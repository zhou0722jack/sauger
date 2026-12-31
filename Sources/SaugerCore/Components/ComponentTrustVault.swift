import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Security)
import Security
#endif

/// Trust lifecycle state for an installed component.
enum ComponentTrustState: String, Codable, Equatable, Sendable {
    case trusted
    case pendingApproval = "pending_approval"
    case dataModified = "data_modified"
    case tamperedSuspended = "tampered_suspended"

    var displayTitle: String {
        switch self {
        case .trusted: return "已信任"
        case .pendingApproval: return "待审核"
        case .dataModified: return "已本地编辑"
        case .tamperedSuspended: return "已暂停"
        }
    }
}

struct ComponentInstallRecord: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let domain: ComponentDomain
    var manifest: ComponentManifest
    var installedAt: Date
    var updatedAt: Date
    var sourceLabel: String
    var isLegacyFallback: Bool
    var globallyEnabled: Bool
    var relativeDirectory: String
    var totalBytes: Int64
    var fileCount: Int
}

struct ComponentRegistrySnapshot: Codable, Equatable, Sendable {
    var schemaVersion: Int = 1
    var components: [String: ComponentInstallRecord] = [:]
    /// Per-project component enable overrides: `projectKey -> [componentID: enabled]`.
    var projectOverrides: [String: [String: Bool]] = [:]
    /// Per-Bot component enable overrides: `botID -> [componentID: enabled]`.
    var botOverrides: [String: [String: Bool]] = [:]
}

struct ComponentTrustRecord: Codable, Equatable, Sendable {
    let componentID: String
    var approvedVersion: String
    var approvedPermissions: [ComponentPermission]
    var approvedHostCapabilities: [ComponentHostCapability]
    var approvedEndpoint: String?
    var approvedAllowedHosts: [String]
    var approvedMatchPatterns: [String]
    var hasExecutableContent: Bool
    var fileDigests: [String: String]
    var trustState: ComponentTrustState
    var statusReason: String?
    var approvedAt: Date
    var lastVerifiedAt: Date
}

struct ComponentTrustSnapshot: Codable, Equatable, Sendable {
    var schemaVersion: Int = 1
    var records: [String: ComponentTrustRecord] = [:]
}

struct ComponentIntegrityResult: Equatable, Sendable {
    let state: ComponentTrustState
    let modifiedFiles: [String]
    let addedFiles: [String]
    let removedFiles: [String]
    let securityExpanded: Bool
    let reason: String
}

// MARK: - Component Secret Vault (Keychain Isolated)

protocol ComponentSecretBackend: Sendable {
    func read(account: String) throws -> String
    func save(_ secret: String, account: String) throws
    func delete(account: String) throws
}

#if canImport(Security)
final class KeychainComponentSecretBackend: ComponentSecretBackend, @unchecked Sendable {
    private let service: String

    init(service: String = "Sauger.ComponentSecret") {
        self.service = service
    }

    private func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    func read(account: String) throws -> String {
        var attrs = query(account)
        attrs[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(attrs as CFDictionary, &item)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess,
              let bytes = item as? Data,
              let secret = String(data: bytes, encoding: .utf8) else {
            throw Failure("无法从钥匙串读取组件密钥")
        }
        return secret
    }

    func save(_ secret: String, account: String) throws {
        if secret.isEmpty {
            try delete(account: account)
            return
        }
        let item = query(account)
        let attrs: [String: Any] = [
            kSecValueData as String: Data(secret.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(item as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(item.merging(attrs) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw Failure("无法保存组件密钥到系统钥匙串")
        }
    }

    func delete(account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Failure("无法从系统钥匙串移除组件密钥")
        }
    }
}
#endif

/// Thread-safe in-memory backend used on non-Apple host test platforms and unit tests.
final class InMemoryComponentSecretBackend: ComponentSecretBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storage = [String: String]()

    func read(account: String) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        return storage[account] ?? ""
    }

    func save(_ secret: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if secret.isEmpty {
            storage.removeValue(forKey: account)
        } else {
            storage[account] = secret
        }
    }

    func delete(account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: account)
    }
}

/// Keychain-backed secret store isolated per `(componentID, secretKey)`.
/// Secrets are NEVER written to `Documents/Components/`.
final class ComponentSecretVault: @unchecked Sendable {
    private let backend: ComponentSecretBackend

    init(backend: ComponentSecretBackend? = nil) {
        if let backend {
            self.backend = backend
        } else {
            #if canImport(Security)
            self.backend = KeychainComponentSecretBackend()
            #else
            self.backend = InMemoryComponentSecretBackend()
            #endif
        }
    }

