import Foundation

/// The listener only receives immutable bytes from this gate, never a project URL.
struct LocalInstallPackage: Sendable {
    let bytes: Data
    let bundleID: String
    let version: String
    let name: String
    let kind: ProvisioningProfileMetadata.ProfileKind

    static func verified(_ record: LocalRunRecord, in workspace: Workspace) async throws -> Self {
        guard record.mode == .signedExport, record.ok, record.signed, record.signingVerified,
              record.cdHashSHA256?.count == 64 else { throw Failure("安装需要本项目独立验签通过的签名导出。") }
        let snapshot = try await IPAContainerStore.shared.snapshot(record, in: workspace)
        defer { withExtendedLifetime(snapshot) {} }
        let report = AppleCodeSignatureVerifier.verifySignedIPA(at: snapshot.url, expectedBundleID: record.bundleID,
            context: .from(.makeDefault()))
        guard report.verified, report.chainTrustEvaluated, report.chainTrustedBySystem,
              report.cdHashSHA256 == record.cdHashSHA256 else {
            throw Failure("安装前复验失败 · " + (report.error ?? "证书链或 CDHash 不匹配"))
        }
        let entries = try NativeZipReader.readStoredEntries(from: snapshot.url)
        guard let item = entries.first(where: { $0.key.hasSuffix(".app/embedded.mobileprovision") && $0.key.split(separator: "/").count == 3 }),
              let plist = entries[String(item.key.dropLast("embedded.mobileprovision".count)) + "Info.plist"],
              let info = try PropertyListSerialization.propertyList(from: plist.data, format: nil) as? [String: Any],
              let version = info["CFBundleVersion"] as? String, !version.isEmpty
        else { throw Failure("安装清单缺少应用版本或描述文件。") }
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

/// Single-use origin. The random URL permits retries, HEAD, and byte ranges only
/// for the same two in-memory resources, until the session expires.
struct LocalInstallRoute: Sendable {
    let manifestURL: URL
    let ipaURL: URL
    let installURL: URL
    let manifest: Data
    let expires: Date
    private let ipa: Data
    private let authority: String

    init(package: LocalInstallPackage, port: UInt16, now: Date = Date()) throws {
        authority = "127.0.0.1:\(port)"
        let origin = "https://\(authority)/\(UUID().uuidString)/"
        manifestURL = URL(string: origin + "manifest.plist")!
        ipaURL = URL(string: origin + "app.ipa")!
        var components = URLComponents(string: "itms-services://")!
        components.queryItems = [.init(name: "action", value: "download-manifest"),
                                 .init(name: "url", value: manifestURL.absoluteString)]
        installURL = components.url!
        ipa = package.bytes
        expires = now.addingTimeInterval(120)
        let item: [String: Any] = [
            "assets": [["kind": "software-package", "url": ipaURL.absoluteString]],
            "metadata": ["kind": "software", "bundle-identifier": package.bundleID,
                         "bundle-version": package.version, "title": package.name]
        ]
        manifest = try PropertyListSerialization.data(fromPropertyList: ["items": [item]], format: .xml, options: 0)
    }

    struct Response {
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
              line[1] == manifestURL.path || line[1] == ipaURL.path else { return nil }
        var host: String?
        var range: String?
        for field in lines.dropFirst().dropLast(2) {
            guard let colon = field.firstIndex(of: ":"), field.first != " ", field.first != "\t" else { return nil }
            let value = field[field.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch field[..<colon].lowercased() {
            case "host": guard host == nil else { return nil }; host = value
            case "range": guard range == nil else { return nil }; range = value
            case "transfer-encoding": return nil
            case "content-length": guard value == "0" else { return nil }
            default: break
            }
        }
        guard host == authority else { return nil }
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
        return Response(header: Data(header.utf8), content: data, range: line[0] == "HEAD" ? 0..<0 : bounds)
    }
}
