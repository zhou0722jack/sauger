import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

enum IPAStage {
    static func run<T>(_ stage: String, _ work: () throws -> T) throws -> T {
        do { return try work() }
        catch is CancellationError { throw CancellationError() }
        catch let error as Failure { throw Failure("[\(stage)] " + error.localizedDescription) }
        catch {
            let e = error as NSError
            let underlying = e.userInfo[NSUnderlyingErrorKey] as? NSError
            let posix = e.domain == NSPOSIXErrorDomain ? e : underlying
            let code = posix?.domain == NSPOSIXErrorDomain ? "errno=\(posix!.code)" : "code=\(e.code)"
            throw Failure("[\(stage)] 文件操作失败（\(code)），请检查文件权限、可用空间和文件是否仍在本机。")
        }
    }
}

/// A copy of an archive, never a registered or installed app. No paths from the
/// archive or its metadata are used as storage keys.
struct IPAContainer: Identifiable, Codable, Equatable, Sendable {
    enum Origin: String, Codable, Sendable { case project, picker }

    /// Persisted preparation state for the isolated `Runtime/` directory (`Bundle/<App>.app`
    /// + `Data/`). Optional on `IPAContainer` for full backward compatibility with older `record.json`.
    struct RuntimeState: Codable, Equatable, Sendable {
        let preparedAt: Date?
        let appBundleRelativePath: String?
        let executableRelativePath: String?
        let resignedTeamID: String?
        let resignedCDHashSHA256: String?
        let patchedToDylib: Bool
        let nestedBinariesSigned: Int
        let kernelLVVerified: Bool?
    }

    let id: UUID
    let importedAt: Date
    let origin: Origin
    let name: String
    let bundleID: String
    let version: String
    let build: String
    let executable: String
    let minimumOS: Int
    let hasSignatureCommand: Bool
    let fileCount: Int
    let byteCount: Int
    let sha256: String
    let matchesBuildRecord: Bool
    var runtime: RuntimeState?

    init(
        id: UUID,
        importedAt: Date,
        origin: Origin,
        name: String,
        bundleID: String,
        version: String,
        build: String,
        executable: String,
        minimumOS: Int,
        hasSignatureCommand: Bool,
        fileCount: Int,
        byteCount: Int,
        sha256: String,
        matchesBuildRecord: Bool,
        runtime: RuntimeState? = nil
    ) {
        self.id = id
        self.importedAt = importedAt
        self.origin = origin
        self.name = name
        self.bundleID = bundleID
        self.version = version
        self.build = build
        self.executable = executable
        self.minimumOS = minimumOS
        self.hasSignatureCommand = hasSignatureCommand
        self.fileCount = fileCount
        self.byteCount = byteCount
        self.sha256 = sha256
        self.matchesBuildRecord = matchesBuildRecord
        self.runtime = runtime
    }

    var minimumLabel: String {
        "\(minimumOS >> 16).\((minimumOS >> 8) & 255).\(minimumOS & 255)"
    }

    static let limits = SafeZipExtractor.Limits(
        maxArchiveBytes: 512 << 20, maxEntries: 8192,
        maxFileBytes: 256 << 20, maxTotalBytes: 1024 << 20, maxSymlinkBytes: 0
    )

