import Foundation

/// Explicitly distinguishes pure on-device execution, build, signing, and native launch modes
/// so Sauger cleanly decouples on-device development code signing from on-device native app launch,
/// and never conflates interactive preview, preflight, or IPA export with actually running an app.
enum AppExecutionMode: String, Codable, Equatable, Sendable {
    case interactivePreview = "interactive_preview"
    case nativeCompile = "native_compile"
    case unsignedExport = "unsigned_export"
    case signedExport = "signed_export"
    case signingPreflight = "signing_preflight"
    case nativeRun = "native_run"

    var displayTitle: String {
        switch self {
        case .interactivePreview: return "本机交互预览"
        case .nativeCompile: return "本机原生编译"
        case .unsignedExport: return "未签名 IPA 导出"
        case .signedExport: return "本机开发签名导出"
        case .signingPreflight: return "本机签名预检"
        case .nativeRun: return "本机原生应用运行"
        }
    }
}

/// Verified iOS / iPadOS platform blockers preventing stock pure-on-device installation or
/// launch of a newly compiled & signed native app (decoupled from on-device development signing,
/// which IS implemented via Keychain SecIdentity/SecKeyCreateSignature without exporting keys).
struct NativeRunBlocker: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let stage: String
    let title: String
    let detail: String
    let verifiedAgainst: String

    func toObject() -> Object {
        [
            "id": id,
            "stage": stage,
            "title": title,
            "detail": detail,
            "verified_against": verifiedAgainst
        ]
    }

    static let iosOnDeviceBlockers: [NativeRunBlocker] = [
        NativeRunBlocker(
            id: "no_public_offline_ipa_installer",
            stage: "app_install",
            title: "iOS / iPadOS 无纯本机离线安装已签名 IPA 的公开 API",
            detail: "本机开发签名、独立验签与容器运行均不会将 App 安装到桌面。用户可在签名与导出面板签名验签后自行选择「安装到本机…」，通过本机 HTTPS 清单向系统请求安装，最终结果由系统决定。",
            verifiedAgainst: "iPhoneOS26.5.sdk public UIKit / Foundation / MobileCoreServices APIs"
        ),
        NativeRunBlocker(
            id: "amfi_sandbox_blocks_new_macho",
            stage: "sandbox_amfi",
            title: "iOS 内核 AMFI 与沙盒禁止在宿主内直接启动新编译 Mach-O 应用",
            detail: "未越狱 iOS / iPadOS 应用沙盒不允许直接派生子进程执行沙盒内新编译的 Mach-O 二进制，内核 AMFI 亦禁止在宿主进程内直接将新编译的 MH_EXECUTE 可执行文件作为独立应用启动。",
            verifiedAgainst: "iPhoneOS26.5.sdk dlfcn.h / spawn.h & iOS AMFI enforcement"
        ),
        NativeRunBlocker(
            id: "extensionkit_static_only",
            stage: "app_extension",
            title: "系统应用扩展（ExtensionKit / NSExtension）仅支持静态预签名 .appex",
            detail: "iPhoneOS 26.5 的 ExtensionKit（EXHostViewController、AppExtensionPoint.Monitor、AppExtensionIdentity）仅能发现并宿主随主应用预先编译且经标准签名的静态 .appex 扩展，无法在运行期动态注册、安装或启动用户新编译并签名的原生 App。",
            verifiedAgainst: "iPhoneOS26.5.sdk ExtensionKit.framework & ExtensionFoundation.framework"
        ),
        NativeRunBlocker(
            id: "private_hooks_and_agpl_forbidden",
            stage: "runtime_injection",
            title: "容器运行需单独检查 LiveProcess 能力",
            detail: "编译和开发签名不授予原生运行权限。仅启用 LiveProcess 且通过运行环境预检后，才可尝试在内置模拟器中启动工作区源码。不得绕过系统保护。",
            verifiedAgainst: "Nyxian 0.11.4 LICENSE (AGPL-3.0-or-later), LiveProcess/Info.plist, LCBootstrap.m, LCMachOUtils.m"
        )
    ]
}

/// Redacts credentials, tokens, private-key blocks, and host filesystem paths from
/// any build, signing, or runtime output before displaying or returning to AI agents.
enum NativeRunRedactor {
    static func redact(_ text: String, workspaceRoot: URL? = nil) -> String {
        var out = text
        if let root = workspaceRoot {
            out = out.replacingOccurrences(of: root.path, with: "<workspace>")
            let container = ProjectLayout.descriptor(for: root).containerURL
            if container.path != root.path {
                out = out.replacingOccurrences(of: container.path, with: "<workspace>")
            }
        }
        out = out.replacingOccurrences(of: NSHomeDirectory(), with: "<home>")
        out = out.replacingOccurrences(
            of: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#,
            with: "[REDACTED_PRIVATE_KEY]",
            options: .regularExpression
        )
        out = out.replacingOccurrences(
            of: #"(?i)(authorization\s*:\s*bearer\s+|bearer\s+|(?:pairing[_-]?token|token|api[_-]?key|password|passphrase|secret|p12[_-]?password)\s*[=:]\s*)[^\s,"'\]}]+"#,
            with: "$1***",
            options: .regularExpression
        )
        out = out.replacingOccurrences(
            of: #"(?i)(sk-[a-z0-9_-]{10,}|gh[pousr]_[a-z0-9_]+|github_pat_[a-z0-9_]+)"#,
            with: "***",
            options: .regularExpression
        )
        return out
    }
}

/// Lifecycle stage of a pure on-device local build, signing, or pipeline session.
enum LocalRunStage: String, Codable, Equatable, Sendable {
    case preparing
    case preflighting
    case compiling
    case signing
    case packaging
    case completed
    case blockedByPlatform = "blocked_by_platform"
    case stopped
    case failed

    var isActive: Bool {
        switch self {
        case .preparing, .preflighting, .compiling, .signing, .packaging: return true
        case .completed, .blockedByPlatform, .stopped, .failed: return false
        }
    }

    var displayTitle: String {
        switch self {
        case .preparing: return "准备中"
        case .preflighting: return "签名预检中"
        case .compiling: return "本机编译中"
        case .signing: return "本机开发签名与验签中"
        case .packaging: return "未签名打包中"
        case .completed: return "已完成"
        case .blockedByPlatform: return "止步于 iOS 启动卡点"
        case .stopped: return "已停止"
        case .failed: return "失败"
        }
    }
}

/// Immutable snapshot of a pure on-device build/signing/pipeline run tracked per workspace.
/// Strict honesty invariant:
/// - `signed && signingVerified` is true ONLY when real Keychain Mach-O/CMS signing AND
///   independent post-sign cryptographic verification both succeeded.
/// - A verified container launch requires a positive guest PID and an active scene.
///   It never sets installed.
struct LocalRunRecord: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let action: String
    let mode: AppExecutionMode
    var stage: LocalRunStage
    let projectName: String
    let targetPath: String
    let bundleID: String
    var ok: Bool
    var compiled: Bool
    var preflightPassed: Bool
    var signed: Bool
    var signingVerified: Bool
    var cdHashSHA256: String?
    var frameworksSignedCount: Int
    var installed: Bool
    var launched: Bool
    var launchedNativeBinary: Bool
    var sceneActivated: Bool = false
    var guestPID: Int32? = nil
    var guestSessionID: String? = nil
    var artifactPath: String?
    var artifactSHA256: String?
    var blockers: [NativeRunBlocker]
    var logs: String
    var error: String?
    let startedAt: Date
    var updatedAt: Date

    var isVerifiedSignedExport: Bool {
        mode == .signedExport && stage == .completed && ok && signed && signingVerified &&
            artifactPath?.hasSuffix(".ipa") == true && cdHashSHA256?.count == 64 && artifactSHA256?.count == 64
    }

    func toObject() -> Object {
        let iso = ISO8601DateFormatter()
        let verifiedSigned = signed && signingVerified && (cdHashSHA256?.count == 64)
        let verifiedLaunched = launched && launchedNativeBinary && sceneActivated && ((guestPID ?? 0) > 0)
        var obj: Object = [
            "run_id": id,
            "action": action,
            "mode": mode.rawValue,
            "stage": stage.rawValue,
            "stage_title": stage.displayTitle,
            "project_name": projectName,
            "path": targetPath,
            "bundle_id": bundleID,
            "ok": ok,
            "compiled": compiled,
            "preflight_passed": preflightPassed,
            "signed": verifiedSigned,
            "signing_verified": verifiedSigned,
            "frameworks_signed_count": frameworksSignedCount,
            "installed": installed,
            "launched": verifiedLaunched,
            "launched_native_binary": verifiedLaunched,
            "scene_activated": verifiedLaunched,
            "remote_backend_used": false,
            "uploads_source_code": false,
            "blockers": blockers.map { $0.toObject() },
            "logs": logs,
            "log_length": logs.utf8.count,
            "started_at": iso.string(from: startedAt),
            "updated_at": iso.string(from: updatedAt)
        ]
        if let guestPID, guestPID > 0 { obj["guest_pid"] = Int(guestPID) }
        if let guestSessionID, !guestSessionID.isEmpty { obj["guest_session_id"] = guestSessionID }
        if let cdHashSHA256 { obj["cdhash_sha256"] = cdHashSHA256 }
        if let artifactPath { obj["artifact_path"] = artifactPath }
        if let artifactSHA256 { obj["artifact_sha256"] = artifactSHA256 }
        if let error, !error.isEmpty { obj["error"] = error }
        return obj
    }
}

