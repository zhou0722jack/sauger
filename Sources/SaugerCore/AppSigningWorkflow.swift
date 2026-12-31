import Foundation

/// Per-project signing configuration persisted outside user workspaces so no signing
/// settings leak into project git repositories or AI tool files.
struct ProjectSigningConfig: Codable, Equatable, Sendable {
    enum ExportMode: String, Codable, CaseIterable, Sendable {
        case unsignedExport
        case autoSigned

        var title: String {
            switch self {
            case .unsignedExport: return "手动未签名导出"
            case .autoSigned: return "启用项目自动签名"
            }
        }
    }

    let projectKey: String
    /// Must be explicitly enabled per project before auto-signing participates in builds.
    var autoSignEnabled: Bool
    var selectedProfileID: String?
    var bundleIdentifierOverride: String?
    // Missing provenance means a legacy choice is manual. Manual blank opts out of autofill.
    var automaticProfileID: String?
    var automaticBundleID: String?
    var useProjectBundleID: Bool?
    var targetDeviceUDID: String?
    var requestedEntitlements: [String]
    var updatedAt: Date

    init(
        projectKey: String,
        autoSignEnabled: Bool = false,
        selectedProfileID: String? = nil,
        bundleIdentifierOverride: String? = nil,
        targetDeviceUDID: String? = nil,
        requestedEntitlements: [String] = [],
        updatedAt: Date = Date()
    ) {
        self.projectKey = projectKey
        self.autoSignEnabled = autoSignEnabled
        self.selectedProfileID = selectedProfileID
        self.bundleIdentifierOverride = bundleIdentifierOverride
        self.targetDeviceUDID = targetDeviceUDID
        self.requestedEntitlements = requestedEntitlements
        self.updatedAt = updatedAt
    }

    mutating func selectProfile(_ id: String?) {
        selectedProfileID = id
        automaticProfileID = nil
    }

    mutating func setManualBundleID(_ value: String) {
        bundleIdentifierOverride = value
        automaticBundleID = nil
        useProjectBundleID = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // Keep the selection criteria and preflight explanations in one place.
    static func profileCandidates(_ status: SigningCertificateStatus, profiles: [ProvisioningProfileMetadata],
                                  now: Date) -> (matches: [ProvisioningProfileMetadata], reasons: [String]) {
        guard case .importedReady(let cert) = status else {
            return ([], ["签名证书未就绪，请检查本机钥匙串签名身份"])
        }
        if let issue = cert.validityIssue(at: now) { return ([], [issue]) }
        guard let team = cert.organizationalUnit, !team.isEmpty else { return ([], ["证书缺少团队标识"]) }
        func rejection(_ profile: ProvisioningProfileMetadata) -> String? {
            if let issue = profile.validityIssue(at: now) { return issue }
            guard profile.cmsVerifiedStructure else { return "描述文件 CMS 结构无效" }
            guard profile.matchesCertificate(cert) else { return "描述文件未授权当前证书指纹" }
            guard profile.matchesTeam(cert),
                  profile.teamIdentifiers.isEmpty || profile.teamIdentifiers.contains(team),
                  profile.entitlementsTeamID == nil || profile.entitlementsTeamID == team
            else { return "描述文件与证书团队不匹配" }
            guard let pattern = profile.bundleIDPattern, !pattern.isEmpty,
                  let appID = profile.applicationIdentifier,
                  (profile.applicationIdentifierPrefix.isEmpty ? [team] : profile.applicationIdentifierPrefix)
                    .contains(where: { appID == $0 + "." + pattern }),
                  pattern == "*" || SigningPreflightValidator.validateBundleIDFormat(
                    pattern.hasSuffix("*") ? String(pattern.dropLast()) + "app" : pattern
                  )
            else { return "描述文件的 App ID 或前缀无效" }
            return nil
        }
        var reasons = Set<String>()
        let matches = profiles.filter { profile in
            guard let reason = rejection(profile) else { return true }
            reasons.insert(reason)
            return false
        }
        return (matches, reasons.sorted())
    }

    mutating func reconcile(_ status: SigningCertificateStatus, profiles: [ProvisioningProfileMetadata], now: Date) {
        let candidates = Self.profileCandidates(status, profiles: profiles, now: now).matches
        if selectedProfileID == nil || selectedProfileID == automaticProfileID {
            selectedProfileID = candidates.count == 1 ? candidates[0].id : nil
            automaticProfileID = selectedProfileID
        }
        guard useProjectBundleID != true,
              bundleIdentifierOverride == nil || bundleIdentifierOverride == automaticBundleID else { return }
        let pattern = candidates.first { $0.id == selectedProfileID }?.bundleIDPattern
        automaticBundleID = pattern.flatMap { SigningPreflightValidator.validateBundleIDFormat($0) ? $0 : nil }
        bundleIdentifierOverride = automaticBundleID
    }

    var exportMode: ExportMode {
        autoSignEnabled ? .autoSigned : .unsignedExport
    }
}

/// Persists per-project signing preferences safely in Application Support.
final class ProjectSigningStore: @unchecked Sendable {
    static let shared = ProjectSigningStore()
    private static let lock = NSRecursiveLock()
    private let baseDirectory: URL?
    private let fm = FileManager.default

