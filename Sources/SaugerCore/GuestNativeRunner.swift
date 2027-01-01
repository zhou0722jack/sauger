import Foundation
#if SAUGER_LIVE_PROCESS && os(iOS)
import DeviceShell
import UIKit
#endif

// MARK: - Guest Launch Stage & Preflight Models

enum GuestLaunchStage: Equatable, Sendable {
    case idle
    case compiling
    case packaging
    case preparingRuntime
    case spawningExtension
    case activatingScene
    case running
    case exited(code: Int32)
    case failed(String)

    var displayTitle: String {
        switch self {
        case .idle: return "空闲"
        case .compiling: return "源码编译中"
        case .packaging: return "打包 IPA 中"
        case .preparingRuntime: return "Dylib 化与本机重签中"
        case .spawningExtension: return "拉起 LiveProcess 中"
        case .activatingScene: return "激活原生画面中"
        case .running: return "原生运行中"
        case .exited(let code): return "已退出（退出码 \(code)）"
        case .failed: return "运行失败"
        }
    }

    /// 1-based step index for the 4-step pipeline progress bar in the Simulator UI:
    /// 1 = 源码编译打包, 2 = Dylib 化与本机重签, 3 = 拉起 LiveProcess, 4 = 激活原生画面 / 运行中.
    var pipelineStepIndex: Int {
        switch self {
        case .idle: return 0
        case .compiling, .packaging: return 1
        case .preparingRuntime: return 2
        case .spawningExtension: return 3
        case .activatingScene, .running: return 4
        case .exited, .failed: return 0
        }
    }

    var isBusy: Bool {
        switch self {
        case .compiling, .packaging, .preparingRuntime, .spawningExtension, .activatingScene:
            return true
        case .idle, .running, .exited, .failed:
            return false
        }
    }

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

struct GuestRuntimePreflight: Equatable, Sendable {
    let probe: LiveProcessProbeReport
    let certificateStatus: SigningCertificateStatus
    let teamComparison: LiveProcessTeamIDComparison
    let blockingReasons: [String]
    let checkedAt: Date

    var allPassed: Bool { blockingReasons.isEmpty }
    var hostTeamID: String? { probe.hostTeamID }

    var summary: String {
        if allPassed {
            let team = hostTeamID ?? "未知"
            return "宿主预检通过（Team ID \(team)）。扩展加载、场景挂载和触控仍待验证。"
        }
        return blockingReasons.joined(separator: "；")
    }

    static func evaluate(
        probe: LiveProcessProbeReport,
        certificateStatus: SigningCertificateStatus,
        now: Date = Date()
    ) -> GuestRuntimePreflight {
        var reasons = [String]()
        if !probe.compiledWithLiveProcess {
            reasons.append("当前构建未启用 SAUGER_LIVE_PROCESS（请使用 -LiveProcess 构建侧载版本）")
        } else {
            if !probe.isExtensionPresent {
                reasons.append("应用包内缺少完整的 PlugIns/LiveProcess.appex 扩展")
            }
            if !probe.extensionResolved {
                let extra = probe.extensionResolveError.map { "：\(GuestDiagnostic.clean($0))" } ?? ""
                reasons.append("NSExtension 未能解析到 LiveProcess.appex\(extra)")
            }
            if probe.hostGetTaskAllow != true {
                if probe.hostGetTaskAllow == false {
                    reasons.append("宿主权限 get-task-allow 为 false，无法加载重签后的 Guest Dylib")
                } else {
                    reasons.append("未能确认宿主 get-task-allow 权限为 true（侧载安装需使用启用 get-task-allow 的开发签名）")
                }
            }
            if probe.extensionGetTaskAllow == false {
                reasons.append("LiveProcess.appex 的 get-task-allow 权限为 false")
            }
        }

        if !certificateStatus.isIdentityReady {
            reasons.append("本机钥匙串缺少有效的 P12 签名证书（请前往「设置 → 开发工具链」导入）")
        }

        let teamComp = LiveProcessProbe.compareTeamID(hostTeamID: probe.hostTeamID, certificateStatus: certificateStatus)
        if probe.compiledWithLiveProcess && certificateStatus.isIdentityReady && !teamComp.isMatched {
            reasons.append(teamComp.summary)
        }

        return GuestRuntimePreflight(
            probe: probe,
            certificateStatus: certificateStatus,
            teamComparison: teamComp,
            blockingReasons: reasons,
            checkedAt: now
        )
    }
}

// MARK: - Launch Request, Result & Active Session

struct GuestLaunchRequest: Equatable, Sendable {
    let appName: String
    let bundleID: String
    let executablePath: String
    let bundlePath: String
    let dataContainerPath: String
    let logFilePath: String
    let environment: [String: String]
    let arguments: [String]
}

struct GuestLaunchResult: Equatable, Sendable {
    let ok: Bool
    let sessionID: String
    let pid: Int32
    let sceneActivated: Bool
    let iosBranch: String
    let error: String?
}

struct GuestActiveSession: Equatable, Sendable {
    enum OriginSource: Equatable, Sendable {
        case workspaceSource(entryPath: String, sdk: String)
        case ipaContainer(containerID: UUID)
    }