    private func account(componentID: String, key: String) throws -> String {
        guard ComponentManifest.isValidComponentID(componentID),
              ComponentManifest.isValidSecretKey(key) else {
            throw Failure("组件密钥槽位标识无效")
        }
        return "\(componentID)::\(key)"
    }

    func read(componentID: String, key: String) throws -> String {
        try backend.read(account: account(componentID: componentID, key: key))
    }

    func save(_ secret: String, componentID: String, key: String) throws {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        try backend.save(trimmed, account: account(componentID: componentID, key: key))
    }

    func delete(componentID: String, key: String) throws {
        try backend.delete(account: account(componentID: componentID, key: key))
    }

    func deleteAll(componentID: String, keys: [String]) {
        for key in keys {
            try? delete(componentID: componentID, key: key)
        }
    }

    func hasSecret(componentID: String, key: String) -> Bool {
        ((try? read(componentID: componentID, key: key)) ?? "").isEmpty == false
    }
}

// MARK: - Trust Vault & Integrity Verifier

/// Manages private metadata under `Application Support/SaugerComponents/`:
/// `registry.json` (install records + global/project/Bot activation) and
/// `trust.json` (approved permissions + full normalized SHA-256 file tree).
final class ComponentTrustVault: @unchecked Sendable {
    private static let executableExtensions: Set<String> = [
        "wasm", "js", "mjs", "cjs", "dylib", "so", "sh", "bash", "zsh",
        "py", "rb", "pl", "command", "bin", "exe", "app"
    ]

    let supportDirectory: URL
    let secretVault: ComponentSecretVault
    private let lock = NSLock()
    private let fm = FileManager.default

    var registryURL: URL { supportDirectory.appendingPathComponent("registry.json") }
    var trustURL: URL { supportDirectory.appendingPathComponent("trust.json") }