/// Tracks pure on-device local runs strictly bound to their originating canonical workspace root
/// so one workspace/chat can never inspect logs from or stop another workspace's local run.
final class LocalRunSessionRegistry: @unchecked Sendable {
    static let shared = LocalRunSessionRegistry()
    static let maxRetainedRuns = 64
    static let didEvict = Notification.Name("SaugerLocalRunDidEvict")
    static let maxLogChars = 32_768

    private struct Entry {
        let ownerRoot: String
        var record: LocalRunRecord
        var cancelHandler: (() -> Void)?
        var stopGuest: (@Sendable () async -> Void)?
        var stopping: Task<Void, Never>?
    }

    private let lock = NSLock()
    private var entries = [String: Entry]()
    private var order = [String]()

    private static func canonicalKey(_ root: URL) -> String {
        let url = root.standardizedFileURL.resolvingSymlinksInPath()
        let fingerprint = (try? BotWorkspace.directoryFingerprint(url)) ?? "missing"
        return url.path + "\n" + fingerprint
    }

    static func validateRunID(_ runID: String) throws {
        guard !runID.isEmpty, runID.count <= 96,
              runID.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else {
            throw Failure("无效的 run_id。")
        }
    }

    @discardableResult
    func create(
        action: String,
        mode: AppExecutionMode,
        stage: LocalRunStage,
        workspaceRoot: URL,
        projectName: String,
        targetPath: String,
        bundleID: String,
        initialLog: String = "",
        now: Date = Date()
    ) -> LocalRunRecord {
        let id = "local-" + UUID().uuidString.prefix(8).lowercased()
        let owner = Self.canonicalKey(workspaceRoot)
        let redactedLog = String(NativeRunRedactor.redact(initialLog, workspaceRoot: workspaceRoot).prefix(Self.maxLogChars))
        let record = LocalRunRecord(
            id: id,
            action: action,
            mode: mode,
            stage: stage,
            projectName: projectName,
            targetPath: targetPath,
            bundleID: bundleID,
            ok: false,
            compiled: false,
            preflightPassed: false,
            signed: false,
            signingVerified: false,
            cdHashSHA256: nil,
            frameworksSignedCount: 0,
            installed: false,
            launched: false,
            launchedNativeBinary: false,
            artifactPath: nil,
            artifactSHA256: nil,
            blockers: [],
            logs: redactedLog,
            error: nil,
            startedAt: now,
            updatedAt: now
        )
        lock.lock()
        entries[id] = Entry(ownerRoot: owner, record: record, cancelHandler: nil)
        order.append(id)
        var evicted = false
        while order.count > Self.maxRetainedRuns {
            guard let index = order.firstIndex(where: {
                guard let entry = entries[$0] else { return false }
                return !entry.record.stage.isActive && entry.cancelHandler == nil && entry.stopGuest == nil && entry.stopping == nil
            }) else { break }
            entries.removeValue(forKey: order.remove(at: index))
            evicted = true
        }
        lock.unlock()
        if evicted { NotificationCenter.default.post(name: Self.didEvict, object: self) }
        return record
    }

    func registerCancelHandler(runID: String, workspaceRoot: URL, handler: (@Sendable () -> Void)?) {
        let owner = Self.canonicalKey(workspaceRoot)
        lock.lock()
        if var item = entries[runID], item.ownerRoot == owner {
            item.cancelHandler = handler
            entries[runID] = item
        }
        lock.unlock()
    }

    // Start and register together so even a stop from onLaunchCreated owns this exact task.
    func startGuestLaunch<Value: Sendable, E: Error>(
        runID: String, workspaceRoot: URL, runner: GuestNativeRunner,
        task start: @autoclosure () -> Task<Value, E>
    ) -> Task<Value, E>? {
        let owner = Self.canonicalKey(workspaceRoot)
        return lock.withLock {
            guard var entry = entries[runID], entry.ownerRoot == owner, entry.record.stage.isActive,
                  entry.stopGuest == nil, entry.stopping == nil else { return nil }
            let task = start()
            entry.stopGuest = {
                task.cancel()
                // The bridge can still return a session after cancellation. Let the
                // launch finish disposing it before stopping any already active session.
                _ = await task.result
                await runner.stopActiveSession(quiet: true)
            }
            entries[runID] = entry
            return task
        }
    }

    @discardableResult
    func update(
        runID: String,
        workspaceRoot: URL,
        now: Date = Date(),
        mutate: (inout LocalRunRecord) -> Void
    ) -> LocalRunRecord? {
        let owner = Self.canonicalKey(workspaceRoot)
        lock.lock()
        defer { lock.unlock() }
        guard var item = entries[runID], item.ownerRoot == owner else { return nil }
        mutate(&item.record)
        item.record.logs = String(NativeRunRedactor.redact(item.record.logs, workspaceRoot: workspaceRoot).suffix(Self.maxLogChars))
        if let err = item.record.error {
            item.record.error = NativeRunRedactor.redact(err, workspaceRoot: workspaceRoot)
        }
        item.record.updatedAt = now
        if !item.record.stage.isActive && !item.record.launched && !(item.record.mode == .interactivePreview && item.record.ok && item.record.stage == .completed) {
            item.cancelHandler = nil
            item.stopGuest = nil
        }
        entries[runID] = item
        return item.record
    }

    func appendLog(runID: String, workspaceRoot: URL, text: String, now: Date = Date()) {
        guard !text.isEmpty else { return }
        _ = update(runID: runID, workspaceRoot: workspaceRoot, now: now) { rec in
            if !rec.logs.isEmpty && !rec.logs.hasSuffix("\n") {
                rec.logs += "\n"
            }
            rec.logs += text
        }
    }

    func record(runID: String, workspaceRoot: URL) throws -> LocalRunRecord {
        try Self.validateRunID(runID)
        let owner = Self.canonicalKey(workspaceRoot)
        lock.lock()
        let entry = entries[runID]
        lock.unlock()
        guard let entry, entry.ownerRoot == owner else {
            throw Failure("该本机运行任务（\(runID)）不属于当前工作区或不存在，已拒绝跨工作区访问。")
        }
        return entry.record
    }

    /// The simulator can compare a selected IPA against the originating build
    /// without exposing the user's private library through app_runtime.
    func ipaDigests(workspaceRoot: URL) -> [String: String] {
        let owner = Self.canonicalKey(workspaceRoot)
        lock.lock()
        defer { lock.unlock() }
        var result = [String: String]()
        for id in order {
            guard let entry = entries[id], entry.ownerRoot == owner,
                  let path = entry.record.artifactPath, path.lowercased().hasSuffix(".ipa"),
                  let digest = entry.record.artifactSHA256 else { continue }
            result[path] = digest
        }
        return result
    }

    func latestRecord(workspaceRoot: URL) -> LocalRunRecord? {
        let owner = Self.canonicalKey(workspaceRoot)
        lock.lock()
        defer { lock.unlock() }
        for id in order.reversed() {
            if let entry = entries[id], entry.ownerRoot == owner {
                return entry.record
            }
        }
        return nil
    }

    func logs(runID: String, workspaceRoot: URL, offset: Int = 0, limit: Int = 8192) throws -> (slice: String, nextOffset: Int, totalLength: Int) {
        let rec = try record(runID: runID, workspaceRoot: workspaceRoot)
        let utf8 = Array(rec.logs.utf8)
        let total = utf8.count
        var start = min(max(0, offset), total)
        while start > 0 && start < total && utf8[start] & 0xc0 == 0x80 { start -= 1 }
        var end = min(total, start + min(16_384, max(4, limit)))
        while end < total && utf8[end] & 0xc0 == 0x80 { end -= 1 }
        return (String(decoding: utf8[start..<end], as: UTF8.self), end, total)
    }

    /// Synchronous UI callers can request cancellation. For a guest the snapshot
    /// remains live until termination completes. Use stopAndWait before relaunch.
    @discardableResult
    func stop(runID: String, workspaceRoot: URL, now: Date = Date()) throws -> LocalRunRecord {
        try Self.validateRunID(runID)
        let owner = Self.canonicalKey(workspaceRoot)
        let cancel: (() -> Void)?
        lock.lock()
        guard var item = entries[runID], item.ownerRoot == owner else {
            lock.unlock()
            throw Failure("该本机运行任务（\(runID)）不属于当前工作区或不存在，已拒绝跨工作区停止。")
        }
        if item.stopping != nil || item.record.stage == .stopped {
            lock.unlock()
            return item.record
        }
        if let stopGuest = item.stopGuest {
            item.stopGuest = nil
            item.stopping = Task {
                await stopGuest()
                lock.withLock {
                    guard var current = entries[runID], current.ownerRoot == owner else { return }
                    current.stopping = nil
                    Self.markStopped(&current, now: now)
                    entries[runID] = current
                }
            }
            entries[runID] = item
            lock.unlock()
            return item.record
        }
        cancel = item.cancelHandler
        item.cancelHandler = nil
        Self.markStopped(&item, now: now)
        entries[runID] = item
        lock.unlock()
        cancel?()
        return item.record
    }

