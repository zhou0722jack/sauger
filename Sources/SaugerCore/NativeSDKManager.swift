import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Manages manual download, local import, strict validation, atomic install,
/// failure rollback, and safe removal of `Documents/iPhoneOS.sdk` for `native_build`.
///
/// Reference note:
/// - Verified local Xcode 26.5 official SDK metadata:
///   Version = 26.5, CanonicalName = iphoneos26.5, Archs = [arm64e, arm64],
///   Swift & SwiftUI swiftinterface = Swift version 6.3.2 (compatible with built-in CoreCompiler Swift 6.3.3),
///   SDKSettings.json SHA-256 = 6d01ffc01efe09ccb1bbaf5e90a96a34b07bfe049ee77e7352303984193f83f0.
/// - emexlab/Nyxian 0.11.4 NXBootstrap.m line 325 downloads an external ~33.88 MB ZIP whose
///   redistribution license is unverified. Sauger never bundles, uploads, auto-downloads on launch,
///   or labels any third-party source as Apple official. The preset applies only to manual downloads.
///   Users may change it or import a local archive/folder under their own authorization.
final class NativeSDKManager: @unchecked Sendable {
    enum Reference {
        static let nyxianURL = "https://nyxian.app/bootstrap/iPhoneOS26.5.sdk.zip"
        // Digest of the observed third-party ZIP, independent of SDKSettings.json.
        static let nyxianSHA256 = "357fa38f5985f838998e9897b48b14c4adcd0e40241e12b5ef41b50bf75e5bbb"
        static let targetVersion = "26.5"
        static let targetCanonical = "iphoneos26.5"
        static let compilerSwiftVersion = "6.3.3"
        static let verifiedSwiftInterface = "Swift version 6.3.2"
        static let verifiedOfficialSettingsSHA256 =
            "6d01ffc01efe09ccb1bbaf5e90a96a34b07bfe049ee77e7352303984193f83f0"
        static let maxArchiveBytes: Int64 = 512 * 1024 * 1024
        static let maxRedirects = 5
    }

    enum Compatibility: Equatable, Sendable {
        case compatible(String)
        case warning(String)
        case incompatible(String)

        var isCompatible: Bool {
            if case .compatible = self { return true }
            return false
        }

        var isIncompatible: Bool {
            if case .incompatible = self { return true }
            return false
        }

        var message: String {
            switch self {
            case .compatible(let text), .warning(let text), .incompatible(let text):
                return text
            }
        }
    }

    struct SourceConfig: Codable, Equatable, Sendable {
        var urlString: String
        var expectedSHA256: String

        init(urlString: String = Reference.nyxianURL, expectedSHA256: String = "") {
            self.urlString = urlString
            self.expectedSHA256 = expectedSHA256
        }

        var isNyxian: Bool {
            urlString.trimmingCharacters(in: .whitespacesAndNewlines) == Reference.nyxianURL
        }

        mutating func editURL(_ newValue: String) {
            if newValue.trimmingCharacters(in: .whitespacesAndNewlines) !=
                urlString.trimmingCharacters(in: .whitespacesAndNewlines) {
                expectedSHA256 = ""
            }
            urlString = newValue
        }

        func downloadSHA256() throws -> String? {
            try validatedSHA256() ?? (isNyxian ? Reference.nyxianSHA256 : nil)
        }

        func validatedURL() throws -> URL {
            let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw Failure("请先填写你获准使用的 HTTPS iPhoneOS 26.5 SDK ZIP 下载地址")
            }
            guard trimmed.utf8.count <= 2048,
                  trimmed.rangeOfCharacter(from: .controlCharacters.union(.whitespacesAndNewlines)) == nil,
                  let comps = URLComponents(string: trimmed),
                  comps.scheme?.lowercased() == "https",
                  let host = comps.host, !host.isEmpty,
                  comps.user == nil, comps.password == nil,
                  let url = comps.url else {
                throw Failure("下载地址必须是有效的 HTTPS URL，且不能包含用户名、密码或非法字符")
            }
            return url
        }

