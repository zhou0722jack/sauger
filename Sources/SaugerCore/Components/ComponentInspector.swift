import Foundation

/// Structured pre-installation inspection report presented to the user before committing files.
struct ComponentInspectionReport: Equatable, Sendable {
    struct SubcomponentReport: Equatable, Sendable, Identifiable {
        let relativePath: String
        let optional: Bool
        let manifest: ComponentManifest
        let fileCount: Int
        let uncompressedByteCount: Int64

        var id: String { manifest.id }
    }

    let manifest: ComponentManifest
    let kind: ComponentPackageKind
    let isLegacyFallback: Bool
    let legacyFallbackReason: String?
    let wrapperDirectory: String?
    let archiveByteCount: Int64
    let uncompressedByteCount: Int64
    let fileCount: Int
    let hasChecksumsFile: Bool
    let checksumsRelativePath: String?
    let requiredHostCapabilities: [ComponentHostCapability]
    let missingHostCapabilities: [ComponentHostCapability]
    let permissions: [ComponentPermission]
    let dependencies: [String]
    let missingDependencies: [String]
    let secretSlots: [ComponentSecretSlot]
    let subcomponents: [SubcomponentReport]

    var canInstallOnCurrentHost: Bool {
        missingHostCapabilities.isEmpty
    }
}

/// Zero-extraction in-memory pre-flight inspector for component `.zip` archives and directories.
enum ComponentInspector {
    private static let legacySkillMaxBytes = 64 * 1024
    private static let wasmMagic = Data([0x00, 0x61, 0x73, 0x6D])

    private struct ScannedFile {
        let size: Int64
        let capturedPrefix: Data
    }

    private struct ScannedTree {
        let files: [String: ScannedFile] // normalized relative POSIX path -> metadata
        let dirs: Set<String>
        let wrapperDirectory: String?
        let archiveByteCount: Int64
        let totalUncompressedBytes: Int64
        let maxSingleFileBytes: Int64

        func hasFile(_ path: String) -> Bool { files[path] != nil }
        func hasPath(_ path: String) -> Bool { files[path] != nil || dirs.contains(path) }

        func subtree(at prefix: String) -> ScannedTree {
            let pfx = prefix.hasSuffix("/") ? prefix : prefix + "/"
            var subFiles = [String: ScannedFile]()
            var total: Int64 = 0
            var maxFile: Int64 = 0
            for (path, info) in files where path.hasPrefix(pfx) {
                let rel = String(path.dropFirst(pfx.count))
                subFiles[rel] = info
                total += info.size
                if info.size > maxFile { maxFile = info.size }
            }
            return ScannedTree(
                files: subFiles,
                dirs: Self.computeDirs(from: subFiles.keys),
                wrapperDirectory: nil,
                archiveByteCount: total,
                totalUncompressedBytes: total,
                maxSingleFileBytes: maxFile
            )
        }

        static func computeDirs<S: Sequence>(from paths: S) -> Set<String> where S.Element == String {
            var dirs = Set<String>()
            for path in paths {
                let parts = path.split(separator: "/")
                if parts.count > 1 {
                    var acc = ""
                    for idx in 0..<(parts.count - 1) {
                        acc = acc.isEmpty ? String(parts[idx]) : "\(acc)/\(parts[idx])"
                        dirs.insert(acc)
                    }
                }
            }
            return dirs
        }
    }