    init(directory: URL? = nil) {
        self.baseDirectory = directory
    }

    private func configFile() throws -> URL {
        let root = try baseDirectory ?? fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        var dir = root.appendingPathComponent("SaugerProjectSigning-v1", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        #if os(iOS)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        #endif
        return dir.appendingPathComponent("configs.json")
    }

    func explicitConfig(projectKey: String) -> ProjectSigningConfig? {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return loadAllLocked()[projectKey]
    }

    func hasExplicitConfig(projectKey: String) -> Bool {
        explicitConfig(projectKey: projectKey) != nil
    }

    func load(projectKey: String) -> ProjectSigningConfig {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let all = loadAllLocked()
        return all[projectKey] ?? ProjectSigningConfig(projectKey: projectKey)
    }

    /// Loads per-project signing config using a sandbox-relocation-safe stable key
    /// (`sauger-project-v2:<id>` for projects under `项目/`) while falling back to
    /// historical absolute worktree/container paths and suffix matches across container UUID changes.
    func load(workspaceRoot: URL) -> ProjectSigningConfig {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let all = loadAllLocked()
        let stableKey = ProjectLayout.stableSigningKey(for: workspaceRoot)
        for key in ProjectLayout.legacySigningKeys(for: workspaceRoot) {
            if let found = all[key] {
                return rekeyed(found, to: stableKey)
            }
        }
        let desc = ProjectLayout.descriptor(for: workspaceRoot)
        if desc.projectsRootURL.lastPathComponent == "项目" {
            let suffixes = [
                "/项目/\(desc.id)/\(ProjectLayout.containerMainName)",
                "/项目/\(desc.id)"
            ]
            let matched = all.values
                .filter { cfg in suffixes.contains(where: { cfg.projectKey.hasSuffix($0) }) }
                .max { $0.updatedAt < $1.updatedAt }
            if let matched {
                return rekeyed(matched, to: stableKey)
            }
        }
        return ProjectSigningConfig(projectKey: stableKey)
    }

    private func rekeyed(_ source: ProjectSigningConfig, to key: String) -> ProjectSigningConfig {
        guard source.projectKey != key else { return source }
        var copy = ProjectSigningConfig(
            projectKey: key,
            autoSignEnabled: source.autoSignEnabled,
            selectedProfileID: source.selectedProfileID,
            bundleIdentifierOverride: source.bundleIdentifierOverride,
            targetDeviceUDID: source.targetDeviceUDID,
            requestedEntitlements: source.requestedEntitlements,
            updatedAt: source.updatedAt
        )
        copy.automaticProfileID = source.automaticProfileID
        copy.automaticBundleID = source.automaticBundleID
        copy.useProjectBundleID = source.useProjectBundleID
        return copy
    }

    // Read, reconcile and persist under one lock so a background refresh cannot undo editing.
    func resolved(projectKey: String, status: SigningCertificateStatus,
                  profiles: [ProvisioningProfileMetadata], now: Date = Date()) -> ProjectSigningConfig {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let previous = load(projectKey: projectKey)
        var next = previous
        next.reconcile(status, profiles: profiles, now: now)
        if next != previous { try? save(next) }
        return next
    }

    func resolved(workspaceRoot: URL, status: SigningCertificateStatus,
                  profiles: [ProvisioningProfileMetadata], now: Date = Date()) -> ProjectSigningConfig {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let previous = load(workspaceRoot: workspaceRoot)
        var next = previous
        next.reconcile(status, profiles: profiles, now: now)
        if next != previous { try? save(next) }
        return next
    }

    func save(_ config: ProjectSigningConfig) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var all = loadAllLocked()
        var clean = config
        clean.bundleIdentifierOverride = clean.bundleIdentifierOverride?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.bundleIdentifierOverride?.isEmpty == true { clean.bundleIdentifierOverride = nil }
        clean.targetDeviceUDID = clean.targetDeviceUDID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.targetDeviceUDID?.isEmpty == true { clean.targetDeviceUDID = nil }
        clean.requestedEntitlements = Array(Set(
            clean.requestedEntitlements
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )).sorted()
        clean.updatedAt = Date()
        all[clean.projectKey] = clean
        let data = try JSONEncoder().encode(all)
        try data.write(to: try configFile(), options: .atomic)
    }

