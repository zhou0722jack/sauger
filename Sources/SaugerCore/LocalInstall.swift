import Foundation

/// The listener only receives immutable bytes from this gate, never a project URL.
struct LocalInstallPackage: Sendable {
    let bytes: Data
    let bundleID: String
    let version: String
    let name: String
    let kind: ProvisioningProfileMetadata.ProfileKind

    static func verified(_ record: LocalRunRecord, in workspace: Workspace,
                         target: SimulatorTargets.Install? = nil) async throws -> Self {
        guard record.mode == .signedExport, record.ok, record.signed, record.signingVerified,
              record.cdHashSHA256?.count == 64 else { throw Failure("安装需要本项目独立验签通过的签名导出。") }
        try SimulatorTargets.checkBundle(record.bundleID)
        let original = try LocalRunSessionRegistry.shared.record(runID: record.id, workspaceRoot: workspace.root)
        guard original == record, original.stage == .completed, record.artifactSHA256?.count == 64 else {
            throw Failure("导出记录已变更，请重新签名导出。")
        }
        if let target, try target.record(in: workspace) != record {
            throw Failure("安装清单与导出记录不符。")
        }
        try Task.checkCancellation()
        let snapshot = try await IPAContainerStore.shared.snapshot(record, in: workspace)
        defer { withExtendedLifetime(snapshot) {} }
        let report = AppleCodeSignatureVerifier.verifySignedIPA(at: snapshot.url, expectedBundleID: record.bundleID,
            context: .from(.makeDefault()))
        guard report.verified, report.chainTrustEvaluated, report.chainTrustedBySystem,
              report.cdHashSHA256 == record.cdHashSHA256 else {
            throw Failure("安装前复验失败 · " + (report.error ?? "证书链或 CDHash 不匹配"))
        }
        try Task.checkCancellation()
        let entries = try NativeZipReader.readStoredEntries(from: snapshot.url)
        guard let item = entries.first(where: { $0.key.hasSuffix(".app/embedded.mobileprovision") && $0.key.split(separator: "/").count == 3 }),
              let plist = entries[String(item.key.dropLast("embedded.mobileprovision".count)) + "Info.plist"],
              let info = try PropertyListSerialization.propertyList(from: plist.data, format: nil) as? [String: Any],
              let version = info["CFBundleVersion"] as? String, !version.isEmpty
        else { throw Failure("安装清单缺少应用版本或描述文件。") }
        if let target {
            guard target.bundleID == report.bundleID, target.build == version,
                  target.version == info["CFBundleShortVersionString"] as? String else {
                throw Failure("签名 IPA 的标识或版本与安装清单不符，请让助手更新。")
            }
        }
        let profile = try ProvisioningProfileParser.parse(item.value.data, fileName: "embedded.mobileprovision")
        guard [.enterprise, .adHoc, .development].contains(profile.profileKind),
              profile.supportsDevice(nil).supported else { throw Failure("此分发类型不能直接安装到本机。") }
        let bytes = try NativePackage.read(snapshot.url, limit: 100 << 20)
        guard NativeZip.digest(bytes) == record.artifactSHA256?.lowercased() else {
            throw Failure("安装前 SHA-256 复核失败。")
        }
        let name = info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String ?? report.bundleID
        return Self(bytes: bytes, bundleID: report.bundleID, version: version, name: name, kind: profile.profileKind)
    }
}

enum InstallMode: String, Sendable {
    case local
    case oneTap
}

enum InstallHost {
    // Exact names only. Never trust an arbitrary hostname from project data.
    static let localName = "sauger-install.local"
    static let names = [localName, "sauger.localtest.me", "sauger.lvh.me", "127.0.0.1.sslip.io"]
    static let generator = "https://api.palera.in/genPlist"

    static func candidates(after last: String?) -> [String] {
        guard let last, let i = names.firstIndex(of: last) else { return names }
        return Array(names.dropFirst(i + 1) + names.prefix(i + 1))
    }

    static func allowed(_ answers: Set<String>) -> Bool {
        !answers.isEmpty && answers.isSubset(of: ["127.0.0.1", "::1"])
    }

    private static func encode(_ value: String) throws -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        guard let escaped = value.addingPercentEncoding(withAllowedCharacters: safe) else {
            throw Failure("安装参数编码失败。")
        }
        return escaped
    }

    static func remoteManifest(package: LocalInstallPackage, file: URL) throws -> URL {
        guard file.scheme == "http", file.host == "127.0.0.1", file.port != nil,
              file.user == nil, file.password == nil, file.query == nil, file.fragment == nil,
              file.pathComponents.count == 3, UUID(uuidString: file.pathComponents[1]) != nil,
              file.lastPathComponent == "app.ipa" else { throw Failure("临时包地址无效。") }
        let fields = [("bundleid", package.bundleID), ("name", package.name.isEmpty ? package.bundleID : package.name),
                      ("version", package.version), ("fetchurl", file.absoluteString)]
        let query = try fields.map { key, value in key + "=" + (try encode(value)) }.joined(separator: "&")
        guard let url = URL(string: generator + "?" + query) else { throw Failure("无法生成 HTTPS 清单地址。") }
        return url
    }

    static func systemURL(_ manifest: URL) throws -> URL {
        guard manifest.scheme == "https", manifest.user == nil, manifest.password == nil,
              manifest.fragment == nil, manifest.host != nil,
              let url = URL(string: "itms-services://?action=download-manifest&url=" + (try encode(manifest.absoluteString)))
        else { throw Failure("无法生成系统安装请求。") }
        return url
    }
}