    @discardableResult
    func stopAndWait(runID: String, workspaceRoot: URL, now: Date = Date()) async throws -> LocalRunRecord {
        let snapshot = try stop(runID: runID, workspaceRoot: workspaceRoot, now: now)
        if snapshot.stage == .stopped { return snapshot }
        let pending = lock.withLock { entries[runID]?.stopping }
        await pending?.value
        return try record(runID: runID, workspaceRoot: workspaceRoot)
    }

    private static func markStopped(_ item: inout Entry, now: Date) {
        item.record.stage = .stopped
        item.record.ok = false
        item.record.launched = false
        item.record.launchedNativeBinary = false
        item.record.sceneActivated = false
        item.record.updatedAt = now
        if !item.record.logs.hasSuffix("\n") && !item.record.logs.isEmpty {
            item.record.logs += "\n"
        }
        item.record.logs += "[已停止] 本机任务已按请求终止。"
    }
}

/// Pure on-device build, Keychain development code signing + independent verification,
/// interactive preview validation, and honest native-run pipeline engine.
/// Zero Mac dependency, zero remote service, zero source upload, zero private key export.
struct LocalAppRuntimeService: Sendable {
    typealias NativeBuildExecutor = @Sendable (Object, Workspace) async throws -> String

    let certificateManager: SigningCertificateManager
    let profileStore: ProvisioningProfileStore
    let projectSigningStore: ProjectSigningStore
    let runRegistry: LocalRunSessionRegistry
    let sdkManager: NativeSDKManager
    let nativeExecutor: NativeBuildExecutor
    let guestLaunchBackend: (any GuestLaunchBackend)?
    let containerStore: IPAContainerStore

    init(
        certificateManager: SigningCertificateManager = .makeDefault(),
        profileStore: ProvisioningProfileStore = .shared,
        projectSigningStore: ProjectSigningStore = .shared,
        runRegistry: LocalRunSessionRegistry = .shared,
        sdkManager: NativeSDKManager = NativeSDKManager(),
        nativeExecutor: NativeBuildExecutor? = nil,
        guestLaunchBackend: (any GuestLaunchBackend)? = LiveProcessProbe.isCompiledIn ? LiveProcessBridgeBackend.shared : nil,
        containerStore: IPAContainerStore = .shared
    ) {
        self.certificateManager = certificateManager
        self.profileStore = profileStore
        self.projectSigningStore = projectSigningStore
        self.runRegistry = runRegistry
        self.sdkManager = sdkManager
        self.guestLaunchBackend = guestLaunchBackend
        self.containerStore = containerStore
        if let nativeExecutor {
            self.nativeExecutor = nativeExecutor
        } else {
            let signingDeps = NativeBuild.SigningDependencies(
                certificateManager: certificateManager,
                profileStore: profileStore,
                projectSigningStore: projectSigningStore
            )
            self.nativeExecutor = { args, workspace in
                try await NativeBuild.run(args, workspace: workspace, signingDeps: signingDeps)
            }
        }
    }

    func signingPreflight(workspace: Workspace, folder: String, now: Date = Date()) -> SigningPreflightReport {
        let projectKey = ProjectLayout.stableSigningKey(for: workspace.root)
        let certStatus = certificateManager.inspect(now: now)
        let profiles = profileStore.list()
        let config = projectSigningStore.resolved(workspaceRoot: workspace.root, status: certStatus, profiles: profiles, now: now)
        let detectedBundle = SigningPreflightValidator.detectProjectBundleID(workspace: workspace, folder: folder)
        return SigningPreflightValidator.validate(
            projectKey: projectKey,
            config: config,
            detectedBundleID: detectedBundle,
            certificateStatus: certStatus,
            profiles: profiles,
            now: now, trustCheck: certificateManager.signingTrustCheck(status: certStatus, now: now)
        )
    }

    func inspectCapabilities(workspace: Workspace, folder: String, offset: Int = 0, limit: Int = 32, now: Date = Date()) -> Object {
        let cap = SimulatorCapabilityReport.inspect(
            sdkManager: sdkManager,
            certificateManager: certificateManager,
            now: now
        )
        let profiles = profileStore.list()
        let preflight = signingPreflight(workspace: workspace, folder: Self.folderFor(folder, in: workspace), now: now)
        let entries = ((try? SimulatorScanner.scan(workspace: workspace, includePages: true)) ?? []).filter {
            folder == "." || $0.entryFile == folder || $0.entryFile.hasPrefix(folder + "/")
        }
        let start = min(entries.count, max(0, offset))
        let page = entries.dropFirst(start).prefix(min(32, max(1, limit)))
        let next = start + page.count
        let projectName = ProjectLayout.projectID(for: workspace.root)
        let latest = runRegistry.latestRecord(workspaceRoot: workspace.root)

        var response: Object = [
            "action": "capabilities",
            "workspace": projectName,
            "runtime_topology": "on_device_only",
            "foreground_panel_actions": AppRuntimeTool.panelActions.sorted(),
            "native_automation": false,
            "file_requests_require_user": true,
            "remote_backend_used": false,
            "uploads_source_code": false,
            "entry_count": entries.count, "offset": start, "next_offset": next, "has_more": next < entries.count,
            "entries": page.map { entry -> Object in
                [
                    "id": entry.id,
                    "display_name": entry.displayName,
                    "folder_path": entry.folderPath,
                    "entry_file": entry.entryFile,
                    "root_type": entry.rootTypeName ?? "",
                    "kind": entry.kind.rawValue,
                    "supports_interactive_preview": entry.supportsInteractivePreview,
                    "source_file_count": entry.sourceFiles.count
                ]
            },
            "modes": [
                "interactive_preview": [
                    "available": cap.interactivePreviewSupported,
                    "is_native_binary_run": false,
                    "scope": cap.interactivePreviewScope
                ] as Object,
                "native_compile": [
                    "available": cap.nativeCompilerLinked,
                    "swift_sdk_ready": cap.isSDKReadyForSwift,
                    "sdk_status": cap.sdkShortStatus,
                    "compiler": cap.nativeCompilerSummary
                ] as Object,
                "unsigned_export": [
                    "available": cap.nativeCompilerLinked,
                    "sdk_status": cap.sdkShortStatus,
                    "produces_signed_ipa": false
                ] as Object,
                "signed_export": [
                    "on_device_keychain_signing_supported": preflight.onDeviceMachOSigningSupported,
                    "project_auto_sign_enabled": preflight.autoSignEnabled,
                    "preflight_passed": preflight.allRequirementsMet,
                    "key_export_required": false,
                    "arbitrary_data_signing_allowed": false,
                    "independent_post_sign_verification": true,
                    "engine": "Keychain SecIdentity/SecKeyCreateSignature + Mach-O LC_CODE_SIGNATURE (v0x20400) + CodeResources v2 + XML/DER Entitlements + RFC 5652 CMS SignedData",
                    "summary": preflight.summary
                ] as Object,
                "native_run": { () -> Object in
                    let lpProbe = guestLaunchBackend?.probeRuntime(now: now)
                    if let lpProbe, lpProbe.compiledWithLiveProcess {
                        let lpCheck = GuestRuntimePreflight.evaluate(
                            probe: lpProbe,
                            certificateStatus: cap.signingStatus,
                            now: now
                        )
                        return [
                            "supported_on_device": lpCheck.allPassed,
                            "live_process_enabled": true,
                            "live_process_preflight_passed": lpCheck.allPassed,
                            "live_process_summary": lpCheck.summary,
                            "picker_ipa_access_allowed": false,
                            "launched_native_binary": false,
                            "stage": lpCheck.allPassed ? "live_process_ready" : LocalRunStage.blockedByPlatform.rawValue,
                            "boundary": "app_runtime 的 native_run 仅处理当前工作区源码。导入的 IPA 需使用当前项目副本 ID 请求运行。容器启动不会安装到桌面。",
                            "nyxian_comparison": cap.nyxianPathComparison,
                            "blockers": lpCheck.allPassed ? ([] as [Object]) : NativeRunBlocker.iosOnDeviceBlockers.map { $0.toObject() }
                        ]
                    }
                    return [
                        "supported_on_device": false,
                        "live_process_enabled": false,
                        "picker_ipa_access_allowed": false,
                        "launched_native_binary": false,
                        "stage": LocalRunStage.blockedByPlatform.rawValue,
                        "boundary": "当前未启用 LiveProcess。stage=live_process 会报错，stage=auto 仅尝试链接或按项目自动签名设置打包验签，不会启动或安装。",
                        "nyxian_comparison": cap.nyxianPathComparison,
                        "blockers": NativeRunBlocker.iosOnDeviceBlockers.map { $0.toObject() }
                    ]
                }()
            ] as Object,
            "certificate_status": cap.signingStatus.badgeTitle,
            "profile_count": profiles.count,
            "on_device_signing_boundary_note": SigningPreflightReport.onDeviceSigningBoundaryNote,
            "secrets_exposed": false
        ]
        if let latest {
            response["latest_run_id"] = latest.id
            response["latest_run_stage"] = latest.stage.rawValue
        }
        return response
    }