    func remove(projectKey: String) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var all = loadAllLocked()
        all.removeValue(forKey: projectKey)
        let data = try JSONEncoder().encode(all)
        try data.write(to: try configFile(), options: .atomic)
    }

    // Migration must distinguish an absent preference from an unreadable store.
    // Preserve the original legacy key and do not undo a later user edit.
    struct Migration: Codable {
        let config: ProjectSigningConfig
        let needsCopy: Bool
    }

    func migrationSnapshot(for root: URL) throws -> Migration? {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let all = try migrationConfigs()
        let key = ProjectLayout.stableSigningKey(for: root)
        if let current = all[key] { return Migration(config: current, needsCopy: false) }
        guard let legacy = all[root.path] else { return nil }
        return Migration(config: rekeyed(legacy, to: key), needsCopy: true)
    }

    func applyMigration(_ change: Migration, restoring: Bool) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var all = try migrationConfigs()
        let key = change.config.projectKey
        let target = restoring && change.needsCopy ? nil : change.config
        if all[key] == target { return }
        guard change.needsCopy, all[key] == (restoring ? change.config : nil) else {
            throw Failure("项目签名设置已被其他操作更改")
        }
        all[key] = target
        try JSONEncoder().encode(all).write(to: configFile(), options: .atomic)
        guard try migrationConfigs()[key] == target else { throw Failure("签名配置写入校验失败") }
    }

    private func migrationConfigs() throws -> [String: ProjectSigningConfig] {
        let file = try configFile()
        guard ProjectLayout.isDirectory(file.deletingLastPathComponent()) else {
            throw Failure("签名存储目录无效")
        }
        guard ProjectLayout.entryExists(file) else { return [:] }
        guard ProjectLayout.isRegularSingleLinkFile(file, maxBytes: 64 << 20) else {
            throw Failure("签名配置文件不可用")
        }
        return try JSONDecoder().decode([String: ProjectSigningConfig].self, from: Data(contentsOf: file))
    }

    private func loadAllLocked() -> [String: ProjectSigningConfig] {
        guard let file = try? configFile(),
              fm.fileExists(atPath: file.path),
              let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode([String: ProjectSigningConfig].self, from: data) else {
            return [:]
        }
        return decoded
    }
}

/// Single diagnostic check item emitted by `SigningPreflightValidator`.
struct SigningPreflightCheck: Codable, Identifiable, Equatable, Sendable {
    enum Severity: String, Codable, Equatable, Sendable {
        case ok
        case warning
        case error
    }

