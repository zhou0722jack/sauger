import SwiftUI
import UIKit

/// Persistent controller for the embedded right-hand Simulator pane.
/// Owned by `Session` so layout changes, rotation, sidebar toggles, and repeated
/// clicks never destroy logs, entry selection, or an active interactive preview.
@MainActor
final class SplitSimulatorController: ObservableObject, Identifiable {
    enum NativeOperation: String {
        case probe = "环境探测"
        case typecheck = "原生类型检查"
        case link = "本机编译链接"
        case package = "导出未签名 IPA"
        case packageSigned = "本机签名导出 IPA"
    }

    let id = UUID()
    let root: URL
    let directoryFingerprint: String
    let workspaceMode: Workspace.Mode
    let scopeTitle: String
    let branchTitle: String?
    let ownerBotID: String?

    enum Detail: String, Identifiable {
        case pages = "交互预览"
        case tests = "IPA 测试"
        case install = "安装 IPA"
        case operations = "项目运行"
        case library = "项目 IPA 副本"
        case signing = "签名与导出"
        case logs = "运行日志"
        case environment = "环境诊断"
        var id: String { rawValue }
    }
    @Published var detail: Detail?
    @Published private(set) var exportResult: LocalRunRecord?
    @Published var deviceID = "iphone"
    @Published var selectedCustomDevice: SimulatorCustomDevicePreset?
    @Published private(set) var customDevicePresets: [SimulatorCustomDevicePreset] = []
    @Published var landscapeViewport = false
    @Published var zoom = 85
    @Published private(set) var targetRevision = 0
    var targets: SimulatorTargets { SimulatorTargets(root: root, fingerprint: directoryFingerprint) }
    var device: SimulatorDevice {
        SimulatorDevice(pad: deviceID == "ipad", landscape: landscapeViewport, custom: selectedCustomDevice, zoom: zoom)
    }
    struct PanelRequest {
        let action: String
        let isCurrent: @MainActor () -> Bool
    }
    var pendingRequest: PanelRequest?

    var workspaceIsCurrent: Bool {
        !closed && (try? BotWorkspace.directoryFingerprint(root)) == directoryFingerprint
    }
    weak var previewView: UIView?
    private var attachmentObserver: NSObjectProtocol?
    private(set) var previewID: String?
    private(set) var nativeID: String?
    private let registry = LocalRunSessionRegistry.shared

    var componentScopeProjectKey: String? {
        workspaceMode == .project ? ProjectLayout.projectID(for: root) : nil
    }
    @Published private(set) var entries: [SimulatorEntry] = []
    @Published var selectedEntryID: String = ""
    @Published private(set) var scanning = false
    @Published private(set) var isPreviewRunning = false
    @Published private(set) var renderedSnapshot: SimRenderedSnapshot?
    @Published private(set) var previewFrameworkLabel = ""
    @Published private(set) var diagnostics: [SimulatorDiagnostic] = []
    @Published private(set) var consoleLogs: [String] = []
    @Published private(set) var statusBanner: String?
    @Published private(set) var errorBanner: String?

    // Native build (typecheck / link / unsigned or signed IPA export) state — strictly separated from interactive preview
    @Published private(set) var activeNativeOp: NativeOperation?
    @Published private(set) var nativeBuildLog = ""
    @Published private(set) var lastExportedArtifact: String?
    @Published private(set) var lastSignedExportSummary: String?

    // Per-project auto-signing configuration, provisioning profiles & preflight report
    @Published var signingConfig: ProjectSigningConfig
    @Published private(set) var availableProfiles: [ProvisioningProfileMetadata] = []
    @Published private(set) var signingPreflight: SigningPreflightReport

    // Pure on-device native pipeline state (zero Mac / remote dependency; strictly separated from interactive preview)
    @Published private(set) var activeLocalRun: LocalRunRecord?
    @Published private(set) var localPipelineBusy = false
    @Published private(set) var localPipelineLogs = ""

    // Phase 3 LiveProcess native Guest runtime state (mutually exclusive with interactive preview)
    @Published private(set) var activeGuestSession: GuestActiveSession?
    @Published private(set) var guestStage: GuestLaunchStage = .idle
    @Published private(set) var guestLogs = ""
    @Published private(set) var guestLastExitCode: Int32?
    @Published private(set) var liveProcessPreflight: GuestRuntimePreflight?
    private var lastGuestSource: GuestActiveSession.OriginSource?

    // Real environment & capability check (including P12 signing certificate status)
    @Published private(set) var capabilityReport: SimulatorCapabilityReport

    private let runtimeService = LocalAppRuntimeService()
    private var guestRunner = GuestNativeRunner()
    private var selectedArchiveDigest: String?
    private var previewSession: SimulatorSession?
    private var scanTask: Task<Void, Never>?
    private var buildTask: Task<Void, Never>?
    private var localPipelineTask: Task<Void, Never>?
    private var guestLaunchTask: Task<Void, Never>?
    private var closed = false

    var isNativeAppRunning: Bool { activeGuestSession != nil && guestStage.isRunning }
    var isNativeLaunching: Bool { guestStage.isBusy }
    var nativeRunProgress: Int { guestStage.pipelineStepIndex }
    var isBuilding: Bool { activeNativeOp != nil || localPipelineBusy || isNativeLaunching }

    var canonicalRootPath: String {
        root.standardizedFileURL.resolvingSymlinksInPath().path
    }

    var selectedEntry: SimulatorEntry? {
        entries.first { $0.id == selectedEntryID }
    }

    var rightPaneState: SplitRightPaneState {
        .simulator(
            rootPath: canonicalRootPath,
            fingerprint: directoryFingerprint,
            mode: workspaceMode,
            scopeTitle: scopeTitle,
            building: isBuilding
        )
    }

