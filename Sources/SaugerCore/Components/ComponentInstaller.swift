import Foundation

/// Atomic installer, verifier, rescan engine, and safe uninstaller for `Documents/Components/`.
final class ComponentInstaller: @unchecked Sendable {
    struct SkippedOptional: Equatable, Sendable {
        let relativePath: String
        let reason: String
    }

    struct InstallResult: Equatable, Sendable {
        let installed: [ComponentInstallRecord]
        let skippedOptional: [SkippedOptional]
        let report: ComponentInspectionReport
    }

    struct RescanSummary: Equatable, Sendable {
        let verifiedTrusted: [String]
        let dataModified: [String]
        let tamperedSuspended: [String]
        let newlyDiscoveredPending: [String]
        let missingFromDisk: [String]
    }

    let documentsDirectory: URL
    let trustVault: ComponentTrustVault
    private let lock = NSLock()
    private let fm = FileManager.default

    var componentsRootURL: URL {
        documentsDirectory.resolvingSymlinksInPath().appendingPathComponent("Components", isDirectory: true)
    }

    init(
        documentsDirectory: URL? = nil,
        trustVault: ComponentTrustVault = ComponentTrustVault()
    ) {
        if let documentsDirectory {
            self.documentsDirectory = documentsDirectory
        } else {
            self.documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents", isDirectory: true)
        }
        self.trustVault = trustVault
    }

    func domainDirectory(for domain: ComponentDomain) -> URL {
        componentsRootURL.appendingPathComponent(domain.folderName, isDirectory: true)
    }

    func installDirectory(domain: ComponentDomain, id: String) -> URL {
        domainDirectory(for: domain).appendingPathComponent(id, isDirectory: true)
    }

    // MARK: - Full Installation Pipeline