    init(
        supportDirectory: URL? = nil,
        secretVault: ComponentSecretVault = ComponentSecretVault()
    ) {
        if let supportDirectory {
            self.supportDirectory = supportDirectory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory())
            self.supportDirectory = base.appendingPathComponent("SaugerComponents", isDirectory: true)
        }
        self.secretVault = secretVault
    }

    private func makeEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return enc
    }

    private func makeDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    func loadRegistry() throws -> ComponentRegistrySnapshot {
        lock.lock()
        defer { lock.unlock() }
        return try loadRegistryUnlocked()
    }

    func saveRegistry(_ snapshot: ComponentRegistrySnapshot) throws {
        lock.lock()
        defer { lock.unlock() }
        try saveRegistryUnlocked(snapshot)
    }

    func loadTrust() throws -> ComponentTrustSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return try loadTrustUnlocked()
    }

    func saveTrust(_ snapshot: ComponentTrustSnapshot) throws {
        lock.lock()
        defer { lock.unlock() }
        try saveTrustUnlocked(snapshot)
    }

    private func loadRegistryUnlocked() throws -> ComponentRegistrySnapshot {
        guard fm.fileExists(atPath: registryURL.path) else { return ComponentRegistrySnapshot() }
        let data = try Data(contentsOf: registryURL)
        return try makeDecoder().decode(ComponentRegistrySnapshot.self, from: data)
    }

    private func saveRegistryUnlocked(_ snapshot: ComponentRegistrySnapshot) throws {
        try fm.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        let data = try makeEncoder().encode(snapshot)
        try data.write(to: registryURL, options: .atomic)
    }

    private func loadTrustUnlocked() throws -> ComponentTrustSnapshot {
        guard fm.fileExists(atPath: trustURL.path) else { return ComponentTrustSnapshot() }
        let data = try Data(contentsOf: trustURL)
        return try makeDecoder().decode(ComponentTrustSnapshot.self, from: data)
    }

    private func saveTrustUnlocked(_ snapshot: ComponentTrustSnapshot) throws {
        try fm.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        let data = try makeEncoder().encode(snapshot)
        try data.write(to: trustURL, options: .atomic)
    }

    // MARK: - Recording & Lifecycle

    @discardableResult
    func recordInstallation(
        _ record: ComponentInstallRecord,
        directory: URL,
        trustState: ComponentTrustState = .trusted,
        statusReason: String? = nil,
        now: Date = Date()
    ) throws -> ComponentTrustRecord {
        let tree = try Self.computeDirectoryDigests(at: directory, allowLegacySymlinks: record.isLegacyFallback && record.domain == .toolchain)
        let hasExec = record.manifest.hasExecutablePayload || Self.containsExecutableFiles(tree.digests.keys)

        let trustRecord = ComponentTrustRecord(
            componentID: record.id,
            approvedVersion: record.manifest.version,
            approvedPermissions: record.manifest.permissions,
            approvedHostCapabilities: record.manifest.requiresHost,
            approvedEndpoint: record.manifest.mcp?.endpoint,
            approvedAllowedHosts: record.manifest.mcp?.allowedHosts ?? [],
            approvedMatchPatterns: record.manifest.workspace?.matchPatterns ?? [],
            hasExecutableContent: hasExec,
            fileDigests: tree.digests,
            trustState: trustState,
            statusReason: statusReason,
            approvedAt: now,
            lastVerifiedAt: now
        )

        lock.lock()
        defer { lock.unlock() }
        var reg = try loadRegistryUnlocked()
        var updatedRecord = record
        updatedRecord.totalBytes = tree.totalBytes
        updatedRecord.fileCount = tree.digests.count
        reg.components[record.id] = updatedRecord

        var trust = try loadTrustUnlocked()
        trust.records[record.id] = trustRecord

        try saveRegistryUnlocked(reg)
        try saveTrustUnlocked(trust)
        return trustRecord
    }

    func removeComponent(id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var reg = try loadRegistryUnlocked()
        let removedRecord = reg.components.removeValue(forKey: id)
        for key in Array(reg.projectOverrides.keys) {
            reg.projectOverrides[key]?.removeValue(forKey: id)
            if reg.projectOverrides[key]?.isEmpty == true {
                reg.projectOverrides.removeValue(forKey: key)
            }
        }
        for key in Array(reg.botOverrides.keys) {
            reg.botOverrides[key]?.removeValue(forKey: id)
            if reg.botOverrides[key]?.isEmpty == true {
                reg.botOverrides.removeValue(forKey: key)
            }
        }
        var trust = try loadTrustUnlocked()
        trust.records.removeValue(forKey: id)

        try saveRegistryUnlocked(reg)
        try saveTrustUnlocked(trust)

        if let removedRecord {
            secretVault.deleteAll(componentID: id, keys: removedRecord.manifest.secrets.map(\.key))
        }
    }

    func setGloballyEnabled(_ enabled: Bool, id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var reg = try loadRegistryUnlocked()
        guard var rec = reg.components[id] else {
            throw Failure("未找到已安装组件：\(id)")
        }
        rec.globallyEnabled = enabled
        rec.updatedAt = Date()
        reg.components[id] = rec
        try saveRegistryUnlocked(reg)
    }

    func setProjectEnabled(_ enabled: Bool?, projectKey: String, componentID: String) throws {
        let key = projectKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw Failure("项目标识不能为空") }
        lock.lock()
        defer { lock.unlock() }
        var reg = try loadRegistryUnlocked()
        guard reg.components[componentID] != nil else {
            throw Failure("未找到已安装组件：\(componentID)")
        }
        var map = reg.projectOverrides[key] ?? [:]
        if let enabled {
            map[componentID] = enabled
        } else {
            map.removeValue(forKey: componentID)
        }
        if map.isEmpty {
            reg.projectOverrides.removeValue(forKey: key)
        } else {
            reg.projectOverrides[key] = map
        }
        try saveRegistryUnlocked(reg)
    }

    func setBotEnabled(_ enabled: Bool?, botID: String, componentID: String) throws {
        let key = botID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw Failure("Bot 标识不能为空") }
        lock.lock()
        defer { lock.unlock() }
        var reg = try loadRegistryUnlocked()
        guard reg.components[componentID] != nil else {
            throw Failure("未找到已安装组件：\(componentID)")
        }
        var map = reg.botOverrides[key] ?? [:]
        if let enabled {
            map[componentID] = enabled
        } else {
            map.removeValue(forKey: componentID)
        }
        if map.isEmpty {
            reg.botOverrides.removeValue(forKey: key)
        } else {
            reg.botOverrides[key] = map
        }
        try saveRegistryUnlocked(reg)
    }

    /// Evaluates effective enablement: Bot override > Project override > global flag.
    static func isEnabled(
        componentID: String,
        in registry: ComponentRegistrySnapshot,
        projectKey: String? = nil,
        botID: String? = nil
    ) -> Bool {
        guard let record = registry.components[componentID] else { return false }
        if let botID, let botOverride = registry.botOverrides[botID]?[componentID] {
            return botOverride
        }
        if let projectKey, let projectOverride = registry.projectOverrides[projectKey]?[componentID] {
            return projectOverride
        }
        return record.globallyEnabled
    }

    // MARK: - Integrity & Tamper Detection

    @discardableResult
    func verifyIntegrity(of componentID: String, directory: URL, now: Date = Date()) throws -> ComponentIntegrityResult {
        let reg = try loadRegistry()
        var trustSnapshot = try loadTrust()

        guard var trustRecord = trustSnapshot.records[componentID] else {
            return ComponentIntegrityResult(
                state: .pendingApproval,
                modifiedFiles: [],
                addedFiles: [],
                removedFiles: [],
                securityExpanded: false,
                reason: "该组件尚未在信任库登记，需要用户审核确认后才可启用"
            )
        }
        let installRecord = reg.components[componentID]

        // Missing or symlinked root directory immediately suspends trust.
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue,
              (try? fm.destinationOfSymbolicLink(atPath: directory.path)) == nil else {
            let reason = "组件目录缺失或被替换为非目录/符号链接，已暂停加载"
            trustRecord.trustState = .tamperedSuspended
            trustRecord.statusReason = reason
            trustRecord.lastVerifiedAt = now
            trustSnapshot.records[componentID] = trustRecord
            try saveTrust(trustSnapshot)
            return ComponentIntegrityResult(
                state: .tamperedSuspended,
                modifiedFiles: [],
                addedFiles: [],
                removedFiles: Array(trustRecord.fileDigests.keys).sorted(),
                securityExpanded: false,
                reason: reason
            )
        }

        let currentTree: (digests: [String: String], totalBytes: Int64)
        do {
            let allowLegacyLinks = (installRecord?.isLegacyFallback == true && installRecord?.domain == .toolchain)
            currentTree = try Self.computeDirectoryDigests(at: directory, allowLegacySymlinks: allowLegacyLinks)
        } catch {
            let reason = "检测到非法文件或符号链接：\(error.localizedDescription)"
            trustRecord.trustState = .tamperedSuspended
            trustRecord.statusReason = reason
            trustRecord.lastVerifiedAt = now
            trustSnapshot.records[componentID] = trustRecord
            try saveTrust(trustSnapshot)
            return ComponentIntegrityResult(
                state: .tamperedSuspended,
                modifiedFiles: [],
                addedFiles: [],
                removedFiles: [],
                securityExpanded: true,
                reason: reason
            )
        }

        let expected = trustRecord.fileDigests
        let actual = currentTree.digests
        let expectedKeys = Set(expected.keys)
        let actualKeys = Set(actual.keys)

        let added = actualKeys.subtracting(expectedKeys).sorted()
        let removed = expectedKeys.subtracting(actualKeys).sorted()
        let modified = expectedKeys.intersection(actualKeys).filter { expected[$0] != actual[$0] }.sorted()

        if added.isEmpty && removed.isEmpty && modified.isEmpty {
            if trustRecord.trustState == .pendingApproval {
                // Keep pending approval until explicitly approved by the user.
                trustRecord.lastVerifiedAt = now
                trustSnapshot.records[componentID] = trustRecord
                try saveTrust(trustSnapshot)
                return ComponentIntegrityResult(
                    state: .pendingApproval,
                    modifiedFiles: [],
                    addedFiles: [],
                    removedFiles: [],
                    securityExpanded: false,
                    reason: trustRecord.statusReason ?? "等待用户审核并信任"
                )
            }
            trustRecord.trustState = .trusted
            trustRecord.statusReason = nil
            trustRecord.lastVerifiedAt = now
            trustSnapshot.records[componentID] = trustRecord
            try saveTrust(trustSnapshot)
            return ComponentIntegrityResult(
                state: .trusted,
                modifiedFiles: [],
                addedFiles: [],
                removedFiles: [],
                securityExpanded: false,
                reason: "文件指纹一致"
            )
        }

        let changedPaths = modified + added + removed
        var suspended = false
        var securityExpanded = false
        var suspendReasons = [String]()

        // 1. Any change to executable binaries/scripts or framework paths triggers immediate suspension.
        let touchedExecutables = changedPaths.filter { Self.isExecutablePath($0) }
        if !touchedExecutables.isEmpty {
            suspended = true
            suspendReasons.append("可执行或脚本文件被修改：\(touchedExecutables.prefix(3).joined(separator: "、"))")
        }

        // 2. Check manifest changes (missing, corrupted, or expanded permissions/host/endpoint/match_patterns).
        let manifestFile = installRecord?.domain.manifestFileName
        let manifestTouched = changedPaths.contains { path in
            !path.contains("/") && path.hasPrefix("sauger.") && path.hasSuffix(".json")
        }
        if manifestTouched || (manifestFile != nil && installRecord?.isLegacyFallback == false) {
            if let manifestFile, installRecord?.isLegacyFallback == false {
                let manifestURL = directory.appendingPathComponent(manifestFile)
                if !fm.fileExists(atPath: manifestURL.path) {
                    suspended = true
                    securityExpanded = true
                    suspendReasons.append("组件清单 \(manifestFile) 被删除")
                } else if manifestTouched {
                    do {
                        let data = try Data(contentsOf: manifestURL)
                        let latest = try ComponentManifest.decode(from: data, expectedFileName: manifestFile)
                        if latest.id != componentID {
                            suspended = true
                            securityExpanded = true
                            suspendReasons.append("清单组件 ID 被篡改")
                        }
                        let newPerms = Set(latest.permissions).subtracting(trustRecord.approvedPermissions)
                        if !newPerms.isEmpty {
                            suspended = true
                            securityExpanded = true
                            suspendReasons.append("清单权限扩大：\(newPerms.map(\.rawValue).sorted().joined(separator: ", "))")
                        }
                        let newHosts = Set(latest.requiresHost).subtracting(trustRecord.approvedHostCapabilities)
                        if !newHosts.isEmpty {
                            suspended = true
                            securityExpanded = true
                            suspendReasons.append("所需宿主能力扩大：\(newHosts.map(\.rawValue).sorted().joined(separator: ", "))")
                        }
                        if latest.mcp?.endpoint != trustRecord.approvedEndpoint {
                            suspended = true
                            securityExpanded = true
                            suspendReasons.append("MCP 远端 endpoint 已变更")
                        }
                        let newAllowedHosts = Set((latest.mcp?.allowedHosts ?? []).map { $0.lowercased() })
                            .subtracting(trustRecord.approvedAllowedHosts.map { $0.lowercased() })
                        if !newAllowedHosts.isEmpty {
                            suspended = true
                            securityExpanded = true
                            suspendReasons.append("MCP 允许主机范围扩大")
                        }
                        let newPatterns = Set(latest.workspace?.matchPatterns ?? [])
                            .subtracting(trustRecord.approvedMatchPatterns)
                        if !newPatterns.isEmpty {
                            suspended = true
                            securityExpanded = true
                            suspendReasons.append("浏览器匹配模式范围扩大")
                        }
                        if latest.hasExecutablePayload && !trustRecord.hasExecutableContent {
                            suspended = true
                            securityExpanded = true
                            suspendReasons.append("清单新增了可执行载荷")
                        }
                    } catch {
                        suspended = true
                        securityExpanded = true
                        suspendReasons.append("清单已被篡改或无法通过校验：\(error.localizedDescription)")
                    }
                }
            }
        }

        // 3. Any extra root sauger.*.json file added externally triggers suspension.
        let extraRootManifests = actualKeys.filter {
            !$0.contains("/") && $0.hasPrefix("sauger.") && $0.hasSuffix(".json") && $0 != manifestFile
        }
        if !extraRootManifests.isEmpty {
            suspended = true
            securityExpanded = true
            suspendReasons.append("检测到新增冲突清单文件：\(extraRootManifests.sorted().joined(separator: "、"))")
        }

        let finalState: ComponentTrustState = suspended ? .tamperedSuspended : .dataModified
        let reason: String
        if suspended {
            reason = suspendReasons.joined(separator: "；")
        } else {
            reason = "本地编辑了纯数据文件（\(changedPaths.prefix(3).joined(separator: "、"))），可在组件中心一键刷新指纹"
        }

        trustRecord.trustState = finalState
        trustRecord.statusReason = reason
        trustRecord.lastVerifiedAt = now
        trustSnapshot.records[componentID] = trustRecord
        try saveTrust(trustSnapshot)

        return ComponentIntegrityResult(
            state: finalState,
            modifiedFiles: modified,
            addedFiles: added,
            removedFiles: removed,
            securityExpanded: securityExpanded,
            reason: reason
        )
    }

    /// One-click fingerprint refresh allowed ONLY when the component is `.dataModified`
    /// (never bypasses `.tamperedSuspended` or `.pendingApproval`).
    func refreshDataFingerprint(for componentID: String, directory: URL, now: Date = Date()) throws {
        let check = try verifyIntegrity(of: componentID, directory: directory, now: now)
        guard check.state == .dataModified || check.state == .trusted else {
            throw Failure("当前组件存在可执行内容或权限风险变更（\(check.reason)），必须执行完整重新审核确认")
        }
        let reg = try loadRegistry()
        guard let record = reg.components[componentID] else {
            throw Failure("未找到组件记录：\(componentID)")
        }
        let tree = try Self.computeDirectoryDigests(at: directory, allowLegacySymlinks: record.isLegacyFallback && record.domain == .toolchain)

        lock.lock()
        defer { lock.unlock() }
        var trust = try loadTrustUnlocked()
        guard var trustRecord = trust.records[componentID] else {
            throw Failure("未找到信任记录：\(componentID)")
        }
        trustRecord.fileDigests = tree.digests
        trustRecord.trustState = .trusted
        trustRecord.statusReason = nil
        trustRecord.lastVerifiedAt = now
        trust.records[componentID] = trustRecord
        try saveTrustUnlocked(trust)

        var mutableReg = try loadRegistryUnlocked()
        if var r = mutableReg.components[componentID] {
            r.totalBytes = tree.totalBytes
            r.fileCount = tree.digests.count
            r.updatedAt = now
            mutableReg.components[componentID] = r
            try saveRegistryUnlocked(mutableReg)
        }
    }

    /// Explicit user re-approval after reviewing modified code/permissions or newly discovered folders.
    func reapproveTrust(
        for componentID: String,
        directory: URL,
        availableHostCapabilities: Set<ComponentHostCapability>,
        enableAfterApproval: Bool = true,
        now: Date = Date()
    ) throws -> ComponentTrustRecord {
        let report = try ComponentInspector.inspectDirectory(
            at: directory,
            availableHostCapabilities: availableHostCapabilities
        )
        guard report.manifest.id == componentID || report.isLegacyFallback else {
            throw Failure("目录中清单的组件 ID（\(report.manifest.id)）与当前组件（\(componentID)）不符")
        }
        let reg = try loadRegistry()
        guard var existing = reg.components[componentID] else {
            throw Failure("未找到组件记录：\(componentID)")
        }
        if !report.isLegacyFallback {
            existing.manifest = report.manifest
        }
        existing.updatedAt = now
        if enableAfterApproval {
            existing.globallyEnabled = true
        }
        return try recordInstallation(existing, directory: directory, trustState: .trusted, statusReason: nil, now: now)
    }

    // MARK: - SHA-256 Helpers

    static func isExecutablePath(_ relativePath: String) -> Bool {
        let lower = relativePath.lowercased()
        if lower.contains(".framework/") || lower.hasSuffix(".framework") {
            return true
        }
        let ext = (lower as NSString).pathExtension
        return executableExtensions.contains(ext)
    }

    static func containsExecutableFiles<S: Sequence>(_ paths: S) -> Bool where S.Element == String {
        paths.contains { isExecutablePath($0) }
    }

    static func sha256(of fileURL: URL) throws -> String {
        #if canImport(CryptoKit)
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        #else
        let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        return NativeZip.digest(data)
        #endif
    }

    static func computeDirectoryDigests(
        at directory: URL,
        allowLegacySymlinks: Bool = false
    ) throws -> (digests: [String: String], totalBytes: Int64) {
        let fm = FileManager.default
        let canonicalRoot = directory.resolvingSymlinksInPath()
        let rootParts = canonicalRoot.pathComponents
        guard let enumerator = fm.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        ) else {
            throw Failure("无法读取组件目录内容")
        }

        var digests = [String: String]()
        var totalBytes: Int64 = 0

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
                if allowLegacySymlinks {
                    let target = try fm.destinationOfSymbolicLink(atPath: entry.path)
                    try SafeZipExtractor.validateSymlinkTarget(target, linkRelativePath: relative)
                    digests[relative] = "symlink:" + NativeZip.digest(Data(target.utf8))
                    continue
                }
                throw Failure("不允许在组件目录中存在符号链接：\(relative)")
            }
            if vals.isDirectory == true { continue }
            guard vals.isRegularFile == true else {
                throw Failure("不支持的特殊文件：\(relative)")
            }
            let clean = try SafeZipExtractor.sanitizeEntryPath(relative)
            digests[clean] = try sha256(of: entry)
            totalBytes += Int64(vals.fileSize ?? 0)
        }
        return (digests, totalBytes)
    }
}