    init(
        root: URL,
        directoryFingerprint: String,
        workspaceMode: Workspace.Mode,
        scopeTitle: String,
        branchTitle: String? = nil,
        ownerBotID: String? = nil
    ) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        self.directoryFingerprint = directoryFingerprint
        self.workspaceMode = workspaceMode
        self.scopeTitle = scopeTitle
        self.branchTitle = branchTitle
        self.ownerBotID = ownerBotID
        let cap = SimulatorCapabilityReport.inspect()
        self.capabilityReport = cap
        let key = ProjectLayout.stableSigningKey(for: self.root)
        let profiles = ProvisioningProfileStore.shared.list()
        let cfg = ProjectSigningStore.shared.resolved(workspaceRoot: self.root, status: cap.signingStatus, profiles: profiles)
        let detectedBundle = (try? Workspace(self.root, mode: workspaceMode))
            .map { SigningPreflightValidator.detectProjectBundleID(workspace: $0, folder: ".") }
            ?? SigningPreflightValidator.defaultBundleID
        self.signingConfig = cfg
        self.availableProfiles = profiles
        self.signingPreflight = SigningPreflightValidator.validate(
            projectKey: key,
            config: cfg,
            detectedBundleID: detectedBundle,
            certificateStatus: cap.signingStatus,
            profiles: profiles
        )
        self.activeLocalRun = LocalRunSessionRegistry.shared.latestRecord(workspaceRoot: self.root)
        self.customDevicePresets = ComponentWorkspaceBridge.simulatorDevicePresets(
            projectKey: workspaceMode == .project ? ProjectLayout.projectID(for: self.root) : nil,
            botID: ownerBotID
        )
        attachmentObserver = NotificationCenter.default.addObserver(
            forName: .guestSceneAttachment, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated { self?.handleAttachment(note) }
        }
        scanEntries()
    }

    func handleRuntime(_ command: [String: String], workspace: Workspace, caller: SimulatorCallScope,
                       isCurrent: @escaping @MainActor () -> Bool) async throws -> String {
        try Task.checkCancellation()
        guard isCurrent() else { throw Failure("原会话已变化，未执行模拟器请求。") }
        guard !closed, workspace.mode == .project, workspaceMode == workspace.mode, workspace.root.path == canonicalRootPath,
              try BotWorkspace.directoryFingerprint(root) == directoryFingerprint else { throw Failure("前台项目不匹配。") }
        let action = command["action"] ?? ""
        let listedCopies = caller.listing(in: id)
        let turn = caller.turn
        let runID = command["run_id"] ?? ""
        func status() -> Object {
            var result: Object = [
                "action": action, "panel_open": true, "device": deviceID,
                "orientation": landscapeViewport ? "landscape" : "portrait",
                "zoom": zoom, "width_pt": device.width, "height_pt": device.height,
                "entry_id": selectedEntryID, "preview_running": isPreviewRunning,
                "install_mode": targets.installMode == .local ? "local" : "remote",
                "guest_stage": guestStage.displayTitle, "native_automation": false,
                "window_mounted": NSNull() // The host no longer probes the window.
            ]
            result["mode"] = isPreviewRunning ? "interactive_preview" : (nativeID == nil ? "idle" : "native_run")
            result["launched_native_binary"] = false
            if let id = previewID ?? nativeID {
                result["run_id"] = id
                if let record = try? registry.record(runID: id, workspaceRoot: root) {
                    result["stage"] = record.stage.rawValue
                    result["log_bytes"] = record.logs.utf8.count
                    result["launched_native_binary"] = record.launchedNativeBinary && record.sceneActivated &&
                        (record.guestPID ?? 0) > 0 && record.guestSessionID == activeGuestSession?.sessionID &&
                        activeGuestSession.map { LiveProcessBridgeBackend.shared.isRunning(sessionID: $0.sessionID) } == true
                    if record.action == "ipa_run_request" { result["ipa_id"] = record.targetPath }
                    if let error = record.error { result["error"] = GuestDiagnostic.clean(error, workspace: root) }
                }
            }
            if result["error"] == nil, let errorBanner { result["error"] = GuestDiagnostic.clean(errorBanner, workspace: root) }
            return result
        }
        func present(_ sheet: Detail) throws -> String {
            guard detail == nil else { throw Failure("已有面板，请先由用户完成或取消。") }
            pendingRequest = PanelRequest(action:action, isCurrent:isCurrent)
            detail = sheet
            return try json(["action": action, "status": "requested", "requires_user_interaction": action != "ipa_manage", "installed": false, "launched": false] as Object)
        }
        switch action {
        case "native_run":
            let path = command["path"] ?? "."
            _ = try workspace.url(path)
            let result = try await runSource(path: path, stage: command["stage"] ?? "auto",
                                             sdk: command["sdk"] == "" ? nil : command["sdk"])
            return try json(result.toObject())
        case "panel_open", "panel_status": break
        case "preview_list", "preview_upsert", "preview_remove", "ipa_test_list", "ipa_test_upsert", "ipa_test_remove",
             "ipa_install_list", "ipa_install_upsert", "ipa_install_remove", "install_mode":
            if action == "install_mode", detail != nil || LocalIPAInstaller.shared.active {
                throw Failure("请先关闭当前面板或结束正在进行的安装。")
            }
            return try await targets.perform(command, in: workspace, turn: turn, grant: listedCopies,
                                             didChange: { self.targetRevision += 1 },
                                             isCurrent: { isCurrent() && self.workspaceIsCurrent })
        case "device_list":
            var devices: [Object] = [["id":"iphone", "width_pt":402, "height_pt":874],
                                     ["id":"ipad", "width_pt":1194, "height_pt":834]]
            devices += customDevicePresets.map { ["id":$0.id, "name":$0.name, "width_pt":$0.widthPt, "height_pt":$0.heightPt, "scale":$0.scale] as Object }
            return try json(["devices": devices, "current": deviceID] as Object)
        case "device_set":
            let id = command["device"] ?? deviceID
            let custom = customDevicePresets.first { $0.id == id }
            let percent = Int(command["zoom"] ?? String(zoom)) ?? 0
            let orientation = command["orientation"]
            guard id == "iphone" || id == "ipad" || custom != nil, (25...100).contains(percent),
                  orientation == nil || orientation == "portrait" || orientation == "landscape" else {
                throw Failure("请先用 device_list 核对机型，方向为 portrait 或 landscape，缩放 25–100。")
            }
            if id != deviceID { landscapeViewport = id == "ipad" || custom?.isPadFamily == true }
            deviceID = id
            selectedCustomDevice = custom
            zoom = percent
            if let orientation { landscapeViewport = orientation == "landscape" }
        case "entry_select", "preview_run", "preview_rerun":
            guard !isBuilding else { throw Failure("请先停止当前构建。") }
            if action == "preview_rerun", let requested = command["run_id"], requested != previewID {
                throw Failure("预览会话不匹配。")
            }
            scanTask?.cancel()
            let found = try await SimulatorScanner.pages(in: workspace)
            try Task.checkCancellation()
            guard isCurrent(), workspaceIsCurrent, !isBuilding else { throw Failure("当前项目或会话已变化。") }
            entries = found
            let id = command["entry_id"] ?? selectedEntryID
            guard let entry = entries.first(where: { $0.id == id }), action != "entry_select" || command["entry_id"] != nil else {
                throw Failure("未找到项目入口，请刷新 capabilities。")
            }
            selectEntry(entry.id)
            if action != "entry_select" {
                if activeGuestSession != nil { await stopNativeApp(silent: true) }
                runPreview()
                if !isPreviewRunning, let failed = registry.latestRecord(workspaceRoot: root) { return try json(failed.toObject()) }
            }
        case "ipa_list":
            let copies = try await IPAContainerStore.shared.list(in: workspace)
            try Task.checkCancellation()
            guard isCurrent(), workspaceIsCurrent else { throw Failure("项目或会话已变化。") }
            caller.listed(Dictionary(uniqueKeysWithValues: copies.map { ($0.id, $0.sha256) }), in: id)
            return try json(["copies": copies.map { ["ipa_id": $0.id.uuidString, "name": GuestDiagnostic.clean($0.name),
                "bundle_id": $0.bundleID, "version": $0.version, "build": $0.build, "sha256": $0.sha256] }])
        case "ipa_run_request":
            guard let id = UUID(uuidString: command["ipa_id"] ?? ""), listedCopies?.turn == turn,
                  let item = try await IPAContainerStore.shared.list(in:workspace).first(where: { $0.id == id }),
                  listedCopies?.matches(turn:turn,id:id,digest:item.sha256) == true,
                  isCurrent(), workspaceIsCurrent, detail == nil, !isBuilding, LiveProcessProbe.isCompiledIn else {
                throw Failure("请先在本轮调用 ipa_list，核对当前项目副本和 LiveProcess，并确认没有打开的面板或进行中的构建。")
            }
            try Task.checkCancellation()
            let target = try SimulatorTargets.Test(name: "IPA", copy: item, bundleID: item.bundleID, sha256: item.sha256)
            let checked = try await IPAContainerStore.shared.verifiedTest(target, in: workspace)
            try Task.checkCancellation()
            guard isCurrent(), workspaceIsCurrent, detail == nil, !isBuilding else { throw Failure("当前项目或会话已变化。") }
            if activeGuestSession?.containerID != id || selectedArchiveDigest != checked.sha256 { launchIPAContainer(checked) }
            return try json(status())
        case "ipa_manage", "import_request": return try present(.library)
        case "signing_config": return try present(.signing)
        case "save_request", "share_request", "install_request":
            let record = try registry.record(runID: runID, workspaceRoot: root)
            guard detail == nil, record.ok, record.stage == .completed, record.artifactPath != nil,
                  record.mode == .signedExport || record.mode == .unsignedExport,
                  action != "install_request" || (record.mode == .signedExport && record.signed && record.signingVerified) else {
                throw Failure("需本项目已完成的导出记录，安装还需已签名并独立验签。")
            }
            exportResult = record
            return try present(.signing)
        default:
            guard !runID.isEmpty, runID == previewID, isPreviewRunning, activeGuestSession == nil,
                  let renderedSnapshot, try registry.record(runID: runID, workspaceRoot: root).ok else {
                throw Failure("仅支持当前项目正在运行的交互预览，请提供其 run_id。LiveProcess 不支持自动注入或截屏。")
            }
            let model = SimulatorInspection(renderedSnapshot)
            let target = command["target"] ?? ""
            switch action {
            case "preview_stop": stopPreview()
            case "preview_inspect":
                func clean(_ value: String) -> String { String(NativeRunRedactor.redact(value, workspaceRoot: root).prefix(512)) }
                return try json(["run_id": runID, "model_text": model.labels.prefix(120).map(clean),
                                 "buttons": model.buttons.mapValues(clean), "inputs": model.inputs.mapValues(clean)] as Object)
            case "preview_tap":
                guard model.buttons[target] != nil else { throw Failure("按钮不可用，请重新检查预览。") }
                tapButton(actionID: target)
            case "preview_input":
                guard model.inputs[target] != nil, let text = command["text"], text.count <= 2048 else { throw Failure("需要可编辑的非密码字段和不超过 2048 字的输入。") }
                setText(bindingKey: target, value: text)
            case "preview_wait":
                guard let expected = command["text"], !expected.isEmpty else { throw Failure("需要等待的文本。") }
                let millis = min(5000, max(0, Int(command["timeout_ms"] ?? "") ?? 1500))
                let deadline = ContinuousClock.now + .milliseconds(millis)
                while let snapshot = self.renderedSnapshot, previewID == runID, !closed {
                    if SimulatorInspection(snapshot).labels.contains(where: { $0.contains(expected) }) {
                        return try json(["matched": true, "run_id": runID] as Object)
                    }
                    if ContinuousClock.now >= deadline { break }
                    try await Task.sleep(for: .milliseconds(80))
                }
                throw Failure("等待超时或预览已改变。")
            case "preview_screenshot", "preview_swipe":
                guard detail == nil, let view = previewView, view.window?.windowScene?.activationState == .foregroundActive,
                      !view.bounds.isEmpty else { throw Failure("预览尚未挂载到前台窗口。") }
                view.layoutIfNeeded()
                if action == "preview_screenshot" {
                    guard !model.secure else { throw Failure("含密码输入的预览不允许截图。") }
                    let format = UIGraphicsImageRendererFormat()
                    format.scale = 2
                    var rendered = false
                    let png = UIGraphicsImageRenderer(bounds: view.bounds, format: format).pngData { _ in
                        rendered = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
                    }
                    guard rendered else { throw Failure("系统未完成预览截图。") }
                    let file = "Preview-\(UUID().uuidString).png"
                    try png.write(to: workspace.url(file), options: .withoutOverwriting)
                    return try json(["run_id": runID, "path": file, "scope": "preview_content"])
                }
                func scrollView(_ view: UIView) -> UIScrollView? {
                    guard !view.isHidden, view.alpha > 0.01 else { return nil }
                    if let scroll = view as? UIScrollView, scroll.isScrollEnabled, scroll.contentSize.height > scroll.bounds.height { return scroll }
                    for child in view.subviews { if let found = scrollView(child) { return found } }
                    return nil
                }
                guard let scroll = scrollView(view), let direction = command["direction"], ["up","down"].contains(direction) else {
                    throw Failure("仅支持预览内可上下滚动的视图。")
                }
                let maxY = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
                let y = scroll.contentOffset.y + scroll.bounds.height * (direction == "up" ? 0.7 : -0.7)
                let next = min(maxY, max(-scroll.adjustedContentInset.top,y))
                guard abs(next-scroll.contentOffset.y) > 0.5 else { throw Failure("已到滚动边界。") }
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x,y: next), animated: false)
            default: throw Failure("不支持的预览操作。")
            }
        }
        return try json(status())
    }

    func shutdown() {
        closed = true
        if let attachmentObserver { NotificationCenter.default.removeObserver(attachmentObserver) }
        if let nativeID, let run = try? registry.record(runID: nativeID, workspaceRoot: root), run.launched || run.stage.isActive { _ = try? registry.stop(runID: nativeID, workspaceRoot: root) }
        scanTask?.cancel()
        scanTask = nil
        buildTask?.cancel()
        buildTask = nil
        localPipelineTask?.cancel()
        localPipelineTask = nil
        guestLaunchTask?.cancel()
        guestLaunchTask = nil
        if let sid = activeGuestSession?.sessionID {
            LiveProcessBridgeBackend.shared.terminate(sessionID: sid)
        }
        let runner = guestRunner
        Task { await runner.stopActiveSession(quiet: true) }
        activeGuestSession = nil
        guestStage = .idle
        if let run = activeLocalRun, run.stage.isActive {
            _ = try? LocalRunSessionRegistry.shared.stop(runID: run.id, workspaceRoot: root)
        }
        activeNativeOp = nil
        localPipelineBusy = false
        stopPreview(silent: true)
    }

    private var refreshGeneration = 0

    func refreshCapabilities() {
        refreshGeneration += 1
        let generation = refreshGeneration
        let rootURL = root
        let mode = workspaceMode
        let folderPath = selectedEntry?.folderPath ?? "."
        let key = ProjectLayout.stableSigningKey(for: root)
        let compProjectKey = componentScopeProjectKey
        let compBotID = ownerBotID
        let runner = guestRunner
        Task.detached(priority: .userInitiated) {
            let report = SimulatorCapabilityReport.inspect()
            let profiles = ProvisioningProfileStore.shared.list()
            let cfg = ProjectSigningStore.shared.resolved(workspaceRoot: rootURL, status: report.signingStatus, profiles: profiles)
            let detected = (try? Workspace(rootURL, mode: mode))
                .map { SigningPreflightValidator.detectProjectBundleID(workspace: $0, folder: folderPath) }
                ?? SigningPreflightValidator.defaultBundleID
            let preflight = SigningPreflightValidator.validate(
                projectKey: key,
                config: cfg,
                detectedBundleID: detected,
                certificateStatus: report.signingStatus,
                profiles: profiles,
                trustCheck: SigningCertificateManager.makeDefault().signingTrustCheck(status: report.signingStatus)
            )
            let lpPreflight = await runner.preflight()
            let latest = LocalRunSessionRegistry.shared.latestRecord(workspaceRoot: rootURL)
            let customDevices = ComponentWorkspaceBridge.simulatorDevicePresets(
                projectKey: compProjectKey,
                botID: compBotID
            )
            await MainActor.run { [weak self] in
                guard let self, !self.closed, self.refreshGeneration == generation else { return }
                self.capabilityReport = report
                self.availableProfiles = profiles
                self.signingConfig = cfg
                self.signingPreflight = preflight
                self.liveProcessPreflight = lpPreflight
                self.customDevicePresets = customDevices
                if let selected = self.selectedCustomDevice,
                   !customDevices.contains(where: { $0.id == selected.id }) {
                    self.selectedCustomDevice = nil
                    self.deviceID = "iphone"
                }
                if let active = self.activeGuestSession, self.guestStage.isRunning,
                   !LiveProcessBridgeBackend.shared.isRunning(sessionID: active.sessionID) {
                    // Keep the session identity until the exit callback delivers
                    // its actual code and redacted loader diagnostics.
                    self.guestStage = .failed("进程已结束，等待退出诊断。")
                }
                if let latest {
                    self.activeLocalRun = latest
                    if !latest.logs.isEmpty { self.localPipelineLogs = latest.logs }
                }
            }
        }
    }

    // MARK: - Phase 3 LiveProcess Guest Native Execution (Entry A & Entry B)

    private func handleGuestRunnerEvent(_ event: GuestRunnerEvent) {
        guard !closed else { return }
        switch event {
        case .stageChanged(let next):
            if case .failed(let reason) = next { errorBanner = GuestDiagnostic.clean(reason, workspace: root) }
            guestStage = next
        case .logAppended(let chunk):
            if let nativeID, let stored = try? registry.record(runID: nativeID, workspaceRoot: root) {
                guestLogs = stored.logs
            } else {
                guestLogs += GuestDiagnostic.clean(chunk, workspace: root) + "\n"
            }
            if guestLogs.count > 64_000 {
                guestLogs = String(guestLogs.suffix(48_000))
            }
        case .sessionStarted(let session):
            guard activeGuestSession?.sessionID == session.sessionID else { return }
            activeGuestSession = session
            lastGuestSource = session.source
            guestLastExitCode = nil
            statusBanner = nil
            errorBanner = nil
        case .sessionExited(let sid, let exitCode, let reason):
            if activeGuestSession?.sessionID == sid {
                activeGuestSession = nil
            }
            guestLastExitCode = exitCode
            guestStage = .exited(code: exitCode)
            if exitCode == 0 {
                statusBanner = reason.isEmpty ? "原生应用已正常退出（退出码 0）。" : reason
            } else {
                errorBanner = "原生应用已退出（退出码 \(exitCode)）：\(reason)"
            }
        }
    }

    /// Entry B: One-click "源码编译 → 打包 → Dylib 化与本机重签 → 直接在分屏拉起".
    func compileAndRunNativeApp() {
        guard !closed, !isBuilding else { return }
        errorBanner = nil
        statusBanner = nil

        guard LiveProcessProbe.isCompiledIn else {
            errorBanner = "当前构建未启用 SAUGER_LIVE_PROCESS，请使用 -LiveProcess（或 -Nyxian -LiveProcess）侧载版本。"
            return
        }
        guard let entry = selectedEntry else {
            errorBanner = "请先选择要编译并原生运行的项目入口。"
            return
        }
        do {
            let liveFP = try BotWorkspace.directoryFingerprint(root)
            guard liveFP == directoryFingerprint else {
                errorBanner = "目录已变化或被替换，已中止一键编译并运行。"
                return
            }
        } catch {
            errorBanner = error.localizedDescription
            return
        }

        detail = nil
        guestLaunchTask = Task { [weak self] in
            guard let self else { return }
            do { _ = try await self.runSource(path: entry.folderPath, stage: "live_process", sdk: entry.kind == .nativeNonUI ? "none" : "iphoneos") }
            catch { self.errorBanner = error.localizedDescription }
        }
    }

    func runSource(path: String, stage: String, sdk: String?) async throws -> LocalRunRecord {
        guard !isBuilding, !closed, try BotWorkspace.directoryFingerprint(root) == directoryFingerprint else {
            throw Failure("项目已变化或已有任务正在运行。")
        }
        if activeGuestSession != nil {
            guestLaunchTask = nil
            await stopNativeApp(silent: true)
        }
        let workspace = try Workspace(root, mode: workspaceMode)
        stopPreview(silent: true)
        detail = nil
        localPipelineBusy = true
        guestStage = .compiling
        guestLastExitCode = nil
        selectedArchiveDigest = nil
        guestLogs = ""
        errorBanner = nil
        defer { localPipelineBusy = false; if activeGuestSession == nil && guestStage.isBusy { guestStage = .idle } }
        let launchedRecord = try await runtimeService.runLocalNativePipeline(
            workspace: workspace, path: path, compileStage: stage, sdk: sdk,
            onLaunchCreated: { [weak self] record in
                guard let self, !self.closed else { return }
                self.nativeID = record.id
                self.activeLocalRun = record
            }
        )
        guard !closed else { throw CancellationError() }
        let result = (try? registry.record(runID: launchedRecord.id, workspaceRoot: root)) ?? launchedRecord
        activeLocalRun = result
        lastGuestSource = .workspaceSource(entryPath: path, sdk: sdk ?? "iphoneos")
        guestLogs = result.logs
        errorBanner = result.error
        if result.stage == .failed { guestStage = .failed(result.error ?? "原生运行失败") }
        if result.launched, let sid = result.guestSessionID, sid == activeGuestSession?.sessionID {
            guestStage = .running
        }
        return result
    }

    /// Entry A: Launches any imported IPA container in LiveProcess (auto-preparing if needed).
    func launchIPAContainer(_ record: IPAContainer) {
        guard !closed, !isBuilding else { return }
        do { try SimulatorTargets.checkBundle(record.bundleID) }
        catch { errorBanner = error.localizedDescription; return }
        errorBanner = nil
        statusBanner = nil

        guard LiveProcessProbe.isCompiledIn else {
            errorBanner = "当前构建未启用 SAUGER_LIVE_PROCESS，无法在容器内直接运行 IPA。"
            return
        }

        guard (try? BotWorkspace.directoryFingerprint(root)) == directoryFingerprint else {
            errorBanner = "项目已变化，请重新打开模拟器。"
            return
        }
        let previousID = nativeID
        let run = registry.create(action: "ipa_run_request", mode: .nativeRun, stage: .preparing,
            workspaceRoot: root, projectName: ProjectLayout.projectID(for: root), targetPath: record.id.uuidString,
            bundleID: record.bundleID, initialLog: "准备运行项目 IPA 副本 \(record.id.uuidString) · SHA-256 \(record.sha256.prefix(12))")
        nativeID = run.id
        activeLocalRun = run
        activeGuestSession = nil
        detail = nil
        stopPreview(silent: true)
        guestLastExitCode = nil
        guestStage = .preparingRuntime
        guestLogs = ""
        selectedArchiveDigest = record.sha256
        lastGuestSource = .ipaContainer(containerID: record.id)

        let rootURL = root
        let mode = workspaceMode
        let runner = GuestNativeRunner()
        guestRunner = runner
        guestLaunchTask?.cancel()
        guestLaunchTask = registry.startGuestLaunch(runID: run.id, workspaceRoot: root, runner: runner, task: Task { @MainActor [weak self] in
            defer {
                if self?.nativeID == run.id {
                    self?.guestLaunchTask = nil
                    self?.refreshCapabilities()
                }
            }
            do {
                let workspace = try Workspace(rootURL, mode: mode)
                let registry = LocalRunSessionRegistry.shared
                if let previousID, let old = try? registry.record(runID: previousID, workspaceRoot: rootURL),
                   old.launched || old.stage.isActive {
                    try await registry.stopAndWait(runID: previousID, workspaceRoot: rootURL)
                }
                try Task.checkCancellation()
                guard self?.nativeID == run.id, self?.closed == false else { throw CancellationError() }
                await runner.setEventSink { [weak self] event in
                    switch event {
                    case .logAppended(let line): registry.appendLog(runID: run.id, workspaceRoot: rootURL, text: line)
                    case .sessionStarted(let session):
                        _ = registry.update(runID: run.id, workspaceRoot: rootURL) { rec in
                            guard rec.stage == .preparing else { return }
                            rec.guestSessionID = session.sessionID
                        }
                    case .sessionExited(let sid, let code, let reason):
                        _ = registry.update(runID: run.id, workspaceRoot: rootURL) { rec in
                            guard rec.stage != .stopped, rec.guestSessionID == sid else { return }
                            rec.stage = code == 0 ? .stopped : .failed
                            rec.launched = false; rec.launchedNativeBinary = false; rec.sceneActivated = false
                            rec.ok = false; rec.error = "进程退出 \(code) \(reason)"
                        }
                    default: break
                    }
                    Task { @MainActor [weak self] in
                        guard let self, self.nativeID == run.id else { return }
                        if case .stageChanged(let stage) = event, stage.isBusy || stage.isRunning {
                            guard let live = try? registry.record(runID: run.id, workspaceRoot: rootURL),
                                  live.stage.isActive || live.launched else { return }
                        }
                        self.handleGuestRunnerEvent(event)
                    }
                }
                let outcome = try await runner.launchContainer(record, in: workspace)
                guard !Task.isCancelled, let self, !self.closed, self.nativeID == run.id,
                      outcome.session.containerID == record.id,
                      self.activeGuestSession?.sessionID == outcome.session.sessionID else {
                    await runner.stopActiveSession(quiet: true)
                    throw CancellationError()
                }
                let completed = registry.update(runID: run.id, workspaceRoot: rootURL) { rec in
                    guard rec.stage == .preparing, rec.guestSessionID == outcome.session.sessionID else { return }
                    rec.stage = .completed; rec.ok = true
                    rec.guestPID = outcome.session.pid; rec.guestSessionID = outcome.session.sessionID
                    rec.launched = true; rec.launchedNativeBinary = true; rec.sceneActivated = outcome.session.sceneActivated
                }
                guard let completed, completed.launched else { return }
                self.activeLocalRun = completed
                self.activeGuestSession = outcome.session
                self.lastGuestSource = outcome.session.source
                self.guestStage = .running
                self.statusBanner = nil
            } catch is CancellationError {
                guard let self, !self.closed, self.nativeID == run.id else { return }
                if let live = try? self.registry.record(runID: run.id, workspaceRoot: rootURL), live.stage.isActive {
                    _ = try? self.registry.stop(runID: run.id, workspaceRoot: rootURL)
                }
                if let finished = try? self.registry.record(runID: run.id, workspaceRoot: rootURL), finished.stage == .failed {
                    self.guestStage = .failed(finished.error ?? "原生进程已退出")
                    self.errorBanner = finished.error
                    self.guestLogs = finished.logs
                } else {
                    self.guestStage = .idle
                    self.statusBanner = "已取消运行 IPA。"
                }
            } catch {
                guard let self, !self.closed, self.nativeID == run.id else { return }
                let reason = GuestDiagnostic.clean(error.localizedDescription, workspace: rootURL)
                self.activeGuestSession = nil
                self.guestStage = .failed(reason)
                self.errorBanner = reason
                self.activeLocalRun = self.registry.update(runID: run.id, workspaceRoot: rootURL) { rec in
                    guard rec.stage != .stopped else { return }
                    rec.stage = .failed
                    rec.error = reason
                    rec.ok = false
                    rec.launched = false
                    rec.launchedNativeBinary = false
                    rec.sceneActivated = false
                    if !rec.logs.contains(reason) { rec.logs += "\n[失败] " + reason }
                }
                self.guestLogs = self.activeLocalRun?.logs ?? reason
            }
        })
    }

    func rerunNativeApp() {
        guard !closed else { return }
        let source = activeGuestSession?.source ?? lastGuestSource
        let rootURL = root
        let mode = workspaceMode
        switch source {
        case .ipaContainer(let containerID):
            Task { @MainActor [weak self] in
                guard let self, !self.closed else { return }
                await self.stopNativeApp(silent: true)
                do {
                    let ws = try Workspace(rootURL, mode: mode)
                    let records = try await IPAContainerStore.shared.list(in: ws)
                    if let target = records.first(where: { $0.id == containerID && $0.sha256 == self.selectedArchiveDigest }) {
                        self.launchIPAContainer(target)
                    } else {
                        self.errorBanner = "原 IPA 副本已变化或不存在，请重新选择。"
                    }
                } catch {
                    self.errorBanner = error.localizedDescription
                }
            }
        case .workspaceSource, .none:
            Task { @MainActor [weak self] in
                guard let self, !self.closed else { return }
                await self.stopNativeApp(silent: true)
                self.compileAndRunNativeApp()
            }
        }
    }

    func stopNativeApp(silent: Bool = false) async {
        let stoppingID = nativeID
        guestLaunchTask?.cancel()
        guestLaunchTask = nil
        if let stoppingID, let run = try? registry.record(runID: stoppingID, workspaceRoot: root),
           run.launched || run.stage.isActive {
            do {
                let stopped = try await registry.stopAndWait(runID: stoppingID, workspaceRoot: root)
                if activeLocalRun?.id == stoppingID { activeLocalRun = stopped }
            } catch {
                if nativeID == stoppingID { errorBanner = error.localizedDescription }
                return
            }
        }
        guard nativeID == stoppingID else { return }
        nativeID = nil
        activeGuestSession = nil
        guestStage = .idle
        if !silent {
            statusBanner = "已停止原生 Guest 应用。"
        }
    }

    func stopNativeAppAction() {
        let stoppingID = nativeID
        Task { @MainActor [weak self] in
            guard self?.nativeID == stoppingID else { return }
            await self?.stopNativeApp(silent: false)
        }
    }

    func setGuestForeground(_ foreground: Bool) {
        guard activeGuestSession != nil else { return }
        if let sid = activeGuestSession?.sessionID {
            LiveProcessBridgeBackend.shared.setForeground(sessionID: sid, foreground: foreground)
        }
    }

    func updateSigningConfig(_ mutate: (inout ProjectSigningConfig) -> Void) {
        var next = signingConfig
        mutate(&next)
        do {
            try ProjectSigningStore.shared.save(next)
            signingConfig = next
            refreshCapabilities()
            errorBanner = nil
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    /// Reports the outcome of the requested local build or runtime stage.
    func runLocalNativePipeline() {
        guard !closed, !isBuilding else { return }
        errorBanner = nil
        statusBanner = nil
        guard let entry = selectedEntry else {
            errorBanner = "请先选择要执行本机编译与签名预检的项目入口。"
            return
        }
        do {
            let liveFP = try BotWorkspace.directoryFingerprint(root)
            guard liveFP == directoryFingerprint else {
                errorBanner = "目录已变化或被替换，已中止本机原生流水线。"
                return
            }
        } catch {
            errorBanner = error.localizedDescription
            return
        }

        let targetPath = entry.folderPath
        let sdkArg = entry.kind == .nativeNonUI ? "none" : "iphoneos"
        localPipelineBusy = true
        localPipelineLogs = "正在本机离线执行签名身份/描述文件预检与 arm64 原生编译（\(targetPath)）…\n"
        let rootURL = root
        let mode = workspaceMode
        let service = runtimeService
        localPipelineTask = Task { @MainActor [weak self] in
            defer {
                self?.localPipelineBusy = false
                self?.localPipelineTask = nil
                self?.refreshCapabilities()
            }
            do {
                let workspace = try Workspace(rootURL, mode: mode)
                let result = try await service.runLocalNativePipeline(
                    workspace: workspace,
                    path: targetPath,
                    compileStage: "auto",
                    sdk: sdkArg
                )
                guard !Task.isCancelled, let self, !self.closed else { return }
                self.activeLocalRun = result
                self.localPipelineLogs = result.logs.isEmpty ? "阶段：\(result.stage.displayTitle)" : result.logs
                if result.signed && result.signingVerified, let artPath = result.artifactPath {
                    let cdShort = result.cdHashSHA256.map { String($0.prefix(16)) + "…" } ?? ""
                    self.lastSignedExportSummary = "已签名且独立验签通过：\(artPath) · CDHash=\(cdShort)"
                }
                if result.stage == .stopped {
                    self.statusBanner = "本机原生流水线已停止。"
                } else if result.stage == .blockedByPlatform {
                    self.statusBanner = result.signed && result.signingVerified
                        ? "本机编译、开发签名与独立验签均已通过（已产出已签名 IPA），按预期止步于 iOS 启动卡点（未伪造已启动）。"
                        : "本机预检与编译已完成（compiled=\(result.compiled ? "是" : "否")），按预期止步于 iOS 启动卡点（未伪造已启动）。"
                } else {
                    self.errorBanner = result.error ?? "本机原生流水线未通过（阶段：\(result.stage.displayTitle)）。"
                }
            } catch is CancellationError {
                guard let self, !self.closed else { return }
                self.localPipelineLogs += "\n[已取消]"
                self.statusBanner = "已取消本机原生流水线。"
            } catch {
                guard let self, !self.closed else { return }
                self.localPipelineLogs += "\n[失败] " + error.localizedDescription
                self.errorBanner = error.localizedDescription
            }
        }
    }

    func refreshLocalRunStatus() {
        guard !closed else { return }
        if let run = activeLocalRun,
           let latest = try? LocalRunSessionRegistry.shared.record(runID: run.id, workspaceRoot: root) {
            activeLocalRun = latest
            if !latest.logs.isEmpty { localPipelineLogs = latest.logs }
            statusBanner = "本机任务状态：\(latest.stage.displayTitle) · 编译=\(latest.compiled ? "成功" : "未完成") · 已启动原生=\(latest.launchedNativeBinary ? "是" : "否")"
        } else if let latest = LocalRunSessionRegistry.shared.latestRecord(workspaceRoot: root) {
            activeLocalRun = latest
            if !latest.logs.isEmpty { localPipelineLogs = latest.logs }
            statusBanner = "本机任务状态：\(latest.stage.displayTitle)"
        } else {
            statusBanner = "当前工作区尚无本机原生任务记录。"
        }
    }

    func stopLocalRun() {
        guard !closed else { return }
        buildTask?.cancel()
        localPipelineTask?.cancel()
        guestLaunchTask?.cancel()
        if activeGuestSession != nil || isNativeLaunching {
            stopNativeAppAction()
            return
        }
        if let run = activeLocalRun {
            if let stopped = try? LocalRunSessionRegistry.shared.stop(runID: run.id, workspaceRoot: root) {
                activeLocalRun = stopped
                localPipelineLogs = stopped.logs
            }
        }
        statusBanner = "已停止当前本机任务。"
    }

    /// Scans the active workspace read-only to discover SwiftUI / UIKit / native entries.
    /// Never auto-executes external or workspace source files.
    func scanEntries() {
        guard !closed else { return }
        scanTask?.cancel()
        scanning = true
        let rootURL = root
        let mode = workspaceMode
        let expectedFP = directoryFingerprint
        let previousID = selectedEntryID
        scanTask = Task { @MainActor [weak self] in
            defer { self?.scanning = false }
            do {
                let found = try await Task.detached(priority: .userInitiated) {
                    let liveFP = try BotWorkspace.directoryFingerprint(rootURL)
                    guard liveFP == expectedFP else {
                        throw Failure("目标目录已变化或被替换，请关闭并重新打开模拟器。")
                    }
                    let workspace = try Workspace(rootURL, mode: mode)
                    return try SimulatorScanner.scan(workspace: workspace, includePages: true)
                }.value
                guard !Task.isCancelled, let self, !self.closed else { return }
                self.entries = found
                if found.contains(where: { $0.id == previousID }) {
                    self.selectedEntryID = previousID
                } else {
                    self.selectedEntryID = found.first?.id ?? ""
                }
                self.refreshCapabilities()
                if self.nativeID == nil { self.errorBanner = nil }
            } catch is CancellationError {
                return
            } catch {
                guard let self, !self.closed, self.nativeID == nil else { return }
                self.errorBanner = GuestDiagnostic.clean(error.localizedDescription, workspace: self.root)
            }
        }
    }

    func handleAttachment(_ event: Notification) {
        guard !closed, let session = event.object as? GuestActiveSession,
              event.userInfo?["root"] as? String == canonicalRootPath else { return }
        switch event.userInfo?["state"] as? String {
        case "attach":
            guard activeGuestSession?.sessionID != session.sessionID, let nativeID,
                  let run = try? registry.record(runID: nativeID, workspaceRoot: root),
                  run.stage.isActive, (try? BotWorkspace.directoryFingerprint(root)) == directoryFingerprint else { return }
            switch session.source {
            case .ipaContainer(let id):
                guard run.action == "ipa_run_request", run.targetPath == id.uuidString, session.containerID == id else { return }
            case .workspaceSource(let entryPath, _):
                guard run.action == "native_run", run.targetPath == entryPath else { return }
            }
            detail = nil
            stopPreview(silent: true)
            activeGuestSession = session
            guestStage = .activatingScene
            statusBanner = nil
        case "stopped", "exited", "failed":
            guard activeGuestSession?.sessionID == session.sessionID else { return }
            activeGuestSession = nil
            statusBanner = nil
            let state = event.userInfo?["state"] as? String
            if state == "stopped" {
                guestStage = .idle
            } else if state == "exited", let nativeID,
                      let rec = try? registry.record(runID: nativeID, workspaceRoot: root),
                      rec.guestSessionID == session.sessionID {
                guestLogs = rec.logs
                activeLocalRun = rec
                if rec.stage == .failed {
                    errorBanner = rec.error
                    guestStage = .failed(rec.error ?? "原生进程退出")
                } else {
                    guestStage = .idle
                }
            }
            // A launch failure's actual cause is delivered by the runner.
        default: break
        }
    }

    func selectEntry(_ id: String) {
        guard selectedEntryID != id else { return }
        selectedEntryID = id
        exportResult = nil
        refreshCapabilities()
        if isPreviewRunning {
            stopPreview(silent: true)
            statusBanner = "已切换入口，请在「交互预览」中选择页面。"
        }
    }

    func choosePage(_ page: SimulatorTargets.Page) async throws {
        guard detail == .pages, workspaceIsCurrent, !isBuilding else { throw Failure("请确认当前项目并等待构建结束。") }
        let workspace = try Workspace(root, mode: workspaceMode)
        let found = try await SimulatorScanner.pages(in: workspace)
        try Task.checkCancellation()
        guard detail == .pages, workspaceIsCurrent, !isBuilding, try targets.pages().contains(page) else {
            throw Failure("项目或页面已变化，请重新选择。")
        }
        let entry = try page.resolve(in: found)
        if activeGuestSession != nil { await stopNativeApp(silent: true) }
        try Task.checkCancellation()
        guard detail == .pages, workspaceIsCurrent, !isBuilding, try targets.pages().contains(page) else {
            throw Failure("项目或页面已变化，请重新选择。")
        }
        scanTask?.cancel()
        entries = found
        selectEntry(entry.id)
        runPreview()
        guard isPreviewRunning else { throw Failure(errorBanner ?? "无法预览所选页面。") }
        detail = nil
    }

    func chooseTest(_ test: SimulatorTargets.Test) async throws {
        guard detail == .tests, workspaceIsCurrent, !isBuilding else { throw Failure("请确认当前项目并等待构建结束。") }
        guard LiveProcessProbe.isCompiledIn else { throw Failure("当前构建未启用 LiveProcess，不能测试 IPA。") }
        let workspace = try Workspace(root, mode: workspaceMode)
        let copy = try await IPAContainerStore.shared.verifiedTest(test, in: workspace)
        try Task.checkCancellation()
        guard detail == .tests, workspaceIsCurrent, !isBuilding, try targets.tests().contains(test) else {
            throw Failure("项目或测试清单已变化，请重新选择。")
        }
        launchIPAContainer(copy)
    }

    // MARK: - Interactive Preview Lifecycle (Run / Stop / Rerun)

    func runPreview() {
        guard !closed else { return }
        errorBanner = nil
        statusBanner = nil
        if activeGuestSession != nil || isNativeLaunching {
            Task { @MainActor [weak self] in
                await self?.stopNativeApp(silent: true)
                self?.runPreview()
            }
            return
        }
        nativeID = nil
        guestStage = .idle
        guard let entry = selectedEntry else {
            errorBanner = "当前工作区未发现可预览的 SwiftUI 或 UIKit 项目。你可以先创建 SwiftUI/UIKit 文件，然后点刷新扫描。"
            return
        }
        stopPreview(silent: true)
        let run = registry.create(action: "preview_run", mode: .interactivePreview, stage: .preparing,
                                  workspaceRoot: root, projectName: ProjectLayout.projectID(for: root),
                                  targetPath: entry.entryFile, bundleID: "", initialLog: "解析 \(entry.entryFile)")
        defer {
            let messages = diagnostics.map { $0.message } + consoleLogs
            _ = registry.update(runID: run.id, workspaceRoot: root) { rec in
                rec.ok = isPreviewRunning
                rec.stage = isPreviewRunning ? .completed : .failed
                rec.error = errorBanner
                rec.logs += "\n" + messages.joined(separator: "\n")
            }
            if isPreviewRunning {
                previewID = run.id
                registry.registerCancelHandler(runID: run.id, workspaceRoot: root) { [weak self] in
                    Task { @MainActor [weak self] in
                        if self?.previewID == run.id { self?.stopPreview(silent: true) }
                    }
                }
            }
        }
        guard entry.supportsInteractivePreview else {
            diagnostics = [SimulatorDiagnostic(
                severity: .warning,
                file: (entry.entryFile as NSString).lastPathComponent,
                line: 1,
                message: "「\(entry.displayName)」是 \(entry.kind.displayTitle)，没有 SwiftUI / UIKit 界面入口，无法进行交互预览。可在签名与导出面板导出未签名 IPA。"
            )]
            errorBanner = "当前入口为非 UI 原生源码，无法启动界面交互预览；可使用原生检查或导出未签名 IPA。"
            isPreviewRunning = false
            renderedSnapshot = nil
            return
        }
        do {
            let liveFP = try BotWorkspace.directoryFingerprint(root)
            guard liveFP == directoryFingerprint else {
                errorBanner = "目录已变化或被替换，未执行代码，请关闭并重新打开模拟器。"
                return
            }
            let workspace = try Workspace(root, mode: workspaceMode)
            let session = try SimulatorSession(workspace: workspace, entry: entry)
            previewSession = session
            diagnostics = session.diagnostics
            consoleLogs = session.consoleLogs
            previewFrameworkLabel = session.frameworkTitle
            if session.hasErrors {
                isPreviewRunning = false
                renderedSnapshot = nil
                errorBanner = "解析失败，请查看「日志」中的错误详情后修改代码重跑。"
            } else {
                renderedSnapshot = session.snapshot
                isPreviewRunning = true
                let warnCount = diagnostics.filter { $0.severity == .warning }.count
                statusBanner = warnCount > 0
                    ? "\(session.frameworkTitle)已启动（含 \(warnCount) 条兼容性提示，可在日志查看）"
                    : "\(session.frameworkTitle)已启动 · \(session.entryName)"
            }
        } catch {
            isPreviewRunning = false
            renderedSnapshot = nil
            previewSession = nil
            errorBanner = error.localizedDescription
            appendLog("[错误] " + error.localizedDescription)
        }
    }

    func stopPreview(silent: Bool = false) {
        if let previewID, (try? registry.record(runID: previewID, workspaceRoot: root))?.stage != .stopped {
            _ = try? registry.stop(runID: previewID, workspaceRoot: root)
        }
        previewID = nil
        previewView = nil
        previewSession = nil
        renderedSnapshot = nil
        isPreviewRunning = false
        previewFrameworkLabel = ""
        if !silent {
            statusBanner = "交互预览已停止。"
            appendLog("[模拟器] 交互预览已停止")
        }
    }

    // MARK: - Live Interaction Dispatch

    func tapButton(actionID: String) {
        guard let session = previewSession, isPreviewRunning else { return }
        session.tapButton(actionID: actionID)
        syncFromPreviewSession(session)
    }

    func setText(bindingKey: String, value: String) {
        guard let session = previewSession, isPreviewRunning else { return }
        session.setText(bindingKey: bindingKey, value: value)
        syncFromPreviewSession(session)
    }

    func setBool(bindingKey: String, value: Bool) {
        guard let session = previewSession, isPreviewRunning else { return }
        session.setBool(bindingKey: bindingKey, value: value)
        syncFromPreviewSession(session)
    }

    func setDouble(bindingKey: String, value: Double) {
        guard let session = previewSession, isPreviewRunning else { return }
        session.setDouble(bindingKey: bindingKey, value: value)
        syncFromPreviewSession(session)
    }

    func setSelection(bindingKey: String, value: String) {
        guard let session = previewSession, isPreviewRunning else { return }
        session.setSelection(bindingKey: bindingKey, value: value)
        syncFromPreviewSession(session)
    }

    func loadWorkspaceImage(relativePath: String) -> UIImage? {
        guard let ws = try? Workspace(root, mode: workspaceMode),
              let url = try? ws.url(relativePath),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.intValue, size <= 4 * 1024 * 1024,
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return UIImage(data: data)
    }

    func clearLogs() {
        previewSession?.clearLogs()
        consoleLogs.removeAll()
        nativeBuildLog = ""
        localPipelineLogs = ""
        guestLogs = ""
        guestLastExitCode = nil
    }

    private func syncFromPreviewSession(_ session: SimulatorSession) {
        if let previewID {
            for line in session.consoleLogs.dropFirst(consoleLogs.count) {
                registry.appendLog(runID: previewID, workspaceRoot: root, text: line)
            }
        }
        renderedSnapshot = session.snapshot
        diagnostics = session.diagnostics
        consoleLogs = session.consoleLogs
    }

    private func appendLog(_ line: String) {
        if consoleLogs.count >= 200 { consoleLogs.removeFirst() }
        consoleLogs.append(line)
    }

    // MARK: - Native Compile Check & Unsigned IPA Export (Strictly Separated)

    func runNativeOperation(_ op: NativeOperation) {
        guard !closed, !isBuilding else { return }
        errorBanner = nil
        statusBanner = nil
        let targetPath: String
        let sdkArg: String?
        if op == .probe {
            targetPath = "."
            sdkArg = nil
        } else {
            guard let entry = selectedEntry else {
                errorBanner = "请先选择要执行原生检查或打包的项目入口。"
                return
            }
            targetPath = entry.folderPath
            sdkArg = entry.kind == .nativeNonUI ? "none" : "iphoneos"
        }

        do {
            let liveFP = try BotWorkspace.directoryFingerprint(root)
            guard liveFP == directoryFingerprint else {
                errorBanner = "目录已变化或被替换，已中止原生操作。"
                return
            }
        } catch {
            errorBanner = error.localizedDescription
            return
        }

        activeNativeOp = op
        nativeBuildLog = "正在执行「\(op.rawValue)」(\(targetPath))…\n"
        if op == .package || op == .packageSigned {
            exportResult = nil
        }

        let rootURL = root
        let mode = workspaceMode
        let service = runtimeService
        buildTask = Task { @MainActor [weak self] in
            defer {
                self?.activeNativeOp = nil
                self?.buildTask = nil
                self?.refreshCapabilities()
            }
            do {
                let workspace = try Workspace(rootURL, mode: mode)
                switch op {
                case .probe:
                    let output = try await NativeBuild.run(["action": "probe", "path": "."], workspace: workspace)
                    guard !Task.isCancelled, let self, !self.closed else { return }
                    self.nativeBuildLog = output
                    if output.hasPrefix("exit_code=0") {
                        self.statusBanner = "\(op.rawValue)完成。"
                    } else {
                        self.errorBanner = "\(op.rawValue)未通过，请查看日志诊断。"
                    }
                case .typecheck, .link:
                    let stage = op == .typecheck ? "typecheck" : "link"
                    let rec = try await service.runNativeCompile(workspace: workspace, path: targetPath, stage: stage, sdk: sdkArg)
                    guard !Task.isCancelled, let self, !self.closed else { return }
                    self.activeLocalRun = rec
                    self.nativeBuildLog = rec.logs
                    if rec.ok {
                        self.statusBanner = "\(op.rawValue)完成（run_id=\(rec.id)）。"
                    } else if rec.stage == .stopped {
                        self.statusBanner = "已停止\(op.rawValue)。"
                    } else {
                        self.errorBanner = rec.error ?? "\(op.rawValue)未通过，请查看日志诊断。"
                    }
                case .package:
                    let rec = try await service.exportUnsignedIPA(workspace: workspace, path: targetPath, sdk: sdkArg)
                    guard !Task.isCancelled, let self, !self.closed else { return }
                    self.activeLocalRun = rec
                    self.nativeBuildLog = rec.logs
                    if rec.ok {
                        self.exportResult = rec
                        if let artPath = rec.artifactPath {
                            self.lastExportedArtifact = "artifact=\(artPath)" + (rec.artifactSHA256.map { " SHA256=\($0)" } ?? "")
                        }
                        self.statusBanner = "已导出未签名 IPA（未签名且不会在 Sauger 内直接启动该二进制）。"
                    } else if rec.stage == .stopped {
                        self.statusBanner = "已停止导出未签名 IPA。"
                    } else {
                        self.errorBanner = rec.error ?? "\(op.rawValue)未通过，请查看日志诊断。"
                    }
                case .packageSigned:
                    let rec = try await service.exportSignedIPA(workspace: workspace, path: targetPath, sdk: sdkArg)
                    guard !Task.isCancelled, let self, !self.closed else { return }
                    self.activeLocalRun = rec
                    self.nativeBuildLog = rec.logs
                    if rec.ok && rec.signed && rec.signingVerified {
                        self.exportResult = rec
                        let artPath = rec.artifactPath ?? ""
                        let cdShort = rec.cdHashSHA256.map { String($0.prefix(16)) + "…" } ?? ""
                        self.lastSignedExportSummary = "已签名且独立验签通过：\(artPath) · CDHash=\(cdShort)"
                        self.statusBanner = "已通过本机 Keychain 完成开发签名与独立验签（未在 iOS 内直接安装或启动）。"
                    } else if rec.stage == .stopped {
                        self.statusBanner = "已停止本机签名导出。"
                    } else {
                        self.errorBanner = rec.error ?? "本机开发签名导出未通过，请查看日志诊断。"
                    }
                }
            } catch is CancellationError {
                guard let self, !self.closed else { return }
                self.nativeBuildLog += "\n[已取消]"
                self.statusBanner = "已取消\(op.rawValue)。"
            } catch {
                guard let self, !self.closed else { return }
                self.nativeBuildLog += "\n[失败] " + error.localizedDescription
                self.errorBanner = error.localizedDescription
            }
        }
    }

    func cancelNativeOperation() {
        stopLocalRun()
    }
}

// MARK: - Split Simulator Pane View

struct SplitSimulatorPane: View {
    @ObservedObject var controller: SplitSimulatorController
    @EnvironmentObject private var app: Session
    @State private var showingToolchainSettings = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        SimulatorDeviceView(device: controller.device, native: controller.activeGuestSession != nil) {
            if let session = controller.activeGuestSession {
                GuestSceneHostRepresentable(sessionID: session.sessionID, device: controller.device)
                    .id(session.sessionID)
                    .accessibilityIdentifier("simulator-native-guest-host")
            } else if controller.isPreviewRunning {
                ProjectPreviewHost(controller: controller)
            } else if controller.isNativeLaunching {
                ProgressView(controller.guestStage.displayTitle)
            } else if let error = controller.errorBanner {
                Text(GuestDiagnostic.clean(error)).foregroundStyle(.red).padding()
            }
        } controls: { diameter in
            SimulatorControls(controller: controller, diameter: diameter)
        }
        #if DEBUG && targetEnvironment(simulator)
        // XCUITest supplies a named page in lieu of a model turn. Never run it on open.
        .task {
            if let entry = ProcessInfo.processInfo.environment["SAUGER_TEST_PREVIEW_ENTRY"],
               let workspace = try? Workspace(controller.root, mode: controller.workspaceMode) {
                _ = try? await controller.handleRuntime(
                    ["action":"preview_upsert", "name":"Counter", "entry_id":entry],
                    workspace: workspace, caller: SimulatorCallScope(), isCurrent: { controller.workspaceIsCurrent })
            }
        }
        #endif
        .sheet(item: $controller.detail, onDismiss: {
            controller.pendingRequest = nil
            controller.refreshCapabilities()
        }) { detail in
            NavigationStack {
                Group {
                    switch detail {
                    case .pages, .tests: SimulatorTargetList(controller: controller, detail: detail)
                    case .install:
                        ScrollView { IPAExportActions(controller: controller, installOnly: true).padding() }
                            .id(controller.id)
                    case .logs: logsTab
                    case .environment: environmentTab
                    case .library: IPAContainerPane(controller: controller)
                    case .signing:
                        ScrollView {
                            VStack(alignment: .leading) {
                                projectAutoSigningCard
                                IPAExportActions(controller: controller)
                            }.padding()
                        }
                    case .operations: operations
                    }
                }
                .navigationTitle(detail.rawValue)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if detail == .pages || detail == .tests {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("项目运行") { controller.detail = .operations }
                                .accessibilityIdentifier("simulator-project-operations")
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { controller.detail = nil }
                    }
                }
            }
            .sheet(isPresented: $showingToolchainSettings, onDismiss: { controller.refreshCapabilities() }) {
                ToolchainView(focusSigningCertificate: true)
            }
        }
        .onAppear { controller.refreshCapabilities() }
        .onReceive(NotificationCenter.default.publisher(for: .signingMaterialsChanged)) { _ in controller.refreshCapabilities() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { controller.refreshCapabilities() }
            controller.setGuestForeground(phase == .active)
        }
        .accessibilityIdentifier("split-simulator-pane")
    }

    private var operations: some View {
        Form {
            Section("设备") {
                Picker("机型", selection: $controller.deviceID) {
                    Text("iPhone").tag("iphone")
                    Text("iPad").tag("ipad")
                    ForEach(controller.customDevicePresets) { Text($0.name).tag($0.id) }
                }.onChange(of: controller.deviceID) { _, id in
                    controller.selectedCustomDevice = controller.customDevicePresets.first { $0.id == id }
                    controller.landscapeViewport = id == "ipad" || controller.selectedCustomDevice?.isPadFamily == true
                }
                Toggle("横屏", isOn: $controller.landscapeViewport)
                Stepper("缩放 \(controller.zoom)%", value: $controller.zoom, in: 25...100, step: 5)
            }
            Section("项目") {
                Picker("入口", selection: Binding(get: { controller.selectedEntryID }, set: controller.selectEntry)) {
                    ForEach(controller.entries) { Text($0.displayName).tag($0.id) }
                }
                Button("刷新入口") { controller.scanEntries() }
                Button("交互预览") { controller.detail = .pages }
                Button("编译并原生运行") { controller.compileAndRunNativeApp() }.disabled(controller.isBuilding)
                if controller.isNativeAppRunning {
                    Button("重新运行") { controller.detail = nil; controller.rerunNativeApp() }
                }
                Button("停止运行") {
                    controller.stopPreview()
                    controller.stopNativeAppAction()
                }
                if controller.isPreviewRunning {
                    Text("当前为源码交互预览，未运行 IPA。")
                } else if let id = controller.nativeID {
                    Text("原生会话 · \(id) · \(controller.guestStage.displayTitle)")
                }
                if let error = controller.errorBanner { Text(GuestDiagnostic.clean(error)).foregroundStyle(.red) }
            }
            Section {
                Button("项目 IPA 副本") { controller.detail = .library }.accessibilityIdentifier("runtime-library")
                Button("签名与导出") { controller.detail = .signing }.accessibilityIdentifier("runtime-signing")
                Button("运行日志") { controller.detail = .logs }
                Button("环境诊断") { controller.detail = .environment }
                Button("关闭分屏", role: .destructive) { app.closeSplitSimulator() }
                    .disabled(controller.isBuilding)
                    .accessibilityIdentifier("runtime-close")
            }
        }
    }

    private var logsTab: some View {
        VStack(spacing: 0) {
            HStack {
                Text("诊断、控制台与原生构建日志")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(muted)
                Spacer()
                Button("清空") { controller.clearLogs() }
                    .font(.caption.weight(.medium))
                    .disabled(controller.consoleLogs.isEmpty && controller.nativeBuildLog.isEmpty && controller.localPipelineLogs.isEmpty && controller.guestLogs.isEmpty)
                    .accessibilityIdentifier("simulator-logs-clear")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(white: 0.98))
            Divider().opacity(0.6)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if LiveProcessProbe.isCompiledIn || !controller.guestLogs.isEmpty || controller.activeGuestSession != nil {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("原生 Guest 进程实时日志（stdout / stderr）")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(muted)
                                Spacer()
                                SettingsBadge(
                                    text: controller.guestStage.displayTitle,
                                    tone: controller.isNativeAppRunning ? .positive : (controller.isNativeLaunching ? .warning : .neutral)
                                )
                            }
                            if let session = controller.activeGuestSession {
                                let cdShort = session.cdHashSHA256.map { String($0.prefix(16)) + "…" } ?? "未知"
                                Text(verbatim: "应用：\(session.appName)（\(session.bundleID)） · PID \(session.pid) · CDHash \(cdShort) · 分支 \(session.iosBranch)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(muted)
                            } else if let exitCode = controller.guestLastExitCode {
                                Text(verbatim: "最近一次退出码：\(exitCode)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(exitCode == 0 ? muted : Color.red)
                            }
                            Text(verbatim: controller.guestLogs.isEmpty ? "暂无原生 Guest 进程输出" : GuestDiagnostic.clean(controller.guestLogs))
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(controller.guestLogs.isEmpty ? muted : Color.primary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .background(surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }

                    if !controller.diagnostics.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("预览解析诊断（\(controller.diagnostics.count)）")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(muted)
                            ForEach(controller.diagnostics) { diag in
                                SettingsNotice(
                                    tone: diag.severity == .error ? .error : (diag.severity == .warning ? .warning : .info),
                                    text: diag.formatted
                                )
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("交互预览控制台输出（print）")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(muted)
                        Text(verbatim: controller.consoleLogs.isEmpty ? "暂无控制台输出" : controller.consoleLogs.joined(separator: "\n"))
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(controller.consoleLogs.isEmpty ? muted : Color.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    if !controller.localPipelineLogs.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("纯本机原生流水线日志（已脱敏）")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(muted)
                                Spacer()
                                if controller.localPipelineBusy {
                                    ProgressView().controlSize(.mini)
                                }
                            }
                            Text(verbatim: controller.localPipelineLogs)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(Color.primary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .background(surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }

                    if !controller.nativeBuildLog.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("原生构建 / 导出日志（NativeBuild）")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(muted)
                                Spacer()
                                if controller.isBuilding {
                                    ProgressView().controlSize(.mini)
                                }
                            }
                            Text(verbatim: controller.nativeBuildLog)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(Color.primary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .background(surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                }
                .padding(12)
            }
        }
    }

    // MARK: - Tab 3: Environment & Capabilities

    private var environmentTab: some View {
        let cap = controller.capabilityReport
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                #if SAUGER_LIVE_PROCESS
                liveProcessContainerCard
                #endif

                // Card 1: Interactive Preview
                capabilityCard(
                    title: "本机交互预览",
                    badge: "可用",
                    tone: .positive,
                    body: cap.interactivePreviewScope
                )

                // Card 2: Native Compiler, Unsigned Export & Keychain Signed IPA Export
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("本机原生编译与 IPA 导出")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        SettingsBadge(
                            text: cap.canNativeCheckSwift ? "26.5 就绪" : (cap.nativeCompilerLinked ? "缺 SDK" : "未链接 MDK"),
                            tone: cap.canNativeCheckSwift ? .positive : .warning
                        )
                    }
                    Text(verbatim: cap.nativeCompilerSummary)
                        .font(.caption)
                        .foregroundStyle(muted)
                    Text(verbatim: "SDK 状态：\(cap.sdkShortStatus)")
                        .font(.caption)
                        .foregroundStyle(muted)
                    if let art = controller.lastExportedArtifact {
                        SettingsNotice(tone: .info, text: "最近导出（未签名 IPA）：\(art)")
                    }
                    if let signedInfo = controller.lastSignedExportSummary {
                        SettingsNotice(tone: .success, text: signedInfo)
                    }
                    VStack(spacing: 6) {
                        HStack(spacing: 8) {
                            Button("探测") { controller.runNativeOperation(.probe) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .frame(maxWidth: .infinity)
                                .disabled(controller.isBuilding)
                            Button("原生检查") { controller.runNativeOperation(.typecheck) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .frame(maxWidth: .infinity)
                                .disabled(controller.isBuilding || controller.selectedEntry == nil)
                            Button("编译链接") { controller.runNativeOperation(.link) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .frame(maxWidth: .infinity)
                                .disabled(controller.isBuilding || controller.selectedEntry == nil)
                        }
                    }
                }
                .padding(12)
                .background(surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                // Card 5: Platform Boundary & Nyxian Comparison
                capabilityCard(
                    title: "原生二进制应用内运行边界",
                    badge: LiveProcessProbe.isCompiledIn ? "LiveProcess 已启用" : "受 iOS 平台限制",
                    tone: LiveProcessProbe.isCompiledIn ? .positive : .warning,
                    body: cap.inAppNativeBinaryBoundary + "\n\n" + cap.nyxianPathComparison
                )
            }
            .padding(12)
        }
    }

    #if SAUGER_LIVE_PROCESS
    private var liveProcessContainerCard: some View {
        let preflight = controller.liveProcessPreflight
        let ready = preflight?.allPassed == true
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("LiveProcess 本机原生容器运行")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                SettingsBadge(
                    text: controller.isNativeAppRunning ? "原生运行中" : (ready ? "宿主预检通过" : "待配置"),
                    tone: (controller.isNativeAppRunning || ready) ? .positive : .warning
                )
            }
            if let preflight {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "扩展：\(preflight.probe.isExtensionPresent ? "已内嵌" : "缺失") · NSExtension \(preflight.probe.extensionResolved ? "已解析" : "未解析")")
                    Text(verbatim: "get-task-allow：宿主 \(preflight.probe.hostGetTaskAllow.map { $0 ? "true" : "false" } ?? "未知") · 扩展 \(preflight.probe.extensionGetTaskAllow.map { $0 ? "true" : "false" } ?? "未知")")
                    Text(verbatim: "Team ID 匹配：\(preflight.teamComparison.summary)")
                        .foregroundStyle(preflight.teamComparison.isMatched ? mint : Color.orange)
                }
                .font(.caption)
                .foregroundStyle(muted)
                if !preflight.blockingReasons.isEmpty {
                    SettingsNotice(tone: .warning, text: preflight.summary)
                }
            } else {
                Text("正在检测 LiveProcess.appex 扩展与本机 P12 证书匹配状态…")
                    .font(.caption)
                    .foregroundStyle(muted)
            }
            HStack(spacing: 8) {
                Button {
                    controller.compileAndRunNativeApp()
                } label: {
                    Label("编译并原生运行", systemImage: "play.circle.fill")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .tint(mint)
                .foregroundStyle(.white)
                .disabled(controller.isBuilding || controller.selectedEntry == nil)
                .accessibilityIdentifier("simulator-env-compile-and-run-native")

                if controller.isNativeAppRunning || controller.isNativeLaunching {
                    Button("停止", role: .destructive) {
                        controller.stopNativeAppAction()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button("证书设置") {
                        showingToolchainSettings = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(12)
        .background(surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
    #endif

    private var projectAutoSigningCard: some View {
        let cap = controller.capabilityReport
        let preflight = controller.signingPreflight
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("项目自动签名与描述文件")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                SettingsBadge(
                    text: preflight.autoSignEnabled
                        ? (preflight.allRequirementsMet ? "核验通过" : "核验未通过")
                        : "未签名导出",
                    tone: preflight.autoSignEnabled
                        ? (preflight.allRequirementsMet ? .positive : .warning)
                        : .neutral
                )
            }

            Toggle("为当前项目启用自动签名（关闭则手动未签名导出）", isOn: Binding(
                get: { controller.signingConfig.autoSignEnabled },
                set: { enabled in controller.updateSigningConfig { $0.autoSignEnabled = enabled } }
            ))
            .font(.caption.weight(.medium))
            .accessibilityIdentifier("simulator-project-autosign-toggle")

            LabeledContent("本地 P12 证书", value: cap.signingStatus.badgeTitle)
                .font(.caption)

            let missingID: String? = controller.signingConfig.selectedProfileID.flatMap { id in
                controller.availableProfiles.contains { $0.id == id } ? nil : id
            }
            if missingID != nil {
                HStack {
                    Text("原选描述文件已不存在")
                    Button("恢复自动匹配") {
                        controller.updateSigningConfig { $0.selectProfile(nil) }
                    }
                }.font(.caption)
            }
            if controller.availableProfiles.isEmpty {
                Text("尚未导入 .mobileprovision 描述文件，请前往「设置 → 开发工具链」导入。")
                    .font(.caption)
                    .foregroundStyle(muted)
            } else {
                Picker("描述文件", selection: Binding(
                    get: { controller.signingConfig.selectedProfileID ?? "" },
                    set: { id in
                        controller.updateSigningConfig { $0.selectProfile(id.isEmpty ? nil : id) }
                    }
                )) {
                    Text("自动匹配唯一有效描述文件").tag("")
                    if let missingID { Text("原选描述文件已不存在").tag(missingID) }
                    ForEach(controller.availableProfiles) { profile in
                        Text("\(profile.name) · \(profile.primaryTeamID ?? "")").tag(profile.id)
                    }
                }
                .font(.caption)
            }

            TextField("Bundle ID（留空使用 Info.plist：\(preflight.effectiveBundleID)）", text: Binding(
                get: { controller.signingConfig.bundleIdentifierOverride ?? "" },
                set: { value in controller.updateSigningConfig { $0.setManualBundleID(value) } }
            ))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.caption.monospaced())
            .padding(.horizontal, 8)
            .frame(height: 32)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            HStack {
                Text("签名使用 " + preflight.effectiveBundleID).textSelection(.enabled)
                Spacer()
                Button("恢复自动填写") {
                    controller.updateSigningConfig { $0.bundleIdentifierOverride = nil; $0.useProjectBundleID = nil }
                }
            }.font(.caption)
            TextField("可选目标真机 UDID（校对描述文件设备列表）", text: Binding(
                get: { controller.signingConfig.targetDeviceUDID ?? "" },
                set: { value in controller.updateSigningConfig { $0.targetDeviceUDID = value } }
            ))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.caption.monospaced())
            .padding(.horizontal, 8)
            .frame(height: 32)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            Text(preflight.summary).font(.caption).textSelection(.enabled)
            DisclosureGroup("核验详情") {
                ForEach(preflight.checks) { check in
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: check.passed ? "checkmark.circle.fill" : (check.severity == .error ? "xmark.circle.fill" : "exclamationmark.triangle.fill"))
                            .font(.caption)
                            .foregroundStyle(check.passed ? mint : (check.severity == .error ? Color.red : Color.orange))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: check.title)
                                .font(.caption.weight(.semibold))
                            Text(verbatim: check.detail)
                                .font(.caption2)
                                .foregroundStyle(muted)
                        }
                    }
                }
            }
            .padding(8)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            Text(verbatim: SigningCertificateStatus.platformBoundaryNote)
                .font(.caption2)
                .foregroundStyle(muted)

            Button {
                showingToolchainSettings = true
            } label: {
                Label("前往设置 · 签名证书与描述文件", systemImage: "key.fill")
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("simulator-open-signing-settings")
        }
        .padding(12)
        .background(surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    #if !SAUGER_LIVE_PROCESS
    private var localNativePipelineCard: some View {
        let active = controller.activeLocalRun
        let badgeText = active?.stage.displayTitle ?? "纯本机受平台限制"
        let badgeTone: SettingsBadgeTone = {
            guard let active else { return .warning }
            switch active.stage {
            case .completed: return .positive
            case .blockedByPlatform, .preparing, .preflighting, .compiling, .packaging, .signing: return .warning
            case .failed: return .danger
            case .stopped: return .neutral
            }
        }()
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("纯本机原生运行流程（参考 Nyxian）")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                SettingsBadge(text: badgeText, tone: badgeTone)
            }
            Text("零 Mac、零远程服务、不上传源码。开发签名与原生启动已解耦：本机可真实完成 arm64 编译链接、系统钥匙串开发签名导出与独立密码学验签；仅「离线直接安装/启动新签名 App」仍受 iOS 平台公开接口与沙盒限制，绝不伪造已启动。")
                .font(.caption)
                .foregroundStyle(muted)

            if let active {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "任务 ID：\(active.id) · 阶段：\(active.stage.displayTitle)")
                    Text(verbatim: "预检：\(active.preflightPassed ? "通过" : "未通过") · 编译：\(active.compiled ? "成功" : "未通过/未执行") · 签名验签：\(active.signed && active.signingVerified ? "已通过" : "否") · 已启动原生：\(active.launchedNativeBinary ? "是" : "否")")
                    if let cd = active.cdHashSHA256 {
                        Text(verbatim: "CDHash：\(cd.prefix(24))…")
                    }
                    if let art = active.artifactPath {
                        Text(verbatim: "产物：\(art)")
                    }
                }
                .font(.caption2.monospaced())
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("剩余的 iOS 纯本机启动卡点（iPhoneOS 26.5）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(muted)
                ForEach(NativeRunBlocker.iosOnDeviceBlockers) { blocker in
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: blocker.title)
                                .font(.caption2.weight(.semibold))
                            Text(verbatim: blocker.detail)
                                .font(.caption2)
                                .foregroundStyle(muted)
                        }
                    }
                }
            }
            .padding(8)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            HStack(spacing: 8) {
                Button {
                    controller.runLocalNativePipeline()
                } label: {
                    Label("执行本机编译签名流水线", systemImage: "hammer.circle.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(white: 0.09))
                .foregroundStyle(.white)
                .controlSize(.small)
                .disabled(controller.isBuilding || controller.selectedEntry == nil)
                .accessibilityIdentifier("simulator-local-native-pipeline")

                if active != nil {
                    Button("刷新状态") { controller.refreshLocalRunStatus() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(controller.isBuilding)
                }
                if controller.isBuilding || active?.stage.isActive == true {
                    Button("停止", role: .destructive) { controller.stopLocalRun() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
        .padding(12)
        .background(surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
    #endif

    private func capabilityCard(title: String, badge: String, tone: SettingsBadgeTone, body: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                SettingsBadge(text: badge, tone: tone)
            }
            Text(verbatim: body)
                .font(.caption)
                .foregroundStyle(muted)
                .textSelection(.enabled)
        }
        .padding(12)
        .background(surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct ProjectPreviewHost: UIViewControllerRepresentable {
    @ObservedObject var controller: SplitSimulatorController

    @ViewBuilder private var project: some View {
        switch controller.renderedSnapshot {
        case .swiftUI(let root, _): SimulatorSwiftUICanvas(node: root, controller: controller)
        case .uikit(let scene): SimulatorUIKitCanvas(scene: scene, controller: controller)
        case nil: Color.clear
        }
    }

    func makeUIViewController(context: Context) -> UIHostingController<AnyView> {
        let vc = UIHostingController(rootView: AnyView(project))
        vc.safeAreaRegions = []
        controller.previewView = vc.view
        return vc
    }
    func updateUIViewController(_ vc: UIHostingController<AnyView>, context: Context) {
        controller.previewView = vc.view
        vc.rootView = AnyView(project)
    }
}

// MARK: - Live Native SwiftUI Interactive Renderer

private struct SimulatorSwiftUICanvas: View {
    let node: SimViewNode
    @ObservedObject var controller: SplitSimulatorController

    var body: some View {
        renderNode(node)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func renderNode(_ node: SimViewNode) -> AnyView {
        let base: AnyView
        switch node.kind {
        case .vStack(let alignment, let spacing, let children):
            base = AnyView(
                VStack(alignment: horizontalAlignment(alignment), spacing: spacing.map { CGFloat($0) }) {
                    ForEach(children) { child in renderNode(child) }
                }
            )
        case .hStack(let alignment, let spacing, let children):
            base = AnyView(
                HStack(alignment: verticalAlignment(alignment), spacing: spacing.map { CGFloat($0) }) {
                    ForEach(children) { child in renderNode(child) }
                }
            )
        case .zStack(let alignment, let children):
            base = AnyView(
                ZStack(alignment: boxAlignment(alignment)) {
                    ForEach(children) { child in renderNode(child) }
                }
            )
        case .scrollView(let horizontal, let children):
            base = AnyView(
                ScrollView(horizontal ? .horizontal : .vertical) {
                    if horizontal {
                        HStack(spacing: 12) { ForEach(children) { renderNode($0) } }
                    } else {
                        VStack(spacing: 12) { ForEach(children) { renderNode($0) } }
                            .frame(maxWidth: .infinity)
                    }
                }
            )
        case .list(let children):
            base = AnyView(
                List {
                    ForEach(children) { child in renderNode(child) }
                }
                .listStyle(.insetGrouped)
            )
        case .form(let children):
            base = AnyView(
                Form {
                    ForEach(children) { child in renderNode(child) }
                }
            )
        case .section(let header, let footer, let children):
            base = AnyView(
                Section {
                    ForEach(children) { child in renderNode(child) }
                } header: {
                    if let header { Text(verbatim: header) }
                } footer: {
                    if let footer { Text(verbatim: footer) }
                }
            )
        case .navigationStack(let title, let children):
            base = AnyView(
                NavigationStack {
                    Group {
                        if children.count == 1 {
                            renderNode(children[0])
                        } else {
                            VStack(spacing: 12) { ForEach(children) { renderNode($0) } }
                        }
                    }
                    .navigationTitle(title ?? "")
                    .navigationBarTitleDisplayMode(.inline)
                }
            )
        case .navigationLink(let label, let destination):
            base = AnyView(
                NavigationLink(label) {
                    VStack(spacing: 12) { ForEach(destination) { renderNode($0) } }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.white)
                }
            )
        case .tabView(let bindingKey, let selection, let children):
            let selBinding = Binding<String>(
                get: { selection ?? children.first?.style.tagValue ?? "0" },
                set: { newVal in
                    if let bindingKey { controller.setSelection(bindingKey: bindingKey, value: newVal) }
                }
            )
            base = AnyView(
                TabView(selection: bindingKey != nil ? selBinding : .constant("0")) {
                    ForEach(Array(children.enumerated()), id: \.element.id) { idx, child in
                        renderNode(child)
                            .tabItem {
                                Label(
                                    child.style.tabItemTitle ?? "标签 \(idx + 1)",
                                    systemImage: child.style.tabItemSystemImage ?? "square"
                                )
                            }
                            .tag(child.style.tagValue ?? String(idx))
                    }
                }
            )
        case .group(let children):
            base = AnyView(
                Group {
                    ForEach(children) { child in renderNode(child) }
                }
            )
        case .text(let value):
            base = AnyView(Text(verbatim: value))
        case .label(let title, let systemImage):
            base = AnyView(Label(title, systemImage: systemImage))
        case .systemImage(let name):
            base = AnyView(Image(systemName: name))
        case .workspaceImage(let relativePath, _):
            if let img = controller.loadWorkspaceImage(relativePath: relativePath) {
                base = AnyView(Image(uiImage: img).resizable().scaledToFit())
            } else {
                base = AnyView(Image(systemName: "photo").foregroundStyle(muted))
            }
        case .button(let actionID, let title, let labelChildren):
            let btn = Button {
                controller.tapButton(actionID: actionID)
            } label: {
                if !labelChildren.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(labelChildren) { renderNode($0) }
                    }
                } else {
                    Text(verbatim: title ?? "按钮")
                }
            }
            base = applyButtonStyle(btn, styleName: node.style.buttonStyle)
        case .textField(let placeholder, let text, let secure, let bindingKey):
            let binding = Binding<String>(
                get: { text },
                set: { newVal in
                    if let bindingKey { controller.setText(bindingKey: bindingKey, value: newVal) }
                }
            )
            if secure {
                base = AnyView(SecureField(placeholder, text: binding).textFieldStyle(.roundedBorder))
            } else {
                base = AnyView(TextField(placeholder, text: binding).textFieldStyle(.roundedBorder))
            }
        case .textEditor(let text, let bindingKey):
            let binding = Binding<String>(
                get: { text },
                set: { newVal in
                    if let bindingKey { controller.setText(bindingKey: bindingKey, value: newVal) }
                }
            )
            base = AnyView(
                TextEditor(text: binding)
                    .frame(minHeight: 80)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.black.opacity(0.12), lineWidth: 1))
            )
        case .toggle(let title, let isOn, let bindingKey):
            let binding = Binding<Bool>(
                get: { isOn },
                set: { newVal in
                    if let bindingKey { controller.setBool(bindingKey: bindingKey, value: newVal) }
                }
            )
            base = AnyView(Toggle(title, isOn: binding))
        case .slider(let value, let minV, let maxV, let step, let bindingKey):
            let safeMax = max(minV + 0.01, maxV)
            let binding = Binding<Double>(
                get: { min(safeMax, max(minV, value)) },
                set: { newVal in
                    if let bindingKey { controller.setDouble(bindingKey: bindingKey, value: newVal) }
                }
            )
            if let step, step > 0 {
                base = AnyView(Slider(value: binding, in: minV...safeMax, step: step))
            } else {
                base = AnyView(Slider(value: binding, in: minV...safeMax))
            }
        case .stepper(let title, let value, let minV, let maxV, let step, let bindingKey, let incID, let decID):
            if let incID, let decID {
                base = AnyView(Stepper(title, onIncrement: {
                    controller.tapButton(actionID: incID)
                }, onDecrement: {
                    controller.tapButton(actionID: decID)
                }))
            } else {
                let binding = Binding<Double>(
                    get: { value },
                    set: { newVal in
                        if let bindingKey { controller.setDouble(bindingKey: bindingKey, value: newVal) }
                    }
                )
                if let minV, let maxV, maxV > minV {
                    base = AnyView(Stepper(title, value: binding, in: minV...maxV, step: step))
                } else {
                    base = AnyView(Stepper(title, value: binding, step: step))
                }
            }
        case .picker(let title, let selection, let options, let bindingKey):
            let binding = Binding<String>(
                get: { selection },
                set: { newVal in
                    if let bindingKey { controller.setSelection(bindingKey: bindingKey, value: newVal) }
                }
            )
            base = AnyView(
                Picker(title, selection: binding) {
                    ForEach(options, id: \.tag) { opt in
                        Text(verbatim: opt.label).tag(opt.tag)
                    }
                }
            )
        case .progressView(let label, let value, let total):
            if let value {
                let cap = max(0.01, total ?? 1.0)
                if let label {
                    base = AnyView(ProgressView(label, value: min(cap, max(0, value)), total: cap))
                } else {
                    base = AnyView(ProgressView(value: min(cap, max(0, value)), total: cap))
                }
            } else if let label {
                base = AnyView(ProgressView(label))
            } else {
                base = AnyView(ProgressView())
            }
        case .divider:
            base = AnyView(Divider())
        case .spacer:
            base = AnyView(Spacer())
        case .color(let c):
            base = AnyView(swiftUIColor(c))
        case .shape(let kind, let cr, let fill, let stroke, let lineWidth):
            base = renderShape(kind: kind, cornerRadius: cr, fill: fill, stroke: stroke, lineWidth: lineWidth)
        case .empty:
            base = AnyView(EmptyView())
        case .unsupported(let name, let detail):
            base = AnyView(
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text(verbatim: "\(name)：\(detail)")
                        .font(.caption)
                        .foregroundStyle(muted)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
            )
        }
        return applyModifier(base, style: node.style)
    }

    private func applyButtonStyle<Label: View>(_ button: Button<Label>, styleName: String?) -> AnyView {
        switch styleName {
        case "borderedProminent": return AnyView(button.buttonStyle(.borderedProminent))
        case "bordered": return AnyView(button.buttonStyle(.bordered))
        case "plain": return AnyView(button.buttonStyle(.plain))
        case "borderless": return AnyView(button.buttonStyle(.borderless))
        default: return AnyView(button.buttonStyle(.bordered))
        }
    }

    private func renderShape(kind: String, cornerRadius: Double, fill: SimColor?, stroke: SimColor?, lineWidth: Double) -> AnyView {
        let fillColor = fill.map(swiftUIColor) ?? Color.blue.opacity(0.2)
        let strokeColor = stroke.map(swiftUIColor)
        switch kind {
        case "Circle":
            return AnyView(
                Circle()
                    .fill(fillColor)
                    .overlay { if let strokeColor { Circle().stroke(strokeColor, lineWidth: CGFloat(lineWidth)) } }
            )
        case "Capsule":
            return AnyView(
                Capsule()
                    .fill(fillColor)
                    .overlay { if let strokeColor { Capsule().stroke(strokeColor, lineWidth: CGFloat(lineWidth)) } }
            )
        case "RoundedRectangle":
            let r = CGFloat(cornerRadius)
            return AnyView(
                RoundedRectangle(cornerRadius: r, style: .continuous)
                    .fill(fillColor)
                    .overlay { if let strokeColor { RoundedRectangle(cornerRadius: r, style: .continuous).stroke(strokeColor, lineWidth: CGFloat(lineWidth)) } }
            )
        default:
            return AnyView(
                Rectangle()
                    .fill(fillColor)
                    .overlay { if let strokeColor { Rectangle().stroke(strokeColor, lineWidth: CGFloat(lineWidth)) } }
            )
        }
    }

    private func applyModifier(_ view: AnyView, style: SimModifier) -> AnyView {
        var v = view
        if let font = style.font { v = AnyView(v.font(swiftUIFont(font))) }
        if style.bold { v = AnyView(v.bold()) }
        if style.italic { v = AnyView(v.italic()) }
        if let fg = style.foregroundColor { v = AnyView(v.foregroundStyle(swiftUIColor(fg))) }
        if let tint = style.tintColor { v = AnyView(v.tint(swiftUIColor(tint))) }
        if let align = style.multilineAlignment {
            let ta: TextAlignment = align == "center" ? .center : (align == "trailing" ? .trailing : .leading)
            v = AnyView(v.multilineTextAlignment(ta))
        }
        if let pad = style.padding {
            v = AnyView(v.padding(EdgeInsets(top: CGFloat(pad.top), leading: CGFloat(pad.leading), bottom: CGFloat(pad.bottom), trailing: CGFloat(pad.trailing))))
        }
        if style.frameWidth != nil || style.frameHeight != nil || style.frameMaxWidthInfinity || style.frameMaxHeightInfinity {
            let align = boxAlignment(style.frameAlignment ?? "center")
            if style.frameMaxWidthInfinity || style.frameMaxHeightInfinity {
                v = AnyView(v.frame(
                    maxWidth: style.frameMaxWidthInfinity ? .infinity : style.frameWidth.map { CGFloat($0) },
                    maxHeight: style.frameMaxHeightInfinity ? .infinity : style.frameHeight.map { CGFloat($0) },
                    alignment: align
                ))
            } else {
                v = AnyView(v.frame(
                    width: style.frameWidth.map { CGFloat($0) },
                    height: style.frameHeight.map { CGFloat($0) },
                    alignment: align
                ))
            }
        }
        if let bg = style.backgroundColor {
            if let cr = style.cornerRadius {
                v = AnyView(v.background(swiftUIColor(bg), in: RoundedRectangle(cornerRadius: CGFloat(cr), style: .continuous)))
            } else if style.clipCapsule {
                v = AnyView(v.background(swiftUIColor(bg), in: Capsule()))
            } else if style.clipCircle {
                v = AnyView(v.background(swiftUIColor(bg), in: Circle()))
            } else {
                v = AnyView(v.background(swiftUIColor(bg)))
            }
        } else if let cr = style.cornerRadius {
            v = AnyView(v.clipShape(RoundedRectangle(cornerRadius: CGFloat(cr), style: .continuous)))
        } else if style.clipCircle {
            v = AnyView(v.clipShape(Circle()))
        } else if style.clipCapsule {
            v = AnyView(v.clipShape(Capsule()))
        }
        if let border = style.borderColor {
            v = AnyView(v.border(swiftUIColor(border), width: CGFloat(style.borderWidth ?? 1)))
        }
        if let shadow = style.shadowRadius {
            v = AnyView(v.shadow(radius: CGFloat(shadow)))
        }
        if let opacity = style.opacity {
            v = AnyView(v.opacity(opacity))
        }
        if style.disabled {
            v = AnyView(v.disabled(true))
        }
        if let alert = style.alert {
            v = AnyView(v.alert(alert.title, isPresented: Binding(
                get: { true },
                set: { if !$0 { controller.setBool(bindingKey: alert.bindingKey, value: false) } }
            )) {
                Button("好的") { controller.setBool(bindingKey: alert.bindingKey, value: false) }
            } message: {
                if let msg = alert.message { Text(verbatim: msg) }
            })
        }
        if let sheet = style.sheet {
            v = AnyView(v.sheet(isPresented: Binding(
                get: { true },
                set: { if !$0 { controller.setBool(bindingKey: sheet.bindingKey, value: false) } }
            )) {
                NavigationStack {
                    VStack(spacing: 12) {
                        ForEach(sheet.content) { child in renderNode(child) }
                    }
                    .padding()
                    .toolbar {
                        Button("关闭") { controller.setBool(bindingKey: sheet.bindingKey, value: false) }
                    }
                }
                .preferredColorScheme(.light)
            })
        }
        return v
    }

    private func swiftUIColor(_ c: SimColor) -> Color {
        Color(red: c.red, green: c.green, blue: c.blue, opacity: c.opacity)
    }

    private func swiftUIFont(_ f: SimFont) -> Font {
        switch f {
        case .largeTitle: return .largeTitle
        case .title: return .title
        case .title2: return .title2
        case .title3: return .title3
        case .headline: return .headline
        case .subheadline: return .subheadline
        case .body: return .body
        case .callout: return .callout
        case .footnote: return .footnote
        case .caption: return .caption
        case .caption2: return .caption2
        case .system(let size, let weight, let mono):
            let w: Font.Weight = {
                switch weight {
                case "bold": return .bold
                case "semibold": return .semibold
                case "medium": return .medium
                case "light": return .light
                case "heavy": return .heavy
                default: return .regular
                }
            }()
            return .system(size: CGFloat(size), weight: w, design: mono ? .monospaced : .default)
        }
    }

    private func horizontalAlignment(_ name: String) -> HorizontalAlignment {
        switch name {
        case "leading": return .leading
        case "trailing": return .trailing
        default: return .center
        }
    }

    private func verticalAlignment(_ name: String) -> VerticalAlignment {
        switch name {
        case "top": return .top
        case "bottom": return .bottom
        default: return .center
        }
    }

    private func boxAlignment(_ name: String) -> Alignment {
        switch name {
        case "leading": return .leading
        case "trailing": return .trailing
        case "top": return .top
        case "bottom": return .bottom
        case "topLeading": return .topLeading
        case "topTrailing": return .topTrailing
        case "bottomLeading": return .bottomLeading
        case "bottomTrailing": return .bottomTrailing
        default: return .center
        }
    }
}

// MARK: - Live Native UIKit Interactive Renderer (UIViewControllerRepresentable)

private struct SimulatorUIKitCanvas: UIViewControllerRepresentable {
    let scene: SimUIKitScene
    @ObservedObject var controller: SplitSimulatorController

    final class HostViewController: UIViewController {
        let scrollView = UIScrollView()
        let contentStack = UIStackView()
        let titleLabel = UILabel()
        var currentController: SplitSimulatorController?
        private var currentScene: SimUIKitScene?
        private var buttonActions = [ObjectIdentifier: String]()
        private var textBindings = [ObjectIdentifier: String]()
        private var switchBindings = [ObjectIdentifier: String]()
        private var sliderBindings = [ObjectIdentifier: String]()
        private var stepperBindings = [ObjectIdentifier: String]()
        private var segmentBindings = [ObjectIdentifier: String]()

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .white
            scrollView.translatesAutoresizingMaskIntoConstraints = false
            scrollView.alwaysBounceVertical = true
            scrollView.keyboardDismissMode = .interactive
            view.addSubview(scrollView)

            contentStack.axis = .vertical
            contentStack.spacing = 14
            contentStack.alignment = .fill
            contentStack.translatesAutoresizingMaskIntoConstraints = false
            scrollView.addSubview(contentStack)

            NSLayoutConstraint.activate([
                scrollView.topAnchor.constraint(equalTo: view.topAnchor),
                scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 18),
                contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -18),
                contentStack.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor, constant: 18),
                contentStack.trailingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.trailingAnchor, constant: -18)
            ])
        }

        func apply(scene: SimUIKitScene, controller: SplitSimulatorController) {
            // Geometry changes should only relayout existing controls, preserving focus and scroll.
            guard currentController !== controller || currentScene != scene else { return }
            currentScene = scene
            currentController = controller
            view.backgroundColor = uiColor(scene.backgroundColor)
            buttonActions.removeAll()
            textBindings.removeAll()
            switchBindings.removeAll()
            sliderBindings.removeAll()
            stepperBindings.removeAll()
            segmentBindings.removeAll()

            for arranged in contentStack.arrangedSubviews {
                contentStack.removeArrangedSubview(arranged)
                arranged.removeFromSuperview()
            }

            if let navTitle = scene.navigationTitle, !navTitle.isEmpty {
                titleLabel.text = navTitle
                titleLabel.font = .boldSystemFont(ofSize: 22)
                titleLabel.textColor = .label
                titleLabel.numberOfLines = 0
                contentStack.addArrangedSubview(titleLabel)
            }

            for widget in scene.widgets {
                contentStack.addArrangedSubview(buildView(widget, controller: controller))
            }
        }

        private func buildView(_ widget: SimUIKitWidget, controller: SplitSimulatorController) -> UIView {
            let built: UIView
            switch widget.kind {
            case .label(let text, let fontSize, let bold, let color, let alignment, let lines):
                let lbl = UILabel()
                lbl.text = text
                let size = CGFloat(fontSize ?? 17)
                lbl.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
                lbl.textColor = color.map(uiColor) ?? .label
                lbl.textAlignment = alignment == "center" ? .center : (alignment == "right" || alignment == "trailing" ? .right : .left)
                lbl.numberOfLines = lines
                built = lbl

            case .button(let title, let titleColor, let backgroundColor, let cornerRadius, let actionID):
                let btn = UIButton(type: .system)
                if let backgroundColor {
                    var cfg = UIButton.Configuration.filled()
                    cfg.title = title
                    cfg.baseBackgroundColor = uiColor(backgroundColor)
                    cfg.baseForegroundColor = titleColor.map(uiColor) ?? .white
                    cfg.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16)
                    if let cornerRadius {
                        cfg.background.cornerRadius = CGFloat(cornerRadius)
                    }
                    btn.configuration = cfg
                } else {
                    btn.setTitle(title, for: .normal)
                    btn.setTitleColor(titleColor.map(uiColor) ?? .systemBlue, for: .normal)
                }
                if let actionID {
                    buttonActions[ObjectIdentifier(btn)] = actionID
                    btn.addTarget(self, action: #selector(handleButtonTap(_:)), for: .touchUpInside)
                }
                built = btn

            case .textField(let placeholder, let text, let bindingKey, _):
                let tf = UITextField()
                tf.placeholder = placeholder
                tf.text = text
                tf.borderStyle = .roundedRect
                textBindings[ObjectIdentifier(tf)] = bindingKey
                tf.addTarget(self, action: #selector(handleTextChange(_:)), for: .editingChanged)
                built = tf

            case .toggle(let isOn, let bindingKey, _):
                let sw = UISwitch()
                sw.isOn = isOn
                switchBindings[ObjectIdentifier(sw)] = bindingKey
                sw.addTarget(self, action: #selector(handleSwitchChange(_:)), for: .valueChanged)
                let wrap = UIStackView(arrangedSubviews: [sw, UIView()])
                wrap.axis = .horizontal
                built = wrap

            case .slider(let value, let minV, let maxV, let bindingKey, _):
                let sl = UISlider()
                sl.minimumValue = Float(minV)
                sl.maximumValue = Float(max(minV + 0.01, maxV))
                sl.value = Float(value)
                sliderBindings[ObjectIdentifier(sl)] = bindingKey
                sl.addTarget(self, action: #selector(handleSliderChange(_:)), for: .valueChanged)
                built = sl

            case .stepper(let value, let minV, let maxV, let step, let bindingKey, _):
                let st = UIStepper()
                st.minimumValue = minV
                st.maximumValue = max(minV + 1, maxV)
                st.stepValue = max(0.1, step)
                st.value = value
                stepperBindings[ObjectIdentifier(st)] = bindingKey
                st.addTarget(self, action: #selector(handleStepperChange(_:)), for: .valueChanged)
                let wrap = UIStackView(arrangedSubviews: [st, UIView()])
                wrap.axis = .horizontal
                built = wrap

            case .segmentedControl(let items, let selectedIndex, let bindingKey, _):
                let seg = UISegmentedControl(items: items)
                if selectedIndex >= 0 && selectedIndex < items.count {
                    seg.selectedSegmentIndex = selectedIndex
                }
                segmentBindings[ObjectIdentifier(seg)] = bindingKey
                seg.addTarget(self, action: #selector(handleSegmentChange(_:)), for: .valueChanged)
                built = seg

            case .progressView(let progress):
                let pv = UIProgressView(progressViewStyle: .default)
                pv.progress = Float(min(1, max(0, progress)))
                built = pv

            case .activityIndicator(let animating):
                let ind = UIActivityIndicatorView(style: .medium)
                if animating { ind.startAnimating() }
                built = ind

            case .imageView(let systemName, let resourcePath, let tint):
                let iv = UIImageView()
                iv.contentMode = .scaleAspectFit
                if let systemName {
                    iv.image = UIImage(systemName: systemName)
                } else if let resourcePath {
                    iv.image = controller.loadWorkspaceImage(relativePath: resourcePath)
                }
                if let tint { iv.tintColor = uiColor(tint) }
                iv.heightAnchor.constraint(lessThanOrEqualToConstant: 140).isActive = true
                built = iv

            case .stackView(let vertical, let spacing, let alignment, let children):
                let stack = UIStackView()
                stack.axis = vertical ? .vertical : .horizontal
                stack.spacing = CGFloat(spacing)
                stack.alignment = alignment == "leading" ? .leading : (alignment == "trailing" ? .trailing : (alignment == "fill" ? .fill : .center))
                for child in children {
                    stack.addArrangedSubview(buildView(child, controller: controller))
                }
                built = stack

            case .containerView(let backgroundColor, let cornerRadius, let children):
                let box = UIStackView()
                box.axis = .vertical
                box.spacing = 10
                box.layoutMargins = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
                box.isLayoutMarginsRelativeArrangement = true
                if let backgroundColor { box.backgroundColor = uiColor(backgroundColor) }
                if let cornerRadius { box.layer.cornerRadius = CGFloat(cornerRadius) }
                for child in children {
                    box.addArrangedSubview(buildView(child, controller: controller))
                }
                built = box
            }

            built.isHidden = widget.isHidden
            built.alpha = CGFloat(widget.alpha)
            if let control = built as? UIControl {
                control.isEnabled = widget.isEnabled
            }
            return built
        }

        @objc private func handleButtonTap(_ sender: UIButton) {
            guard let id = buttonActions[ObjectIdentifier(sender)] else { return }
            currentController?.tapButton(actionID: id)
        }

        @objc private func handleTextChange(_ sender: UITextField) {
            guard let key = textBindings[ObjectIdentifier(sender)] else { return }
            currentController?.setText(bindingKey: key, value: sender.text ?? "")
        }

        @objc private func handleSwitchChange(_ sender: UISwitch) {
            guard let key = switchBindings[ObjectIdentifier(sender)] else { return }
            currentController?.setBool(bindingKey: key, value: sender.isOn)
        }

        @objc private func handleSliderChange(_ sender: UISlider) {
            guard let key = sliderBindings[ObjectIdentifier(sender)] else { return }
            currentController?.setDouble(bindingKey: key, value: Double(sender.value))
        }

        @objc private func handleStepperChange(_ sender: UIStepper) {
            guard let key = stepperBindings[ObjectIdentifier(sender)] else { return }
            currentController?.setDouble(bindingKey: key, value: sender.value)
        }

        @objc private func handleSegmentChange(_ sender: UISegmentedControl) {
            guard let key = segmentBindings[ObjectIdentifier(sender)] else { return }
            currentController?.setSelection(bindingKey: key, value: String(sender.selectedSegmentIndex))
        }

        private func uiColor(_ c: SimColor) -> UIColor {
            UIColor(red: CGFloat(c.red), green: CGFloat(c.green), blue: CGFloat(c.blue), alpha: CGFloat(c.opacity))
        }
    }

    func makeUIViewController(context: Context) -> HostViewController {
        let vc = HostViewController()
        vc.loadViewIfNeeded()
        vc.apply(scene: scene, controller: controller)
        return vc
    }

    func updateUIViewController(_ uiViewController: HostViewController, context: Context) {
        uiViewController.apply(scene: scene, controller: controller)
    }
}

// MARK: - Phase 3 LiveProcess Native Guest FBScene Representable

private struct GuestSceneHostRepresentable: UIViewControllerRepresentable {
    let sessionID: String
    let device: SimulatorDevice

    final class ContainerViewController: UIViewController {
        private var currentSessionID: String = ""
        private var hostedChild: UIViewController?

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .systemBackground
            view.clipsToBounds = true
        }

        var insets: UIEdgeInsets = .zero
        func detach() {
            guard let child = hostedChild, child.parent === self else { return }
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
            hostedChild = nil
        }

        func attach(sessionID: String) {
            guard currentSessionID != sessionID || hostedChild?.parent !== self else {
                hostedChild?.additionalSafeAreaInsets = insets
                hostedChild?.view.setNeedsLayout()
                return
            }
            detach()
            currentSessionID = sessionID
            guard let ptr = LiveProcessBridgeBackend.copySceneViewControllerOpaque(sessionID: sessionID) else {
                return
            }
            let child = Unmanaged<UIViewController>.fromOpaque(ptr).takeRetainedValue()
            if let previous = child.parent as? ContainerViewController { previous.detach() }
            guard child.parent == nil else { return }
            addChild(child)
            child.additionalSafeAreaInsets = insets
            child.view.translatesAutoresizingMaskIntoConstraints = false
            child.view.clipsToBounds = true
            view.addSubview(child.view)
            NSLayoutConstraint.activate([
                child.view.topAnchor.constraint(equalTo: view.topAnchor),
                child.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                child.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                child.view.trailingAnchor.constraint(equalTo: view.trailingAnchor)
            ])
            child.didMove(toParent: self)
            hostedChild = child
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            hostedChild?.view.setNeedsLayout()
        }
    }

    func makeUIViewController(context: Context) -> ContainerViewController {
        let vc = ContainerViewController()
        vc.loadViewIfNeeded()
        vc.insets = safeInsets
        vc.attach(sessionID: sessionID)
        return vc
    }

    func updateUIViewController(_ uiViewController: ContainerViewController, context: Context) {
        uiViewController.insets = safeInsets
        uiViewController.attach(sessionID: sessionID)
    }

    private var safeInsets: UIEdgeInsets {
        UIEdgeInsets(top: device.top, left: device.side, bottom: device.bottom, right: device.side)
    }
    static func dismantleUIViewController(_ vc: ContainerViewController, coordinator: ()) {
        vc.detach()
    }
}