    func validatePreview(workspace: Workspace, path: String, entryID: String? = nil) throws -> Object {
        let entries = try SimulatorScanner.scan(workspace: workspace, includePages: entryID != nil)
        let matched = entries.first { entry in
            if let entryID { return entry.id == entryID }
            return entry.folderPath == path || entry.entryFile == path
        }
        guard let entry = matched else {
            return [
                "action": "preview_validate",
                "mode": AppExecutionMode.interactivePreview.rawValue,
                "ok": false,
                "launched": false,
                "launched_native_binary": false,
                "is_native_app_running": false,
                "remote_backend_used": false,
                "error": "当前工作区未发现可预览的 SwiftUI 或 UIKit 入口。"
            ]
        }
        guard entry.supportsInteractivePreview else {
            return [
                "action": "preview_validate",
                "mode": AppExecutionMode.interactivePreview.rawValue,
                "entry": entry.displayName,
                "kind": entry.kind.rawValue,
                "ok": false,
                "launched": false,
                "launched_native_binary": false,
                "is_native_app_running": false,
                "remote_backend_used": false,
                "error": "该入口为非 UI 原生源码，不能进行界面交互预览。"
            ]
        }
        let session = try SimulatorSession(workspace: workspace, entry: entry)
        let diagnostics = session.diagnostics.map { d -> Object in
            ["severity": d.severity.rawValue, "file": d.file, "line": d.line, "message": d.message]
        }
        return [
            "action": "preview_validate",
            "mode": AppExecutionMode.interactivePreview.rawValue,
            "entry": entry.displayName,
            "entry_file": entry.entryFile,
            "framework": session.frameworkTitle,
            "ok": !session.hasErrors,
            "launched": false,
            "launched_native_binary": false,
            "is_native_app_running": false,
            "remote_backend_used": false,
            "note": "仅验证受支持子集的本机交互预览解析与渲染树，不等同于原生 Mach-O 二进制已在 iOS 上启动。",
            "diagnostics": diagnostics,
            "console_logs": session.consoleLogs
        ]
    }

    /// Independently verifies an already exported signed `.ipa` inside the current project
    /// (supports `<container>/IPA/NativeBuild-*`, `<container>/Builds/NativeBuild-*`, and legacy `NativeBuild-*`).
    func verifySignedIPA(workspace: Workspace, ipaRelativePath: String, now: Date = Date()) throws -> CodeSignatureVerificationReport {
        let resolved = try ProjectArtifacts.resolveArtifact(ipaRelativePath, for: workspace)
        let url = resolved.url
        guard url.pathExtension.lowercased() == "ipa" else {
            throw Failure("verify_signed_ipa 仅支持验签工作区内的 .ipa 文件。")
        }
        let ctx = AppleCodeSignatureVerifier.VerifierContext.from(certificateManager)
        return AppleCodeSignatureVerifier.verifySignedIPA(at: url, context: ctx, now: now)
    }

    /// Executes real on-device `native_build` (`typecheck` | `compile` | `link`) tracked in `LocalRunSessionRegistry`.
    func runNativeCompile(
        workspace: Workspace,
        path: String,
        stage: String = "link",
        sdk: String? = nil,
        now: Date = Date()
    ) async throws -> LocalRunRecord {
        guard AppRuntimeTool.compileStages.contains(stage) else {
            throw Failure("无效的编译阶段：\(stage)。可选值：\(AppRuntimeTool.compileStages.joined(separator: "、"))。")
        }
        let resolvedSDK = Self.resolveSDK(requested: sdk, workspace: workspace, path: path)
        let preflight = signingPreflight(workspace: workspace, folder: Self.folderFor(path, in: workspace), now: now)
        let created = runRegistry.create(
            action: "native_compile",
            mode: .nativeCompile,
            stage: .compiling,
            workspaceRoot: workspace.root,
            projectName: ProjectLayout.projectID(for: workspace.root),
            targetPath: path,
            bundleID: preflight.effectiveBundleID,
            initialLog: "[本机编译] 阶段=\(stage) · 路径=\(path) · SDK=\(resolvedSDK)",
            now: now
        )
        let exec = nativeExecutor
        let args: Object = ["action": stage, "path": path, "sdk": resolvedSDK]
        let workerTask = Task<String, Error> { try await exec(args, workspace) }
        runRegistry.registerCancelHandler(runID: created.id, workspaceRoot: workspace.root) {
            workerTask.cancel()
        }
        do {
            let raw = try await workerTask.value
            let parsed = Self.parseNativeBuildOutput(raw)
            let updated = runRegistry.update(runID: created.id, workspaceRoot: workspace.root) { rec in
                if rec.stage == .stopped { return }
                rec.compiled = parsed.succeeded
                rec.ok = parsed.succeeded
                rec.preflightPassed = preflight.allRequirementsMet
                rec.signed = false
                rec.signingVerified = false
                rec.installed = false
                rec.launched = false
                rec.launchedNativeBinary = false
                rec.artifactPath = parsed.artifactPath
                rec.artifactSHA256 = parsed.artifactSHA256
                rec.stage = parsed.succeeded ? .completed : .failed
                rec.logs += "\n" + raw
                if !parsed.succeeded {
                    rec.error = "本机原生 \(stage) 未通过，请查看已脱敏诊断日志。"
                }
            }
            return updated ?? created
        } catch is CancellationError {
            return markStopped(runID: created.id, workspaceRoot: workspace.root, note: "[已停止] 本机编译任务已取消。", fallback: created)
        } catch {
            return markFailed(runID: created.id, workspaceRoot: workspace.root, error: error, fallback: created)
        }
    }

    /// Executes real on-device manual unsigned IPA export (`native_build package signing=unsigned`).
    func exportUnsignedIPA(
        workspace: Workspace,
        path: String,
        sdk: String? = nil,
        now: Date = Date()
    ) async throws -> LocalRunRecord {
        let resolvedSDK = Self.resolveSDK(requested: sdk, workspace: workspace, path: path)
        let preflight = signingPreflight(workspace: workspace, folder: Self.folderFor(path, in: workspace), now: now)
        let created = runRegistry.create(
            action: "export_unsigned_ipa",
            mode: .unsignedExport,
            stage: .packaging,
            workspaceRoot: workspace.root,
            projectName: ProjectLayout.projectID(for: workspace.root),
            targetPath: path,
            bundleID: preflight.effectiveBundleID,
            initialLog: "[手动未签名 IPA 导出] 路径=\(path) · SDK=\(resolvedSDK)",
            now: now
        )
        let exec = nativeExecutor
        let args: Object = ["action": "package", "path": path, "sdk": resolvedSDK, "signing": "unsigned"]
        let workerTask = Task<String, Error> { try await exec(args, workspace) }
        runRegistry.registerCancelHandler(runID: created.id, workspaceRoot: workspace.root) {
            workerTask.cancel()
        }
        do {
            let raw = try await workerTask.value
            let parsed = Self.parseNativeBuildOutput(raw)
            let updated = runRegistry.update(runID: created.id, workspaceRoot: workspace.root) { rec in
                if rec.stage == .stopped { return }
                rec.compiled = parsed.succeeded
                rec.ok = parsed.succeeded
                rec.preflightPassed = preflight.allRequirementsMet
                rec.signed = false
                rec.signingVerified = false
                rec.installed = false
                rec.launched = false
                rec.launchedNativeBinary = false
                rec.artifactPath = parsed.artifactPath
                rec.artifactSHA256 = parsed.artifactSHA256
                rec.stage = parsed.succeeded ? .completed : .failed
                rec.logs += "\n" + raw
                if !parsed.succeeded {
                    rec.error = "本机未签名 IPA 导出未通过，请查看已脱敏诊断日志。"
                }
            }
            return updated ?? created
        } catch is CancellationError {
            return markStopped(runID: created.id, workspaceRoot: workspace.root, note: "[已停止] 未签名 IPA 导出已取消。", fallback: created)
        } catch {
            return markFailed(runID: created.id, workspaceRoot: workspace.root, error: error, fallback: created)
        }
    }