    /// Inspects a `.zip` archive strictly in memory using `SafeZipExtractor.inspectFiles`
    /// without extracting any files to disk.
    static func inspectArchive(
        at archiveURL: URL,
        availableHostCapabilities: Set<ComponentHostCapability>,
        installedComponentIDs: Set<String> = []
    ) throws -> ComponentInspectionReport {
        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: archiveURL.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let archiveSize = (attrs[.size] as? NSNumber)?.int64Value,
              archiveSize >= 22 else {
            throw Failure("所选文件不是有效的 ZIP 压缩包")
        }

        let outerLimits = ComponentPackageKind.bundle.zipLimits
        guard archiveSize <= outerLimits.maxArchiveBytes else {
            throw Failure("组件压缩包超过 512 MiB 最大上限")
        }

        let scanResult: (tree: ScannedTree, usedConfinedSymlinks: Bool)
        do {
            let tree = try scanZip(archiveURL, archiveSize: archiveSize, limits: outerLimits, allowConfinedSymlinks: false)
            scanResult = (tree, false)
        } catch {
            let msg = error.localizedDescription
            if msg.contains("符号链接") {
                // Only legacy Apple iPhoneOS.sdk archives may contain confined symlinks;
                // every normal component archive with symlinks must still be rejected.
                let retryTree = try scanZip(archiveURL, archiveSize: archiveSize, limits: outerLimits, allowConfinedSymlinks: true)
                let rootManifests = rootManifestFiles(in: retryTree)
                let isLegacySDK = rootManifests.isEmpty
                    && retryTree.hasFile("SDKSettings.json")
                    && retryTree.hasFile("usr/lib/libSystem.tbd")
                guard isLegacySDK else {
                    throw error
                }
                scanResult = (retryTree, true)
            } else {
                throw error
            }
        }

        let fallbackNameHint = archiveURL.deletingPathExtension().lastPathComponent
        let report = try evaluateTree(
            scanResult.tree,
            isArchive: true,
            fallbackNameHint: fallbackNameHint,
            availableHostCapabilities: availableHostCapabilities,
            installedComponentIDs: installedComponentIDs,
            allowBundle: true
        )
        if scanResult.usedConfinedSymlinks && !report.isLegacyFallback {
            throw Failure("普通组件压缩包禁止包含符号链接")
        }
        return report
    }

    /// Inspects an already-extracted directory on disk (e.g. under `Documents/Components/`).
    static func inspectDirectory(
        at directoryURL: URL,
        availableHostCapabilities: Set<ComponentHostCapability>,
        installedComponentIDs: Set<String> = []
    ) throws -> ComponentInspectionReport {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directoryURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw Failure("组件目录不存在：\(directoryURL.lastPathComponent)")
        }
        if (try? fm.destinationOfSymbolicLink(atPath: directoryURL.path)) != nil {
            throw Failure("组件目录不能是符号链接：\(directoryURL.lastPathComponent)")
        }