    /// Inspects, stages, verifies `checksums.sha256`, applies backup exclusion flags,
    /// atomically replaces destination directories with automatic rollback on failure,
    /// and updates `ComponentTrustVault`.
    func installArchive(
        at archiveURL: URL,
        availableHostCapabilities: Set<ComponentHostCapability>,
        sourceLabel: String? = nil,
        autoEnable: Bool = true,
        now: Date = Date(),
        injectFailureBeforeCommit: ((String) throws -> Void)? = nil
    ) throws -> InstallResult {
        lock.lock()
        defer { lock.unlock() }

        let initialRegistry = try trustVault.loadRegistry()
        let initialTrust = try trustVault.loadTrust()
        let installedIDs = Set(initialRegistry.components.keys)

        let report = try ComponentInspector.inspectArchive(
            at: archiveURL,
            availableHostCapabilities: availableHostCapabilities,
            installedComponentIDs: installedIDs
        )
        guard report.canInstallOnCurrentHost else {
            let names = report.missingHostCapabilities.map(\.displayTitle).joined(separator: "、")
            throw Failure("当前宿主缺少必需能力，无法安装：\(names)")
        }

        let stagingRoot = fm.temporaryDirectory.appendingPathComponent("sauger-comp-stage-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingRoot) }

        let extractedDir = stagingRoot.appendingPathComponent("extracted", isDirectory: true)
        let rejectSymlinks = !(report.isLegacyFallback && report.kind == .toolchain)
        _ = try SafeZipExtractor.extract(
            archive: archiveURL,
            to: extractedDir,
            limits: report.kind.zipLimits,
            rejectSymlinks: rejectSymlinks
        )

        let effectiveRoot: URL
        if let wrapper = report.wrapperDirectory {
            effectiveRoot = extractedDir.appendingPathComponent(wrapper, isDirectory: true)
        } else {
            effectiveRoot = extractedDir
        }

        // Strict checksums.sha256 verification when declared or present.
        if let csPath = report.checksumsRelativePath {
            try verifyChecksumsFile(at: effectiveRoot, checksumsRelativePath: csPath)
        }

        let label = sourceLabel ?? archiveURL.lastPathComponent

        if report.kind == .bundle {
            return try commitBundle(
                report: report,
                stagedRoot: effectiveRoot,
                availableHostCapabilities: availableHostCapabilities,
                sourceLabel: label,
                autoEnable: autoEnable,
                initialRegistry: initialRegistry,
                initialTrust: initialTrust,
                now: now,
                injectFailureBeforeCommit: injectFailureBeforeCommit
            )
        }

        guard let domain = report.kind.domain else {
            throw Failure("无法确定组件安装目标域")
        }

        // Re-verify sub-level manifest if not legacy fallback
        let record = try commitSingleComponent(
            stagedDir: effectiveRoot,
            domain: domain,
            manifest: report.manifest,
            isLegacyFallback: report.isLegacyFallback,
            sourceLabel: label,
            autoEnable: autoEnable,
            existingRecord: initialRegistry.components[report.manifest.id],
            now: now,
            injectFailureBeforeCommit: injectFailureBeforeCommit
        )
        return InstallResult(installed: [record], skippedOptional: [], report: report)
    }

    // MARK: - Bundle Atomic Commit & Rollback

    private struct CommittedBackup {
        let componentID: String
        let targetURL: URL
        let backupURL: URL?
    }

    private func commitBundle(
        report: ComponentInspectionReport,
        stagedRoot: URL,
        availableHostCapabilities: Set<ComponentHostCapability>,
        sourceLabel: String,
        autoEnable: Bool,
        initialRegistry: ComponentRegistrySnapshot,
        initialTrust: ComponentTrustSnapshot,
        now: Date,
        injectFailureBeforeCommit: ((String) throws -> Void)?
    ) throws -> InstallResult {
        var committedBackups = [CommittedBackup]()
        var installedRecords = [ComponentInstallRecord]()
        var skippedOptional = [SkippedOptional]()

        do {
            for sub in report.subcomponents {
                let subDir = stagedRoot.appendingPathComponent(sub.relativePath, isDirectory: true)
                let missingHosts = sub.manifest.requiresHost.filter { !availableHostCapabilities.contains($0) }
                if !missingHosts.isEmpty {
                    let msg = "缺少宿主能力：\(missingHosts.map(\.displayTitle).joined(separator: "、"))"
                    if sub.optional {
                        skippedOptional.append(SkippedOptional(relativePath: sub.relativePath, reason: msg))
                        continue
                    }
                    throw Failure("必需子组件 \(sub.manifest.id) 无法安装（\(msg)）")
                }

                // If the subcomponent itself contains a checksums file, verify it as well.
                let subCS = sub.manifest.checksums ?? (fm.fileExists(atPath: subDir.appendingPathComponent("checksums.sha256").path) ? "checksums.sha256" : nil)
                if let subCS {
                    do {
                        try verifyChecksumsFile(at: subDir, checksumsRelativePath: subCS)
                    } catch {
                        if sub.optional {
                            skippedOptional.append(SkippedOptional(relativePath: sub.relativePath, reason: error.localizedDescription))
                            continue
                        }
                        throw error
                    }
                }

                guard let domain = sub.manifest.domain else {
                    throw Failure("Bundle 子组件缺少有效域：\(sub.relativePath)")
                }

                do {
                    let (record, backup) = try stageAndSwapDirectory(
                        stagedDir: subDir,
                        domain: domain,
                        manifest: sub.manifest,
                        isLegacyFallback: false,
                        sourceLabel: "\(sourceLabel)::\(sub.relativePath)",
                        autoEnable: autoEnable,
                        existingRecord: initialRegistry.components[sub.manifest.id],
                        now: now,
                        injectFailureBeforeCommit: injectFailureBeforeCommit
                    )
                    committedBackups.append(backup)
                    installedRecords.append(record)
                } catch {
                    if sub.optional {
                        skippedOptional.append(SkippedOptional(relativePath: sub.relativePath, reason: error.localizedDescription))
                        continue
                    }
                    throw error
                }
            }

            // All required components succeeded; clean up backups.
            for item in committedBackups {
                if let backup = item.backupURL {
                    try? fm.removeItem(at: backup)
                }
            }

            return InstallResult(installed: installedRecords, skippedOptional: skippedOptional, report: report)
        } catch {
            // Roll back EVERY committed component in reverse order and restore registry/trust snapshots.
            for item in committedBackups.reversed() {
                try? fm.removeItem(at: item.targetURL)
                if let backup = item.backupURL, fm.fileExists(atPath: backup.path) {
                    try? fm.moveItem(at: backup, to: item.targetURL)
                }
            }
            try? trustVault.saveRegistry(initialRegistry)
            try? trustVault.saveTrust(initialTrust)
            throw Failure("套装安装失败，已自动回滚全部变更：\(error.localizedDescription)")
        }
    }

    // MARK: - Single Component Atomic Commit & Rollback

    private func commitSingleComponent(
        stagedDir: URL,
        domain: ComponentDomain,
        manifest: ComponentManifest,
        isLegacyFallback: Bool,
        sourceLabel: String,
        autoEnable: Bool,
        existingRecord: ComponentInstallRecord?,
        now: Date,
        injectFailureBeforeCommit: ((String) throws -> Void)?
    ) throws -> ComponentInstallRecord {
        let initialRegistry = try trustVault.loadRegistry()
        let initialTrust = try trustVault.loadTrust()

        do {
            let (record, backup) = try stageAndSwapDirectory(
                stagedDir: stagedDir,
                domain: domain,
                manifest: manifest,
                isLegacyFallback: isLegacyFallback,
                sourceLabel: sourceLabel,
                autoEnable: autoEnable,
                existingRecord: existingRecord,
                now: now,
                injectFailureBeforeCommit: injectFailureBeforeCommit
            )
            if let backupURL = backup.backupURL {
                try? fm.removeItem(at: backupURL)
            }
            return record
        } catch {
            try? trustVault.saveRegistry(initialRegistry)
            try? trustVault.saveTrust(initialTrust)
            throw error
        }
    }

    private func stageAndSwapDirectory(
        stagedDir: URL,
        domain: ComponentDomain,
        manifest: ComponentManifest,
        isLegacyFallback: Bool,
        sourceLabel: String,
        autoEnable: Bool,
        existingRecord: ComponentInstallRecord?,
        now: Date,
        injectFailureBeforeCommit: ((String) throws -> Void)?
    ) throws -> (ComponentInstallRecord, CommittedBackup) {
        let parentDir = domainDirectory(for: domain)
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        if domain.excludeFromBackupByDefault {
            applyExcludeFromBackup(to: parentDir)
        }

        let targetDir = installDirectory(domain: domain, id: manifest.id)
        let backupDir = parentDir.appendingPathComponent(".bak-\(manifest.id)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        var movedExisting = false

        if fm.fileExists(atPath: targetDir.path) || (try? fm.destinationOfSymbolicLink(atPath: targetDir.path)) != nil {
            try fm.moveItem(at: targetDir, to: backupDir)
            movedExisting = true
        }

        do {
            try injectFailureBeforeCommit?(manifest.id)
            try fm.moveItem(at: stagedDir, to: targetDir)
            if domain.excludeFromBackupByDefault {
                applyExcludeFromBackup(to: targetDir)
            }

            let enabledFlag = existingRecord?.globallyEnabled ?? autoEnable
            let record = ComponentInstallRecord(
                id: manifest.id,
                domain: domain,
                manifest: manifest,
                installedAt: existingRecord?.installedAt ?? now,
                updatedAt: now,
                sourceLabel: sourceLabel,
                isLegacyFallback: isLegacyFallback,
                globallyEnabled: enabledFlag,
                relativeDirectory: "\(domain.folderName)/\(manifest.id)",
                totalBytes: 0,
                fileCount: 0
            )
            let trustRecord = try trustVault.recordInstallation(record, directory: targetDir, trustState: .trusted, now: now)
            var finalRecord = record
            finalRecord.fileCount = trustRecord.fileDigests.count
            finalRecord.totalBytes = (try? trustVault.loadRegistry().components[manifest.id]?.totalBytes) ?? 0
            return (finalRecord, CommittedBackup(componentID: manifest.id, targetURL: targetDir, backupURL: movedExisting ? backupDir : nil))
        } catch {
            if fm.fileExists(atPath: targetDir.path) {
                try? fm.removeItem(at: targetDir)
            }
            if movedExisting && fm.fileExists(atPath: backupDir.path) {
                try? fm.moveItem(at: backupDir, to: targetDir)
            }
            throw Failure("安装组件 \(manifest.id) 失败，已回滚原有版本：\(error.localizedDescription)")
        }
    }

    // MARK: - Strict checksums.sha256 Verification

    func verifyChecksumsFile(at rootDir: URL, checksumsRelativePath: String) throws {
        let cleanCS = try ComponentManifest.validateRelativePath(checksumsRelativePath, fieldName: "checksums")
        let csURL = rootDir.appendingPathComponent(cleanCS)
        guard fm.fileExists(atPath: csURL.path),
              let raw = try? Data(contentsOf: csURL),
              let text = String(data: raw, encoding: .utf8) else {
            throw Failure("无法读取校验和文件：\(cleanCS)")
        }

        var expected = [String: String]()
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        for (idx, rawLine) in lines.enumerated() {
            let line = String(rawLine)
            if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            guard line.count > 66 else {
                throw Failure("\(cleanCS) 第 \(idx + 1) 行格式无效")
            }
            let digest = String(line.prefix(64))
            let sepStart = line.index(line.startIndex, offsetBy: 64)
            let sepEnd = line.index(sepStart, offsetBy: 2)
            let sep = String(line[sepStart..<sepEnd])
            let relRaw = String(line[sepEnd...])
            guard sep == "  ",
                  digest.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
                throw Failure("\(cleanCS) 第 \(idx + 1) 行不是标准 `<64位小写SHA256>  <相对路径>` 格式")
            }
            let rel = try ComponentManifest.validateRelativePath(relRaw, fieldName: "\(cleanCS):\(idx + 1)")
            guard rel != cleanCS else {
                throw Failure("\(cleanCS) 不应包含自身")
            }
            guard expected[rel] == nil else {
                throw Failure("\(cleanCS) 包含重复路径：\(rel)")
            }
            expected[rel] = digest
        }

        let actualTree = try ComponentTrustVault.computeDirectoryDigests(at: rootDir)
        let actualWithoutCS = actualTree.digests.filter { $0.key != cleanCS }

        let expectedKeys = Set(expected.keys)
        let actualKeys = Set(actualWithoutCS.keys)

        let missing = expectedKeys.subtracting(actualKeys).sorted()
        if !missing.isEmpty {
            throw Failure("checksums.sha256 声明的文件缺失：\(missing.prefix(3).joined(separator: "、"))")
        }
        let extra = actualKeys.subtracting(expectedKeys).sorted()
        if !extra.isEmpty {
            throw Failure("存在未记录在 checksums.sha256 中的多余文件：\(extra.prefix(3).joined(separator: "、"))")
        }

        for (rel, expectedDigest) in expected {
            guard actualWithoutCS[rel] == expectedDigest else {
                throw Failure("SHA-256 校验失败：\(rel)")
            }
        }
    }

    // MARK: - Rescan Documents/Components/

    /// Scans `Documents/Components/<domain>/` to verify integrity of registered components
    /// and register externally dropped folders as `pendingApproval` (disabled by default —
    /// NEVER silently enabled).
    func rescanDocumentsComponents(
        availableHostCapabilities: Set<ComponentHostCapability>,
        now: Date = Date()
    ) throws -> RescanSummary {
        lock.lock()
        defer { lock.unlock() }

        var verifiedTrusted = [String]()
        var dataModified = [String]()
        var tamperedSuspended = [String]()
        var newlyDiscoveredPending = [String]()
        var missingFromDisk = [String]()

        let registry = try trustVault.loadRegistry()

        // 1. Re-verify all currently registered components.
        for record in registry.components.values.sorted(by: { $0.id < $1.id }) {
            let dir = installDirectory(domain: record.domain, id: record.id)
            if !fm.fileExists(atPath: dir.path) {
                _ = try trustVault.verifyIntegrity(of: record.id, directory: dir, now: now)
                missingFromDisk.append(record.id)
                tamperedSuspended.append(record.id)
                continue
            }
            let res = try trustVault.verifyIntegrity(of: record.id, directory: dir, now: now)
            switch res.state {
            case .trusted:
                verifiedTrusted.append(record.id)
            case .dataModified:
                dataModified.append(record.id)
            case .tamperedSuspended:
                tamperedSuspended.append(record.id)
            case .pendingApproval:
                newlyDiscoveredPending.append(record.id)
            }
        }

        // 2. Discover any unregistered folders manually placed in Documents/Components/<domain>/.
        let updatedRegistry = try trustVault.loadRegistry()
        for domain in ComponentDomain.allCases {
            let dDir = domainDirectory(for: domain)
            guard fm.fileExists(atPath: dDir.path),
                  let children = try? fm.contentsOfDirectory(at: dDir, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) else {
                continue
            }
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = child.lastPathComponent
                if name.hasPrefix(".") { continue }
                let vals = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard vals?.isDirectory == true, vals?.isSymbolicLink != true else { continue }
                if updatedRegistry.components[name] != nil { continue }

                guard let inspected = try? ComponentInspector.inspectDirectory(
                    at: child,
                    availableHostCapabilities: availableHostCapabilities,
                    installedComponentIDs: Set(updatedRegistry.components.keys)
                ) else {
                    continue
                }
                guard inspected.kind.domain == domain else { continue }
                let compID = inspected.manifest.id
                guard compID == name, updatedRegistry.components[compID] == nil else { continue }

                let pendingRecord = ComponentInstallRecord(
                    id: compID,
                    domain: domain,
                    manifest: inspected.manifest,
                    installedAt: now,
                    updatedAt: now,
                    sourceLabel: "Documents/Components 手动放入",
                    isLegacyFallback: inspected.isLegacyFallback,
                    globallyEnabled: false, // NEVER silently enable externally dropped folders!
                    relativeDirectory: "\(domain.folderName)/\(compID)",
                    totalBytes: inspected.uncompressedByteCount,
                    fileCount: inspected.fileCount
                )
                _ = try trustVault.recordInstallation(
                    pendingRecord,
                    directory: child,
                    trustState: .pendingApproval,
                    statusReason: "在文稿目录中发现新组件，需用户审核确认权限后方可启用",
                    now: now
                )
                newlyDiscoveredPending.append(compID)
            }
        }

        return RescanSummary(
            verifiedTrusted: verifiedTrusted,
            dataModified: dataModified,
            tamperedSuspended: tamperedSuspended,
            newlyDiscoveredPending: newlyDiscoveredPending,
            missingFromDisk: missingFromDisk
        )
    }