    /// Executes real on-device Keychain development signing & independent post-sign verification
    /// for a Sauger-built project IPA (`native_build package signing=signed`).
    /// Fail-closed: never falls back to unsigned or ad-hoc signing; never exports private keys;
    /// never claims the signed app is installed or launched on iOS.
    func exportSignedIPA(
        workspace: Workspace,
        path: String,
        sdk: String? = nil,
        now: Date = Date()
    ) async throws -> LocalRunRecord {
        let folder = Self.folderFor(path, in: workspace)
        let preflight = signingPreflight(workspace: workspace, folder: folder, now: now)
        let resolvedSDK = Self.resolveSDK(requested: sdk, workspace: workspace, path: path)

        let created = runRegistry.create(
            action: "export_signed_ipa",
            mode: .signedExport,
            stage: .signing,
            workspaceRoot: workspace.root,
            projectName: ProjectLayout.projectID(for: workspace.root),
            targetPath: path,
            bundleID: preflight.effectiveBundleID,
            initialLog: "[本机开发签名与独立验签导出] 路径=\(path) · SDK=\(resolvedSDK) · BundleID=\(preflight.effectiveBundleID)",
            now: now
        )

        guard preflight.autoSignEnabled else {
            return runRegistry.update(runID: created.id, workspaceRoot: workspace.root) { rec in
                rec.stage = .failed
                rec.ok = false
                rec.preflightPassed = false
                rec.error = "当前项目尚未显式启用自动签名，请先在模拟器中为本项目启用自动签名，或改用 export_unsigned_ipa 导出未签名 IPA。"
                rec.logs += "\n[阻断] " + (rec.error ?? "")
            } ?? created
        }
        guard preflight.allRequirementsMet else {
            return runRegistry.update(runID: created.id, workspaceRoot: workspace.root) { rec in
                rec.stage = .failed
                rec.ok = false
                rec.preflightPassed = false
                rec.error = "本机开发签名预检未通过（未导出不完整或伪签名产物）：\(preflight.summary)"
                rec.logs += "\n[阻断] " + (rec.error ?? "")
            } ?? created
        }

        let exec = nativeExecutor
        let args: Object = ["action": "package", "path": path, "sdk": resolvedSDK, "signing": "signed"]
        let workerTask = Task<String, Error> { try await exec(args, workspace) }
        runRegistry.registerCancelHandler(runID: created.id, workspaceRoot: workspace.root) {
            workerTask.cancel()
        }
        do {
            let raw = try await workerTask.value
            let parsed = Self.parseNativeBuildOutput(raw)
            let trulySignedAndVerified = parsed.succeeded && parsed.signed && parsed.signingVerified && (parsed.cdHashSHA256?.count == 64)
            let updated = runRegistry.update(runID: created.id, workspaceRoot: workspace.root) { rec in
                if rec.stage == .stopped { return }
                rec.compiled = parsed.succeeded
                rec.preflightPassed = true
                rec.signed = trulySignedAndVerified
                rec.signingVerified = trulySignedAndVerified
                rec.cdHashSHA256 = parsed.cdHashSHA256
                rec.frameworksSignedCount = parsed.frameworksSignedCount
                rec.artifactPath = trulySignedAndVerified ? parsed.artifactPath : nil
                rec.artifactSHA256 = trulySignedAndVerified ? parsed.artifactSHA256 : nil
                rec.installed = false
                rec.launched = false
                rec.launchedNativeBinary = false
                rec.ok = trulySignedAndVerified
                rec.stage = trulySignedAndVerified ? .completed : .failed
                rec.logs += "\n" + raw
                if !trulySignedAndVerified {
                    rec.error = "本机开发签名或独立验签未通过，已拒绝将该产物标记为已签名。"
                }
            }
            return updated ?? created
        } catch is CancellationError {
            return markStopped(runID: created.id, workspaceRoot: workspace.root, note: "[已停止] 本机开发签名导出已取消。", fallback: created)
        } catch {
            return markFailed(runID: created.id, workspaceRoot: workspace.root, error: error, fallback: created)
        }
    }

    /// Only auto and live_process can launch a container. Build-only paths never install or launch.
    func runLocalNativePipeline(
        workspace: Workspace,
        path: String,
        compileStage: String = "auto",
        sdk: String? = nil,
        onLaunchCreated: (@MainActor @Sendable (LocalRunRecord) -> Void)? = nil,
        now: Date = Date()
    ) async throws -> LocalRunRecord {
        // Strict security boundary: app_runtime is ONLY allowed to compile & run
        // workspace-owned source code — never external or picker-imported IPA files.
        if path.lowercased().hasSuffix(".ipa") {
            throw Failure("app_runtime 仅允许运行当前工作区源码自产构建，禁止触碰用户从文件选择器导入或外部来源的 IPA。")
        }
        guard AppRuntimeTool.runStages.contains(compileStage) else {
            throw Failure("无效的 native_run 阶段：\(compileStage)。可选值：\(AppRuntimeTool.runStages.joined(separator: "、"))。")
        }
        let folder = Self.folderFor(path, in: workspace)
        let preflight = signingPreflight(workspace: workspace, folder: folder, now: now)
        let resolvedSDK = Self.resolveSDK(requested: sdk, workspace: workspace, path: path)

        if let backend = guestLaunchBackend,
           (compileStage == "live_process" || compileStage == "auto"),
           backend.probeRuntime(now: now).compiledWithLiveProcess {
            return try await runLiveProcessWorkspacePipeline(
                workspace: workspace,
                path: path,
                resolvedSDK: resolvedSDK,
                bundleID: preflight.effectiveBundleID,
                backend: backend,
                onLaunchCreated: onLaunchCreated,
                now: now
            )
        }
        if compileStage == "live_process" {
            throw Failure("当前构建未启用 SAUGER_LIVE_PROCESS，无法通过 LiveProcess.appex 拉起原生容器。")
        }

        let effectiveAction: String
        let effectiveSigning: String?
        switch compileStage {
        case "auto":
            if preflight.autoSignEnabled && preflight.allRequirementsMet {
                effectiveAction = "package"
                effectiveSigning = "signed"
            } else {
                effectiveAction = "link"
                effectiveSigning = nil
            }
        case "sign_package":
            guard preflight.autoSignEnabled && preflight.allRequirementsMet else {
                throw Failure("sign_package 需先为当前项目启用自动签名并通过全部预检：\(preflight.summary)")
            }
            effectiveAction = "package"
            effectiveSigning = "signed"
        case "link":
            effectiveAction = "link"
            effectiveSigning = nil
        case "typecheck":
            effectiveAction = "typecheck"
            effectiveSigning = nil
        default:
            effectiveAction = "preflight_only"
            effectiveSigning = nil
        }

        let projectDisplayName = ProjectLayout.projectID(for: workspace.root)
        var stepLogs = [
            "[纯本机原生流水线] 项目=\(projectDisplayName) · 路径=\(path) · 零 Mac / 零远程依赖",
            "[阶段 1/3 · 本机签名身份与描述文件预检] auto_sign=\(preflight.autoSignEnabled) · preflight_passed=\(preflight.allRequirementsMet) · BundleID=\(preflight.effectiveBundleID)"
        ]
        for check in preflight.checks {
            let mark = check.passed ? "✓" : (check.severity == .error ? "×" : "!")
            stepLogs.append("  [\(mark)] \(check.title)：\(check.detail)")
        }

        let initialStage: LocalRunStage = {
            if effectiveAction == "preflight_only" { return .preflighting }
            if effectiveSigning == "signed" { return .signing }
            return .compiling
        }()

        let created = runRegistry.create(
            action: "native_run",
            mode: .nativeRun,
            stage: initialStage,
            workspaceRoot: workspace.root,
            projectName: projectDisplayName,
            targetPath: path,
            bundleID: preflight.effectiveBundleID,
            initialLog: stepLogs.joined(separator: "\n"),
            now: now
        )

        var compiledOK = false
        var signedVerified = false
        var cdHash: String?
        var fwSignedCount = 0
        var artifactPath: String?
        var artifactSHA: String?
        var buildFailureMessage: String?

        if effectiveAction != "preflight_only" {
            let stepDesc = effectiveSigning == "signed"
                ? "调用 native_build action=package signing=signed sdk=\(resolvedSDK)（含独立密码学验签）"
                : "调用 native_build action=\(effectiveAction) sdk=\(resolvedSDK)"
            runRegistry.appendLog(runID: created.id, workspaceRoot: workspace.root, text: "[阶段 2/3 · 本机编译与开发签名] \(stepDesc)")
            let exec = nativeExecutor
            var args: Object = ["action": effectiveAction, "path": path, "sdk": resolvedSDK]
            if let effectiveSigning { args["signing"] = effectiveSigning }
            let workerTask = Task<String, Error> { try await exec(args, workspace) }
            runRegistry.registerCancelHandler(runID: created.id, workspaceRoot: workspace.root) {
                workerTask.cancel()
            }
            do {
                let raw = try await workerTask.value
                let parsed = Self.parseNativeBuildOutput(raw)
                compiledOK = parsed.succeeded
                signedVerified = parsed.succeeded && parsed.signed && parsed.signingVerified && (parsed.cdHashSHA256?.count == 64)
                cdHash = parsed.cdHashSHA256
                fwSignedCount = parsed.frameworksSignedCount
                artifactPath = parsed.artifactPath
                artifactSHA = parsed.artifactSHA256
                runRegistry.appendLog(runID: created.id, workspaceRoot: workspace.root, text: raw)
                if !parsed.succeeded {
                    buildFailureMessage = "本机原生 \(effectiveAction) 未通过。"
                } else if effectiveSigning == "signed" && !signedVerified {
                    buildFailureMessage = "本机开发签名或独立验签未通过。"
                }
            } catch is CancellationError {
                return markStopped(runID: created.id, workspaceRoot: workspace.root, note: "[已停止] 本机原生流水线已取消。", fallback: created)
            } catch {
                buildFailureMessage = error.localizedDescription
                runRegistry.appendLog(runID: created.id, workspaceRoot: workspace.root, text: "[阶段 2/3 失败] " + error.localizedDescription)
            }
        } else {
            runRegistry.appendLog(runID: created.id, workspaceRoot: workspace.root, text: "[阶段 2/3 · 本机编译与开发签名] 按请求跳过（preflight_only）。")
        }

        let blockers = NativeRunBlocker.iosOnDeviceBlockers
        let blockerSummary = blockers.enumerated().map { idx, b in
            "  \(idx + 1). [\(b.id)] \(b.title)：\(b.detail)"
        }.joined(separator: "\n")

        let final = runRegistry.update(runID: created.id, workspaceRoot: workspace.root) { rec in
            if rec.stage == .stopped { return }
            rec.preflightPassed = preflight.allRequirementsMet
            rec.compiled = compiledOK
            rec.signed = signedVerified
            rec.signingVerified = signedVerified
            rec.cdHashSHA256 = cdHash
            rec.frameworksSignedCount = fwSignedCount
            rec.artifactPath = artifactPath
            rec.artifactSHA256 = artifactSHA
            rec.installed = false
            rec.launched = false
            rec.launchedNativeBinary = false
            rec.ok = false
            rec.blockers = blockers
            rec.logs += "\n[阶段 3/3 · 纯本机安装与原生启动平台阻塞]\n" + blockerSummary
            if let buildFailureMessage {
                rec.stage = .failed
                rec.error = "\(buildFailureMessage) 同时 iOS/iPadOS 平台未提供纯本机离线安装或直接启动新签名 App 的公开 API。"
            } else {
                rec.stage = .blockedByPlatform
                let donePrefix = signedVerified
                    ? "本机编译、开发签名与独立验签均已完成（已产出已签名 IPA）"
                    : "本机预检\(compiledOK ? "与原生编译" : "")已完成"
                rec.error = "\(donePrefix)，但受 iOS/iPadOS 缺少纯本机离线安装与启动公开 API、AMFI 沙盒与静态 ExtensionKit 限制，无法直接启动该原生 App（绝不伪造已运行）。"
            }
        }
        return final ?? created
    }