    let sessionID: String
    let containerID: UUID
    let appName: String
    let bundleID: String
    let pid: Int32
    let sceneActivated: Bool
    let iosBranch: String
    let logFilePath: String
    let cdHashSHA256: String?
    let resignedTeamID: String?
    let source: OriginSource
    let startedAt: Date
}

struct GuestLaunchOutcome: Equatable, Sendable {
    let session: GuestActiveSession
    let container: IPAContainer
    let prepared: PreparedGuestRuntime
    let artifactPath: String?
    let artifactSHA256: String?
    let buildLog: String
}

extension Notification.Name {
    static let guestSceneAttachment = Notification.Name("Sauger.guestSceneAttachment")
}

enum GuestRunnerEvent: Equatable, Sendable {
    case stageChanged(GuestLaunchStage)
    case logAppended(String)
    case sessionStarted(GuestActiveSession)
    case sessionExited(sessionID: String, exitCode: Int32, reason: String)
}

// MARK: - GuestLaunchBackend Protocol & LiveProcessBridgeBackend

enum GuestWindowState: String, Sendable {
    case detached = "窗口未挂载"
    case inactive = "窗口未处于前台活动状态"
    case blocked = "场景触控路径受阻"
    case interactive = "窗口挂载且触控命中原生场景"
}

private final class GuestExitReceipt: @unchecked Sendable {
    private let lock = NSLock()
    private var exits = [String: (Int32, String)]()
    func record(_ id: String, _ code: Int32, _ reason: String) {
        lock.withLock { exits[id] = (code, reason) }
    }
    func message(_ id: String) -> String? {
        lock.withLock {
            guard let (code, reason) = exits[id] ?? exits[""] ?? (id.isEmpty && exits.count == 1 ? exits.values.first : nil) else { return nil }
            return "进程提前退出（退出码 \(code)）：\(reason)"
        }
    }
}

protocol GuestLaunchBackend: Sendable {
    @MainActor func windowState(sessionID: String) -> GuestWindowState

    func probeRuntime(now: Date) -> LiveProcessProbeReport
    func launch(
        request: GuestLaunchRequest,
        onExit: @escaping @Sendable (_ sessionID: String, _ exitCode: Int32, _ reason: String) -> Void
    ) async throws -> GuestLaunchResult
    func setForeground(sessionID: String, foreground: Bool)
    func terminate(sessionID: String)
    func isRunning(sessionID: String) -> Bool
}

#if SAUGER_LIVE_PROCESS && os(iOS)
private final class GuestExitCallbackBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (String, Int32, String) -> Void)?

    func set(_ handler: (@Sendable (String, Int32, String) -> Void)?) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func fire(sessionID: String, code: Int32, reason: String) {
        lock.lock()
        let fn = handler
        lock.unlock()
        fn?(sessionID, code, reason)
    }
}

private let sgGuestExitBox = GuestExitCallbackBox()

private func sgGuestExitTrampoline(
    _ sessionID: UnsafePointer<CChar>?,
    _ exitCode: Int32,
    _ reason: UnsafePointer<CChar>?,
    _ context: UnsafeMutableRawPointer?
) {
    _ = context
    let sid = sessionID.map { String(cString: $0) } ?? ""
    let msg = reason.map { String(cString: $0) } ?? ""
    sgGuestExitBox.fire(sessionID: sid, code: exitCode, reason: msg)
}
#endif

final class LiveProcessBridgeBackend: GuestLaunchBackend, @unchecked Sendable {
    static let shared = LiveProcessBridgeBackend()

    func probeRuntime(now: Date = Date()) -> LiveProcessProbeReport {
        LiveProcessProbe.probe(now: now)
    }