    // MARK: - Safe Uninstallation

    /// Removes the component directory under `Documents/Components/<domain>/<id>/`,
    /// clears `registry.json` & `trust.json`, and deletes all Keychain secrets for the component.
    /// Never touches user project directories.
    func uninstall(componentID: String) throws {
        guard ComponentManifest.isValidComponentID(componentID) else {
            throw Failure("无效的组件 ID：\(componentID)")
        }
        lock.lock()
        defer { lock.unlock() }

        let reg = try trustVault.loadRegistry()
        if let record = reg.components[componentID] {
            let dir = installDirectory(domain: record.domain, id: componentID)
            let canonicalRoot = componentsRootURL.resolvingSymlinksInPath()
            let canonicalTarget = dir.standardizedFileURL
            guard canonicalTarget.pathComponents.starts(with: canonicalRoot.pathComponents),
                  canonicalTarget.pathComponents.count == canonicalRoot.pathComponents.count + 2 else {
                throw Failure("卸载目标路径超出 Components 目录安全范围")
            }
            if fm.fileExists(atPath: dir.path) || (try? fm.destinationOfSymbolicLink(atPath: dir.path)) != nil {
                try fm.removeItem(at: dir)
            }
        }
        try trustVault.removeComponent(id: componentID)
    }

    // MARK: - iCloud Backup Exclusion

    private func applyExcludeFromBackup(to url: URL) {
        #if os(iOS) || os(macOS)
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
        #endif
    }
}