        func validatedSHA256() throws -> String? {
            let trimmed = expectedSHA256
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard !trimmed.isEmpty else { return nil }
            guard trimmed.count == 64, trimmed.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
                throw Failure("SHA-256 校验值应为 64 位十六进制字符（留空则不校验指定哈希）")
            }
            return trimmed
        }

        var displayHost: String? {
            guard let url = try? validatedURL(), let host = url.host else { return nil }
            return host
        }
    }

    struct Receipt: Codable, Equatable, Sendable {
        let sourceKind: String
        let sourceLabel: String
        let archiveSHA256: String?
        let installedAt: Date
        let installedVersion: String
    }

    struct InstalledInfo: Equatable, Sendable {
        let version: String
        let canonicalName: String
        let displayName: String
        let archs: [String]
        let settingsSHA256: String
        let matchesVerified265Settings: Bool
        let swiftInterface: String
        let swiftUIInterface: String
        let compatibility: Compatibility
        let diskBytes: Int64
        let fileCount: Int
        let sourceLabel: String
        let installedAt: Date?
    }

    enum State: Equatable, Sendable {
        case missing
        case installed(InstalledInfo)
        case invalid(String)
    }

    enum Stage: Equatable, Sendable {
        case downloading(received: Int64, total: Int64?)
        case verifyingChecksum
        case extracting(entries: Int)
        case validatingSDK
        case installing

        var label: String {
            switch self {
            case .downloading(let received, let total):
                let got = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
                if let total, total > 0 {
                    let all = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                    return "正在下载 \(got) / \(all)"
                }
                return "正在下载 \(got)…"
            case .verifyingChecksum:
                return "正在校验压缩包 SHA-256…"
            case .extracting(let entries):
                return entries > 0 ? "正在安全解压（已处理 \(entries) 项）…" : "正在安全解压…"
            case .validatingSDK:
                return "正在校验版本、平台与 Swift/SwiftUI 接口…"
            case .installing:
                return "正在原子替换到 Documents/iPhoneOS.sdk…"
            }
        }

        var fraction: Double? {
            switch self {
            case .downloading(let received, let total):
                guard let total, total > 0 else { return nil }
                return min(0.75, max(0, Double(received) / Double(total) * 0.75))
            case .verifyingChecksum: return 0.78
            case .extracting: return 0.85
            case .validatingSDK: return 0.94
            case .installing: return 0.98
            }
        }
    }

    private static let installLock = NSLock()
    private static let sourceURLKey = "sauger.nativeSDK.sourceURL"
    private static let sourceSHAKey = "sauger.nativeSDK.sourceSHA256"

    let documentsDirectory: URL
    let metadataDirectory: URL
    private let defaults: UserDefaults
    private let fm = FileManager.default

    var sdkURL: URL {
        documentsDirectory.resolvingSymlinksInPath().appendingPathComponent("iPhoneOS.sdk", isDirectory: true)
    }

    private var receiptURL: URL {
        metadataDirectory.appendingPathComponent("NativeSDKReceipt.json")
    }

    init(
        documentsDirectory: URL? = nil,
        metadataDirectory: URL? = nil,
        defaults: UserDefaults = .standard
    ) {
        let defaultDocs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents", isDirectory: true)
        let defaultSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? defaultDocs
        self.documentsDirectory = documentsDirectory ?? defaultDocs
        self.metadataDirectory = metadataDirectory ?? defaultSupport.appendingPathComponent("SaugerToolchains", isDirectory: true)
        self.defaults = defaults
    }

    // MARK: - Persisted Source Config

    func loadSourceConfig() -> SourceConfig {
        // A legacy checksum without a URL must never bind to the preset.
        let saved = defaults.string(forKey: Self.sourceURLKey) ?? ""
        guard !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return SourceConfig() }
        return SourceConfig(
            urlString: saved,
            expectedSHA256: defaults.string(forKey: Self.sourceSHAKey) ?? ""
        )
    }

    func saveSourceConfig(_ config: SourceConfig) {
        defaults.set(config.urlString.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.sourceURLKey)
        defaults.set(config.expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), forKey: Self.sourceSHAKey)
    }

    private func loadReceipt() -> Receipt? {
        guard fm.fileExists(atPath: receiptURL.path),
              let data = try? Data(contentsOf: receiptURL) else { return nil }
        return try? JSONDecoder().decode(Receipt.self, from: data)
    }

    private func saveReceipt(_ receipt: Receipt) {
        do {
            try fm.createDirectory(at: metadataDirectory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(receipt)
            try data.write(to: receiptURL, options: .atomic)
        } catch {}
    }

    private func clearReceipt() {
        try? fm.removeItem(at: receiptURL)
    }

    // MARK: - Inspection & Validation

    func inspectInstalled() -> State {
        let target = sdkURL
        if (try? fm.destinationOfSymbolicLink(atPath: target.path)) != nil {
            return .invalid("Documents/iPhoneOS.sdk 不能是符号链接，请安全移除后重新安装")
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: target.path, isDirectory: &isDir) else {
            return .missing
        }
        guard isDir.boolValue else {
            return .invalid("Documents/iPhoneOS.sdk 不是目录，请检查或移除后重试")
        }
        do {
            let receipt = loadReceipt()
            let info = try validateSDK(
                at: target,
                requireVersion: nil,
                rejectIncompatible: false,
                sourceLabel: receipt?.sourceLabel ?? "本机 Documents/iPhoneOS.sdk（已有外部放置）",
                installedAt: receipt?.installedAt
            )
            return .installed(info)
        } catch {
            return .invalid(error.localizedDescription)
        }
    }

    func validateSDK(
        at root: URL,
        requireVersion: String? = Reference.targetVersion,
        rejectIncompatible: Bool = true,
        allowExternalXcodeTestSymlinks: Bool = false,
        sourceLabel: String = "本地验证",
        installedAt: Date? = nil
    ) throws -> InstalledInfo {
        guard (try? fm.destinationOfSymbolicLink(atPath: root.path)) == nil else {
            throw Failure("SDK 根目录不能是符号链接")
        }
        let canonicalRoot = root.resolvingSymlinksInPath()
        let rootParts = canonicalRoot.pathComponents
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: canonicalRoot.path, isDirectory: &isDir), isDir.boolValue else {
            throw Failure("缺少有效的 iPhoneOS SDK 目录")
        }

        func confinedFile(_ relative: String) throws -> URL {
            let candidate = canonicalRoot.appendingPathComponent(relative)
            let resolved = candidate.resolvingSymlinksInPath()
            guard resolved.pathComponents.starts(with: rootParts) else {
                throw Failure("SDK 文件路径超出安全目录：\(relative)")
            }
            return resolved
        }

        let settingsURL = try confinedFile("SDKSettings.json")
        guard fm.fileExists(atPath: settingsURL.path) else {
            throw Failure("SDK 缺少 SDKSettings.json")
        }
        let settingsAttrs = try fm.attributesOfItem(atPath: settingsURL.path)
        guard settingsAttrs[.type] as? FileAttributeType == .typeRegular,
              let settingsSize = (settingsAttrs[.size] as? NSNumber)?.intValue,
              settingsSize > 0, settingsSize <= 1 << 20 else {
            throw Failure("SDKSettings.json 大小或类型无效")
        }
        let settingsData = try Data(contentsOf: settingsURL)
        guard let info = try JSONSerialization.jsonObject(with: settingsData) as? Object else {
            throw Failure("SDKSettings.json 不是有效的 JSON")
        }

        guard let version = info["Version"] as? String,
              version.range(of: "^[0-9]{1,2}(\\.[0-9]{1,2}){0,2}$", options: .regularExpression) != nil else {
            throw Failure("SDKSettings.json 缺少有效的 iPhoneOS Version 字段")
        }
        if let requireVersion, version != requireVersion {
            throw Failure("期望 iPhoneOS \(requireVersion) SDK，但检测到版本 \(version)")
        }
        let canonicalName = info["CanonicalName"] as? String ?? ""
        guard canonicalName == "iphoneos" + version else {
            throw Failure("SDK 平台不匹配：期望 iphoneos\(version)，实际为 \(canonicalName.isEmpty ? "空" : canonicalName)")
        }
        let supportedTargets = info["SupportedTargets"] as? Object
        let iphoneosTarget = supportedTargets?["iphoneos"] as? Object
        let archs = iphoneosTarget?["Archs"] as? [String] ?? []
        guard archs.contains("arm64") else {
            throw Failure("SDKSettings.json 未声明 iPhoneOS arm64 架构")
        }
        let displayName = (info["DisplayName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "iOS \(version)"
        let settingsSHA256 = NativeZip.digest(settingsData)

        let includeDir = try confinedFile("usr/include")
        var includeIsDir: ObjCBool = false
        guard fm.fileExists(atPath: includeDir.path, isDirectory: &includeIsDir), includeIsDir.boolValue else {
            throw Failure("SDK 缺少 usr/include 头文件目录")
        }
        let libSystem = try confinedFile("usr/lib/libSystem.tbd")
        guard fm.fileExists(atPath: libSystem.path) else {
            throw Failure("SDK 缺少 usr/lib/libSystem.tbd")
        }

        let swiftVersion = try inspectSwiftInterface(
            module: "Swift",
            relativeDir: "usr/lib/swift",
            confinedFile: confinedFile
        )
        let swiftUIVersion = try inspectSwiftInterface(
            module: "SwiftUI",
            relativeDir: "System/Library/Frameworks/SwiftUI.framework/Modules",
            confinedFile: confinedFile
        )

        // Full tree audit: ensure no symlink escapes SDK root and measure size/count.
        var unreadable = false
        guard let enumerator = fm.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey],
            errorHandler: { _, _ in unreadable = true; return false }
        ) else {
            throw Failure("无法遍历校验 SDK 目录")
        }
        var entryCount = 0
        var diskBytes: Int64 = 0
        for case let entry as URL in enumerator {
            if entryCount % 256 == 0 { try Task.checkCancellation() }
            entryCount += 1
            guard entryCount <= 100_000 else {
                throw Failure("SDK 文件数量超过 100,000 限制")
            }
            let values = try entry.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey])
            if values.isSymbolicLink == true {
                let resolved = entry.resolvingSymlinksInPath()
                if !resolved.pathComponents.starts(with: rootParts) {
                    let entryParts = entry.pathComponents
                    let relativePath = entryParts.starts(with: rootParts)
                        ? entryParts.dropFirst(rootParts.count).joined(separator: "/")
                        : entry.lastPathComponent
                    let linkTarget = (try? fm.destinationOfSymbolicLink(atPath: entry.path)) ?? ""
                    if allowExternalXcodeTestSymlinks,
                       SafeZipExtractor.isKnownExternalAppleXcodeTestSymlink(
                           relativePath: relativePath,
                           target: linkTarget
                       ) {
                        continue
                    }
                    throw Failure("SDK 内部符号链接超出安全目录：\(entry.lastPathComponent)")
                }
            } else if values.isDirectory != true {
                diskBytes += Int64(values.fileSize ?? 0)
            }
        }
        guard !unreadable else {
            throw Failure("无法完成 SDK 完整性扫描")
        }

        let compatibility = evaluateCompatibility(
            sdkVersion: version,
            swiftInterface: swiftVersion,
            swiftUIInterface: swiftUIVersion
        )
        if rejectIncompatible && compatibility.isIncompatible {
            throw Failure(compatibility.message)
        }

        // Confirm NativeEnvironment (used directly by native_build) also recognizes this SDK cleanly.
        let probeEnv = NativeEnvironment(
            tools: canonicalRoot,
            sdk: canonicalRoot,
            scratch: canonicalRoot
        )
        guard probeEnv.sdkVersion == version else {
            throw Failure("native_build 无法识别该 SDK 的版本信息")
        }
        if rejectIncompatible, let issue = probeEnv.swiftIssue {
            throw Failure(issue)
        }

        return InstalledInfo(
            version: version,
            canonicalName: canonicalName,
            displayName: displayName,
            archs: archs,
            settingsSHA256: settingsSHA256,
            matchesVerified265Settings: settingsSHA256 == Reference.verifiedOfficialSettingsSHA256,
            swiftInterface: swiftVersion,
            swiftUIInterface: swiftUIVersion,
            compatibility: compatibility,
            diskBytes: diskBytes,
            fileCount: entryCount,
            sourceLabel: sourceLabel,
            installedAt: installedAt
        )
    }

    private func inspectSwiftInterface(
        module: String,
        relativeDir: String,
        confinedFile: (String) throws -> URL
    ) throws -> String {
        for arch in ["arm64", "arm64e"] {
            let rel = "\(relativeDir)/\(module).swiftmodule/\(arch)-apple-ios.swiftinterface"
            let path = try confinedFile(rel)
            guard fm.fileExists(atPath: path.path) else { continue }
            let handle = try FileHandle(forReadingFrom: path)
            defer { try? handle.close() }
            let header = String(decoding: handle.readData(ofLength: 4096), as: UTF8.self)
            guard let verRange = header.range(of: "Swift version [0-9.]+", options: .regularExpression),
                  header.range(of: "-target arm64e?-apple-ios[0-9.]+\\b", options: .regularExpression) != nil else {
                throw Failure("SDK 的 \(module).swiftinterface 头部目标不是 arm64/arm64e iPhoneOS")
            }
            return String(header[verRange])
        }
        throw Failure("SDK 缺少 arm64/arm64e iPhoneOS \(module).swiftinterface")
    }

    private func evaluateCompatibility(
        sdkVersion: String,
        swiftInterface: String,
        swiftUIInterface: String
    ) -> Compatibility {
        let versions = [swiftInterface, swiftUIInterface]
        if versions.contains(where: { $0.hasPrefix("Swift version 6.4.") || $0.hasPrefix("Swift version 7.") }) {
            return .incompatible(
                "iPhoneOS \(sdkVersion) 的 \(swiftInterface) 接口与内置 CoreCompiler Swift \(Reference.compilerSwiftVersion) 不兼容，请提供匹配 Swift 6.3 的 iPhoneOS 26.5 SDK"
            )
        }
        if swiftInterface.hasPrefix("Swift version 6.3.") && swiftUIInterface.hasPrefix("Swift version 6.3.") {
            return .compatible("兼容内置 CoreCompiler Swift \(Reference.compilerSwiftVersion)（\(swiftInterface)）")
        }
        return .warning("检测到 \(swiftInterface) / SwiftUI \(swiftUIInterface)，与已核验的 Swift 6.3.2 接口不同，请通过 native_build probe 复测")
    }

    // MARK: - Download, Extract, Import & Atomic Install

    typealias ArchiveDownloader = @Sendable (
        URLRequest,
        @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws -> (URL, URLResponse)

    func downloadAndInstall(
        config: SourceConfig,
        requireVersion: String? = Reference.targetVersion,
        sessionConfiguration: URLSessionConfiguration? = nil,
        downloader: ArchiveDownloader? = nil,
        onStage: @escaping @Sendable (Stage) -> Void
    ) async throws -> InstalledInfo {
        let url = try config.validatedURL()
        let expectedSHA = try config.downloadSHA256()
        let host = url.host ?? "自定义来源"

        var request = URLRequest(url: url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        onStage(.downloading(received: 0, total: nil))
        let tempArchive: URL
        let response: URLResponse
        if let downloader {
            (tempArchive, response) = try await downloader(request) { received, total in
                onStage(.downloading(received: received, total: total))
            }
        } else {
            let sessionConfig = sessionConfiguration ?? {
                let c = URLSessionConfiguration.ephemeral
                c.urlCache = nil
                c.httpCookieStorage = nil
                c.urlCredentialStorage = nil
                c.timeoutIntervalForRequest = 60
                c.timeoutIntervalForResource = 1200
                return c
            }()
            let delegate = SDKDownloadDelegate(maxBytes: Reference.maxArchiveBytes, maxRedirects: Reference.maxRedirects) { received, total in
                onStage(.downloading(received: received, total: total))
            }
            let session = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            (tempArchive, response) = try await delegate.download(request, using: session)
        }
        defer { try? fm.removeItem(at: tempArchive) }
        try Task.checkCancellation()

        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw Failure("SDK 下载失败（HTTP \(code)），请核对下载地址后重试")
        }

        let sourceLabel = config.isNyxian ? "Nyxian 第三方来源（非 Apple 官方）" : "用户自定义 HTTPS 来源：\(host)（非 Apple 官方）"
        return try installFromArchive(
            tempArchive,
            sourceKind: config.isNyxian ? "nyxian_https" : "custom_https",
            sourceLabel: sourceLabel,
            expectedSHA256: expectedSHA,
            requireVersion: requireVersion,
            onStage: onStage
        )
    }

    func importLocal(
        from url: URL,
        expectedSHA256: String? = nil,
        requireVersion: String? = Reference.targetVersion,
        onStage: @escaping @Sendable (Stage) -> Void
    ) throws -> InstalledInfo {
        guard url.isFileURL else { throw Failure("仅支持导入本机文件或目录") }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw Failure("所选文件或目录不存在")
        }
        if isDir.boolValue {
            return try installFromDirectory(url, requireVersion: requireVersion, onStage: onStage)
        }
        let cleanSHA: String?
        if let expectedSHA256, !expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            cleanSHA = try SourceConfig(urlString: "https://local.invalid", expectedSHA256: expectedSHA256).validatedSHA256()
        } else {
            cleanSHA = nil
        }
        return try installFromArchive(
            url,
            sourceKind: "manual_zip",
            sourceLabel: "手动导入（\(url.lastPathComponent)）",
            expectedSHA256: cleanSHA,
            requireVersion: requireVersion,
            onStage: onStage
        )
    }

    func installFromArchive(
        _ zipURL: URL,
        sourceKind: String = "manual_zip",
        sourceLabel: String = "手动导入压缩包",
        expectedSHA256: String? = nil,
        requireVersion: String? = Reference.targetVersion,
        onStage: @escaping @Sendable (Stage) -> Void
    ) throws -> InstalledInfo {
        try Task.checkCancellation()
        onStage(.verifyingChecksum)
        let archiveDigest = try streamingSHA256(of: zipURL)
        if let expectedSHA256, !expectedSHA256.isEmpty {
            guard archiveDigest == expectedSHA256.lowercased() else {
                throw Failure("压缩包 SHA-256 校验不匹配，已中止安装并保留原有 SDK")
            }
        }

        try fm.createDirectory(at: documentsDirectory, withIntermediateDirectories: true)
        let docsRoot = documentsDirectory.resolvingSymlinksInPath()
        let stagingDir = docsRoot.appendingPathComponent(".sdk-stg-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? fm.removeItem(at: stagingDir) }

        onStage(.extracting(entries: 0))
        _ = try SafeZipExtractor.extract(
            archive: zipURL,
            to: stagingDir,
            limits: SafeZipExtractor.Limits(maxArchiveBytes: Reference.maxArchiveBytes)
        ) { count in
            onStage(.extracting(entries: count))
        }
        try Task.checkCancellation()

        onStage(.validatingSDK)
        let locatedSDK = try locateSDKRoot(in: stagingDir)
        let installedAt = Date()
        let validated = try validateSDK(
            at: locatedSDK,
            requireVersion: requireVersion,
            rejectIncompatible: true,
            sourceLabel: sourceLabel,
            installedAt: installedAt
        )

        onStage(.installing)
        try Task.checkCancellation()
        try commitAtomically(stagedSDK: locatedSDK)
        saveReceipt(Receipt(
            sourceKind: sourceKind,
            sourceLabel: sourceLabel,
            archiveSHA256: archiveDigest,
            installedAt: installedAt,
            installedVersion: validated.version
        ))
        return validated
    }

    func installFromDirectory(
        _ sourceDir: URL,
        requireVersion: String? = Reference.targetVersion,
        onStage: @escaping @Sendable (Stage) -> Void
    ) throws -> InstalledInfo {
        try Task.checkCancellation()
        guard (try? fm.destinationOfSymbolicLink(atPath: sourceDir.path)) == nil else {
            throw Failure("不支持直接导入符号链接目录")
        }
        try fm.createDirectory(at: documentsDirectory, withIntermediateDirectories: true)
        let docsRoot = documentsDirectory.resolvingSymlinksInPath()
        let stagingDir = docsRoot.appendingPathComponent(".sdk-stg-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? fm.removeItem(at: stagingDir) }

        onStage(.extracting(entries: 0))
        try copyDirectorySafely(from: sourceDir, to: stagingDir, limits: SafeZipExtractor.Limits()) { count in
            onStage(.extracting(entries: count))
        }
        try Task.checkCancellation()

        onStage(.validatingSDK)
        let locatedSDK = try locateSDKRoot(in: stagingDir)
        let installedAt = Date()
        let sourceLabel = "手动导入（\(sourceDir.lastPathComponent)）"
        let validated = try validateSDK(
            at: locatedSDK,
            requireVersion: requireVersion,
            rejectIncompatible: true,
            sourceLabel: sourceLabel,
            installedAt: installedAt
        )

        onStage(.installing)
        try Task.checkCancellation()
        try commitAtomically(stagedSDK: locatedSDK)
        saveReceipt(Receipt(
            sourceKind: "manual_folder",
            sourceLabel: sourceLabel,
            archiveSHA256: nil,
            installedAt: installedAt,
            installedVersion: validated.version
        ))
        return validated
    }

    func removeInstalledSDK() throws {
        Self.installLock.lock()
        defer { Self.installLock.unlock() }
        let target = sdkURL
        if (try? fm.destinationOfSymbolicLink(atPath: target.path)) != nil {
            try fm.removeItem(at: target)
            clearReceipt()
            return
        }
        guard fm.fileExists(atPath: target.path) else {
            clearReceipt()
            return
        }
        let removing = target.deletingLastPathComponent()
            .appendingPathComponent(".sdk-rm-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.moveItem(at: target, to: removing)
        do {
            try fm.removeItem(at: removing)
        } catch {
            // Even if async cleanup hits an error, target is already out of Documents/iPhoneOS.sdk.
        }
        clearReceipt()
    }

    // MARK: - Internal Helpers (Atomic Commit & Rollback)

    static func isSafeRedirectURL(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil else {
            return false
        }
        return true
    }

    private func locateSDKRoot(in stagingDir: URL) throws -> URL {
        if fm.fileExists(atPath: stagingDir.appendingPathComponent("SDKSettings.json").path) {
            return stagingDir
        }
        let children = try fm.contentsOfDirectory(
            at: stagingDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        ).filter { url in
            let name = url.lastPathComponent
            return !name.hasPrefix(".") && name != "__MACOSX"
        }
        let dirs = children.filter { url in
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return vals?.isDirectory == true && vals?.isSymbolicLink != true
        }
        let candidates = dirs.filter { fm.fileExists(atPath: $0.appendingPathComponent("SDKSettings.json").path) }
        if candidates.count == 1 {
            return candidates[0]
        }
        // Allow one extra wrapper folder (e.g. SDK/iPhoneOS26.5.sdk) only if unambiguous.
        if dirs.count == 1 {
            let nested = try fm.contentsOfDirectory(
                at: dirs[0],
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
            ).filter { url in
                let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                return vals?.isDirectory == true && vals?.isSymbolicLink != true &&
                    fm.fileExists(atPath: url.appendingPathComponent("SDKSettings.json").path)
            }
            if nested.count == 1 {
                return nested[0]
            }
        }
        throw Failure("未能定位唯一的 iPhoneOS SDK 根目录（缺少 SDKSettings.json 或目录结构不明确）")
    }

    /// Atomically replaces Documents/iPhoneOS.sdk with automatic rollback on failure.
    func commitAtomically(
        stagedSDK: URL,
        injectFailureBeforePublish: (() throws -> Void)? = nil
    ) throws {
        Self.installLock.lock()
        defer { Self.installLock.unlock() }

        let target = sdkURL
        let parent = target.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        let backup = parent.appendingPathComponent(".sdk-bak-\(UUID().uuidString.prefix(8))", isDirectory: true)
        var movedExistingToBackup = false

        if fm.fileExists(atPath: target.path) || (try? fm.destinationOfSymbolicLink(atPath: target.path)) != nil {
            try fm.moveItem(at: target, to: backup)
            movedExistingToBackup = true
        }

        do {
            try injectFailureBeforePublish?()
            try fm.moveItem(at: stagedSDK, to: target)
        } catch {
            if movedExistingToBackup {
                if !fm.fileExists(atPath: target.path) {
                    try? fm.moveItem(at: backup, to: target)
                }
            }
            throw Failure("安装 SDK 时发生错误，已自动回滚保留原有 SDK：\(error.localizedDescription)")
        }

        if movedExistingToBackup {
            try? fm.removeItem(at: backup)
        }
    }

    private func copyDirectorySafely(
        from sourceDir: URL,
        to stagingDir: URL,
        limits: SafeZipExtractor.Limits,
        onProgress: (Int) -> Void
    ) throws {
        let canonicalSource = sourceDir.resolvingSymlinksInPath()
        let sourceParts = canonicalSource.pathComponents
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let canonicalStaging = stagingDir.resolvingSymlinksInPath()
        let stagingParts = canonicalStaging.pathComponents

        guard let enumerator = fm.enumerator(
            at: canonicalSource,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
        ) else {
            throw Failure("无法读取所选 SDK 目录")
        }

        var count = 0
        var totalBytes: Int64 = 0
        var pendingSymlinks = [(dest: URL, relative: String, target: String)]()

        for case let entry as URL in enumerator {
            count += 1
            if count % 64 == 0 {
                try Task.checkCancellation()
                onProgress(count)
            }
            guard count <= limits.maxEntries else {
                throw Failure("SDK 文件数量超过 \(limits.maxEntries) 限制")
            }
            let entryParts = entry.pathComponents
            guard entryParts.starts(with: sourceParts), entryParts.count > sourceParts.count else {
                throw Failure("SDK 导入路径异常")
            }
            let relative = entryParts.dropFirst(sourceParts.count).joined(separator: "/")
            let cleanRelative = try SafeZipExtractor.sanitizeEntryPath(relative)
            let dest = canonicalStaging.appendingPathComponent(cleanRelative)
            guard dest.standardizedFileURL.pathComponents.starts(with: stagingParts) else {
                throw Failure("SDK 导入路径超出安全范围")
            }

            let values = try entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
            if values.isSymbolicLink == true {
                let target = try fm.destinationOfSymbolicLink(atPath: entry.path)
                if SafeZipExtractor.isKnownExternalAppleXcodeTestSymlink(relativePath: cleanRelative, target: target) {
                    continue
                }
                try SafeZipExtractor.validateSymlinkTarget(target, linkRelativePath: cleanRelative)
                let resolvedSource = entry.resolvingSymlinksInPath()
                guard resolvedSource.pathComponents.starts(with: sourceParts) else {
                    throw Failure("检测到超出 SDK 目录范围的符号链接：\(cleanRelative)")
                }
                pendingSymlinks.append((dest, cleanRelative, target))
            } else if values.isDirectory == true {
                try fm.createDirectory(at: dest, withIntermediateDirectories: true)
            } else if values.isRegularFile == true {
                let size = Int64(values.fileSize ?? 0)
                guard size <= limits.maxFileBytes else {
                    throw Failure("单个 SDK 文件超过大小限制：\(cleanRelative)")
                }
                totalBytes += size
                guard totalBytes <= limits.maxTotalBytes else {
                    throw Failure("SDK 目录总大小超过安全上限")
                }
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: entry, to: dest)
            } else {
                throw Failure("不支持的特殊文件类型：\(cleanRelative)")
            }
        }

        for link in pendingSymlinks {
            try fm.createDirectory(at: link.dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: link.dest.path, withDestinationPath: link.target)
            let resolved = link.dest.resolvingSymlinksInPath()
            guard resolved.pathComponents.starts(with: stagingParts) else {
                throw Failure("导入的符号链接超出安全目录：\(link.relative)")
            }
        }
        onProgress(count)
    }

    private func streamingSHA256(of fileURL: URL) throws -> String {
        #if canImport(CryptoKit)
        let reader = try FileHandle(forReadingFrom: fileURL)
        defer { try? reader.close() }
        var hasher = SHA256()
        while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        #else
        let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        return NativeZip.digest(data)
        #endif
    }
}

private final class SDKDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let maxBytes: Int64
    private let maxRedirects: Int
    private let onProgress: @Sendable (Int64, Int64?) -> Void
    private var redirects = 0
    private var lastReported: Int64 = 0
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var result: (URL, URLResponse)?
    private var failure: Failure?
    private let lock = NSLock()
    private var started = false

    init(
        maxBytes: Int64,
        maxRedirects: Int,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) {
        self.maxBytes = maxBytes
        self.maxRedirects = maxRedirects
        self.onProgress = onProgress
    }

    func download(_ request: URLRequest, using session: URLSession) async throws -> (URL, URLResponse) {
        let task = session.downloadTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                defer { lock.unlock() }
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                continuation = cont
                started = true
                task.resume()
            }
        } onCancel: {
            self.lock.lock()
            defer { self.lock.unlock() }
            if self.started { task.cancel() }
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard redirects < maxRedirects,
              NativeSDKManager.isSafeRedirectURL(request.url) else {
            failure = Failure("SDK 下载重定向不安全或次数过多（仅允许 HTTPS）")
            completionHandler(nil)
            return
        }
        redirects += 1
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > maxBytes || (totalBytesExpectedToWrite > 0 && totalBytesExpectedToWrite > maxBytes) {
            failure = Failure("SDK 压缩包超过 512 MiB 安全大小限制，已中止下载")
            downloadTask.cancel()
            return
        }
        if totalBytesWritten - lastReported >= 128 * 1024 || totalBytesWritten == totalBytesExpectedToWrite {
            lastReported = totalBytesWritten
            let expected: Int64? = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
            onProgress(totalBytesWritten, expected)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard failure == nil, let response = downloadTask.response else { return }
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("sauger-sdk-\(UUID().uuidString).zip")
        do {
            try FileManager.default.moveItem(at: location, to: target)
            result = (target, response)
        } catch {
            failure = Failure("无法保存下载的 SDK 临时文件，请检查存储空间")
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { continuation = nil }
        if let result, error == nil, failure == nil {
            continuation?.resume(returning: result)
        } else {
            if let result { try? FileManager.default.removeItem(at: result.0) }
            if failure == nil && (error as? URLError)?.code == .cancelled {
                continuation?.resume(throwing: CancellationError())
            } else {
                continuation?.resume(throwing: failure ?? Failure("下载中断：\(error?.localizedDescription ?? "请检查网络后重试")"))
            }
        }
    }
}