    func launch(
        request: GuestLaunchRequest,
        onExit: @escaping @Sendable (_ sessionID: String, _ exitCode: Int32, _ reason: String) -> Void
    ) async throws -> GuestLaunchResult {
        #if SAUGER_LIVE_PROCESS && os(iOS)
        let payloadObj: [String: Any] = [
            "executablePath": request.executablePath,
            "bundlePath": request.bundlePath,
            "dataContainerPath": request.dataContainerPath,
            "logFilePath": request.logFilePath,
            "environment": request.environment,
            "arguments": request.arguments
        ]
        let reqData = try JSONSerialization.data(withJSONObject: payloadObj, options: [])
        guard let reqJSON = String(data: reqData, encoding: .utf8) else {
            throw Failure("无法编码 Guest 启动请求 JSON。")
        }

        sgGuestExitBox.set(onExit)

        let rawReply: String = try await Task.detached(priority: .userInitiated) {
            guard let ptr = reqJSON.withCString({ cStr in
                sg_guest_launch_json(cStr, sgGuestExitTrampoline, nil)
            }) else {
                throw Failure("宿主桥接 sg_guest_launch_json 返回空指针。")
            }
            defer { free(ptr) }
            return String(cString: ptr)
        }.value

        guard let replyData = rawReply.data(using: .utf8),
              let dict = try JSONSerialization.jsonObject(with: replyData, options: []) as? [String: Any] else {
            throw Failure("无法解析 sg_guest_launch_json 响应。")
        }

        let ok = (dict["ok"] as? Bool) ?? ((dict["ok"] as? NSNumber)?.boolValue ?? false)
        let sid = (dict["session_id"] as? String) ?? ""
        let pidVal = (dict["pid"] as? Int32) ?? (dict["pid"] as? NSNumber)?.int32Value ?? 0
        let activated = (dict["scene_activated"] as? Bool) ?? ((dict["scene_activated"] as? NSNumber)?.boolValue ?? false)
        let iosBranch = (dict["ios_branch"] as? String) ?? "unknown"
        let errMsg = (dict["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        return GuestLaunchResult(
            ok: ok && pidVal > 0 && activated,
            sessionID: sid,
            pid: pidVal,
            sceneActivated: activated,
            iosBranch: iosBranch,
            error: errMsg
        )
        #else
        _ = request
        _ = onExit
        return GuestLaunchResult(
            ok: false,
            sessionID: "",
            pid: 0,
            sceneActivated: false,
            iosBranch: "disabled",
            error: "当前构建未启用 SAUGER_LIVE_PROCESS（仅在 iOS -LiveProcess 侧载构建中支持原生容器运行）。"
        )
        #endif
    }

    func setForeground(sessionID: String, foreground: Bool) {
        #if SAUGER_LIVE_PROCESS && os(iOS)
        sessionID.withCString { _ = sg_guest_set_foreground($0, foreground ? 1 : 0) }
        #else
        _ = sessionID
        _ = foreground
        #endif
    }

    func terminate(sessionID: String) {
        #if SAUGER_LIVE_PROCESS && os(iOS)
        if sessionID.isEmpty {
            sg_guest_terminate(nil)
        } else {
            sessionID.withCString { sg_guest_terminate($0) }
        }
        #else
        _ = sessionID
        #endif
    }

    func isRunning(sessionID: String) -> Bool {
        #if SAUGER_LIVE_PROCESS && os(iOS)
        return sessionID.withCString { sg_guest_is_running($0) != 0 }
        #else
        _ = sessionID
        return false
        #endif
    }

    @MainActor
    func windowState(sessionID: String) -> GuestWindowState {
        #if SAUGER_LIVE_PROCESS && os(iOS)
        guard let ptr = Self.copySceneViewControllerOpaque(sessionID: sessionID) else { return .detached }
        let host = Unmanaged<UIViewController>.fromOpaque(ptr).takeRetainedValue()
        guard host.parent != nil, let container = host.viewIfLoaded, let window = container.window,
              let content = host.children.first?.viewIfLoaded, content.window === window,
              content.isDescendant(of: container), !content.bounds.isEmpty else { return .detached }
        guard window.windowScene?.activationState == .foregroundActive, !window.isHidden else { return .inactive }
        guard content.isUserInteractionEnabled, !content.isHidden else { return .blocked }
        // Probe the actual embedded scene, never a placeholder or the outer host.
        // A keyboard or a floating control can obscure the center.
        for (x, y) in [(0.5,0.5), (0.25,0.3), (0.75,0.3), (0.5,0.7)] {
            let point = CGPoint(x: content.bounds.width*x, y: content.bounds.height*y)
            let p = content.convert(point, to: window)
            if window.bounds.contains(p), let target = window.hitTest(p, with: nil),
               target === content || target.isDescendant(of: content) { return .interactive }
        }
        return .blocked
        #else
        return .detached
        #endif
    }

    /// Returns a +1 retained opaque pointer to `SGGuestSceneHostViewController` (as `UIViewController`)
    /// on iOS `-LiveProcess` builds. Caller must balance with `Unmanaged<UIViewController>.fromOpaque(ptr).takeRetainedValue()`.
    static func copySceneViewControllerOpaque(sessionID: String) -> UnsafeMutableRawPointer? {
        #if SAUGER_LIVE_PROCESS && os(iOS)
        return sessionID.withCString { sg_guest_copy_scene_view_controller($0) }
        #else
        _ = sessionID
        return nil
        #endif
    }
}

// MARK: - Incremental Log Reader

/// Keep controller, tool error and retained logs on the same evidence. Extension
/// output is untrusted. Only explicit loader messages can classify a load denial.
enum GuestDiagnostic {
    enum LoadFailure: String, Sendable {
        case sandbox = "[扩展加载拒绝] iOS 文件系统沙盒阻止 mmap()，扩展无法把 Guest 可执行文件临时迁入扩展容器完成映射（需要 Guest Bundle 的读写沙盒令牌）。宿主验签通过不代表扩展获准加载。可使用源码交互预览，或按开发签名流程单独安装应用。"
        case signature = "[扩展加载拒绝] 扩展加载时系统拒绝了代码签名。请核对应用与扩展的正式签名和授权。"
        case load = "[扩展加载失败] dlopen 未成功，尚未进入应用。"
        case dataAccess = "[扩展数据访问失败] 扩展无法访问启动所需的数据目录。"
        case entry = "[扩展入口失败] 未找到应用入口。"

        static func detect(_ line: String) -> Self? {
            let text = line.lowercased()
            if text.contains("file system sandbox blocked mmap") || text.contains("mmap recovery failed") { return .sandbox }
            if text.contains("dlopen") && (text.contains("failed:") || text.contains("dlopen:")) {
                if text.contains("code signature") || text.contains("library validation") { return .signature }
                return .load
            }
            if text.contains("[saugerliveprocess] launch error: chdir(") { return .dataAccess }
            if text.contains("[saugerliveprocess] sgbootstrapguestexecutable: failed to locate") { return .entry }
            return nil
        }
    }

