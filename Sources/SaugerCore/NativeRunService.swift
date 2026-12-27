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
            detail: "即便 Sauger 已在设备本地通过系统钥匙串完成真实开发签名与独立验签，Apple 仍未向第三方应用开放纯离线本地安装 .ipa 的公开接口；系统分享面板、文件 App 或外部跳转仅传递文件，不会完成安装或启动；itms-services:// OTA 需要外部 HTTPS 清单服务与企业/Ad Hoc 配置，不属于纯本机离线运行。",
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
            title: "拒绝私有注入、dyld/TPRO 内存补丁与 AGPL/EPSL 受限再分发代码",
            detail: "Nyxian 0.11.4 的本机运行路径依赖 AGPL-3.0-or-later 的 LiveContainer / LiveProcess 扩展（伪造 com.apple.ar.viewer 扩展点与私有 XPCService 键、将 MH_EXECUTE 改写为 MH_DYLIB、FoundationPrivate.h、litehook、dyld 内部配置指针覆写及 TPRO 内存补丁）；Swift Playgrounds 则依赖仅限 Apple 自身的私有权限。Sauger 拒绝绕过保护、私有注入与受限代码。",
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
/// - `installed`, `launched`, `launchedNativeBinary` stay false on stock iOS until an
///   official public launch path exists.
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
    static let maxLogChars = 32_768

    private struct Entry {
        let ownerRoot: String
        var record: LocalRunRecord
        var cancelHandler: (() -> Void)?
    }

    private let lock = NSLock()
    private var entries = [String: Entry]()
    private var order = [String]()

    private static func canonicalKey(_ root: URL) -> String {
        root.standardizedFileURL.resolvingSymlinksInPath().path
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
        while order.count > Self.maxRetainedRuns {
            let evicted = order.removeFirst()
            if entries[evicted]?.record.stage.isActive == false {
                entries.removeValue(forKey: evicted)
            }
        }
        lock.unlock()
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
        item.record.logs = String(NativeRunRedactor.redact(item.record.logs, workspaceRoot: workspaceRoot).prefix(Self.maxLogChars))
        if let err = item.record.error {
            item.record.error = NativeRunRedactor.redact(err, workspaceRoot: workspaceRoot)
        }
        item.record.updatedAt = now
        if !item.record.stage.isActive {
            item.cancelHandler = nil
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

    func logs(runID: String, workspaceRoot: URL, offset: Int = 0) throws -> (slice: String, nextOffset: Int, totalLength: Int) {
        let rec = try record(runID: runID, workspaceRoot: workspaceRoot)
        let utf8 = Array(rec.logs.utf8)
        let total = utf8.count
        let clamped = min(max(0, offset), total)
        let sliceBytes = Array(utf8[clamped..<total])
        let slice = String(decoding: sliceBytes, as: UTF8.self)
        return (slice, total, total)
    }

    @discardableResult
    func stop(runID: String, workspaceRoot: URL, now: Date = Date()) throws -> LocalRunRecord {
        try Self.validateRunID(runID)
        let owner = Self.canonicalKey(workspaceRoot)
        let cancel: (() -> Void)?
        let updated: LocalRunRecord
        lock.lock()
        guard var item = entries[runID], item.ownerRoot == owner else {
            lock.unlock()
            throw Failure("该本机运行任务（\(runID)）不属于当前工作区或不存在，已拒绝跨工作区停止。")
        }
        cancel = item.cancelHandler
        item.cancelHandler = nil
        item.record.stage = .stopped
        item.record.launched = false
        item.record.launchedNativeBinary = false
        item.record.sceneActivated = false
        item.record.updatedAt = now
        if !item.record.logs.hasSuffix("\n") && !item.record.logs.isEmpty {
            item.record.logs += "\n"
        }
        item.record.logs += "[已停止] 本机任务已按请求终止。"
        entries[runID] = item
        updated = item.record
        lock.unlock()
        cancel?()
        return updated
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
        let projectKey = workspace.root.standardizedFileURL.resolvingSymlinksInPath().path
        let certStatus = certificateManager.inspect(now: now)
        let profiles = profileStore.list()
        let config = projectSigningStore.load(projectKey: projectKey)
        let detectedBundle = SigningPreflightValidator.detectProjectBundleID(workspace: workspace, folder: folder)
        return SigningPreflightValidator.validate(
            projectKey: projectKey,
            config: config,
            detectedBundleID: detectedBundle,
            certificateStatus: certStatus,
            profiles: profiles,
            now: now
        )
    }

    func inspectCapabilities(workspace: Workspace, folder: String, now: Date = Date()) -> Object {
        let cap = SimulatorCapabilityReport.inspect(
            sdkManager: sdkManager,
            certificateManager: certificateManager,
            now: now
        )
        let profiles = profileStore.list()
        let preflight = signingPreflight(workspace: workspace, folder: folder, now: now)
        let entries = (try? SimulatorScanner.scan(workspace: workspace)) ?? []
        let projectName = workspace.root.lastPathComponent
        let latest = runRegistry.latestRecord(workspaceRoot: workspace.root)

        var response: Object = [
            "action": "capabilities",
            "workspace": projectName,
            "runtime_topology": "on_device_only",
            "remote_backend_used": false,
            "uploads_source_code": false,
            "entries": entries.prefix(32).map { entry -> Object in
                [
                    "id": entry.id,
                    "display_name": entry.displayName,
                    "folder_path": entry.folderPath,
                    "entry_file": entry.entryFile,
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
                            "boundary": cap.inAppNativeBinaryBoundary,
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
                        "boundary": cap.inAppNativeBinaryBoundary,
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

    func validatePreview(workspace: Workspace, path: String) throws -> Object {
        let entries = try SimulatorScanner.scan(workspace: workspace)
        let matched = entries.first { $0.folderPath == path || $0.entryFile == path } ?? entries.first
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

    /// Independently verifies an already exported signed `.ipa` inside the current workspace.
    func verifySignedIPA(workspace: Workspace, ipaRelativePath: String, now: Date = Date()) throws -> CodeSignatureVerificationReport {
        let url = try workspace.url(ipaRelativePath)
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
        let validStages: Set<String> = ["typecheck", "compile", "link"]
        guard validStages.contains(stage) else {
            throw Failure("无效的编译阶段：\(stage)。可选值：typecheck、compile、link。")
        }
        let resolvedSDK = Self.resolveSDK(requested: sdk, workspace: workspace, path: path)
        let preflight = signingPreflight(workspace: workspace, folder: Self.folderFor(path, in: workspace), now: now)
        let created = runRegistry.create(
            action: "native_compile",
            mode: .nativeCompile,
            stage: .compiling,
            workspaceRoot: workspace.root,
            projectName: workspace.root.lastPathComponent,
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
            projectName: workspace.root.lastPathComponent,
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
            projectName: workspace.root.lastPathComponent,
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

    /// Executes the honest pure on-device native pipeline (decoupled development signing vs native launch):
    /// 1. Local Keychain P12 + `.mobileprovision` preflight (zero key export).
    /// 2. Local arm64 compile/link OR (when `stage == "auto"` / `"sign_package"` and project auto-sign is ready)
    ///    real local development-signed IPA export + independent cryptographic verification!
    /// 3. Explicitly halts at `blocked_by_platform` for stock iOS on-device app install/launch.
    func runLocalNativePipeline(
        workspace: Workspace,
        path: String,
        compileStage: String = "auto",
        sdk: String? = nil,
        now: Date = Date()
    ) async throws -> LocalRunRecord {
        // Strict security boundary: app_runtime is ONLY allowed to compile & run
        // workspace-owned source code — never external or picker-imported IPA files.
        if path.lowercased().hasSuffix(".ipa") {
            throw Failure("app_runtime 仅允许运行当前工作区源码自产构建，禁止触碰用户从文件选择器导入或外部来源的 IPA。")
        }
        let allowedStages: Set<String> = ["auto", "live_process", "sign_package", "link", "typecheck", "preflight_only"]
        guard allowedStages.contains(compileStage) else {
            throw Failure("无效的 native_run 阶段：\(compileStage)。可选值：auto、live_process、sign_package、link、typecheck、preflight_only。")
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

        var stepLogs = [
            "[纯本机原生流水线] 项目=\(workspace.root.lastPathComponent) · 路径=\(path) · 零 Mac / 零远程依赖",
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
            projectName: workspace.root.lastPathComponent,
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
        now: Date
    ) async throws -> LocalRunRecord {
        let created = runRegistry.create(
            action: "native_run",
            mode: .nativeRun,
            stage: .preparing,
            workspaceRoot: workspace.root,
            projectName: workspace.root.lastPathComponent,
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
            case .sessionStarted, .sessionExited:
                break
            }
        }

        let workerTask = Task<GuestLaunchOutcome, Error> {
            try await runner.compilePackageAndLaunch(
                workspace: workspace,
                targetPath: path,
                sdk: resolvedSDK,
                now: now
            )
        }
        runRegistry.registerCancelHandler(runID: runID, workspaceRoot: wsRoot) {
            workerTask.cancel()
            Task { await runner.stopActiveSession(quiet: true) }
        }

        do {
            let outcome = try await workerTask.value
            let session = outcome.session
            let genuinelyLaunched = session.pid > 0 && session.sceneActivated
            let updated = runRegistry.update(runID: runID, workspaceRoot: wsRoot) { rec in
                if rec.stage == .stopped { return }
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
            if genuinelyLaunched {
                runRegistry.registerCancelHandler(runID: runID, workspaceRoot: wsRoot) {
                    backend.terminate(sessionID: session.sessionID)
                }
            }
            return updated ?? created
        } catch is CancellationError {
            await runner.stopActiveSession(quiet: true)
            return markStopped(runID: runID, workspaceRoot: wsRoot, note: "[已停止] LiveProcess 原生运行任务已取消。", fallback: created)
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
/// Strictly isolated by workspace, permissions, and explicit user approval; zero Mac or remote
/// dependency; never exports private keys, never allows arbitrary data signing, never fakes launch.
enum AppRuntimeTool {
    static let name = "app_runtime"
    static let readOnlyActions: Set<String> = [
        "capabilities", "signing_check", "preview_validate", "verify_signed_ipa", "run_status", "run_logs"
    ]
    static let mutatingActions: Set<String> = [
        "native_compile", "export_unsigned_ipa", "export_signed_ipa", "native_run", "run_stop"
    ]

    static let help = """
    Pure on-device tool for Sauger's Simulator, Keychain signing preflight, interactive preview validation, local arm64 compilation/linking, manual unsigned IPA export, Keychain-backed development signed IPA export & independent cryptographic verification, honest native-run pipeline (decoupled from development signing; reports verified iOS install/launch blockers), run status, redacted logs, and stop controls.
    Zero Mac, zero remote server, zero source upload, zero private key export.
    action = capabilities | signing_check | preview_validate | native_compile | export_unsigned_ipa | export_signed_ipa | verify_signed_ipa | native_run | run_status | run_logs | run_stop.
    Optional stage: for native_compile = typecheck | compile | link (default link); for native_run = auto | sign_package | link | typecheck | preflight_only (default auto).
    Optional sdk = iphoneos | none.
    Strictly separates interactive_preview, native_compile, unsigned_export, signed_export, signing_preflight, and native_run.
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
                "offset": "integer"
            ],
            optional: ["path", "stage", "sdk", "run_id", "offset"]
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
        deps: Dependencies = .live(),
        now: Date = Date()
    ) async throws -> String {
        try Tools.validate(args, against: spec)
        let action = (args["action"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard readOnlyActions.contains(action) || mutatingActions.contains(action) else {
            throw Failure("不支持的 app_runtime action：\(action)。可选值：capabilities、signing_check、preview_validate、native_compile、export_unsigned_ipa、export_signed_ipa、verify_signed_ipa、native_run、run_status、run_logs、run_stop。")
        }
        if mutatingActions.contains(action) && !shellEnabled {
            throw Failure("命令与构建执行已禁用，无法运行 \(action)。")
        }
        let rawPath = (args["path"] as? String ?? ".").trimmingCharacters(in: .whitespacesAndNewlines)
        let path = rawPath.isEmpty ? "." : rawPath
        _ = try workspace.url(path)
        let service = deps.runtimeService
        let projectName = workspace.root.lastPathComponent

        switch action {
        case "capabilities":
            return try json(service.inspectCapabilities(workspace: workspace, folder: path, now: now))

        case "signing_check":
            let report = service.signingPreflight(workspace: workspace, folder: path, now: now)
            return try json(report.toRedactedObject())

        case "preview_validate":
            return try json(try service.validatePreview(workspace: workspace, path: path))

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
            try await approve(
                "授权：纯本机原生编译签名流水线 · \(projectName)",
                "在当前设备离线执行签名身份/描述文件预检与本机编译/开发签名（stage=\(stage)），并核实 iOS 本机安装/启动卡点。零 Mac / 远程依赖，不导出私钥、不绕过系统保护。"
            )
            let rec = try await service.runLocalNativePipeline(workspace: workspace, path: path, compileStage: stage, sdk: sdk, now: now)
            var out = rec.toObject()
            out["available_local_alternatives"] = ["interactive_preview", "native_compile", "export_unsigned_ipa", "export_signed_ipa", "verify_signed_ipa", "signing_check"]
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
            let logSlice = try service.runRegistry.logs(runID: runID, workspaceRoot: workspace.root, offset: offset)
            return try json([
                "action": "run_logs",
                "run_id": runID,
                "offset": max(0, offset),
                "next_offset": logSlice.nextOffset,
                "total_length": logSlice.totalLength,
                "redacted": true,
                "remote_backend_used": false,
                "logs": logSlice.slice
            ] as Object)

        case "run_stop":
            let runID = (args["run_id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !runID.isEmpty else { throw Failure("run_stop 需要指定 run_id。") }
            try await approve("停止本机任务", "停止当前工作区的本机运行/构建/签名任务 run_id=\(runID)。")
            let stopped = try service.runRegistry.stop(runID: runID, workspaceRoot: workspace.root, now: now)
            var obj = stopped.toObject()
            obj["action"] = "run_stop"
            return try json(obj)

        default:
            throw Failure("未知的 app_runtime 操作。")
        }
    }
}