/// Union of completed byte ranges. Parallel reads and retries never double count.
struct InstallCoverage {
    private var segments: [Range<Int>] = []
    private(set) var bytes = 0

    mutating func insert(_ range: Range<Int>) {
        guard !range.isEmpty else { return }
        var merged = range
        var retained: [Range<Int>] = []
        for existing in segments {
            if existing.upperBound < merged.lowerBound || existing.lowerBound > merged.upperBound {
                retained.append(existing)
            } else {
                merged = min(merged.lowerBound, existing.lowerBound)..<max(merged.upperBound, existing.upperBound)
            }
        }
        guard retained.count < 1024 else { return }
        retained.append(merged)
        segments = retained
        bytes = retained.reduce(0) { $0 + $1.count }
    }
}

/// A random path per resource and launch. No external manifest is served here.
struct LocalInstallRoute: Sendable {
    let manifestURL: URL
    let ipaURL: URL
    let installURL: URL
    let manifest: Data
    let expires: Date
    let mode: InstallMode
    let probeID = UUID().uuidString
    private let ipa: Data
    private let authority: String

    init(package: LocalInstallPackage, port: UInt16, mode: InstallMode = .local,
         host: String = InstallHost.names[0], now: Date = Date()) throws {
        guard port != 0, !package.bytes.isEmpty, !package.bundleID.isEmpty, !package.version.isEmpty,
              mode == .oneTap || InstallHost.names.contains(host) else { throw Failure("安装参数不完整或主机名无效。") }
        self.mode = mode
        authority = mode == .local ? "\(host):\(port)" : "127.0.0.1:\(port)"
        let origin = (mode == .local ? "https://" : "http://") + authority
        ipaURL = URL(string: origin + "/\(UUID().uuidString)/app.ipa")!
        ipa = package.bytes
        expires = now.addingTimeInterval(180)
        switch mode {
        case .local:
            manifestURL = URL(string: origin + "/\(UUID().uuidString)/manifest.plist")!
            let item: [String: Any] = [
                "assets": [["kind": "software-package", "url": ipaURL.absoluteString]],
                "metadata": ["kind": "software", "bundle-identifier": package.bundleID,
                             "bundle-version": package.version, "title": package.name]
            ]
            manifest = try PropertyListSerialization.data(fromPropertyList: ["items": [item]], format: .xml, options: 0)
        case .oneTap:
            manifestURL = try InstallHost.remoteManifest(package: package, file: ipaURL)
            manifest = Data()
        }
        installURL = try InstallHost.systemURL(manifestURL)
    }

    struct Response {
        let isProbe: Bool
        let isIPA: Bool
        let header: Data
        let content: Data
        let range: Range<Int>
    }

    func response(to request: Data, now: Date = Date()) -> Response? {
        guard now < expires, request.count <= 16_384,
              let text = String(data: request, encoding: .utf8), text.hasSuffix("\r\n\r\n") else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        let line = lines[0].components(separatedBy: " ")
        guard line.count == 3, ["GET", "HEAD"].contains(line[0]), line[2] == "HTTP/1.1",
              (mode == .local && line[1] == manifestURL.path) || line[1] == ipaURL.path else { return nil }
        var probe = false
        var host: String?
        var range: String?
        for field in lines.dropFirst().dropLast(2) {
            guard let colon = field.firstIndex(of: ":"), field.first != " ", field.first != "\t" else { return nil }
            let value = field[field.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch field[..<colon].lowercased() {
            case "x-sauger-probe": guard value == probeID else { return nil }; probe = true
            case "host": guard host == nil else { return nil }; host = value
            case "range": guard range == nil else { return nil }; range = value
            case "transfer-encoding": return nil
            case "content-length": guard value == "0" else { return nil }
            default: break
            }
        }
        guard host?.lowercased() == authority else { return nil }
        let isIPA = line[1] == ipaURL.path
        let data = isIPA ? ipa : manifest
        var bounds = 0..<data.count
        var status = "200 OK"
        var extra = ""
        if let range {
            guard range.hasPrefix("bytes=") else { return nil }
            let pair = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard pair.count == 2, pair.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return nil }
            if pair[0].isEmpty {
                guard let length = Int(pair[1]), length > 0 else { return nil }
                bounds = max(0, data.count - length)..<data.count
            } else {
                guard let start = Int(pair[0]), start < data.count,
                      let end = pair[1].isEmpty ? data.count - 1 : Int(pair[1]), end >= start else { return nil }
                bounds = start..<(min(end, data.count - 1) + 1)
            }
            status = "206 Partial Content"
            extra = "Content-Range: bytes \(bounds.lowerBound)-\(bounds.upperBound - 1)/\(data.count)\r\n"
        }
        let mime = isIPA ? "application/octet-stream" : "text/xml"
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(mime)\r\nContent-Length: \(bounds.count)\r\n" +
            extra + "Accept-Ranges: bytes\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        return Response(isProbe: probe, isIPA: isIPA, header: Data(header.utf8), content: data, range: line[0] == "HEAD" ? 0..<0 : bounds)
    }
}