    static func inspect(_ archive: URL, origin: Origin, expectedDigest: String?) throws -> Self {
        let fingerprint = try IPAContainerStore.stream(archive)
        if let expectedDigest, expectedDigest.lowercased() != fingerprint.sha256 {
            throw Failure("IPA 与本项目构建记录的 SHA-256 不符，请检查产物")
        }
        var app: String?, executable: String?, image: NativeMachO?
        var pendingFatExecutable: (path: String, slice: GuestMachOPatcher.FatSliceInfo)?
        var info = [String: Any]()
        var count = 0
        func field(_ key: String) -> String? {
            guard let value = info[key] as? String, !value.isEmpty, value.utf8.count <= 255,
                  value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            return value
        }
        let invalid = Failure("需要 Payload 下唯一的 .app、有效 Info.plist 和对应的 iPhoneOS arm64 主程序")
        try SafeZipExtractor.inspectFiles(archive, limits: limits, prefixLimit: { path in
            let parts = path.split(separator: "/")
            guard parts.count == 3, parts[0] == "Payload",
                  parts[2] == "Info.plist" || String(parts[2]) == executable else { return 0 }
            return 1 << 20
        }) { path, bytes, size in
            if bytes != nil { count += 1 }
            let parts = path.split(separator: "/")
            guard parts.count >= 2, parts[0].lowercased() == "payload" else { return }
            let folder = String(parts[1])
            guard parts[0] == "Payload", folder.hasSuffix(".app"), folder.count > 4,
                  app == nil || folder == app else { throw invalid }
            app = folder
            guard parts.count == 3, let bytes else { return }
            if parts[2] == "Info.plist" {
                guard bytes.count == size,
                      let plist = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any]
                else { throw invalid }
                info = plist
                guard field("CFBundlePackageType") == "APPL",
                      let file = field("CFBundleExecutable"), !file.hasPrefix("."),
                      !file.contains("/"), !file.contains("\\"), !file.contains(":"),
                      info["CFBundleSupportedPlatforms"] == nil || info["CFBundleSupportedPlatforms"] as? [String] == ["iPhoneOS"]
                else { throw invalid }
                executable = file
            } else if String(parts[2]) == executable {
                if let fatSlice = try GuestMachOPatcher.parseFatArm64SliceRange(bytes, totalFileSize: size) {
                    let neededPrefix = min(fatSlice.size, 1 << 20)
                    if fatSlice.offset + neededPrefix <= bytes.count {
                        let slicePrefix = Data(bytes[fatSlice.offset..<(fatSlice.offset + neededPrefix)])
                        image = try NativeMachO(slicePrefix, kind: .executable, inspectedFileSize: fatSlice.size)
                    } else {
                        pendingFatExecutable = (path, fatSlice)
                    }
                } else {
                    image = try NativeMachO(bytes, kind: .executable, inspectedFileSize: size)
                }
            }
        }
        if image == nil, let pending = pendingFatExecutable {
            let slicePrefix = try SafeZipExtractor.readEntryRange(
                archive,
                entryPath: pending.path,
                offset: pending.slice.offset,
                length: min(pending.slice.size, 1 << 20),
                limits: limits
            )
            image = try NativeMachO(slicePrefix, kind: .executable, inspectedFileSize: pending.slice.size)
        }
        guard let image, let executable, let bundle = field("CFBundleIdentifier"),
              bundle.range(of: #"^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$"#, options: .regularExpression) != nil,
              let build = field("CFBundleVersion"), let version = field("CFBundleShortVersionString")
        else { throw invalid }
        return Self(id: UUID(), importedAt: Date(), origin: origin,
                    name: field("CFBundleDisplayName") ?? field("CFBundleName") ?? executable,
                    bundleID: bundle, version: version, build: build, executable: executable,
                    minimumOS: image.minimum, hasSignatureCommand: image.hasSignatureCommand,
                    fileCount: count, byteCount: fingerprint.size, sha256: fingerprint.sha256,
                    matchesBuildRecord: expectedDigest != nil, runtime: nil)
    }
}

/// Handle describing a prepared, isolated Guest runtime container (`Runtime/Bundle/<App>.app`
/// + `Runtime/Data/`) ready for Phase 2/3 loading without touching `original.ipa`.
struct PreparedGuestRuntime: Equatable, Sendable {
    let containerID: UUID
    let bundleID: String
    let executableName: String
    let runtimeRootURL: URL
    let appBundleURL: URL
    let executableURL: URL
    let dataRootURL: URL
    let runtimeState: IPAContainer.RuntimeState
    let patchReport: GuestMachOPatchReport?
    let verificationReport: CodeSignatureVerificationReport?
    let kernelLVResult: GuestKernelLVResult?
    let skippedItems: [String]
}

