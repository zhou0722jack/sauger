import Foundation
#if canImport(DeviceShell)
import DeviceShell
#endif

struct EngineRuntimeSyncEntry: Codable, Equatable, Sendable {
    let language: String
    let directory: String
    let wasm: String
    let sysroot: String?
    let linkerWasm: String?

    private enum CodingKeys: String, CodingKey {
        case language, directory, wasm, sysroot
        case linkerWasm = "linker_wasm"
    }
}

struct EngineAssetsSyncPayload: Codable, Equatable, Sendable {
    let runtimes: [EngineRuntimeSyncEntry]
    let frontendDir: String

    private enum CodingKeys: String, CodingKey {
        case runtimes
        case frontendDir = "frontend_dir"
    }
}

struct HostCapabilityStatus: Equatable, Identifiable, Sendable {
    let capability: ComponentHostCapability
    let available: Bool
    let detail: String

    var id: ComponentHostCapability { capability }
}

/// Complete resolved view of an installed component for a given global/project/Bot scope.
struct ResolvedComponent: Equatable, Identifiable, Sendable {
    let record: ComponentInstallRecord
    let trust: ComponentTrustRecord?
    let directory: URL
    let missingHostCapabilities: [ComponentHostCapability]
    let missingDependencies: [String]
    let isGloballyEnabled: Bool
    let isEffectiveEnabled: Bool
    let isActive: Bool
    let inactiveReason: String?

    var id: String { record.id }
    var domain: ComponentDomain { record.domain }
    var manifest: ComponentManifest { record.manifest }
    var trustState: ComponentTrustState { trust?.trustState ?? .pendingApproval }
}

/// Single source of truth for host runtime capabilities, installed components,
/// tamper-verified trust state, and scoped (global / project / Bot) activation.
final class ComponentCore: @unchecked Sendable {
    static let shared = ComponentCore()

    let trustVault: ComponentTrustVault
    let installer: ComponentInstaller
    var secretVault: ComponentSecretVault { trustVault.secretVault }
    var componentsDirectory: URL { installer.componentsRootURL }

    private let hostCapabilitiesProvider: @Sendable () -> [HostCapabilityStatus]
    private let engineSyncHandler: (@Sendable (EngineAssetsSyncPayload, String) -> Bool)?

    static let liteMissingFrontendMessage = "当前轻量化版本未内置 Vue/React 预览组件，请前往「设置 → 组件中心」导入 Vue/React 预览组件包（ZIP）后再预览。"