    let id: String
    let title: String
    let passed: Bool
    let severity: Severity
    let detail: String
}

/// Complete, secret-free preflight report covering Keychain SecIdentity,
/// Provisioning Profile, Team ID, Bundle ID, Device/Configuration, and Entitlements scope.
struct SigningPreflightReport: Codable, Equatable, Sendable {
    let projectKey: String
    let effectiveBundleID: String
    let autoSignEnabled: Bool
    let certificateReady: Bool
    let profileReady: Bool
    let allRequirementsMet: Bool
    let checks: [SigningPreflightCheck]
    let teamID: String?
    let profileName: String?
    let profileKind: String?
    let entitlementsSummary: [String: String]
    /// Honest platform reporting: decoupled from native app launch!
    /// On iOS & macOS, Sauger signs its own built Mach-O / `.app` / `.ipa` bundles on-device
    /// using Keychain `SecIdentity` / `SecKeyCreateSignature` (without exporting private keys)
    /// and verifies them independently. Container launch has a separate runtime preflight.
    let onDeviceMachOSigningSupported: Bool
    let summary: String
    let checkedAt: Date

    var errorMessages: [String] {
        checks.filter { !$0.passed && $0.severity == .error }.map { "\($0.title)：\($0.detail)" }
    }

    var warningMessages: [String] {
        checks.filter { $0.severity == .warning }.map { "\($0.title)：\($0.detail)" }
    }

    /// Always shown alongside preflight results so on-device development signing is cleanly
    /// decoupled from on-device native app launch.
    static let onDeviceSigningBoundaryNote =
        "纯本机开发签名说明：Sauger 使用本机系统钥匙串 SecIdentity / SecKeyCreateSignature（仅本设备解锁时可用、绝不导出私钥、不存明文密码、不提供任意数据签名），仅针对用户授权的 Sauger 自产项目包执行标准 Mach-O LC_CODE_SIGNATURE、CodeResources v2、XML+DER Entitlements 与 RFC 5652 CMS SignedData 签发并做独立密码学验签；本机开发签名与本机直接启动 App 已解耦，iOS/iPadOS 仍不提供纯本机离线直接安装或启动新签名 IPA 的公开接口。"

    func toRedactedObject() -> Object {
        [
            "project_key": projectKey,
            "bundle_id": effectiveBundleID,
            "auto_sign_enabled": autoSignEnabled,
            "certificate_ready": certificateReady,
            "profile_ready": profileReady,
            "all_requirements_met": allRequirementsMet,
            "team_id": teamID ?? "",
            "profile_name": profileName ?? "",
            "profile_kind": profileKind ?? "",
            "entitlements": entitlementsSummary,
            "on_device_macho_signing_supported": onDeviceMachOSigningSupported,
            "on_device_native_launch_supported": false,
            "signed": false,
            "signing_verified": false,
            "on_device_signing_boundary_note": Self.onDeviceSigningBoundaryNote,
            "summary": summary,
            "checks": checks.map { item -> Object in
                [
                    "id": item.id,
                    "title": item.title,
                    "passed": item.passed,
                    "severity": item.severity.rawValue,
                    "detail": item.detail
                ]
            }
        ]
    }
}

/// Validates all Apple signing prerequisites before allowing auto-signed packaging or paired-Mac signing.
/// Strictly read-only on certificates & profiles; never extracts private keys or signs arbitrary data.
enum SigningPreflightValidator {
    static let defaultBundleID = "local.sauger.demo"

    /// Reads `CFBundleIdentifier` from `<folder>/Info.plist` through `Workspace` containment.
    static func detectProjectBundleID(workspace: Workspace, folder: String) -> String {
        let rel = (folder == "." || folder.isEmpty) ? "Info.plist" : folder + "/Info.plist"
        guard let url = try? workspace.url(rel),
              let data = try? NativePackage.read(url, limit: 256 << 10),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bundleID = dict["CFBundleIdentifier"] as? String else {
            return defaultBundleID
        }
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? defaultBundleID : trimmed
    }