/// Keeps an isolated, verified export alive until the system picker releases
/// it. On cancellation or error only this freshly-created directory is removed.
final class IPAExportSnapshot: Identifiable, Sendable {
    let url: URL
    private let directory: URL

    fileprivate init(bundleID: String) throws {
        guard bundleID.range(of: #"^[A-Za-z0-9.-]{1,240}$"#, options: .regularExpression) != nil else {
            throw Failure("无法生成安全的 IPA 文件名")
        }
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("IPA-" + UUID().uuidString)
        url = directory.appendingPathComponent(bundleID + ".ipa")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

/// UI-only, serialized across simulator panes. Neither tools nor projects receive
/// a URL to the library, a security-scoped bookmark or a signing capability.
actor IPAContainerStore {
    static let shared = IPAContainerStore()
    struct Product: Identifiable, Sendable {
        let id: String
        let modified: Date
        let digest: String?
        fileprivate let owner: URL
    }

    private let fm = FileManager.default
    private let base: URL
    private let registry: LocalRunSessionRegistry

    init(base: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SaugerIPAContainers"), registry: LocalRunSessionRegistry = .shared) {
        self.base = base
        self.registry = registry
    }

    private func library(_ workspace: Workspace) throws -> URL {
        // The random iOS home directory prefix may change across updates.
        let path = workspace.root.path
        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path + "/"
        let key = workspace.mode.rawValue + "|" + (path.hasPrefix(home) ? "~/" + path.dropFirst(home.count) : path)
        let folder = base.appendingPathComponent(NativeZip.digest(Data(key.utf8)))
        for directory in [base, folder] {
            let resolved = directory.resolvingSymlinksInPath().pathComponents
            guard !resolved.starts(with: workspace.root.pathComponents),
                  !workspace.root.pathComponents.starts(with: resolved)
            else { throw Failure("IPA 存储目录与项目重叠") }
            if !fm.fileExists(atPath: directory.path) {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                #if os(iOS)
                var url = directory
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try url.setResourceValues(values)
                #endif
            }
            guard try fm.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory
            else { throw Failure("IPA 存储目录不可用") }
        }
        return folder
    }

    private func directory(_ id: UUID, in workspace: Workspace) throws -> URL {
        let folder = try library(workspace).appendingPathComponent(id.uuidString)
        guard try fm.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType == .typeDirectory
        else { throw Failure("找不到当前项目的应用副本") }
        return folder
    }

    func list(in workspace: Workspace) throws -> [IPAContainer] {
        let names = try fm.contentsOfDirectory(atPath: library(workspace).path)
        return names.compactMap { name -> IPAContainer? in
            guard let id = UUID(uuidString: name), id.uuidString == name,
                  let folder = try? directory(id, in: workspace),
                  let data = try? NativePackage.read(folder.appendingPathComponent("record.json"), limit: 16 << 10),
                  let record = try? JSONDecoder().decode(IPAContainer.self, from: data), record.id == id else { return nil }
            return record
        }.sorted { $0.importedAt > $1.importedAt }
    }

    func products(in workspace: Workspace) throws -> [Product] {
        let records = registry.ipaDigests(workspaceRoot: workspace.root)
        var results = [Product]()
        for name in try fm.contentsOfDirectory(atPath: workspace.root.path) where name.hasPrefix("NativeBuild-") {
            try Task.checkCancellation()
            guard UUID(uuidString: String(name.dropFirst("NativeBuild-".count))) != nil,
                  let children = try? workspace.list(name) else { continue }
            for path in children where path.lowercased().hasSuffix(".ipa") {
                guard let url = try? workspace.url(path),
                      let attrs = try? fm.attributesOfItem(atPath: url.path),
                      attrs[.type] as? FileAttributeType == .typeRegular else { continue }
                results.append(Product(id: path, modified: attrs[.modificationDate] as? Date ?? .distantPast,
                                       digest: records[path], owner: workspace.root))
            }
        }
        return results.sorted { $0.modified > $1.modified }
    }

    /// Freeze the exact build output before giving it to Files, Share or OTA.
    func snapshot(_ record: LocalRunRecord, in workspace: Workspace) throws -> IPAExportSnapshot {
        guard record.ok, let path = record.artifactPath, path.hasSuffix(".ipa"),
              let digest = record.artifactSHA256, digest.count == 64,
              record.mode == .unsignedExport || (record.mode == .signedExport && record.signed && record.signingVerified)
        else { throw Failure("没有可复核的导出记录。") }
        let file = try workspace.url(path)
        let snapshot = try IPAExportSnapshot(bundleID: file.deletingPathExtension().lastPathComponent)
        let check = try IPAStage.run("导出复核") {
            try Self.stream(file, to: snapshot.url, projectRoot: workspace.root)
        }
        guard check.sha256 == digest.lowercased(), try Self.stream(snapshot.url).sha256 == check.sha256 else {
            throw Failure("导出 IPA 与原构建 SHA-256 不符。")
        }
        return snapshot
    }

    func add(_ product: Product, in workspace: Workspace) throws -> IPAContainer {
        guard product.owner == workspace.root else { throw Failure("构建产物不属于当前项目") }
        let url = try IPAStage.run("导入项目原包") { try workspace.url(product.id) }
        return try store(url, origin: .project, digest: product.digest, in: workspace)
    }

    /// Imports a freshly built IPA artifact located strictly inside the current workspace
    /// (always tagged `origin: .project`). Never reads external picker paths or other workspaces.
    func importProjectArtifact(
        relativePath: String,
        expectedDigest: String?,
        in workspace: Workspace
    ) throws -> IPAContainer {
        let url = try IPAStage.run("导入项目原包") { try workspace.url(relativePath) }
        return try store(url, origin: .project, digest: expectedDigest, in: workspace)
    }

    func importPickedFile(_ url: URL, in workspace: Workspace) throws -> IPAContainer {
        #if os(iOS) || os(macOS)
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        #endif
        return try store(url, origin: .picker, digest: nil, in: workspace)
    }

    private func store(_ url: URL, origin: IPAContainer.Origin, digest: String?, in workspace: Workspace) throws -> IPAContainer {
        guard url.isFileURL, url.pathExtension.lowercased() == "ipa" else { throw Failure("请选择 .ipa 文件") }
        try Task.checkCancellation()
        let root = try IPAStage.run("暂存目录") { try library(workspace) }
        let stage = root.appendingPathComponent(".import-" + UUID().uuidString)
        try IPAStage.run("暂存目录") { try fm.createDirectory(at: stage, withIntermediateDirectories: false) }
        defer { try? fm.removeItem(at: stage) }
        let copy = stage.appendingPathComponent("original.ipa")
        let source = try IPAStage.run(origin == .project ? "导入项目原包" : "导入文件原包") {
            try Self.stream(url, to: copy, projectRoot: origin == .project ? workspace.root : nil)
        }
        let record = try IPAStage.run("暂存复核") {
            try IPAContainer.inspect(copy, origin: origin, expectedDigest: digest)
        }
        guard record.sha256 == source.sha256 else { throw Failure("IPA 暂存副本与原文件不符") }
        try JSONEncoder().encode(record).write(to: stage.appendingPathComponent("record.json"), options: .withoutOverwriting)
        try Task.checkCancellation()
        try IPAStage.run("保存副本") { try fm.moveItem(at: stage, to: root.appendingPathComponent(record.id.uuidString)) }
        return record
    }

    // Recheck the actual byte count while reading, even if a file provider or
    // concurrent project edit changes the input after the initial size check.
    fileprivate static func stream(_ url: URL, to destination: URL? = nil,
                                   projectRoot: URL? = nil) throws -> (size: Int, sha256: String) {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let limit = Int(IPAContainer.limits.maxArchiveBytes)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.referenceCount] as? NSNumber)?.intValue ?? 1 == 1,
              let size = (attrs[.size] as? NSNumber)?.intValue, (22...limit).contains(size)
        else { throw Failure("请选择不超过 512 MiB 的普通 IPA 文件，不能使用链接") }
        #if canImport(Darwin) || canImport(Glibc)
        // Foundation may present /private/var as /var on iOS. Allow platform
        // aliases only above the validated workspace, never in a project path.
        let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW
        func openFailure(_ code: Int32) -> Failure {
            Failure("打开 IPA 失败（errno=\(code)），请检查文件权限、链接或项目是否已移动。")
        }
        let fd: Int32
        if let root = projectRoot {
            let components = url.pathComponents.dropFirst(root.pathComponents.count)
            guard url.pathComponents.starts(with: root.pathComponents), !components.isEmpty,
                  components.allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("/") }) else {
                throw Failure("IPA 路径超出项目")
            }
            #if canImport(Darwin)
            // Resolve only the trusted workspace root. Compare its directory
            // identity before/after opening, and reject links below the root.
            var rootStatus = stat()
            guard lstat(root.path, &rootStatus) == 0 else { throw openFailure(errno) }
            guard rootStatus.st_mode & S_IFMT == S_IFDIR else { throw Failure("项目根目录不可用或已被替换。") }
            guard let canonical = realpath(root.path, nil) else { throw openFailure(errno) }
            defer { free(canonical) }
            var parent = open(canonical, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            #else
            var parent = open(root.path, flags | O_DIRECTORY)
            #endif
            guard parent >= 0 else { throw openFailure(errno) }
            defer { close(parent) }
            #if canImport(Darwin)
            var openedRoot = stat()
            guard fstat(parent, &openedRoot) == 0, rootStatus.st_dev == openedRoot.st_dev,
                  rootStatus.st_ino == openedRoot.st_ino else { throw Failure("打开 IPA 时项目目录被替换。") }
            #endif
            for part in components.dropLast() {
                let child = openat(parent, part, flags | O_DIRECTORY)
                guard child >= 0 else { throw openFailure(errno) }
                close(parent)
                parent = child
            }
            fd = openat(parent, url.lastPathComponent, flags)
            guard fd >= 0 else { throw openFailure(errno) }
        } else {
            fd = url.withUnsafeFileSystemRepresentation { open($0!, flags) }
            guard fd >= 0 else { throw openFailure(errno) }
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        func validateOpenFile() throws {
            var status = stat()
            var current = stat()
            guard fstat(fd, &status) == 0, lstat(url.path, &current) == 0,
                  status.st_mode & S_IFMT == S_IFREG, status.st_nlink == 1, status.st_size == size,
                  status.st_dev == current.st_dev, status.st_ino == current.st_ino,
                  (attrs[.systemFileNumber] as? NSNumber)?.uint64Value == UInt64(status.st_ino)
            else { throw Failure("文件已改变或不是普通文件，请重新选择") }
        }
        try validateOpenFile()
        #else
        let handle = try FileHandle(forReadingFrom: url)
        #endif
        defer { try? handle.close() }
        let output = try destination.map { file in
            try IPAStage.run("创建暂存副本") {
                #if canImport(Darwin) || canImport(Glibc)
                let dest = open(file.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_CREAT | O_EXCL, 0o600)
                guard dest >= 0 else { throw Failure("errno=\(errno)") }
                return FileHandle(fileDescriptor: dest, closeOnDealloc: true)
                #else
                try Data().write(to: file, options: .withoutOverwriting)
                return try FileHandle(forWritingTo: file)
                #endif
            }
        }
        defer { try? output?.close() }
        #if canImport(CryptoKit)
        var hash = SHA256()
        #else
        var hash = PureSHA256()
        #endif
        var count = 0
        while let block = try handle.read(upToCount: 256 << 10), !block.isEmpty {
            try Task.checkCancellation()
            count += block.count
            guard count <= size else { throw Failure("读取时 IPA 已更改") }
            hash.update(data: block)
            try IPAStage.run("写入暂存副本") { try output?.write(contentsOf: block) }
        }
        guard count == size else { throw Failure("未能完整读取 IPA") }
        #if canImport(Darwin) || canImport(Glibc)
        try validateOpenFile()
        #endif
        try IPAStage.run("同步暂存副本") { try output?.synchronize() }
        #if canImport(CryptoKit)
        return (count, hash.finalize().map { String(format: "%02x", $0) }.joined())
        #else
        return (count, hash.finalizeHex())
        #endif
    }