        let canonicalRoot = directoryURL.resolvingSymlinksInPath()
        let rootParts = canonicalRoot.pathComponents
        guard let enumerator = fm.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        ) else {
            throw Failure("无法遍历组件目录：\(directoryURL.lastPathComponent)")
        }

        var files = [String: ScannedFile]()
        var seenLower = Set<String>()
        var totalBytes: Int64 = 0
        var maxSingle: Int64 = 0

        for case let entry as URL in enumerator {
            try Task.checkCancellation()
            let parts = entry.pathComponents
            guard parts.starts(with: rootParts), parts.count > rootParts.count else { continue }
            let relative = parts.dropFirst(rootParts.count).joined(separator: "/")
            if SafeZipExtractor.shouldIgnoreMetadataPath(relative) {
                if (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    enumerator.skipDescendants()
                }
                continue
            }
            let vals = try entry.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
            if vals.isSymbolicLink == true {
                throw Failure("组件目录禁止包含符号链接：\(relative)")
            }
            if vals.isDirectory == true { continue }
            guard vals.isRegularFile == true else {
                throw Failure("组件目录包含不支持的特殊文件：\(relative)")
            }
            let clean = try SafeZipExtractor.sanitizeEntryPath(relative)
            guard seenLower.insert(clean.lowercased()).inserted else {
                throw Failure("组件目录存在大小写冲突的重复路径：\(clean)")
            }
            let size = Int64(vals.fileSize ?? 0)
            totalBytes += size
            if size > maxSingle { maxSingle = size }
            let cap = capturePrefixLimit(forPath: clean)
            let prefix: Data
            if cap > 0 && size > 0 {
                let handle = try FileHandle(forReadingFrom: entry)
                defer { try? handle.close() }
                prefix = (try handle.read(upToCount: cap)) ?? Data()
            } else {
                prefix = Data()
            }
            files[clean] = ScannedFile(size: size, capturedPrefix: prefix)
        }

        let tree = ScannedTree(
            files: files,
            dirs: ScannedTree.computeDirs(from: files.keys),
            wrapperDirectory: nil,
            archiveByteCount: totalBytes,
            totalUncompressedBytes: totalBytes,
            maxSingleFileBytes: maxSingle
        )
        return try evaluateTree(
            tree,
            isArchive: false,
            fallbackNameHint: directoryURL.lastPathComponent,
            availableHostCapabilities: availableHostCapabilities,
            installedComponentIDs: installedComponentIDs,
            allowBundle: true
        )
    }

    // MARK: - Internal Scanning & Evaluation

    private static func capturePrefixLimit(forPath rawPath: String) -> Int {
        let leaf = rawPath.split(separator: "/").last.map(String.init) ?? rawPath
        if leaf.hasPrefix("sauger.") && leaf.hasSuffix(".json") {
            return 512 * 1024
        }
        if leaf == "SKILL.md" {
            return legacySkillMaxBytes + 1
        }
        if leaf == "SDKSettings.json" {
            return 256 * 1024
        }
        if leaf == "checksums.sha256" {
            return 1 << 20
        }
        if leaf.lowercased().hasSuffix(".wasm") {
            return 4
        }
        return 0
    }

    private static func scanZip(
        _ archiveURL: URL,
        archiveSize: Int64,
        limits: SafeZipExtractor.Limits,
        allowConfinedSymlinks: Bool
    ) throws -> ScannedTree {
        var rawFiles = [String: ScannedFile]()
        var totalBytes: Int64 = 0
        var maxSingle: Int64 = 0

        try SafeZipExtractor.inspectFiles(
            archiveURL,
            limits: limits,
            allowZIP64: true,
            ignoreMetadata: true,
            allowConfinedSymlinks: allowConfinedSymlinks,
            prefixLimit: { entryName in
                capturePrefixLimit(forPath: entryName)
            },
            visit: { entryName, prefix, uncompressedSize in
                guard let prefix else { return } // directory entry
                let clean = try SafeZipExtractor.sanitizeEntryPath(entryName)
                let sz = Int64(uncompressedSize)
                rawFiles[clean] = ScannedFile(size: sz, capturedPrefix: prefix)
                totalBytes += sz
                if sz > maxSingle { maxSingle = sz }
            }
        )

        guard !rawFiles.isEmpty else {
            throw Failure("组件压缩包为空（不包含任何有效文件）")
        }

        // Strip a single top-level wrapper folder if every non-ignored file sits inside it.
        var wrapperDir: String?
        let firstSegments = Set(rawFiles.keys.compactMap { path -> String? in
            guard let slash = path.firstIndex(of: "/") else { return nil }
            return String(path[..<slash])
        })
        let allNested = rawFiles.keys.allSatisfy { $0.contains("/") }
        let normalizedFiles: [String: ScannedFile]
        if allNested && firstSegments.count == 1, let onlyWrapper = firstSegments.first {
            wrapperDir = onlyWrapper
            let prefix = onlyWrapper + "/"
            var stripped = [String: ScannedFile]()
            stripped.reserveCapacity(rawFiles.count)
            for (path, info) in rawFiles {
                stripped[String(path.dropFirst(prefix.count))] = info
            }
            normalizedFiles = stripped
        } else {
            normalizedFiles = rawFiles
        }

        return ScannedTree(
            files: normalizedFiles,
            dirs: ScannedTree.computeDirs(from: normalizedFiles.keys),
            wrapperDirectory: wrapperDir,
            archiveByteCount: archiveSize,
            totalUncompressedBytes: totalBytes,
            maxSingleFileBytes: maxSingle
        )
    }

    private static func rootManifestFiles(in tree: ScannedTree) -> [String] {
        tree.files.keys
            .filter { !$0.contains("/") && $0.hasPrefix("sauger.") && $0.hasSuffix(".json") }
            .sorted()
    }

    private static func evaluateTree(
        _ tree: ScannedTree,
        isArchive: Bool,
        fallbackNameHint: String,
        availableHostCapabilities: Set<ComponentHostCapability>,
        installedComponentIDs: Set<String>,
        allowBundle: Bool
    ) throws -> ComponentInspectionReport {
        let rootManifests = rootManifestFiles(in: tree)

        if rootManifests.count > 1 {
            throw Failure("发现多个组件识别文件（禁止在非 Bundle 包根目录混合）：\(rootManifests.joined(separator: "、"))")
        }

        if let manifestFile = rootManifests.first {
            guard let kind = ComponentPackageKind.fromManifestFileName(manifestFile) else {
                throw Failure("不支持的组件识别文件名：\(manifestFile)")
            }
            if kind == .bundle && !allowBundle {
                throw Failure("禁止在 Bundle 子组件中继续嵌套 Bundle")
            }
            try enforceTierLimits(tree: tree, kind: kind, isArchive: isArchive)

            guard let fileInfo = tree.files[manifestFile] else {
                throw Failure("无法读取组件清单：\(manifestFile)")
            }
            guard Int64(fileInfo.capturedPrefix.count) == fileInfo.size else {
                throw Failure("组件清单体积超过 512 KiB 限制：\(manifestFile)")
            }
            let manifest = try ComponentManifest.decode(from: fileInfo.capturedPrefix, expectedFileName: manifestFile)
            try validateReferencedFiles(manifest: manifest, in: tree)

            let declaredChecksums = manifest.checksums
            let effectiveChecksumsPath: String?
            if let declared = declaredChecksums {
                guard tree.hasFile(declared) else {
                    throw Failure("清单声明的校验和文件不存在：\(declared)")
                }
                effectiveChecksumsPath = declared
            } else if tree.hasFile("checksums.sha256") {
                effectiveChecksumsPath = "checksums.sha256"
            } else {
                effectiveChecksumsPath = nil
            }

            if kind == .bundle, let bundlePayload = manifest.bundle {
                var subReports = [ComponentInspectionReport.SubcomponentReport]()
                var seenSubIDs = Set<String>()
                var allPerms = Set<ComponentPermission>(manifest.permissions)
                var allHosts = Set<ComponentHostCapability>(manifest.requiresHost)
                var allDeps = Set<String>(manifest.dependencies)
                var allSecretsByKey = [String: ComponentSecretSlot]()
                for s in manifest.secrets { allSecretsByKey[s.key] = s }

                for entry in bundlePayload.components {
                    let subTree = tree.subtree(at: entry.path)
                    guard !subTree.files.isEmpty else {
                        throw Failure("Bundle 子组件目录为空或不存在：\(entry.path)")
                    }
                    let subEval = try evaluateTree(
                        subTree,
                        isArchive: isArchive,
                        fallbackNameHint: entry.path.split(separator: "/").last.map(String.init) ?? entry.path,
                        availableHostCapabilities: availableHostCapabilities,
                        installedComponentIDs: installedComponentIDs,
                        allowBundle: false
                    )
                    guard !subEval.isLegacyFallback else {
                        throw Failure("Bundle 子组件必须包含显式 sauger.<domain>.json 清单：\(entry.path)")
                    }
                    guard seenSubIDs.insert(subEval.manifest.id).inserted else {
                        throw Failure("Bundle 内存在重复子组件 ID：\(subEval.manifest.id)")
                    }
                    subReports.append(ComponentInspectionReport.SubcomponentReport(
                        relativePath: entry.path,
                        optional: entry.optional,
                        manifest: subEval.manifest,
                        fileCount: subEval.fileCount,
                        uncompressedByteCount: subEval.uncompressedByteCount
                    ))
                    allPerms.formUnion(subEval.manifest.permissions)
                    if !entry.optional {
                        allHosts.formUnion(subEval.manifest.requiresHost)
                    }
                    allDeps.formUnion(subEval.manifest.dependencies)
                    for s in subEval.manifest.secrets {
                        allSecretsByKey[s.key] = s
                    }
                }

                // Dependencies provided by siblings in the same bundle are considered satisfied.
                let externalDeps = allDeps.subtracting(seenSubIDs).sorted()
                let missingDeps = externalDeps.filter { !installedComponentIDs.contains($0) }
                let requiredHostsSorted = allHosts.sorted { $0.rawValue < $1.rawValue }
                let missingHosts = requiredHostsSorted.filter { !availableHostCapabilities.contains($0) }

                return ComponentInspectionReport(
                    manifest: manifest,
                    kind: .bundle,
                    isLegacyFallback: false,
                    legacyFallbackReason: nil,
                    wrapperDirectory: tree.wrapperDirectory,
                    archiveByteCount: tree.archiveByteCount,
                    uncompressedByteCount: tree.totalUncompressedBytes,
                    fileCount: tree.files.count,
                    hasChecksumsFile: effectiveChecksumsPath != nil,
                    checksumsRelativePath: effectiveChecksumsPath,
                    requiredHostCapabilities: requiredHostsSorted,
                    missingHostCapabilities: missingHosts,
                    permissions: allPerms.sorted { $0.rawValue < $1.rawValue },
                    dependencies: externalDeps,
                    missingDependencies: missingDeps,
                    secretSlots: allSecretsByKey.values.sorted { $0.key < $1.key },
                    subcomponents: subReports
                )
            }

            let missingHosts = manifest.requiresHost.filter { !availableHostCapabilities.contains($0) }
            let missingDeps = manifest.dependencies.filter { !installedComponentIDs.contains($0) }
            return ComponentInspectionReport(
                manifest: manifest,
                kind: kind,
                isLegacyFallback: false,
                legacyFallbackReason: nil,
                wrapperDirectory: tree.wrapperDirectory,
                archiveByteCount: tree.archiveByteCount,
                uncompressedByteCount: tree.totalUncompressedBytes,
                fileCount: tree.files.count,
                hasChecksumsFile: effectiveChecksumsPath != nil,
                checksumsRelativePath: effectiveChecksumsPath,
                requiredHostCapabilities: manifest.requiresHost,
                missingHostCapabilities: missingHosts,
                permissions: manifest.permissions,
                dependencies: manifest.dependencies,
                missingDependencies: missingDeps,
                secretSlots: manifest.secrets,
                subcomponents: []
            )
        }

        // Legacy fallback 1: top-level SKILL.md (<= 64 KiB) without sauger.*.json
        if let skillInfo = tree.files["SKILL.md"] {
            guard skillInfo.size > 0 && skillInfo.size <= Int64(legacySkillMaxBytes) else {
                throw Failure("兜底识别的 SKILL.md 为空或超过 64 KiB 限制")
            }
            try enforceTierLimits(tree: tree, kind: .skill, isArchive: isArchive)
            let rawName = tree.wrapperDirectory ?? fallbackNameHint
            let slug = sanitizeLegacySlug(rawName, fallback: "skill")
            let id = "legacy.\(slug)"
            let summary = extractSkillSummary(from: skillInfo.capturedPrefix) ?? "通过 SKILL.md 兼容导入的技能包"
            let manifest = ComponentManifest(
                format: ComponentPackageKind.skill.expectedFormat,
                id: id,
                name: rawName.isEmpty ? slug : rawName,
                version: "1.0.0",
                summary: String(summary.prefix(160)),
                minSaugerVersion: "1.2.0",
                skill: SkillPayload(entry: "SKILL.md")
            )
            try manifest.validate()
            return ComponentInspectionReport(
                manifest: manifest,
                kind: .skill,
                isLegacyFallback: true,
                legacyFallbackReason: "未包含 sauger.skill.json，已按顶层 SKILL.md 兼容识别",
                wrapperDirectory: tree.wrapperDirectory,
                archiveByteCount: tree.archiveByteCount,
                uncompressedByteCount: tree.totalUncompressedBytes,
                fileCount: tree.files.count,
                hasChecksumsFile: false,
                checksumsRelativePath: nil,
                requiredHostCapabilities: [],
                missingHostCapabilities: [],
                permissions: [],
                dependencies: [],
                missingDependencies: [],
                secretSlots: [],
                subcomponents: []
            )
        }

        // Legacy fallback 2: standard iPhoneOS.sdk archive (SDKSettings.json + usr/lib/libSystem.tbd)
        if let settingsInfo = tree.files["SDKSettings.json"], tree.hasFile("usr/lib/libSystem.tbd") {
            try enforceTierLimits(tree: tree, kind: .toolchain, isArchive: isArchive)
            let sdkMeta = parseLegacySDKSettings(settingsInfo.capturedPrefix)
            let version = normalizeSemVer(sdkMeta.version ?? "1.0.0")
            let slug = sanitizeLegacySlug(sdkMeta.canonicalName ?? tree.wrapperDirectory ?? fallbackNameHint, fallback: "iphoneos-sdk")
            let id = "legacy.\(slug)"
            let displayName = sdkMeta.displayName ?? "iPhoneOS SDK \(sdkMeta.version ?? "")".trimmingCharacters(in: .whitespaces)
            let manifest = ComponentManifest(
                format: ComponentPackageKind.toolchain.expectedFormat,
                id: id,
                name: displayName,
                version: version,
                summary: "通过标准 SDKSettings.json 结构兼容识别的 iOS SDK 工具链",
                minSaugerVersion: "1.2.0",
                toolchain: ToolchainPayload(role: .sdk, sdkSettings: "SDKSettings.json")
            )
            try manifest.validate()
            return ComponentInspectionReport(
                manifest: manifest,
                kind: .toolchain,
                isLegacyFallback: true,
                legacyFallbackReason: "未包含 sauger.toolchain.json，已按标准 iPhoneOS SDK 结构兼容识别",
                wrapperDirectory: tree.wrapperDirectory,
                archiveByteCount: tree.archiveByteCount,
                uncompressedByteCount: tree.totalUncompressedBytes,
                fileCount: tree.files.count,
                hasChecksumsFile: false,
                checksumsRelativePath: nil,
                requiredHostCapabilities: [],
                missingHostCapabilities: [],
                permissions: [],
                dependencies: [],
                missingDependencies: [],
                secretSlots: [],
                subcomponents: []
            )
        }

        throw Failure("未识别到有效的组件清单（根目录缺少 sauger.<domain>.json，且不符合 SKILL.md 或 SDK 兼容格式）")
    }

    private static func enforceTierLimits(tree: ScannedTree, kind: ComponentPackageKind, isArchive: Bool) throws {
        let limits = kind.zipLimits
        if isArchive && tree.archiveByteCount > limits.maxArchiveBytes {
            throw Failure("组件压缩包体积超出 \(kind.displayTitle) 上限（\(ByteCountFormatter.string(fromByteCount: limits.maxArchiveBytes, countStyle: .binary))）")
        }
        guard tree.files.count <= limits.maxEntries else {
            throw Failure("组件条目数（\(tree.files.count)）超出 \(kind.displayTitle) 上限（\(limits.maxEntries)）")
        }
        guard tree.maxSingleFileBytes <= limits.maxFileBytes else {
            throw Failure("组件内存在超过 \(kind.displayTitle) 单文件上限的文件")
        }
        guard tree.totalUncompressedBytes <= limits.maxTotalBytes else {
            throw Failure("组件解包总大小超出 \(kind.displayTitle) 安全上限")
        }
    }

    private static func validateReferencedFiles(manifest: ComponentManifest, in tree: ScannedTree) throws {
        for path in manifest.referencedFilePaths {
            guard tree.hasFile(path) else {
                throw Failure("清单引用的必备文件缺失：\(path)")
            }
        }
        for path in manifest.referencedFlexiblePaths {
            guard tree.hasPath(path) else {
                throw Failure("清单引用的路径不存在：\(path)")
            }
        }
        for wasmPath in manifest.expectedWasmPaths {
            guard let info = tree.files[wasmPath], info.capturedPrefix.starts(with: wasmMagic) else {
                throw Failure("WASM 文件魔数无效（缺少 \\0asm 头）：\(wasmPath)")
            }
        }
    }

    private static func sanitizeLegacySlug(_ raw: String, fallback: String) -> String {
        let lowered = raw.lowercased()
        var out = ""
        var prevDash = false
        for scalar in lowered.unicodeScalars {
            let v = scalar.value
            if (v >= 97 && v <= 122) || (v >= 48 && v <= 57) {
                out.unicodeScalars.append(scalar)
                prevDash = false
            } else if (v == 45 || v == 95 || v == 46 || v == 32), !out.isEmpty, !prevDash {
                out.append("-")
                prevDash = true
            }
        }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "-._"))
        if out.isEmpty { out = fallback }
        if out.count > 50 { out = String(out.prefix(50)).trimmingCharacters(in: CharacterSet(charactersIn: "-._")) }
        if out.isEmpty { out = fallback }
        return out
    }

    private static func extractSkillSummary(from data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("description:") {
                let value = trimmed.dropFirst("description:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { return value }
            }
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "---" || trimmed.isEmpty { continue }
            if trimmed.hasPrefix("#") {
                let heading = trimmed.drop(while: { $0 == "#" || $0 == " " })
                if !heading.isEmpty { return String(heading) }
            } else {
                return trimmed
            }
        }
        return nil
    }

    private static func parseLegacySDKSettings(_ data: Data) -> (version: String?, canonicalName: String?, displayName: String?) {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return (nil, nil, nil)
        }
        return (
            version: obj["Version"] as? String,
            canonicalName: obj["CanonicalName"] as? String,
            displayName: obj["DisplayName"] as? String
        )
    }

    private static func normalizeSemVer(_ raw: String) -> String {
        if ComponentSemVer.parse(raw) != nil { return raw }
        let parts = raw.split(separator: ".").compactMap { Int($0) }
        switch parts.count {
        case 1: return "\(parts[0]).0.0"
        case 2: return "\(parts[0]).\(parts[1]).0"
        case 3...: return "\(parts[0]).\(parts[1]).\(parts[2])"
        default: return "1.0.0"
        }
    }
}