    private func runLiveProcessWorkspacePipeline(
        workspace: Workspace,
        path: String,
        resolvedSDK: String,
        bundleID: String,
        backend: any GuestLaunchBackend,
        onLaunchCreated: (@MainActor @Sendable (LocalRunRecord) -> Void)?,
        now: Date
    ) async throws -> LocalRunRecord {
        let created = runRegistry.create(
            action: "native_run",
            mode: .nativeRun,
            stage: .preparing,
            workspaceRoot: workspace.root,
            projectName: ProjectLayout.projectID(for: workspace.root),
            targetPath: path,
            bundleID: bundleID,
            initialLog: "[LiveProcess 一键编译并原生运行] 仅限当前工作区自产源码 · 路径=\(path) · SDK=\(resolvedSDK)",
            now: now
        )

        let runner = GuestNativeRunner(
            backend: backend,
            containerStore: containerStore,
            certificateManager: certificateManager,
            nativeExecutor: nativeExecutor
        )
        let registry = runRegistry
        let wsRoot = workspace.root
        let runID = created.id
        await runner.setEventSink { event in
            switch event {
            case .logAppended(let line):
                registry.appendLog(runID: runID, workspaceRoot: wsRoot, text: line)
            case .stageChanged(let st):
                _ = registry.update(runID: runID, workspaceRoot: wsRoot) { rec in
                    if rec.stage == .stopped { return }
                    switch st {
                    case .compiling: rec.stage = .compiling
                    case .packaging: rec.stage = .packaging
                    case .preparingRuntime: rec.stage = .signing
                    case .spawningExtension, .activatingScene: rec.stage = .preparing
                    default: break
                    }
                }
            case .sessionStarted(let session):
                _ = registry.update(runID: runID, workspaceRoot: wsRoot) { $0.guestSessionID = session.sessionID }
            case .sessionExited(let sid, let code, let reason):
                _ = registry.update(runID: runID, workspaceRoot: wsRoot) { rec in
                    guard rec.stage != .stopped, rec.guestSessionID == sid else { return }
                    rec.launched = false
                    rec.launchedNativeBinary = false
                    rec.sceneActivated = false
                    rec.ok = false
                    rec.stage = code == 0 ? .stopped : .failed
                    rec.error = "进程退出（\(code)）\(reason)"
                }
            }
        }

        guard let workerTask = registry.startGuestLaunch(runID: runID, workspaceRoot: wsRoot, runner: runner, task: Task<GuestLaunchOutcome, Error> {
            // The pane must know this run ID before the runner posts its one attachment request.
            try Task.checkCancellation()
            await onLaunchCreated?(created)
            try Task.checkCancellation()
            guard try registry.record(runID: runID, workspaceRoot: wsRoot).stage != .stopped else {
                throw CancellationError()
            }
            return try await runner.compilePackageAndLaunch(
                workspace: workspace,
                targetPath: path,
                sdk: resolvedSDK,
                now: now
            )
        }) else {
            return try registry.record(runID: runID, workspaceRoot: wsRoot)
        }

        do {
            let outcome = try await withTaskCancellationHandler {
                try await workerTask.value
            } onCancel: {
                workerTask.cancel()
            }
            try Task.checkCancellation()
            if workerTask.isCancelled { throw CancellationError() }
            let session = outcome.session
            let genuinelyLaunched = session.pid > 0 && session.sceneActivated
            let updated = runRegistry.update(runID: runID, workspaceRoot: wsRoot) { rec in
                if rec.stage == .stopped || rec.stage == .failed { return }
                rec.preflightPassed = true
                rec.compiled = true
                rec.signed = outcome.prepared.runtimeState.resignedCDHashSHA256?.count == 64
                rec.signingVerified = rec.signed
                rec.cdHashSHA256 = outcome.prepared.runtimeState.resignedCDHashSHA256
                rec.frameworksSignedCount = outcome.prepared.runtimeState.nestedBinariesSigned
                rec.artifactPath = outcome.artifactPath
                rec.artifactSHA256 = outcome.artifactSHA256
                rec.installed = false
                rec.launched = genuinelyLaunched
                rec.launchedNativeBinary = genuinelyLaunched
                rec.sceneActivated = genuinelyLaunched
                rec.guestPID = session.pid
                rec.guestSessionID = session.sessionID
                rec.ok = genuinelyLaunched
                rec.stage = genuinelyLaunched ? .completed : .failed
                if !genuinelyLaunched {
                    rec.error = "LiveProcess 扩展未完成原生场景激活，未标记为已启动。"
                }
            }
            // The original cancellation closure retains the runner (and log tailer)
            // until stop or backend exit, even after the launch task has returned.
            return updated ?? created
        } catch is CancellationError {
            return try await registry.stopAndWait(runID: runID, workspaceRoot: wsRoot)
        } catch {
            await runner.stopActiveSession(quiet: true)
            return markFailed(runID: runID, workspaceRoot: wsRoot, error: error, fallback: created)
        }
    }

    private func markStopped(runID: String, workspaceRoot: URL, note: String, fallback: LocalRunRecord) -> LocalRunRecord {
        runRegistry.update(runID: runID, workspaceRoot: workspaceRoot) { rec in
            rec.stage = .stopped
            rec.ok = false
            rec.launched = false
            rec.launchedNativeBinary = false
            rec.sceneActivated = false
            rec.logs += "\n" + note
        } ?? fallback
    }

    private func markFailed(runID: String, workspaceRoot: URL, error: Error, fallback: LocalRunRecord) -> LocalRunRecord {
        runRegistry.update(runID: runID, workspaceRoot: workspaceRoot) { rec in
            if rec.stage == .stopped { return }
            rec.stage = .failed
            rec.ok = false
            rec.signed = false
            rec.signingVerified = false
            rec.launched = false
            rec.launchedNativeBinary = false
            rec.sceneActivated = false
            rec.error = error.localizedDescription
            rec.logs += "\n[失败] " + error.localizedDescription
        } ?? fallback
    }

    private static func folderFor(_ path: String, in workspace: Workspace) -> String {
        guard let url = try? workspace.url(path) else { return "." }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            return path.isEmpty ? "." : path
        }
        let parent = path.split(separator: "/").dropLast().joined(separator: "/")
        return parent.isEmpty ? "." : parent
    }

    private static func resolveSDK(requested: String?, workspace: Workspace, path: String) -> String {
        if let requested, ["iphoneos", "none"].contains(requested) {
            return requested
        }
        if let entries = try? SimulatorScanner.scan(workspace: workspace),
           let matched = entries.first(where: { $0.folderPath == path || $0.entryFile == path }) {
            return matched.kind == .nativeNonUI ? "none" : "iphoneos"
        }
        if path.lowercased().hasSuffix(".c") { return "none" }
        return "iphoneos"
    }

    private struct ParsedNativeBuildOutput {
        let succeeded: Bool
        let artifactPath: String?
        let artifactSHA256: String?
        let signed: Bool
        let signingVerified: Bool
        let cdHashSHA256: String?
        let frameworksSignedCount: Int
    }

    private static func parseNativeBuildOutput(_ raw: String) -> ParsedNativeBuildOutput {
        let succeeded = raw.hasPrefix("exit_code=0")
        var artifactPath: String?
        var artifactSHA: String?
        var signed = false
        var signingVerified = false
        var cdHash: String?
        var fwCount = 0

        for line in raw.split(separator: "\n") {
            if line.hasPrefix("artifact=") && artifactPath == nil {
                for token in line.split(separator: " ") {
                    if token.hasPrefix("artifact=") {
                        artifactPath = String(token.dropFirst("artifact=".count))
                    } else if token.hasPrefix("SHA256=") {
                        artifactSHA = String(token.dropFirst("SHA256=".count))
                    }
                }
            }
            if line.hasPrefix("signed=") {
                for token in line.split(separator: " ") {
                    if token == "signed=true" { signed = true }
                    else if token == "signing_verified=true" { signingVerified = true }
                    else if token.hasPrefix("cdhash=") {
                        let val = String(token.dropFirst("cdhash=".count))
                        if val.count == 64 { cdHash = val }
                    } else if token.hasPrefix("frameworks_signed="),
                              let n = Int(token.dropFirst("frameworks_signed=".count)) {
                        fwCount = n
                    }
                }
            }
        }
        return ParsedNativeBuildOutput(
            succeeded: succeeded,
            artifactPath: artifactPath,
            artifactSHA256: artifactSHA,
            signed: signed,
            signingVerified: signingVerified,
            cdHashSHA256: cdHash,
            frameworksSignedCount: fwCount
        )
    }
}