    func verify(_ record: IPAContainer, in workspace: Workspace) throws {
        try verify(record, in: workspace, copyingTo: nil)
    }

    func export(_ record: IPAContainer, in workspace: Workspace) throws -> IPAExportSnapshot {
        let snapshot = try IPAExportSnapshot(bundleID: record.bundleID)
        try verify(record, in: workspace, copyingTo: snapshot.url)
        return snapshot
    }

    private func verify(_ record: IPAContainer, in workspace: Workspace, copyingTo destination: URL?) throws {
        let url = try directory(record.id, in: workspace).appendingPathComponent("original.ipa")
        let checked = try IPAStage.run("副本复核") { try Self.stream(url, to: destination) }
        guard checked.size == record.byteCount, checked.sha256 == record.sha256
        else { throw Failure("副本 SHA-256 与导入时不符，已阻止导出") }
    }

    func delete(_ id: UUID, in workspace: Workspace) throws {
        try fm.removeItem(at: directory(id, in: workspace))
    }

    /// Unpacks `original.ipa` into an isolated staging directory under `<uuid>/`, creates
    /// `Runtime/Bundle/<App>.app` and `Runtime/Data/{Documents,Library/Preferences,Library/Caches,tmp}`,
    /// patches the Guest executable to `MH_DYLIB`, recursively re-signs via Keychain, runs
    /// mandatory independent verification + kernel `F_CHECK_LV`, and atomically swaps `Runtime/`
    /// and `record.json` while keeping `original.ipa` strictly read-only.
    func prepareForRuntime(
        _ record: IPAContainer,
        in workspace: Workspace,
        expectedHostTeamID: String?,
        certificateManager: SigningCertificateManager = .makeDefault(),
        now: Date = Date()
    ) throws -> PreparedGuestRuntime {
        try Task.checkCancellation()
        let containerDir = try directory(record.id, in: workspace)


        // 1. Verify read-only original.ipa integrity before unpacking.
        let verified = try export(record, in: workspace)
        defer { withExtendedLifetime(verified) {} }

        // 2. Open Keychain signing session & fail-fast on Team ID mismatch before unpacking.
        let session = try IPAStage.run("重签身份预检") { try certificateManager.openActiveSigningSession(now: now) }
        guard let certTeamID = LiveProcessProbe.normalizeTeamID(session.context.record.organizationalUnit),
              !certTeamID.isEmpty else {
            throw Failure("本机钥匙串 P12 证书缺少 Team ID（OU 字段），无法准备 Guest 运行容器。")
        }
        if let hostTeam = LiveProcessProbe.normalizeTeamID(expectedHostTeamID) {
            guard certTeamID == hostTeam else {
                throw Failure("Team ID 不匹配：宿主 Team ID（\(hostTeam)）与本机 P12 证书 Team ID（\(certTeamID)）不一致，已阻断容器重签。")
            }
        }

        // 3. Stage unpacking & resigning in an atomic temp directory (cleaned on any failure).
        let stageDir = containerDir.appendingPathComponent(".runtime-stage-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stageDir) }

        let extractDir = stageDir.appendingPathComponent("extract", isDirectory: true)
        _ = try IPAStage.run("解包") { try SafeZipExtractor.extract(archive: verified.url, to: extractDir, limits: IPAContainer.limits) }

        // Locate single Payload/<App>.app directory.
        let payloadDir = extractDir.appendingPathComponent("Payload", isDirectory: true)
        let payloadItems = try fm.contentsOfDirectory(atPath: payloadDir.path).filter { $0.hasSuffix(".app") }
        guard payloadItems.count == 1, let appFolderName = payloadItems.first,
              appFolderName.count > 4, !appFolderName.contains("/"), !appFolderName.contains("\\"), !appFolderName.contains("..") else {
            throw Failure("IPA 中缺少唯一的 Payload/<App>.app 目录。")
        }
        let extractedAppURL = payloadDir.appendingPathComponent(appFolderName, isDirectory: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: extractedAppURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw Failure("解压后的 Payload/\(appFolderName) 不是有效目录。")
        }

        // Build staged Runtime/{Bundle/<App>.app, Data/{Documents,Library/Preferences,Library/Caches,tmp}}.
        let stagedRuntimeRoot = stageDir.appendingPathComponent("Runtime", isDirectory: true)
        let stagedBundleParent = stagedRuntimeRoot.appendingPathComponent("Bundle", isDirectory: true)
        let stagedAppURL = stagedBundleParent.appendingPathComponent(appFolderName, isDirectory: true)
        let stagedDataRoot = stagedRuntimeRoot.appendingPathComponent("Data", isDirectory: true)

        try fm.createDirectory(at: stagedBundleParent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.moveItem(at: extractedAppURL, to: stagedAppURL)
        for sub in ["Documents", "Library/Preferences", "Library/Caches", "tmp"] {
            try fm.createDirectory(
                at: stagedDataRoot.appendingPathComponent(sub, isDirectory: true),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }

        // 4. Patch main executable to dylib, recursively re-sign, and run independent verification + kernel LV.
        let outcome = try AppleGuestBundleResigner.resignGuestAppBundle(
            at: stagedAppURL,
            session: session,
            expectedHostTeamID: expectedHostTeamID,
            signingTime: now
        )
        try Task.checkCancellation()

        if outcome.kernelLV.evaluated && !outcome.kernelLV.passed {
            throw Failure("[内核验签] F_CHECK_LV 拒绝运行（errno=\(outcome.kernelLV.errnoValue ?? 0)），请核对宿主与重签身份、设备权限。")
        }

        // 5. Build persisted RuntimeState and atomically swap `<uuid>/Runtime` + `record.json`.
        let appRelPath = "Runtime/Bundle/\(appFolderName)"
        let execRelPath = "\(appRelPath)/\(outcome.executableName)"
        let runtimeState = IPAContainer.RuntimeState(
            preparedAt: now,
            appBundleRelativePath: appRelPath,
            executableRelativePath: execRelPath,
            resignedTeamID: outcome.teamID,
            resignedCDHashSHA256: outcome.cdHashSHA256,
            patchedToDylib: outcome.mainPatchReport.patchedFileType == GuestMachOPatcher.mhDylib,
            nestedBinariesSigned: outcome.nestedBinariesSigned.count,
            kernelLVVerified: outcome.kernelLV.evaluated ? outcome.kernelLV.passed : nil
        )

        var updatedRecord = record
        updatedRecord.runtime = runtimeState
        let encodedRecord = try JSONEncoder().encode(updatedRecord)

        let finalRuntimeRoot = containerDir.appendingPathComponent("Runtime", isDirectory: true)
        let backupRuntimeRoot = containerDir.appendingPathComponent(".runtime-backup-" + UUID().uuidString, isDirectory: true)
        let hadExistingRuntime = fm.fileExists(atPath: finalRuntimeRoot.path)

        do {
            if hadExistingRuntime {
                try fm.moveItem(at: finalRuntimeRoot, to: backupRuntimeRoot)
            }
            try fm.moveItem(at: stagedRuntimeRoot, to: finalRuntimeRoot)
            try encodedRecord.write(to: containerDir.appendingPathComponent("record.json"), options: .atomic)
            if hadExistingRuntime {
                try? fm.removeItem(at: backupRuntimeRoot)
            }
        } catch {
            // Rollback Runtime swap so existing Runtime/ and record.json remain intact on failure.
            if fm.fileExists(atPath: finalRuntimeRoot.path) {
                try? fm.removeItem(at: finalRuntimeRoot)
            }
            if hadExistingRuntime && fm.fileExists(atPath: backupRuntimeRoot.path) {
                try? fm.moveItem(at: backupRuntimeRoot, to: finalRuntimeRoot)
            }
            throw error
        }

        let finalAppURL = containerDir.appendingPathComponent(appRelPath, isDirectory: true)
        let finalExecURL = containerDir.appendingPathComponent(execRelPath)
        let finalDataURL = finalRuntimeRoot.appendingPathComponent("Data", isDirectory: true)

        return PreparedGuestRuntime(
            containerID: record.id,
            bundleID: outcome.bundleID,
            executableName: outcome.executableName,
            runtimeRootURL: finalRuntimeRoot,
            appBundleURL: finalAppURL,
            executableURL: finalExecURL,
            dataRootURL: finalDataURL,
            runtimeState: runtimeState,
            patchReport: outcome.mainPatchReport,
            verificationReport: outcome.verification,
            kernelLVResult: outcome.kernelLV,
            skippedItems: outcome.skippedItems
        )
    }

    /// Queries the prepared isolated Guest runtime container for a stored IPA record.
    /// Returns `nil` if the container has not yet been prepared or if runtime files are missing.
    func preparedRuntime(for record: IPAContainer, in workspace: Workspace) throws -> PreparedGuestRuntime? {
        let containerDir = try directory(record.id, in: workspace)
        let recordURL = containerDir.appendingPathComponent("record.json")
        let latestRecord: IPAContainer
        if let data = try? NativePackage.read(recordURL, limit: 64 << 10),
           let decoded = try? JSONDecoder().decode(IPAContainer.self, from: data),
           decoded.id == record.id {
            latestRecord = decoded
        } else {
            latestRecord = record
        }

        guard let state = latestRecord.runtime,
              state.patchedToDylib,
              let appRel = state.appBundleRelativePath, !appRel.isEmpty,
              let execRel = state.executableRelativePath, !execRel.isEmpty else {
            return nil
        }

        let rootComponents = containerDir.resolvingSymlinksInPath().pathComponents
        func confinedURL(_ relative: String) -> URL? {
            guard !relative.hasPrefix("/"), !relative.contains(".."), !relative.contains("\\") else { return nil }
            let url = containerDir.appendingPathComponent(relative)
            guard url.resolvingSymlinksInPath().pathComponents.starts(with: rootComponents) else { return nil }
            return url
        }

        guard let runtimeRootURL = confinedURL("Runtime"),
              let appBundleURL = confinedURL(appRel),
              let executableURL = confinedURL(execRel),
              let dataRootURL = confinedURL("Runtime/Data") else {
            return nil
        }

        var appIsDir: ObjCBool = false
        var dataIsDir: ObjCBool = false
        guard fm.fileExists(atPath: appBundleURL.path, isDirectory: &appIsDir), appIsDir.boolValue,
              fm.fileExists(atPath: dataRootURL.path, isDirectory: &dataIsDir), dataIsDir.boolValue,
              fm.fileExists(atPath: executableURL.path) else {
            return nil
        }

        return PreparedGuestRuntime(
            containerID: latestRecord.id,
            bundleID: latestRecord.bundleID,
            executableName: latestRecord.executable,
            runtimeRootURL: runtimeRootURL,
            appBundleURL: appBundleURL,
            executableURL: executableURL,
            dataRootURL: dataRootURL,
            runtimeState: state,
            patchReport: nil,
            verificationReport: nil,
            kernelLVResult: nil,
            skippedItems: []
        )
    }
}