    static func clean(_ text: String, workspace: URL? = nil) -> String {
        // Scrub complete iOS paths (including spaces and /private aliases)
        // before the general redactor can replace just their home prefix.
        let paths = #"(?i)(?:file://)?/(?:private/)?(?:var|tmp|users|home|root|volumes|applications|library|system|opt|usr|mnt|documents|data|containers)/[^\n\r"'\)\],；。]*"#
        let stripped = text.replacingOccurrences(of: paths, with: "<本机路径>", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)[a-z]:\\[^\n\r"'\)\],；。]*"#, with: "<本机路径>", options: .regularExpression)
        return NativeRunRedactor.redact(stripped, workspaceRoot: workspace)
    }

    static func failure(load: LoadFailure?, fallback: String, exit: String?, workspace: URL?) -> String {
        if let cause = load ?? LoadFailure.detect(fallback) ?? exit.flatMap(LoadFailure.detect) {
            // Keep the exit code, not the bridge's speculative crash/signing explanation.
            let detail = exit.map { String($0.prefix(while: { $0 != "：" })) } ?? ""
            return cause.rawValue + (detail.isEmpty ? "" : " " + clean(detail, workspace: workspace))
        }
        // A bridge observer may report interruption without a reason. A code
        // alone cannot identify a signature, entitlement or sandbox failure.
        return clean(exit ?? fallback, workspace: workspace)
            .replacingOccurrences(of: "（可能是签名、权限或崩溃）", with: "")
    }
}

/// Non-blocking incremental UTF-8 file tailer for `<uuid>/Runtime/Data/tmp/guest-stdout.log`.
final class GuestLogTailer: @unchecked Sendable {
    let fileURL: URL
    let workspaceRoot: URL?
    private let lock = NSLock()
    private var offset: UInt64 = 0
    private let maxChunkBytes = 32_768

    init(fileURL: URL, workspaceRoot: URL? = nil) {
        self.fileURL = fileURL
        self.workspaceRoot = workspaceRoot
    }

    private var partial = Data()
    private var droppingLine = false
    private var failure: GuestDiagnostic.LoadFailure?
    private var startup = true
    var loadFailure: GuestDiagnostic.LoadFailure? { lock.withLock { failure } }
    func didMount() { lock.withLock { startup = false } }

    // A path, token, UTF-8 character or loader refusal can cross read boundaries.
    // Redact complete lines only. Never emit a fragment of an oversized line.
    func readNewText(final: Bool = false) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.referenceCount] as? NSNumber)?.intValue ?? 1 == 1,
              let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        var result = ""
        func flush() {
            let line = String(decoding: partial, as: UTF8.self)
            if startup, let cause = GuestDiagnostic.LoadFailure.detect(line) {
                if failure == nil || cause == .sandbox { failure = cause }
                result += cause.rawValue + "\n"
            } else if droppingLine {
                result += "[超长日志行已省略]\n"
            } else {
                result += GuestDiagnostic.clean(line, workspace: workspaceRoot) + "\n"
            }
            partial.removeAll(keepingCapacity: true)
            droppingLine = false
        }
        do {
            let end = try handle.seekToEnd()
            if end < offset { offset = 0; partial.removeAll(); droppingLine = false }
            if final && end - offset > 1_048_576 {
                offset = end - 1_048_576
                partial.removeAll()
                droppingLine = true
                result += "[已跳过过早的输出，保留末尾诊断]\n"
            }
            if end > offset {
                try handle.seek(toOffset: offset)
                let size = min(Int(end - offset), final ? 1_048_576 : maxChunkBytes)
                if let data = try handle.read(upToCount: size) {
                    offset += UInt64(data.count)
                    for byte in data {
                        if byte == 10 { flush() }
                        else if partial.count < 65_536 { partial.append(byte) }
                        else { droppingLine = true }
                    }
                }
            }
            if final && !partial.isEmpty {
                flush()
            } else if startup && !partial.isEmpty {
                // Do not report a launch while a loader refusal is buffered
                // without its terminating newline.
                if let cause = GuestDiagnostic.LoadFailure.detect(String(decoding: partial, as: UTF8.self)),
                   failure == nil || cause == .sandbox { failure = cause }
            }
        } catch { return nil }
        return result.isEmpty ? nil : result
    }
}

// MARK: - GuestNativeRunner Orchestrator