/// Pure on-device Agent tool (`app_runtime`) exposing capabilities, signing preflight,
/// interactive preview validation, local arm64 compilation/linking, manual unsigned IPA export,
/// Keychain-backed development signed IPA export + independent cryptographic verification,
/// honest native-run pipeline (reporting verified iOS install/launch blockers), live run status,
/// redacted logs, and stop/cancel controls.
///
/// Strictly isolated by workspace and live host permissions; zero Mac or remote
/// dependency; never exports private keys, never allows arbitrary data signing, never fakes launch.
/// Only the foreground workspace can consume panel commands. No UI means no
/// deferred command, file access, synthetic success or cross-workspace fallback.
@MainActor enum RuntimePanel {
    static var handler: ((Workspace, [String: String], SimulatorCallScope) async throws -> String)?
    static func perform(_ workspace: Workspace, _ command: [String: String], scope: SimulatorCallScope) async throws -> String {
        guard workspace.mode == .project, let handler else { throw Failure("当前项目没有可用的前台模拟器宿主。") }
        return try await handler(workspace, command, scope)
    }
}

enum AppRuntimeTool {
    static let name = "app_runtime"
    static let readOnlyActions: Set<String> = [
        "capabilities", "signing_check", "preview_validate", "verify_signed_ipa", "run_status", "run_logs"
    ]
    static let panelActions: Set<String> = [
        "panel_open", "panel_close", "panel_status", "device_list", "device_set", "entry_select",
        "preview_run", "preview_stop", "preview_rerun", "preview_inspect", "preview_screenshot",
        "preview_tap", "preview_input", "preview_swipe", "preview_wait", "signing_config",
        "ipa_list", "ipa_manage", "ipa_run_request", "import_request", "save_request", "share_request", "install_request",
        "preview_list", "preview_upsert", "preview_remove", "ipa_test_list", "ipa_test_upsert", "ipa_test_remove",
        "ipa_install_list", "ipa_install_upsert", "ipa_install_remove", "install_mode"
    ]
    static let mutatingActions: Set<String> = panelActions.union([
        "native_compile", "export_unsigned_ipa", "export_signed_ipa", "native_run", "run_stop"
    ])

    static let compileStages = ["typecheck", "compile", "link"]
    static let runStages = ["auto", "live_process", "sign_package", "link", "typecheck", "preflight_only"]

    static let workflow = """
    Use Sauger's built-in simulator. First call app_runtime(action=capabilities, path=relative project folder). For page discovery scope path to a folder or Swift file and pass next_offset as offset while has_more (up to 32 entries per call). Check entries and modes.native_run.live_process_enabled, live_process_preflight_passed and live_process_summary when present.
    For current workspace source only, request action=native_run with stage=auto (default) or stage=live_process. Both attempt a LiveProcess container when enabled, subject to runtime checks. When disabled, live_process errors and auto only links or packages and verifies a signed IPA if project auto-sign is ready. Expect blocked_by_platform or failed, never a launch. Other stages only check or build.
    Inspect stage, ok, error and blockers. Report a container launch only with launched=true, launched_native_binary=true, scene_activated=true and guest_pid > 0. installed stays false. Use run_status(run_id), run_logs(run_id, offset) and next_offset. Stop only an authorized run via run_stop(run_id).
    For export use export_unsigned_ipa or, when explicitly requested, signing_check then export_signed_ipa. Check signed, signing_verified, artifact_path and artifact_sha256. Pass the exported artifact_path as path to verify_signed_ipa and check verified.
    preview_validate checks compatibility only. Use panel_open, panel_status, device_list, device_set(device=iphone|ipad|custom id, orientation=portrait|landscape, zoom=25..100 percent of fit), entry_select(entry_id from capabilities), preview_run, preview_rerun, preview_stop, panel_close. The pane shows a single device. Rotation and resizing keep state. For native rerun stop the old run then repeat native_run.
    For a running supported preview only, use its run_id with preview_inspect, preview_tap(target=action ID), preview_input(target=binding ID, text=non-secret), preview_swipe(direction=up|down), preview_wait(text=expected visible model text, timeout_ms<=5000), preview_screenshot (workspace PNG). No native touch injection, inspection or screenshot. Do not send secrets. Use run_logs with offset and limit in bytes.
    Maintain three independent named lists for the current project. Inspect preview_list, ipa_test_list and ipa_install_list. For each page to show use preview_upsert(name, entry_id from capabilities with the intended root_type). Use preview_run(entry_id) to show it now. After each requested test build use ipa_test_upsert(name, run_id, bundle_id, sha256=artifact_sha256) from that exact successful export. For an existing imported copy use ipa_test_upsert(name, ipa_id, bundle_id, sha256) from this turn's ipa_list, checking version and build. Reuse the name to update. Remove obsolete entries via preview_remove(name) or ipa_test_remove(name). Never guess a target, select Sauger, use a historical copy by name, or ask users to search the library. Default zoom is 85% of fit.
    For requested installation targets use ipa_install_upsert(name, run_id, bundle_id, sha256=artifact_sha256) from that exact completed export_signed_ipa with signed=true and signing_verified=true. Reuse the name to update or call ipa_install_remove(name). Check version, build, sha256 and valid in ipa_install_list. If stale after file changes, eviction or restart, obtain a fresh verified export and update the target. Never substitute build history, a test copy, a path or ipa_id. Registration does not request installation. Only registered targets appear under Install IPA.
    signing_config requests project settings and local certificate setup. import_request requests the system picker. ipa_manage opens the workspace library. Use ipa_run_request only with an exact ipa_id from this turn's ipa_list. Never pass external IPA paths to native_run. save_request, share_request and install_request take a successful export run_id. Only verified signed exports can request installation. The default remote HTTPS manifest receives only name, bundle ID, build and a temporary loopback URL on user install. IPA and credentials stay local. Only on explicit request use action=install_mode with install_mode=local or remote for this project. Leave file selection, secrets, system prompts and trust settings to the user. A request never proves import, launch, saving, sharing or installation.
    """

    static func guidance(for specs: [Object]) -> String {
        let names = Set(specs.compactMap { $0["name"] as? String })
        return [names.contains("native_build") ? NativeBuild.buildGuidance : nil,
                names.contains(name) ? workflow : nil].compactMap { $0 }.joined(separator: "\n")
    }

    static let help = """
    \(workflow)
    action = capabilities | signing_check | preview_validate | native_compile | export_unsigned_ipa | export_signed_ipa | verify_signed_ipa | native_run | run_status | run_logs | run_stop.
    Optional stage for native_compile = \(compileStages.joined(separator: " | ")) (default link), for native_run = \(runStages.joined(separator: " | ")) (default auto).
    Optional sdk = iphoneos | none. On-device only, no source upload. Execute within the current host grant without asking again. Signing still requires configured project authorization.
    Never accesses, exports, or returns private keys or P12 passwords, never grants arbitrary data signing, never bypasses iOS protections, and never claims an app launched unless genuinely verified.
    """

    static var spec: Object {
        Tools.function(
            name,
            help,
            [
                "action": "string",
                "path": "string",
                "stage": "string",
                "sdk": "string",
                "run_id": "string",
                "offset": "integer", "limit": "integer", "device": "string", "orientation": "string",
                "zoom": "integer", "entry_id": "string", "target": "string", "text": "string",
                "direction": "string", "timeout_ms": "integer", "ipa_id": "string",
                "name": "string", "bundle_id": "string", "sha256": "string", "install_mode": "string"
            ],
            optional: ["path", "stage", "sdk", "run_id", "offset", "limit", "device", "orientation", "zoom", "entry_id", "target", "text", "direction", "timeout_ms", "ipa_id", "name", "bundle_id", "sha256", "install_mode"]
        )
    }

    struct Dependencies: Sendable {
        let runtimeService: LocalAppRuntimeService

        init(
            certificateManager: SigningCertificateManager = .makeDefault(),
            profileStore: ProvisioningProfileStore = .shared,
            projectSigningStore: ProjectSigningStore = .shared,
            runRegistry: LocalRunSessionRegistry = .shared,
            sdkManager: NativeSDKManager = NativeSDKManager(),
            nativeExecutor: LocalAppRuntimeService.NativeBuildExecutor? = nil,
            guestLaunchBackend: (any GuestLaunchBackend)? = LiveProcessProbe.isCompiledIn ? LiveProcessBridgeBackend.shared : nil,
            containerStore: IPAContainerStore = .shared
        ) {
            self.runtimeService = LocalAppRuntimeService(
                certificateManager: certificateManager,
                profileStore: profileStore,
                projectSigningStore: projectSigningStore,
                runRegistry: runRegistry,
                sdkManager: sdkManager,
                nativeExecutor: nativeExecutor,
                guestLaunchBackend: guestLaunchBackend,
                containerStore: containerStore
            )
        }