    static func validateBundleIDFormat(_ bundleID: String) -> Bool {
        bundleID.range(of: "^[A-Za-z0-9-]+([.][A-Za-z0-9-]+)+$", options: .regularExpression) != nil
    }

    static func validate(
        projectKey: String,
        config: ProjectSigningConfig,
        detectedBundleID: String,
        certificateStatus: SigningCertificateStatus,
        profiles: [ProvisioningProfileMetadata],
        now: Date = Date(),
        trustCheck: SigningPreflightCheck? = nil
    ) -> SigningPreflightReport {
        var checks = [SigningPreflightCheck]()
        let effectiveBundleID = (config.bundleIdentifierOverride?.isEmpty == false)
            ? config.bundleIdentifierOverride!
            : (detectedBundleID.isEmpty ? defaultBundleID : detectedBundleID)

        // 1. Explicit per-project opt-in
        if config.autoSignEnabled {
            checks.append(SigningPreflightCheck(
                id: "opt_in",
                title: "项目自动签名开关",
                passed: true,
                severity: .ok,
                detail: "已在本项目显式启用自动签名；仍可随时切换为手动未签名导出。"
            ))
        } else {
            checks.append(SigningPreflightCheck(
                id: "opt_in",
                title: "项目自动签名开关",
                passed: false,
                severity: .warning,
                detail: "当前项目未启用自动签名，默认采用手动未签名 IPA 导出。"
            ))
        }

        // 2. Bundle ID syntax
        let validBundleFormat = validateBundleIDFormat(effectiveBundleID)
        checks.append(SigningPreflightCheck(
            id: "bundle_format",
            title: "Bundle ID 格式",
            passed: validBundleFormat,
            severity: validBundleFormat ? .ok : .error,
            detail: validBundleFormat
                ? "当前包标识：\(effectiveBundleID)"
                : "无效的 Bundle ID（\(effectiveBundleID)），需类似 com.example.app。"
        ))

        // 3. Keychain SecIdentity check
        var certRecord: SigningCertificateRecord?
        var certReady: Bool
        switch certificateStatus {
        case .importedReady(let record):
            certRecord = record
            if let validityErr = record.validityIssue(at: now) {
                certReady = false
                checks.append(SigningPreflightCheck(
                    id: "certificate",
                    title: "本机钥匙串签名身份",
                    passed: false,
                    severity: .error,
                    detail: "\(record.commonName)：\(validityErr)"
                ))
            } else {
                certReady = true
                let teamLabel = record.organizationalUnit.map { " · Team \($0)" } ?? ""
                checks.append(SigningPreflightCheck(
                    id: "certificate",
                    title: "本机钥匙串签名身份",
                    passed: true,
                    severity: .ok,
                    detail: "\(record.commonName)\(teamLabel) · 有效至 \(SigningCertificateRecord.formatDate(record.notAfter)) · 含私钥与 codeSigning 用途。"
                ))
            }
        case .importedNeedsAttention(let record, let reason):
            certRecord = record
            certReady = false
            checks.append(SigningPreflightCheck(
                id: "certificate",
                title: "本机钥匙串签名身份",
                passed: false,
                severity: .error,
                detail: "\(record.commonName)：\(reason)"
            ))
        case .notConfigured:
            certReady = false
            checks.append(SigningPreflightCheck(
                id: "certificate",
                title: "本机钥匙串签名身份",
                passed: false,
                severity: .error,
                detail: "尚未在「设置 → 开发工具链 → 签名证书」导入有效的 .p12 / .pfx 签名身份。"
            ))
        case .unavailable(let reason):
            certReady = false
            checks.append(SigningPreflightCheck(
                id: "certificate",
                title: "本机钥匙串签名身份",
                passed: false,
                severity: .error,
                detail: reason
            ))
        }

        if let trustCheck {
            checks.append(trustCheck)
            certReady = certReady && trustCheck.passed
        }

        // 4. Provisioning profile selection & expiry
        let selectedProfile = config.selectedProfileID.flatMap { id in profiles.first { $0.id == id } }
        var profileReady = false
        if let profile = selectedProfile {
            if let expiryErr = profile.validityIssue(at: now) {
                checks.append(SigningPreflightCheck(
                    id: "profile_validity",
                    title: "描述文件有效期",
                    passed: false,
                    severity: .error,
                    detail: "\(profile.name)：\(expiryErr)"
                ))
            } else {
                profileReady = true
                checks.append(SigningPreflightCheck(
                    id: "profile_validity",
                    title: "描述文件有效期",
                    passed: true,
                    severity: .ok,
                    detail: "\(profile.name)（\(profile.profileKind.displayTitle)）· 有效至 \(SigningCertificateRecord.formatDate(profile.expirationDate))。"
                ))
            }

            // 5. Certificate <-> Profile binding & Team ID match
            if let cert = certRecord {
                let certMatched = profile.matchesCertificate(cert)
                checks.append(SigningPreflightCheck(
                    id: "cert_profile_match",
                    title: "证书与描述文件匹配",
                    passed: certMatched,
                    severity: certMatched ? .ok : .error,
                    detail: certMatched
                        ? "本机签名证书指纹存在于该描述文件的 DeveloperCertificates 列表中。"
                        : "本机证书（\(cert.shortFingerprint)）不在所选描述文件的授权证书列表内。"
                ))

                let teamMatched = profile.matchesTeam(cert)
                let certTeam = cert.organizationalUnit ?? "未标注 OU"
                let profileTeam = profile.primaryTeamID ?? "未知"
                checks.append(SigningPreflightCheck(
                    id: "team_match",
                    title: "团队标识 (Team ID)",
                    passed: teamMatched,
                    severity: teamMatched ? .ok : .error,
                    detail: teamMatched
                        ? "证书团队（\(certTeam)）与描述文件团队（\(profileTeam)）一致。"
                        : "证书团队（\(certTeam)）与描述文件团队（\(profileTeam)）不匹配。"
                ))
            }

            // 6. Bundle ID <-> application-identifier
            let bundleMatched = validBundleFormat && profile.matchesBundleID(effectiveBundleID)
            checks.append(SigningPreflightCheck(
                id: "bundle_match",
                title: "Bundle ID 授权匹配",
                passed: bundleMatched,
                severity: bundleMatched ? .ok : .error,
                detail: bundleMatched
                    ? "包标识 \(effectiveBundleID) 符合描述文件授权模式 \(profile.applicationIdentifier ?? profile.bundleIDPattern ?? "")。"
                    : "包标识 \(effectiveBundleID) 不符合描述文件授权模式 \(profile.applicationIdentifier ?? "缺失")。"
            ))

            // 7. Device & configuration match
            let deviceCheck = profile.supportsDevice(config.targetDeviceUDID)
            checks.append(SigningPreflightCheck(
                id: "device_config",
                title: "目标设备与配置",
                passed: deviceCheck.supported,
                severity: deviceCheck.supported ? .ok : .error,
                detail: deviceCheck.detail
            ))

            // 8. Entitlements scope check
            let missingEntitlements = config.requestedEntitlements.filter { !profile.grantsEntitlement($0) }
            if missingEntitlements.isEmpty {
                let count = profile.entitlementKeys.count
                checks.append(SigningPreflightCheck(
                    id: "entitlements",
                    title: "授权范围 (Entitlements)",
                    passed: true,
                    severity: .ok,
                    detail: "描述文件包含 \(count) 项授权（get-task-allow=\(profile.getTaskAllow ? "true" : "false")），所选项目能力均在授权范围内。"
                ))
            } else {
                checks.append(SigningPreflightCheck(
                    id: "entitlements",
                    title: "授权范围 (Entitlements)",
                    passed: false,
                    severity: .error,
                    detail: "以下项目请求的授权不在描述文件允许范围内：\(missingEntitlements.joined(separator: "、"))。"
                ))
            }
        } else {
            let selection = ProjectSigningConfig.profileCandidates(certificateStatus, profiles: profiles, now: now)
            let missing = config.selectedProfileID == nil ? "" : "原选描述文件已不存在，可点击「恢复自动匹配」。"
            let guidance: String
            if profiles.isEmpty {
                guidance = "尚未导入描述文件。请在「设置 → 开发工具链 → 签名证书」导入匹配的 .mobileprovision。"
            } else if selection.matches.isEmpty {
                guidance = "已导入 \(profiles.count) 个描述文件，无匹配项（\(selection.reasons.joined(separator: "、"))）。请检查签名身份或导入匹配的描述文件。"
            } else if selection.matches.count > 1 {
                guidance = "有 \(selection.matches.count) 个有效描述文件匹配当前签名身份，请在项目签名设置中选择其中一个。"
            } else {
                guidance = "有 1 个有效描述文件匹配当前签名身份，请在项目签名设置中选择或恢复自动匹配。"
            }
            checks.append(SigningPreflightCheck(
                id: "profile_validity",
                title: "描述文件 (.mobileprovision)",
                passed: false,
                severity: .error,
                detail: missing + guidance
            ))
        }

        // 9. Honest platform signing capability status (decoupled from native app launch)
        #if canImport(Security) && (os(iOS) || os(macOS))
        let onDeviceMachOSigning = true
        let signingEngineSeverity: SigningPreflightCheck.Severity = .ok
        let signingEngineDetail = "本机已就绪 Keychain SecIdentity / SecKeyCreateSignature 开发签名器与独立密码学验签器（支持主程序与嵌套框架、CodeResources v2、XML+DER Entitlements 与 RFC 5652 CMS，不导出私钥、不依赖 Mac）。"
        #else
        let onDeviceMachOSigning = false
        let signingEngineSeverity: SigningPreflightCheck.Severity = .warning
        let signingEngineDetail = "当前非 Apple 宿主环境无系统 Keychain（单元测试可通过隔离测试身份后端执行完整签名与验签）；iOS/iPadOS 真机构建使用系统 Keychain SecKeyCreateSignature 执行本机开发签名。"
        #endif
        checks.append(SigningPreflightCheck(
            id: "signing_engine",
            title: "本机 Keychain 开发签名器",
            passed: onDeviceMachOSigning,
            severity: signingEngineSeverity,
            detail: signingEngineDetail
        ))

        let coreErrors = checks.filter { !$0.passed && $0.severity == .error }
        let allMet = config.autoSignEnabled && certReady && profileReady && coreErrors.isEmpty
        let summary: String
        if !config.autoSignEnabled {
            summary = "当前项目处于「手动未签名导出」模式；开启项目自动签名并通过全部核验后即可在纯本机执行开发签名并导出已签名 IPA。"
        } else if allMet {
            summary = "本机证书与描述文件核验全部通过（Team \(selectedProfile?.primaryTeamID ?? "") · \(effectiveBundleID)），可执行纯本机开发签名与独立验签导出（本机直接安装/启动仍受 iOS 平台限制）。"
        } else {
            summary = "本机自动签名预检未通过（\(coreErrors.count) 项阻断）：" + (coreErrors.first?.detail ?? "请检查证书与描述文件配置")
        }

        return SigningPreflightReport(
            projectKey: projectKey,
            effectiveBundleID: effectiveBundleID,
            autoSignEnabled: config.autoSignEnabled,
            certificateReady: certReady,
            profileReady: profileReady,
            allRequirementsMet: allMet,
            checks: checks,
            teamID: selectedProfile?.primaryTeamID ?? certRecord?.organizationalUnit,
            profileName: selectedProfile?.name,
            profileKind: selectedProfile?.profileKind.displayTitle,
            entitlementsSummary: selectedProfile?.entitlementsSummary ?? [:],
            onDeviceMachOSigningSupported: onDeviceMachOSigning,
            summary: summary,
            checkedAt: now
        )
    }
}