    static func liteMissingRuntimeMessage(for language: String) -> String {
        let display: String
        switch language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "python", "python3", "unittest": display = "Python"
        case "js", "javascript", "qjs", "quickjs": display = "JavaScript"
        case "node": display = "Node.js / QuickJS"
        case "go", "golang": display = "Go"
        case "c": display = "C"
        case "cpp", "c++", "cxx": display = "C++"
        case "swift": display = "Swift"
        case "rust", "rs": display = "Rust"
        case "objc", "objective-c": display = "Objective-C"
        case "objcpp", "objective-c++": display = "Objective-C++"
        default: display = language
        }
        return "当前轻量化版本未内置「\(display)」运行组件，请前往「设置 → 组件中心」导入对应组件包（ZIP）后再运行。"
    }

    static var isLiteBuild: Bool {
        #if SAUGER_LITE
        return true
        #else
        return false
        #endif
    }

    /// Canonical project scope key for a workspace (`nil` for isolated Bot workspaces).
    static func projectKey(for workspace: Workspace) -> String? {
        guard workspace.mode == .project else { return nil }
        let key = workspace.root.standardizedFileURL.resolvingSymlinksInPath().lastPathComponent
        return key.isEmpty ? nil : key
    }

    /// Securely resolves and validates a regular file inside a `.trusted` component directory,
    /// rejecting path traversal, symlinks (on any path component), hardlinks, oversized files,
    /// and any on-disk SHA-256 mismatch against `ComponentTrustVault`.
    static func validatedTrustedFileURL(
        in component: ResolvedComponent,
        relativePath: String,
        maxBytes: Int
    ) throws -> (url: URL, cleanPath: String, size: Int) {
        guard component.isActive, component.trustState == .trusted else {
            throw Failure("组件「\(component.id)」未处于已信任激活状态，已拒绝访问")
        }
        let clean = try ComponentManifest.validateRelativePath(relativePath, fieldName: "component_file")
        let fm = FileManager.default
        let rootDir = component.directory
        guard (try? fm.destinationOfSymbolicLink(atPath: rootDir.path)) == nil else {
            throw Failure("组件目录包含非法符号链接：\(component.id)")
        }
        let canonicalRoot = rootDir.standardizedFileURL.resolvingSymlinksInPath()
        var current = canonicalRoot
        for part in clean.split(separator: "/") {
            current.appendPathComponent(String(part))
            if (try? fm.destinationOfSymbolicLink(atPath: current.path)) != nil {
                throw Failure("组件文件禁止使用符号链接：\(clean)")
            }
        }
        let canonicalFile = current.standardizedFileURL.resolvingSymlinksInPath()
        guard canonicalFile.pathComponents.starts(with: canonicalRoot.pathComponents),
              canonicalFile.pathComponents.count > canonicalRoot.pathComponents.count else {
            throw Failure("组件文件路径超出组件目录安全范围：\(clean)")
        }
        guard fm.fileExists(atPath: canonicalFile.path) else {
            throw Failure("组件文件不存在：\(clean)")
        }
        let attrs = try fm.attributesOfItem(atPath: canonicalFile.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.referenceCount] as? NSNumber)?.intValue ?? 1 == 1,
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size <= maxBytes else {
            throw Failure("组件文件必须是 \(maxBytes) 字节以内的普通文件且不能是硬链接：\(clean)")
        }
        if let trust = component.trust {
            guard let expectedDigest = trust.fileDigests[clean] else {
                throw Failure("组件文件未记录在信任指纹中，请前往组件中心重新审核：\(clean)")
            }
            let actualDigest = try ComponentTrustVault.sha256(of: canonicalFile)
            guard actualDigest == expectedDigest else {
                throw Failure("检测到组件文件已被外部修改，已暂停加载：\(clean)")
            }
        }
        return (canonicalFile, clean, size)
    }

    static func readTrustedFileData(
        in component: ResolvedComponent,
        relativePath: String,
        maxBytes: Int
    ) throws -> (data: Data, cleanPath: String) {
        let verified = try validatedTrustedFileURL(in: component, relativePath: relativePath, maxBytes: maxBytes)
        let data = try Data(contentsOf: verified.url)
        guard data.count == verified.size else {
            throw Failure("组件文件在读取期间发生变化，请重试：\(verified.cleanPath)")
        }
        return (data, verified.cleanPath)
    }

    static func readTrustedTextFile(
        in component: ResolvedComponent,
        relativePath: String,
        maxBytes: Int
    ) throws -> (text: String, cleanPath: String) {
        let (data, clean) = try readTrustedFileData(in: component, relativePath: relativePath, maxBytes: maxBytes)
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
            throw Failure("组件文件必须是有效的 UTF-8 文本：\(clean)")
        }
        return (text, clean)
    }

    init(
        documentsDirectory: URL? = nil,
        supportDirectory: URL? = nil,
        secretVault: ComponentSecretVault = ComponentSecretVault(),
        hostCapabilitiesProvider: (@Sendable () -> [HostCapabilityStatus])? = nil,
        engineSyncHandler: (@Sendable (EngineAssetsSyncPayload, String) -> Bool)? = nil
    ) {
        let vault = ComponentTrustVault(supportDirectory: supportDirectory, secretVault: secretVault)
        self.trustVault = vault
        self.installer = ComponentInstaller(documentsDirectory: documentsDirectory, trustVault: vault)
        self.hostCapabilitiesProvider = hostCapabilitiesProvider ?? { Self.detectCurrentHostCapabilities() }
        self.engineSyncHandler = engineSyncHandler
    }

    // MARK: - Host Capabilities

    func hostCapabilityStatuses() -> [HostCapabilityStatus] {
        hostCapabilitiesProvider()
    }

    func availableHostCapabilities() -> Set<ComponentHostCapability> {
        Set(hostCapabilitiesProvider().filter(\.available).map(\.capability))
    }

    static func detectCurrentHostCapabilities() -> [HostCapabilityStatus] {
        let hasWASI: Bool = {
            #if SAUGER_WASI
            return true
            #else
            return false
            #endif
        }()

        let hasWKWebView: Bool = {
            #if os(iOS) || os(macOS)
            return true
            #else
            return false
            #endif
        }()

        let hasLibGit2: Bool = {
            #if SAUGER_NATIVE_GIT
            return true
            #else
            return false
            #endif
        }()

        let hasKeychainSign: Bool = {
            #if canImport(Security)
            return true
            #else
            return false
            #endif
        }()

        let liveProcessProbe = LiveProcessProbe.probe()
        let hasLiveProcess: Bool = {
            #if SAUGER_LIVE_PROCESS && os(iOS)
            return liveProcessProbe.isExtensionPresent
            #elseif SAUGER_LIVE_PROCESS
            return true
            #else
            return false
            #endif
        }()

        let hasNativeDylibResign: Bool = {
            #if (SAUGER_LIVE_PROCESS || SAUGER_NYXIAN) && canImport(Security)
            return hasLiveProcess
            #else
            return false
            #endif
        }()

        return [
            HostCapabilityStatus(
                capability: .wasi,
                available: hasWASI,
                detail: hasWASI ? "wazero WASI 沙盒底座已内置" : "当前构建未编译 SAUGER_WASI"
            ),
            HostCapabilityStatus(
                capability: .wkwebview,
                available: hasWKWebView,
                detail: hasWKWebView ? "WKWebView 预览与内置浏览器可用" : "当前非 Apple 图形宿主"
            ),
            HostCapabilityStatus(
                capability: .libgit2,
                available: hasLibGit2,
                detail: hasLibGit2 ? "原生 libgit2 仓库引擎已内置" : "当前构建未启用 SAUGER_NATIVE_GIT"
            ),
            HostCapabilityStatus(
                capability: .packager,
                available: true,
                detail: "纯 Swift ZIP / Mach-O / IPA 打包器已内置"
            ),
            HostCapabilityStatus(
                capability: .keychainSign,
                available: hasKeychainSign,
                detail: hasKeychainSign ? "钥匙串 P12 证书与 CMS 签名引擎可用" : "当前平台不支持系统钥匙串签名"
            ),
            HostCapabilityStatus(
                capability: .liveProcess,
                available: hasLiveProcess,
                detail: hasLiveProcess
                    ? "LiveProcess.appex 侧载容器扩展已就绪"
                    : (LiveProcessProbe.isCompiledIn ? "扩展未就绪（需在侧载真机包中嵌入）" : "当前构建未启用 SAUGER_LIVE_PROCESS")
            ),
            HostCapabilityStatus(
                capability: .nativeDylibResign,
                available: hasNativeDylibResign,
                detail: hasNativeDylibResign ? "侧载原生动态库重签环境可用" : "需要侧载 LiveProcess 与同 Team P12 证书"
            )
        ]
    }

    // MARK: - Unified Component Resolution

    /// Returns all installed components along with their resolved trust, host compatibility,
    /// dependency status, and active flag for the requested scope.
    func allComponents(
        domain: ComponentDomain? = nil,
        projectKey: String? = nil,
        botID: String? = nil,
        verifyDiskIntegrity: Bool = false
    ) -> [ResolvedComponent] {
        let registry = (try? trustVault.loadRegistry()) ?? ComponentRegistrySnapshot()
        let availableHosts = availableHostCapabilities()
        let fm = FileManager.default

        if verifyDiskIntegrity {
            for record in registry.components.values {
                let dir = installer.installDirectory(domain: record.domain, id: record.id)
                _ = try? trustVault.verifyIntegrity(of: record.id, directory: dir)
            }
        }

        let trust = (try? trustVault.loadTrust()) ?? ComponentTrustSnapshot()

        // First pass: determine per-component base eligibility (independent of dependencies).
        var baseEligible = Set<String>()
        var missingHostsByID = [String: [ComponentHostCapability]]()
        var effectiveEnabledByID = [String: Bool]()
        var dirExistsByID = [String: Bool]()

        for (id, record) in registry.components {
            let dir = installer.installDirectory(domain: record.domain, id: id)
            let exists = fm.fileExists(atPath: dir.path)
            dirExistsByID[id] = exists

            let enabled = ComponentTrustVault.isEnabled(
                componentID: id,
                in: registry,
                projectKey: projectKey,
                botID: botID
            )
            effectiveEnabledByID[id] = enabled

            let missingHosts = record.manifest.requiresHost.filter { !availableHosts.contains($0) }
            missingHostsByID[id] = missingHosts

            let trustState = trust.records[id]?.trustState ?? .pendingApproval
            if exists && enabled && trustState == .trusted && missingHosts.isEmpty {
                baseEligible.insert(id)
            }
        }

        // Fixed-point dependency resolution: a component is active ONLY if all its dependencies are also active.
        var activeIDs = baseEligible
        var changed = true
        while changed {
            changed = false
            for id in Array(activeIDs) {
                guard let deps = registry.components[id]?.manifest.dependencies else { continue }
                if !deps.allSatisfy({ activeIDs.contains($0) }) {
                    activeIDs.remove(id)
                    changed = true
                }
            }
        }

        let sortedRecords = registry.components.values
            .filter { domain == nil || $0.domain == domain }
            .sorted {
                if $0.domain != $1.domain { return $0.domain.rawValue < $1.domain.rawValue }
                return $0.manifest.name.localizedStandardCompare($1.manifest.name) == .orderedAscending
            }

        return sortedRecords.map { record in
            let id = record.id
            let dir = installer.installDirectory(domain: record.domain, id: id)
            let trustRecord = trust.records[id]
            let trustState = trustRecord?.trustState ?? .pendingApproval
            let enabled = effectiveEnabledByID[id] ?? false
            let missingHosts = missingHostsByID[id] ?? []
            let missingDeps = record.manifest.dependencies.filter { !activeIDs.contains($0) }
            let isActive = activeIDs.contains(id)

            let reason: String?
            if isActive {
                reason = nil
            } else if dirExistsByID[id] != true {
                reason = "组件目录已从文稿中移除"
            } else if trustState != .trusted {
                reason = trustRecord?.statusReason ?? "信任状态为「\(trustState.displayTitle)」"
            } else if !enabled {
                reason = "未启用"
            } else if !missingHosts.isEmpty {
                reason = "缺少宿主能力：\(missingHosts.map(\.displayTitle).joined(separator: "、"))"
            } else if !missingDeps.isEmpty {
                reason = "依赖未就绪：\(missingDeps.joined(separator: "、"))"
            } else {
                reason = "未激活"
            }

            return ResolvedComponent(
                record: record,
                trust: trustRecord,
                directory: dir,
                missingHostCapabilities: missingHosts,
                missingDependencies: missingDeps,
                isGloballyEnabled: record.globallyEnabled,
                isEffectiveEnabled: enabled,
                isActive: isActive,
                inactiveReason: reason
            )
        }
    }

    /// Returns ONLY components that are installed, enabled in the requested scope,
    /// `.trusted` in `ComponentTrustVault`, compatible with current host capabilities,
    /// and have all declared dependencies transitively active.
    func activeComponents(
        domain: ComponentDomain? = nil,
        projectKey: String? = nil,
        botID: String? = nil,
        verifyDiskIntegrity: Bool = false
    ) -> [ResolvedComponent] {
        allComponents(
            domain: domain,
            projectKey: projectKey,
            botID: botID,
            verifyDiskIntegrity: verifyDiskIntegrity
        ).filter(\.isActive)
    }

    // MARK: - Domain Query Helpers for Stage 2 / 3 / 4

    func activeSkills(projectKey: String? = nil, botID: String? = nil) -> [ResolvedComponent] {
        activeComponents(domain: .skill, projectKey: projectKey, botID: botID)
    }

    func activeMCPComponents(projectKey: String? = nil, botID: String? = nil) -> [ResolvedComponent] {
        activeComponents(domain: .mcp, projectKey: projectKey, botID: botID)
    }

    func activeRuntimes(projectKey: String? = nil, botID: String? = nil) -> [ResolvedComponent] {
        activeComponents(domain: .runtime, projectKey: projectKey, botID: botID)
    }

    func activeToolchains(role: ToolchainPayload.Role? = nil, projectKey: String? = nil, botID: String? = nil) -> [ResolvedComponent] {
        activeComponents(domain: .toolchain, projectKey: projectKey, botID: botID)
            .filter { role == nil || $0.manifest.toolchain?.role == role }
    }

    func activeWorkspacePlugins(surface: WorkspacePayload.Surface? = nil, projectKey: String? = nil, botID: String? = nil) -> [ResolvedComponent] {
        activeComponents(domain: .workspace, projectKey: projectKey, botID: botID)
            .filter { surface == nil || $0.manifest.workspace?.surface == surface }
    }

    func activeAgentPresets(projectKey: String? = nil, botID: String? = nil) -> [ResolvedComponent] {
        activeComponents(domain: .agent, projectKey: projectKey, botID: botID)
    }

    func summaryCounts(projectKey: String? = nil, botID: String? = nil) -> (active: Int, total: Int, needsAttention: Int) {
        let all = allComponents(projectKey: projectKey, botID: botID)
        let active = all.filter(\.isActive).count
        let attention = all.filter { $0.trustState != .trusted }.count
        return (active, all.count, attention)
    }

    func overrideState(componentID: String, projectKey: String? = nil, botID: String? = nil) -> Bool? {
        guard let reg = try? trustVault.loadRegistry() else { return nil }
        if let botID {
            return reg.botOverrides[botID]?[componentID]
        }
        if let projectKey {
            return reg.projectOverrides[projectKey]?[componentID]
        }
        return nil
    }

    // MARK: - High-Level Actions

    func inspectArchive(at url: URL) throws -> ComponentInspectionReport {
        let reg = (try? trustVault.loadRegistry()) ?? ComponentRegistrySnapshot()
        return try ComponentInspector.inspectArchive(
            at: url,
            availableHostCapabilities: availableHostCapabilities(),
            installedComponentIDs: Set(reg.components.keys)
        )
    }

    @discardableResult
    func installArchive(
        at url: URL,
        sourceLabel: String? = nil,
        autoEnable: Bool = true
    ) throws -> ComponentInstaller.InstallResult {
        try installer.installArchive(
            at: url,
            availableHostCapabilities: availableHostCapabilities(),
            sourceLabel: sourceLabel,
            autoEnable: autoEnable
        )
    }

    @discardableResult
    func rescan() throws -> ComponentInstaller.RescanSummary {
        try installer.rescanDocumentsComponents(availableHostCapabilities: availableHostCapabilities())
    }

    func uninstall(componentID: String) throws {
        try installer.uninstall(componentID: componentID)
    }

    func setGloballyEnabled(_ enabled: Bool, componentID: String) throws {
        try trustVault.setGloballyEnabled(enabled, id: componentID)
    }

    func setProjectEnabled(_ enabled: Bool?, projectKey: String, componentID: String) throws {
        try trustVault.setProjectEnabled(enabled, projectKey: projectKey, componentID: componentID)
    }

    func setBotEnabled(_ enabled: Bool?, botID: String, componentID: String) throws {
        try trustVault.setBotEnabled(enabled, botID: botID, componentID: componentID)
    }

    func refreshDataFingerprint(componentID: String) throws {
        let reg = try trustVault.loadRegistry()
        guard let record = reg.components[componentID] else {
            throw Failure("未找到组件：\(componentID)")
        }
        let dir = installer.installDirectory(domain: record.domain, id: componentID)
        try trustVault.refreshDataFingerprint(for: componentID, directory: dir)
    }

    @discardableResult
    func reapprove(componentID: String, enableAfterApproval: Bool = true) throws -> ComponentTrustRecord {
        let reg = try trustVault.loadRegistry()
        guard let record = reg.components[componentID] else {
            throw Failure("未找到组件：\(componentID)")
        }
        let dir = installer.installDirectory(domain: record.domain, id: componentID)
        return try trustVault.reapproveTrust(
            for: componentID,
            directory: dir,
            availableHostCapabilities: availableHostCapabilities(),
            enableAfterApproval: enableAfterApproval
        )
    }

    // MARK: - Stage 3 Engine Runtime & Frontend Asset Synchronization

    private static let maxEngineAssetBytes = 256 << 20

    private static func normalizedEngineLanguage(_ raw: String) -> String? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "python", "python3", "unittest": return "python"
        case "js", "javascript", "qjs", "quickjs", "node": return "js"
        case "go", "golang": return "go"
        case "c": return "c"
        case "cpp", "c++", "cxx": return "cpp"
        case "swift": return "swift"
        case "rust", "rs": return "rust"
        case "objc", "objective-c": return "objc"
        case "objcpp", "objective-c++": return "objcpp"
        default: return nil
        }
    }

    /// Collects all active, tamper-verified external WASI runtime, WASI compiler toolchain,
    /// and `web_preview` frontend components in the given scope.
    func buildEngineAssetsSyncPayload(
        projectKey: String? = nil,
        botID: String? = nil
    ) -> EngineAssetsSyncPayload {
        var entries = [EngineRuntimeSyncEntry]()
        var claimedLanguages = Set<String>()

        for component in activeRuntimes(projectKey: projectKey, botID: botID) {
            guard component.trustState == .trusted,
                  let payload = component.manifest.runtime,
                  payload.engine == .wasi,
                  let language = Self.normalizedEngineLanguage(payload.language),
                  !claimedLanguages.contains(language) else {
                continue
            }
            guard let verifiedWasm = try? Self.validatedTrustedFileURL(
                in: component,
                relativePath: payload.wasm,
                maxBytes: Self.maxEngineAssetBytes
            ) else {
                continue
            }
            var verifiedSysrootPath: String?
            if let sysroot = payload.sysroot {
                guard let verifiedSysroot = try? Self.validatedTrustedFileURL(
                    in: component,
                    relativePath: sysroot,
                    maxBytes: Self.maxEngineAssetBytes
                ) else {
                    continue
                }
                verifiedSysrootPath = verifiedSysroot.cleanPath
            }
            let dirPath = component.directory.standardizedFileURL.resolvingSymlinksInPath().path
            entries.append(EngineRuntimeSyncEntry(
                language: language,
                directory: dirPath,
                wasm: verifiedWasm.cleanPath,
                sysroot: verifiedSysrootPath,
                linkerWasm: ""
            ))
            claimedLanguages.insert(language)
        }

        for component in activeToolchains(role: .wasiCompiler, projectKey: projectKey, botID: botID) {
            guard component.trustState == .trusted,
                  let payload = component.manifest.toolchain,
                  let compilerWasm = payload.compilerWasm else {
                continue
            }
            guard let verifiedCompiler = try? Self.validatedTrustedFileURL(
                in: component,
                relativePath: compilerWasm,
                maxBytes: Self.maxEngineAssetBytes
            ) else {
                continue
            }
            var verifiedLinkerPath = ""
            if let linkerWasm = payload.linkerWasm {
                guard let verifiedLinker = try? Self.validatedTrustedFileURL(
                    in: component,
                    relativePath: linkerWasm,
                    maxBytes: Self.maxEngineAssetBytes
                ) else {
                    continue
                }
                verifiedLinkerPath = verifiedLinker.cleanPath
            }
            var verifiedSysrootPath: String?
            if let sysroot = payload.sysroot {
                guard let verifiedSysroot = try? Self.validatedTrustedFileURL(
                    in: component,
                    relativePath: sysroot,
                    maxBytes: Self.maxEngineAssetBytes
                ) else {
                    continue
                }
                verifiedSysrootPath = verifiedSysroot.cleanPath
            }
            let dirPath = component.directory.standardizedFileURL.resolvingSymlinksInPath().path
            for rawLang in payload.languages {
                guard let language = Self.normalizedEngineLanguage(rawLang),
                      !claimedLanguages.contains(language) else {
                    continue
                }
                entries.append(EngineRuntimeSyncEntry(
                    language: language,
                    directory: dirPath,
                    wasm: verifiedCompiler.cleanPath,
                    sysroot: verifiedSysrootPath,
                    linkerWasm: verifiedLinkerPath
                ))
                claimedLanguages.insert(language)
            }
        }

        let frontendDir = ComponentWorkspaceBridge.resolveFrontendAssetsDirectory(
            componentCore: self,
            projectKey: projectKey,
            botID: botID
        )?.path ?? ""

        return EngineAssetsSyncPayload(runtimes: entries, frontendDir: frontendDir)
    }

    func hasExternalRuntime(
        for language: String,
        projectKey: String? = nil,
        botID: String? = nil
    ) -> Bool {
        guard let canonical = Self.normalizedEngineLanguage(language) else { return false }
        let payload = buildEngineAssetsSyncPayload(projectKey: projectKey, botID: botID)
        return payload.runtimes.contains { entry in
            entry.language == canonical || (canonical == "objcpp" && entry.language == "objc")
        }
    }

    func hasExternalFrontendAssets(
        projectKey: String? = nil,
        botID: String? = nil
    ) -> Bool {
        !buildEngineAssetsSyncPayload(projectKey: projectKey, botID: botID).frontendDir.isEmpty
    }

    /// Synchronizes verified active external WASI runtimes, compilers, and frontend assets
    /// into the embedded Go engine via `sg_component_runtimes_sync`.
    @discardableResult
    func syncEngineAssets(
        projectKey: String? = nil,
        botID: String? = nil
    ) -> Bool {
        let payload = buildEngineAssetsSyncPayload(projectKey: projectKey, botID: botID)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(payload) else {
            return false
        }
        let manifestJSON = String(decoding: data, as: UTF8.self)
        if let engineSyncHandler {
            return engineSyncHandler(payload, manifestJSON)
        }
        #if SAUGER_WASI
        return sg_component_runtimes_sync(manifestJSON) == 0
        #else
        return true
        #endif
    }
}