        static func live() -> Dependencies { Dependencies() }
    }

    static func run(
        _ args: Object,
        workspace: Workspace,
        shellEnabled: Bool,
        approve: (String, String) async throws -> Void,
        simulatorScope: SimulatorCallScope = SimulatorCallScope(),
        deps: Dependencies = .live(),
        now: Date = Date()
    ) async throws -> String {
        guard workspace.mode == .project else { throw Failure("隔离工作区不可使用 app_runtime。") }
        try Tools.validate(args, against: spec)
        let action = (args["action"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard readOnlyActions.contains(action) || mutatingActions.contains(action) else {
            throw Failure("不支持的 app_runtime action：\(action)。请核对当前工具的 action 列表。")
        }
        if mutatingActions.contains(action) && !shellEnabled {
            throw Failure("命令与构建执行已禁用，无法运行 \(action)。")
        }
        let rawPath = (args["path"] as? String ?? ".").trimmingCharacters(in: .whitespacesAndNewlines)
        let path = rawPath.isEmpty ? "." : rawPath
        if action == "verify_signed_ipa" {
            _ = try ProjectArtifacts.resolveArtifact(path, for: workspace)
        } else {
            _ = try workspace.url(path)
        }
        let service = deps.runtimeService
        let projectName = ProjectLayout.projectID(for: workspace.root)

        if panelActions.contains(action) {
            let fingerprint = try BotWorkspace.directoryFingerprint(workspace.root)
            let command = args.mapValues { String(describing: $0) }
            let scope = action == "install_mode" ? "切换当前项目安装方式为 \(command["install_mode"] ?? "")。远程清单只接收应用名称、标识、构建版本和本机临时地址。此操作不会启动安装。" :
                action.hasPrefix("ipa_install_") ? "仅操作当前项目的独立安装清单，核对签名导出记录、标识、版本与摘要。不会发起安装、上传文件或修改测试清单。" :
                action.hasPrefix("ipa_") ? "仅操作当前项目 IPA 库和测试清单。列表提供名称、标识、版本、摘要和副本 ID，登记导出时会在本机保留对应副本。" :
                action == "preview_screenshot" ? "仅截取当前预览内容，在项目内新建 PNG，可能包含敏感界面信息。" :
                "仅操作当前项目。预览界面和诊断结果可能返回模型，导入、分享、安装及签名设置须在设备上继续。"
            try await approve("模拟器 · \(projectName) · \(action)", scope + "\n" + (command["target"] ?? command["ipa_id"] ?? command["run_id"] ?? ""))
            guard try BotWorkspace.directoryFingerprint(workspace.root) == fingerprint else { throw Failure("授权后项目目录已变化。") }
            return try await RuntimePanel.perform(workspace, command, scope: simulatorScope)
        }
        switch action {
        case "capabilities":
            return try json(service.inspectCapabilities(workspace: workspace, folder: path,
                offset: args["offset"] as? Int ?? 0, limit: args["limit"] as? Int ?? 32, now: now))

        case "signing_check":
            let report = service.signingPreflight(workspace: workspace, folder: path, now: now)
            return try json(report.toRedactedObject())

        case "preview_validate":
            return try json(try service.validatePreview(workspace: workspace, path: path, entryID: args["entry_id"] as? String))

        case "verify_signed_ipa":
            let report = try service.verifySignedIPA(workspace: workspace, ipaRelativePath: path, now: now)
            var out = report.toObject()
            out["action"] = "verify_signed_ipa"
            out["path"] = path
            out["launched_native_binary"] = false
            return try json(out)

        case "native_compile":
            let stage = (args["stage"] as? String ?? "link").trimmingCharacters(in: .whitespacesAndNewlines)
            let sdk = (args["sdk"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            try await approve(
                "授权：本机原生编译（\(stage)）· \(projectName)",
                "对当前工作区路径 \(path) 在本机离线调用内置编译器执行 \(stage)。绝不上传源码、不导出私钥、不签名也不启动产物。"
            )
            let rec = try await service.runNativeCompile(workspace: workspace, path: path, stage: stage, sdk: sdk, now: now)
            return try json(rec.toObject())

        case "export_unsigned_ipa":
            let sdk = (args["sdk"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            try await approve(
                "授权：本机手动导出未签名 IPA · \(path)",
                "对当前工作区路径 \(path) 执行纯本机原生编译打包，生成未签名 IPA。不签名、不安装、不启动、不上传源码。"
            )
            let rec = try await service.exportUnsignedIPA(workspace: workspace, path: path, sdk: sdk, now: now)
            return try json(rec.toObject())

        case "export_signed_ipa":
            let sdk = (args["sdk"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            try await approve(
                "授权：本机开发签名并导出已签名 IPA · \(projectName)",
                "使用本机钥匙串已授权签名身份（SecIdentity/SecKeyCreateSignature，绝不导出私钥）与项目所选 .mobileprovision 对 Sauger 构建产出的 \(path) 开发包执行标准 Mach-O / CodeResources / XML+DER Entitlements / CMS 签名，并在发布前执行独立密码学验签。不会安装或启动该 App。"
            )
            let rec = try await service.exportSignedIPA(workspace: workspace, path: path, sdk: sdk, now: now)
            return try json(rec.toObject())

        case "native_run":
            let stage = (args["stage"] as? String ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines)
            let sdk = (args["sdk"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let originalDirectory = try BotWorkspace.directoryFingerprint(workspace.root)
            let operation: String
            switch stage {
            case "auto", "live_process":
                let fallback = stage == "auto"
                    ? "未启用时仅链接，或在项目自动签名已开启且预检通过时签名打包并验签，不启动。"
                    : "未启用时直接报错。"
                operation = "启用 LiveProcess 且通过预检时，将编译打包、使用本机钥匙串重签并尝试在容器内原生运行。" + fallback
            case "sign_package":
                operation = "项目自动签名已开启且预检通过时，编译打包、开发签名并独立验签，不启动。"
            default:
                operation = "仅预检或按指定阶段执行原生检查、链接，不签名、不启动。"
            }
            try await approve(
                "授权：内置模拟器原生运行 · \(projectName)",
                "仅处理当前工作区源码 \(path)（stage=\(stage)）。\(operation)不访问文件导入的 IPA，不安装到桌面，不上传源码、不导出私钥、不绕过系统保护。"
            )
            guard try BotWorkspace.directoryFingerprint(workspace.root) == originalDirectory else {
                throw Failure("授权后项目目录已变化。")
            }
            #if os(iOS) && SAUGER_LIVE_PROCESS
            if (stage == "auto" || stage == "live_process"), service.guestLaunchBackend is LiveProcessBridgeBackend {
                guard !path.lowercased().hasSuffix(".ipa") else { throw Failure("源码运行不接受 IPA 文件。") }
                return try await RuntimePanel.perform(workspace, ["action": "native_run", "path": path, "stage": stage, "sdk": sdk ?? ""], scope: simulatorScope)
            }
            #endif
            let rec = try await service.runLocalNativePipeline(workspace: workspace, path: path, compileStage: stage, sdk: sdk, now: now)
            var out = rec.toObject()
            out["available_local_alternatives"] = ["preview_validate", "native_compile", "export_unsigned_ipa", "export_signed_ipa", "verify_signed_ipa", "signing_check"]
            return try json(out)

        case "run_status":
            let rawID = (args["run_id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rec: LocalRunRecord
            if rawID.isEmpty {
                guard let latest = service.runRegistry.latestRecord(workspaceRoot: workspace.root) else {
                    return try json([
                        "action": "run_status",
                        "has_run": false,
                        "stage": "idle",
                        "signed": false,
                        "signing_verified": false,
                        "launched": false,
                        "launched_native_binary": false,
                        "remote_backend_used": false,
                        "note": "当前工作区尚无本机运行记录。"
                    ] as Object)
                }
                rec = latest
            } else {
                rec = try service.runRegistry.record(runID: rawID, workspaceRoot: workspace.root)
            }
            var obj = rec.toObject()
            obj["action"] = "run_status"
            obj["has_run"] = true
            return try json(obj)

        case "run_logs":
            let runID = (args["run_id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !runID.isEmpty else { throw Failure("run_logs 需要指定 run_id。") }
            let offset = args["offset"] as? Int ?? 0
            let logSlice = try service.runRegistry.logs(runID: runID, workspaceRoot: workspace.root, offset: offset, limit: args["limit"] as? Int ?? 8192)
            return try json([
                "action": "run_logs",
                "run_id": runID,
                "offset": max(0, offset),
                "next_offset": logSlice.nextOffset,
                "has_more": logSlice.nextOffset < logSlice.totalLength,
                "total_length": logSlice.totalLength,
                "redacted": true,
                "remote_backend_used": false,
                "logs": logSlice.slice
            ] as Object)

        case "run_stop":
            let runID = (args["run_id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !runID.isEmpty else { throw Failure("run_stop 需要指定 run_id。") }
            try await approve("停止本机任务", "停止当前工作区的本机运行/构建/签名任务 run_id=\(runID)。")
            let stopped = try await service.runRegistry.stopAndWait(runID: runID, workspaceRoot: workspace.root, now: now)
            var obj = stopped.toObject()
            obj["action"] = "run_stop"
            return try json(obj)

        default:
            throw Failure("未知的 app_runtime 操作。")
        }
    }
}