/// Cross-platform testable orchestrator for:
/// - Entry A: Running any imported IPA container (auto Dylib patch + Keychain resign if needed -> LiveProcess + FBScene).
/// - Entry B: One-click "源码编译 → 打包 → Dylib 化与本机重签 → 直接在分屏拉起" pipeline.
actor GuestNativeRunner {
    let backend: any GuestLaunchBackend
    let containerStore: IPAContainerStore
    let certificateManager: SigningCertificateManager
    let nativeExecutor: LocalAppRuntimeService.NativeBuildExecutor
    let logPollIntervalNanoseconds: UInt64

    private(set) var stage: GuestLaunchStage = .idle
    private(set) var activeSession: GuestActiveSession?
    private var launchToken = UUID()
    private var sessionRoot: String?
    private var logTailerTask: Task<Void, Never>?
    private var activeLogTailer: GuestLogTailer?
    private var eventSink: (@Sendable (GuestRunnerEvent) -> Void)?

    init(
        backend: any GuestLaunchBackend = LiveProcessBridgeBackend.shared,
        containerStore: IPAContainerStore = .shared,
        certificateManager: SigningCertificateManager = .makeDefault(),
        nativeExecutor: LocalAppRuntimeService.NativeBuildExecutor? = nil,
        logPollIntervalNanoseconds: UInt64 = 200_000_000
    ) {
        self.backend = backend
        self.containerStore = containerStore
        self.certificateManager = certificateManager
        self.nativeExecutor = nativeExecutor ?? { args, workspace in
            try await NativeBuild.run(args, workspace: workspace)
        }
        self.logPollIntervalNanoseconds = max(10_000_000, logPollIntervalNanoseconds)
    }

    func setEventSink(_ sink: (@Sendable (GuestRunnerEvent) -> Void)?) {
        self.eventSink = sink
    }

    func preflight(now: Date = Date()) -> GuestRuntimePreflight {
        let probe = backend.probeRuntime(now: now)
        let certStatus = certificateManager.inspect(now: now)
        return GuestRuntimePreflight.evaluate(probe: probe, certificateStatus: certStatus, now: now)
    }

    /// Entry B: One-click "源码编译 → 打包未签名 IPA → 导入容器 → Dylib 化与本机重签 → 拉起 LiveProcess & 激活原生画面".
    func compilePackageAndLaunch(
        workspace: Workspace,
        targetPath: String,
        sdk: String = "iphoneos",
        now: Date = Date()
    ) async throws -> GuestLaunchOutcome {
        // Reject external IPA paths in the source pipeline.
        if targetPath.lowercased().hasSuffix(".ipa") {
            let msg = "一键源码编译运行仅接受工作区源码入口，不接受外部 IPA 文件路径。"
            setStage(.failed(msg))
            throw Failure(msg)
        }

        // 1. Pre-compile prerequisite check (fail fast before spending time compiling).
        let check = preflight(now: now)
        guard check.allPassed else {
            let msg = "原生运行前置校验未通过：\(check.summary)"
            emitLog("[前置校验阻断] \(msg)")
            setStage(.failed(msg))
            throw Failure(msg)
        }
        emitLog("[1/4 · 源码编译与打包] 前置校验通过（Team ID \(check.hostTeamID ?? "未知")），开始编译打包 \(targetPath)（SDK=\(sdk)）…")

        // Stop any existing Guest session before starting a new build/run cycle.
        await stopActiveSession(quiet: true)

        // 2. Compile & package unsigned IPA via NativeBuild (container mode immediately patches & re-signs).
        setStage(.compiling)
        try Task.checkCancellation()
        setStage(.packaging)

        let buildArgs: Object = [
            "action": "package",
            "path": targetPath,
            "sdk": sdk,
            "signing": "unsigned"
        ]
        let rawBuildOutput: String
        do {
            rawBuildOutput = try await nativeExecutor(buildArgs, workspace)
        } catch is CancellationError {
            setStage(.idle)
            throw CancellationError()
        } catch {
            let msg = "源码编译打包失败：\(GuestDiagnostic.clean(error.localizedDescription, workspace: workspace.root))"
            emitLog("[编译失败] \(msg)")
            setStage(.failed(msg))
            throw Failure(msg)
        }

        let redactedBuildLog = GuestDiagnostic.clean(rawBuildOutput, workspace: workspace.root)
        emitLog(redactedBuildLog)

        let parsed = Self.parseBuildOutput(rawBuildOutput)
        guard parsed.succeeded, let artifactPath = parsed.artifactPath,
              artifactPath.lowercased().hasSuffix(".ipa"), parsed.artifactSHA256?.count == 64 else {
            let msg = "源码编译或未签名 IPA 打包未通过，未产出有效 .ipa 产物。"
            emitLog("[打包失败] \(msg)")
            setStage(.failed(msg))
            throw Failure(msg)
        }

        try Task.checkCancellation()

        // 3. Import fresh project IPA into IPAContainerStore and run Dylib patch + Keychain recursive resign.
        setStage(.preparingRuntime)
        emitLog("[2/4 · Dylib 化与本机重签] 正在导入 \(artifactPath) 并准备隔离运行容器…")

        let container: IPAContainer
        let prepared: PreparedGuestRuntime
        do {
            container = try await containerStore.importProjectArtifact(
                relativePath: artifactPath,
                expectedDigest: parsed.artifactSHA256,
                in: workspace
            )
            prepared = try await containerStore.prepareForRuntime(
                container,
                in: workspace,
                expectedHostTeamID: check.hostTeamID,
                certificateManager: certificateManager,
                now: now
            )
        } catch is CancellationError {
            setStage(.idle)
            throw CancellationError()
        } catch {
            let msg = "准备 IPA 失败：\(GuestDiagnostic.clean(error.localizedDescription, workspace: workspace.root))"
            emitLog("[准备失败] \(msg)")
            setStage(.failed(msg))
            throw Failure(msg)
        }

        let cdShort = prepared.runtimeState.resignedCDHashSHA256.map { String($0.prefix(16)) + "…" } ?? "未知"
        emitLog("[2/4 完成] Dylib 化与本机重签通过 · Team=\(prepared.runtimeState.resignedTeamID ?? "未知") · CDHash=\(cdShort) · 嵌套重签 \(prepared.runtimeState.nestedBinariesSigned) 项")

        // 4. Spawn LiveProcess.appex & activate native FBScene.
        let session = try await launchPrepared(
            container: container,
            prepared: prepared,
            source: .workspaceSource(entryPath: targetPath, sdk: sdk),
            workspace: workspace,
            now: now
        )

        var updatedContainer = container
        updatedContainer.runtime = prepared.runtimeState
        return GuestLaunchOutcome(
            session: session,
            container: updatedContainer,
            prepared: prepared,
            artifactPath: artifactPath,
            artifactSHA256: parsed.artifactSHA256,
            buildLog: redactedBuildLog
        )
    }

    /// Entry A: Verify the exact selected archive and the private preparation receipt before reuse.
    func launchContainer(
        _ record: IPAContainer,
        in workspace: Workspace,
        forceReprepare: Bool = false,
        now: Date = Date()
    ) async throws -> GuestLaunchOutcome {
        let check = preflight(now: now)
        guard check.allPassed else {
            let msg = "原生运行前置校验未通过：\(check.summary)"
            emitLog("[前置校验阻断] \(msg)")
            setStage(.failed(msg))
            throw Failure(msg)
        }

        await stopActiveSession(quiet: true)

        emitLog("[宿主预检通过] 选定 IPA 副本 \(record.id.uuidString) · SHA-256 \(record.sha256.prefix(12))")
        var prepared: PreparedGuestRuntime?
        do {
            try await containerStore.verify(record, in: workspace)
            if !forceReprepare {
                prepared = try await containerStore.preparedRuntime(for: record, in: workspace,
                    certificateFingerprint: check.certificateStatus.record?.sha256Fingerprint)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let message = "[副本复核失败] " + GuestDiagnostic.clean(error.localizedDescription, workspace: workspace.root)
            emitLog(message)
            setStage(.failed(message))
            throw Failure(message)
        }

        let needsPrepare: Bool = {
            guard let existing = prepared else { return true }
            if !existing.runtimeState.patchedToDylib || existing.runtimeState.kernelLVVerified == false { return true }
            #if os(iOS)
            if existing.runtimeState.kernelLVVerified != true { return true }
            #endif
            let existingTeam = LiveProcessProbe.normalizeTeamID(existing.runtimeState.resignedTeamID)
            if let hostTeam = check.hostTeamID, existingTeam != hostTeam { return true }
            let report = AppleCodeSignatureVerifier.verifyResignedGuestBundle(
                at: existing.appBundleURL, expectedTeamID: existingTeam,
                context: .from(certificateManager), now: now)
            guard report.verified, report.bundleID == record.bundleID,
                  report.cdHashSHA256 == existing.runtimeState.resignedCDHashSHA256 else {
                emitLog("[缓存失效] 私有运行副本独立验签未通过，需从已核对的原包重新准备。")
                return true
            }
            return false
        }()

        if needsPrepare {
            setStage(.preparingRuntime)
            emitLog("[准备容器] 正在对 \(record.name) 执行解包、Dylib 化与本机 Keychain 重签…")
            do {
                prepared = try await containerStore.prepareForRuntime(
                    record,
                    in: workspace,
                    expectedHostTeamID: check.hostTeamID,
                    certificateManager: certificateManager,
                    now: now
                )
            } catch is CancellationError {
                setStage(.idle)
                throw CancellationError()
            } catch {
                let msg = "准备 IPA 运行容器失败：\(GuestDiagnostic.clean(error.localizedDescription, workspace: workspace.root))"
                emitLog("[准备失败] \(msg)")
                setStage(.failed(msg))
                throw Failure(msg)
            }
            if let rt = prepared?.runtimeState {
                let cdShort = rt.resignedCDHashSHA256.map { String($0.prefix(16)) + "…" } ?? "未知"
                emitLog("[准备完成] Dylib 化与重签通过 · Team=\(rt.resignedTeamID ?? "未知") · CDHash=\(cdShort)")
            }
        } else {
            emitLog("[复用容器] \(record.name) 已完成 Dylib 化与同 Team ID（\(check.hostTeamID ?? "未知")）重签。宿主检查与扩展实际加载分开判定。")
        }

        guard let ready = prepared else {
            let msg = "未能获取就绪的 Guest 运行容器。"
            setStage(.failed(msg))
            throw Failure(msg)
        }

        let session = try await launchPrepared(
            container: record,
            prepared: ready,
            source: .ipaContainer(containerID: record.id),
            workspace: workspace,
            now: now
        )

        var updatedRecord = record
        updatedRecord.runtime = ready.runtimeState
        return GuestLaunchOutcome(
            session: session,
            container: updatedRecord,
            prepared: ready,
            artifactPath: nil,
            artifactSHA256: record.sha256,
            buildLog: ""
        )
    }

    func setForeground(_ foreground: Bool) {
        guard let session = activeSession else { return }
        backend.setForeground(sessionID: session.sessionID, foreground: foreground)
    }

    func stopActiveSession(quiet: Bool = false) async {
        launchToken = UUID()
        finishLogs()

        if let session = activeSession {
            activeSession = nil
            backend.terminate(sessionID: session.sessionID)
            await Self.notify(session, root: sessionRoot, state: "stopped")
            if !quiet {
                emitLog("[已停止] Guest 原生进程已终止（\(session.appName) · PID \(session.pid)）。")
                setStage(.idle)
            }
        } else if !quiet {
            setStage(.idle)
        }
    }

    private func launchPrepared(
        container: IPAContainer,
        prepared: PreparedGuestRuntime,
        source: GuestActiveSession.OriginSource,
        workspace: Workspace,
        now: Date
    ) async throws -> GuestActiveSession {
        try Task.checkCancellation()

        // Ensure tmp directory & fresh real-time stdout/stderr log file exist.
        let tmpDir = prepared.dataRootURL.appendingPathComponent("tmp", isDirectory: true)
        guard !ProjectLayout.isSymbolicLink(prepared.dataRootURL), !ProjectLayout.isSymbolicLink(tmpDir) else {
            throw Failure("运行数据目录包含链接，已停止启动。")
        }
        if !ProjectLayout.entryExists(tmpDir) {
            try IPAStage.run("准备扩展数据目录") {
                try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: false)
            }
        }
        let logFileURL = tmpDir.appendingPathComponent("guest-stdout.log")
        guard !ProjectLayout.isSymbolicLink(logFileURL) else { throw Failure("运行日志文件已被替换。") }
        try IPAStage.run("创建扩展诊断日志") {
            try Data().write(to: logFileURL, options: .atomic)
        }

        let token = UUID()
        launchToken = token
        sessionRoot = workspace.root.path
        let receipt = GuestExitReceipt()
        startLogTailer(fileURL: logFileURL, workspaceRoot: workspace.root)
        defer { if launchToken == token && activeSession == nil { finishLogs() } }
        setStage(.spawningExtension)
        emitLog("[3/4 · 拉起 LiveProcess] 正在启动 \(container.name)（\(prepared.bundleID)）…")

        let request = GuestLaunchRequest(
            appName: container.name,
            bundleID: prepared.bundleID,
            executablePath: prepared.executableURL.path,
            bundlePath: prepared.appBundleURL.path,
            dataContainerPath: prepared.dataRootURL.path,
            logFilePath: logFileURL.path,
            environment: [
                "SAUGER_GUEST_BUNDLE_ID": prepared.bundleID,
                "SAUGER_GUEST_NAME": container.name
            ],
            arguments: [prepared.executableURL.path]
        )

        func startupFailure(_ fallback: String, exit: String? = nil) -> Failure {
            let cause = finishLogs()
            let message = GuestDiagnostic.failure(load: cause, fallback: fallback, exit: exit, workspace: workspace.root)
            emitLog("[原生启动失败] " + message)
            setStage(.failed(message))
            return Failure(message)
        }
        let result: GuestLaunchResult
        do {
            result = try await backend.launch(request: request) { [weak self] sid, code, reason in
                receipt.record(sid, code, reason)
                Task {
                    await self?.handleBackendExit(sessionID: sid, exitCode: code, reason: reason)
                }
            }
        } catch is CancellationError {
            setStage(.idle)
            throw CancellationError()
        } catch {
            guard launchToken == token, !Task.isCancelled else { throw CancellationError() }
            throw startupFailure("[扩展拉起失败] " + error.localizedDescription, exit: receipt.message(""))
        }

        guard launchToken == token, !Task.isCancelled else {
            if !result.sessionID.isEmpty { backend.terminate(sessionID: result.sessionID) }
            throw CancellationError()
        }
        if let tailer = activeLogTailer { pollLog(tailer) }
        // Strict honesty invariant: must have ok == true, valid PID, AND activated scene.
        guard receipt.message(result.sessionID) == nil, activeLogTailer?.loadFailure == nil,
              result.ok, result.pid > 0, result.sceneActivated, !result.sessionID.isEmpty,
              backend.isRunning(sessionID: result.sessionID) else {
            let exitMessage = receipt.message(result.sessionID)
            if !result.sessionID.isEmpty {
                backend.terminate(sessionID: result.sessionID)
            }
            guard launchToken == token, !Task.isCancelled else { throw CancellationError() }
            let stage: String
            if result.pid > 0 && result.sceneActivated && result.ok { stage = "[进程提前退出]" }
            else if result.pid > 0 && !result.sceneActivated { stage = "[场景激活失败]" }
            else { stage = "[扩展启动失败]" }
            throw startupFailure(stage + " " + (result.error ?? "未能确认进程存活和场景激活。"), exit: exitMessage)
        }

        setStage(.activatingScene)
        let session = GuestActiveSession(
            sessionID: result.sessionID,
            containerID: container.id,
            appName: container.name,
            bundleID: prepared.bundleID,
            pid: result.pid,
            sceneActivated: true,
            iosBranch: result.iosBranch,
            logFilePath: logFileURL.path,
            cdHashSHA256: prepared.runtimeState.resignedCDHashSHA256,
            resignedTeamID: prepared.runtimeState.resignedTeamID,
            source: source,
            startedAt: now
        )

        var previous: GuestWindowState?
        var mounted = false
        let rootPath = workspace.root.path
        for attempt in 0..<80 {
            guard !Task.isCancelled, launchToken == token, receipt.message(session.sessionID) == nil,
                  backend.isRunning(sessionID: session.sessionID) else { break }
            if attempt == 0 || (previous == .detached && attempt.isMultiple(of: 5)) {
                await Self.notify(session, root: rootPath, state: "attach")
            }
            let state = await backend.windowState(sessionID: session.sessionID)
            if let tailer = activeLogTailer {
                pollLog(tailer)
                if tailer.loadFailure != nil { break }
            }
            if previous != state { emitLog("[窗口] " + state.rawValue) }
            if state == .interactive && previous == .interactive { mounted = true; break }
            previous = state
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard mounted, !Task.isCancelled, launchToken == token, receipt.message(session.sessionID) == nil,
              backend.isRunning(sessionID: session.sessionID) else {
            let exit = receipt.message(session.sessionID)
            let reason = backend.isRunning(sessionID: session.sessionID)
                ? (previous == .interactive ? "原生场景触控未稳定" : (previous ?? .detached).rawValue) : "进程提前退出"
            backend.terminate(sessionID: session.sessionID)
            await Self.notify(session, root: rootPath, state: "failed")
            guard launchToken == token, !Task.isCancelled else { throw CancellationError() }
            throw startupFailure("启动失败 · " + reason, exit: exit)
        }
        await Self.notify(session, root: rootPath, state: "mounted")
        if let tailer = activeLogTailer { pollLog(tailer) }
        guard launchToken == token, !Task.isCancelled, activeLogTailer?.loadFailure == nil, receipt.message(session.sessionID) == nil,
              backend.isRunning(sessionID: session.sessionID) else {
            let exit = receipt.message(session.sessionID)
            backend.terminate(sessionID: session.sessionID)
            await Self.notify(session, root: rootPath, state: "failed")
            guard launchToken == token, !Task.isCancelled else { throw CancellationError() }
            throw startupFailure("原生场景挂载后进程已退出", exit: exit)
        }
        activeLogTailer?.didMount()
        activeSession = session
        setStage(.running)
        emitLog("[4/4 · 原生运行中] \(session.appName) 已激活原生场景（PID \(session.pid) · 分支 \(session.iosBranch)）。")
        eventSink?(.sessionStarted(session))

        return session
    }

    @MainActor private static func notify(_ session: GuestActiveSession, root: String?, state: String) {
        guard let root else { return }
        NotificationCenter.default.post(name: .guestSceneAttachment, object: session,
                                        userInfo: ["root": root, "state": state])
    }

    @discardableResult private func finishLogs() -> GuestDiagnostic.LoadFailure? {
        logTailerTask?.cancel()
        logTailerTask = nil
        guard let tailer = activeLogTailer else { return nil }
        if let text = tailer.readNewText(final: true) { emitLog(text) }
        activeLogTailer = nil
        return tailer.loadFailure
    }

    private func pollLog(_ tailer: GuestLogTailer) {
        // Offset advancement and delivery must be atomic with respect to the
        // final drain. An early process exit must not strand a pending chunk.
        guard activeLogTailer === tailer, let text = tailer.readNewText() else { return }
        emitLog(text)
    }

    private func startLogTailer(fileURL: URL, workspaceRoot: URL) {
        logTailerTask?.cancel()
        let tailer = GuestLogTailer(fileURL: fileURL, workspaceRoot: workspaceRoot)
        activeLogTailer = tailer
        let interval = logPollIntervalNanoseconds
        logTailerTask = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                await self?.pollLog(tailer)
                try? await Task.sleep(nanoseconds: interval)
            }
        }
    }

    private func handleBackendExit(sessionID: String, exitCode: Int32, reason: String) async {
        guard let current = activeSession,
              sessionID.isEmpty || current.sessionID == sessionID else {
            return
        }
        let cause = finishLogs()
        let safeReason = GuestDiagnostic.failure(load: cause, fallback: reason, exit: nil,
                                                 workspace: sessionRoot.map { URL(fileURLWithPath: $0) })
        activeSession = nil

        let note = safeReason.isEmpty
            ? "[进程退出] \(current.appName)（PID \(current.pid)）已退出，退出码 \(exitCode)。"
            : "[进程退出] \(current.appName)（PID \(current.pid)）退出码 \(exitCode)：\(safeReason)"
        emitLog(note)
        setStage(.exited(code: exitCode))
        eventSink?(.sessionExited(sessionID: current.sessionID, exitCode: exitCode, reason: safeReason))
        await Self.notify(current, root: sessionRoot, state: "exited")
    }

    private func setStage(_ next: GuestLaunchStage) {
        stage = next
        eventSink?(.stageChanged(next))
    }

    private func emitLog(_ text: String) {
        guard !text.isEmpty else { return }
        eventSink?(.logAppended(GuestDiagnostic.clean(text, workspace: sessionRoot.map { URL(fileURLWithPath: $0) })))
    }

    private struct ParsedBuild {
        let succeeded: Bool
        let artifactPath: String?
        let artifactSHA256: String?
    }

    private static func parseBuildOutput(_ raw: String) -> ParsedBuild {
        let succeeded = raw.hasPrefix("exit_code=0")
        var artifactPath: String?
        var artifactSHA: String?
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
        }
        return ParsedBuild(succeeded: succeeded, artifactPath: artifactPath, artifactSHA256: artifactSHA)
    }
}
