import SwiftUI
import UIKit

/// Persistent controller for the embedded right-hand Simulator pane.
/// Owned by `Session` so layout changes, rotation, sidebar toggles, and repeated
/// clicks never destroy logs, entry selection, or an active interactive preview.
@MainActor
final class SplitSimulatorController: ObservableObject, Identifiable {
    enum PanelTab: String, CaseIterable, Identifiable {
        case app = "应用"
        case logs = "日志"
        case environment = "环境"
        var id: String { rawValue }
    }

    enum ViewportPreset: String, CaseIterable, Identifiable {
        case fit = "自适应"
        case phone = "iPhone"
        case pad = "iPad"
        var id: String { rawValue }
    }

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

    @Published var selectedTab: PanelTab = .app
    @Published var viewportPreset: ViewportPreset = .fit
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

    // Real environment & capability check (including P12 signing certificate status)
    @Published private(set) var capabilityReport: SimulatorCapabilityReport

    private let runtimeService = LocalAppRuntimeService()
    private var previewSession: SimulatorSession?
    private var scanTask: Task<Void, Never>?
    private var buildTask: Task<Void, Never>?
    private var localPipelineTask: Task<Void, Never>?
    private var closed = false

    var isBuilding: Bool { activeNativeOp != nil || localPipelineBusy }

    var canonicalRootPath: String {
        root.standardizedFileURL.resolvingSymlinksInPath().path
    }

    var selectedEntry: SimulatorEntry? {
        entries.first { $0.id == selectedEntryID } ?? entries.first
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
        let key = self.root.path
        let cfg = ProjectSigningStore.shared.load(projectKey: key)
        let profiles = ProvisioningProfileStore.shared.list()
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
        scanEntries()
    }

    func shutdown() {
        closed = true
        scanTask?.cancel()
        scanTask = nil
        buildTask?.cancel()
        buildTask = nil
        localPipelineTask?.cancel()
        localPipelineTask = nil
        if let run = activeLocalRun, run.stage.isActive {
            _ = try? LocalRunSessionRegistry.shared.stop(runID: run.id, workspaceRoot: root)
        }
        activeNativeOp = nil
        localPipelineBusy = false
        stopPreview(silent: true)
    }

    func refreshCapabilities() {
        let rootURL = root
        let mode = workspaceMode
        let folderPath = selectedEntry?.folderPath ?? "."
        let key = canonicalRootPath
        Task.detached(priority: .userInitiated) {
            let report = SimulatorCapabilityReport.inspect()
            let profiles = ProvisioningProfileStore.shared.list()
            let cfg = ProjectSigningStore.shared.load(projectKey: key)
            let detected = (try? Workspace(rootURL, mode: mode))
                .map { SigningPreflightValidator.detectProjectBundleID(workspace: $0, folder: folderPath) }
                ?? SigningPreflightValidator.defaultBundleID
            let preflight = SigningPreflightValidator.validate(
                projectKey: key,
                config: cfg,
                detectedBundleID: detected,
                certificateStatus: report.signingStatus,
                profiles: profiles
            )
            let latest = LocalRunSessionRegistry.shared.latestRecord(workspaceRoot: rootURL)
            await MainActor.run { [weak self] in
                guard let self, !self.closed else { return }
                self.capabilityReport = report
                self.availableProfiles = profiles
                self.signingConfig = cfg
                self.signingPreflight = preflight
                if let latest {
                    self.activeLocalRun = latest
                    if !latest.logs.isEmpty { self.localPipelineLogs = latest.logs }
                }
            }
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

    /// Runs the honest pure on-device native pipeline (local Keychain + profile preflight,
    /// local arm64 compile/link via CoreCompiler/MDK, then explicitly halts at verified iOS
    /// platform blockers without faking signing or native app launch).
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
        selectedTab = .logs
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
                    return try SimulatorScanner.scan(workspace: workspace)
                }.value
                guard !Task.isCancelled, let self, !self.closed else { return }
                self.entries = found
                if found.contains(where: { $0.id == previousID }) {
                    self.selectedEntryID = previousID
                } else {
                    self.selectedEntryID = found.first?.id ?? ""
                }
                self.errorBanner = nil
            } catch is CancellationError {
                return
            } catch {
                guard let self, !self.closed else { return }
                self.errorBanner = error.localizedDescription
            }
        }
    }

    func selectEntry(_ id: String) {
        guard selectedEntryID != id else { return }
        selectedEntryID = id
        if isPreviewRunning {
            stopPreview(silent: true)
            statusBanner = "已切换入口，请点击「运行」启动交互预览。"
        }
    }

    // MARK: - Interactive Preview Lifecycle (Run / Stop / Rerun)

    func runPreview() {
        guard !closed else { return }
        errorBanner = nil
        statusBanner = nil
        guard let entry = selectedEntry else {
            errorBanner = "当前工作区未发现可预览的 SwiftUI 或 UIKit 项目。你可以先创建 SwiftUI/UIKit 文件，然后点刷新扫描。"
            return
        }
        guard entry.supportsInteractivePreview else {
            diagnostics = [SimulatorDiagnostic(
                severity: .warning,
                file: (entry.entryFile as NSString).lastPathComponent,
                line: 1,
                message: "「\(entry.displayName)」是 \(entry.kind.displayTitle)，没有 SwiftUI / UIKit 界面入口，无法进行交互预览。请前往「环境」执行原生检查或导出未签名 IPA。"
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
                selectedTab = .logs
            } else {
                renderedSnapshot = session.snapshot
                isPreviewRunning = true
                selectedTab = .app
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
            selectedTab = .logs
        }
    }

    func stopPreview(silent: Bool = false) {
        previewSession = nil
        renderedSnapshot = nil
        isPreviewRunning = false
        previewFrameworkLabel = ""
        if !silent {
            statusBanner = "交互预览已停止。"
            appendLog("[模拟器] 交互预览已停止")
        }
    }

    func rerunPreview() {
        stopPreview(silent: true)
        scanEntriesAndRun()
    }

    private func scanEntriesAndRun() {
        guard !closed else { return }
        let rootURL = root
        let mode = workspaceMode
        let expectedFP = directoryFingerprint
        let preferredID = selectedEntryID
        scanning = true
        scanTask?.cancel()
        scanTask = Task { @MainActor [weak self] in
            defer { self?.scanning = false }
            do {
                let found = try await Task.detached(priority: .userInitiated) {
                    let liveFP = try BotWorkspace.directoryFingerprint(rootURL)
                    guard liveFP == expectedFP else {
                        throw Failure("目录已变化或被替换，未执行代码。")
                    }
                    let workspace = try Workspace(rootURL, mode: mode)
                    return try SimulatorScanner.scan(workspace: workspace)
                }.value
                guard !Task.isCancelled, let self, !self.closed else { return }
                self.entries = found
                if found.contains(where: { $0.id == preferredID }) {
                    self.selectedEntryID = preferredID
                } else if let first = found.first {
                    self.selectedEntryID = first.id
                }
                self.runPreview()
            } catch is CancellationError {
                return
            } catch {
                guard let self, !self.closed else { return }
                self.errorBanner = error.localizedDescription
            }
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
    }

    private func syncFromPreviewSession(_ session: SimulatorSession) {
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
        selectedTab = .logs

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
    let compactBackButton: Bool
    let close: () -> Void

    @State private var showingToolchainSettings = false
    @State private var paneWidth: CGFloat = 0

    private var narrowHeader: Bool {
        paneWidth > 0 && paneWidth < 340
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            controlStrip
            Divider().opacity(0.6)
            tabPickerStrip
            Divider().opacity(0.5)
            bodyContent
        }
        .background(Color.white)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: SimulatorPaneWidthKey.self, value: proxy.size.width)
            }
        }
        .onPreferenceChange(SimulatorPaneWidthKey.self) { next in
            if abs(paneWidth - next) > 0.5 { paneWidth = next }
        }
        .sheet(isPresented: $showingToolchainSettings, onDismiss: {
            controller.refreshCapabilities()
        }) {
            ToolchainView(focusSigningCertificate: true)
        }
        .onAppear {
            controller.refreshCapabilities()
        }
        .accessibilityIdentifier("split-simulator-pane")
    }

    private var header: some View {
        ZStack {
            HStack(spacing: 0) {
                if compactBackButton {
                    Button(action: close) {
                        HStack(spacing: 3) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 14, weight: .semibold))
                            Text("返回")
                                .font(.system(size: 14.5, weight: .medium))
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("返回聊天")
                    .accessibilityIdentifier("simulator-back")
                } else {
                    Button {
                        controller.scanEntries()
                        controller.refreshCapabilities()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 14.5, weight: .semibold))
                            .frame(width: 36, height: 42)
                    }
                    .disabled(controller.scanning || controller.isBuilding)
                    .accessibilityLabel("刷新项目入口与环境")
                    .accessibilityIdentifier("simulator-refresh")
                }

                Spacer()

                if controller.isBuilding {
                    Button { controller.cancelNativeOperation() } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.orange)
                            .frame(width: 34, height: 42)
                    }
                    .accessibilityLabel("停止原生构建")
                    .accessibilityIdentifier("simulator-cancel-build")
                }

                if !compactBackButton {
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 40, height: 44)
                    }
                    .accessibilityLabel("关闭模拟器")
                    .accessibilityIdentifier("simulator-close")
                } else {
                    Button {
                        controller.scanEntries()
                        controller.refreshCapabilities()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 14.5, weight: .semibold))
                            .frame(width: 38, height: 44)
                    }
                    .disabled(controller.scanning || controller.isBuilding)
                    .accessibilityLabel("刷新项目入口与环境")
                    .accessibilityIdentifier("simulator-refresh")
                }
            }

            VStack(spacing: 2) {
                HStack(spacing: 5) {
                    if controller.isBuilding {
                        ProgressView().controlSize(.mini).tint(.orange)
                    } else {
                        Circle()
                            .fill(controller.isPreviewRunning ? mint : Color(white: 0.72))
                            .frame(width: 7.5, height: 7.5)
                    }
                    Text("模拟器")
                        .fontWeight(.semibold)
                        .lineLimit(1)
                }
                .font(.system(size: 14.5))

                HStack(spacing: 4) {
                    Text(compactBackButton ? "预览" : "分屏")
                        .fontWeight(.medium)
                        .foregroundStyle(mint)
                    Text("·")
                    Text(verbatim: controller.scopeTitle)
                    if let branch = controller.branchTitle, !branch.isEmpty {
                        Text("(\(branch))")
                    }
                }
                .font(.system(size: 11.5))
                .foregroundStyle(muted)
                .lineLimit(1)
                .truncationMode(.middle)
            }
            .padding(.horizontal, compactBackButton ? 74 : 48)
            .allowsHitTesting(false)
        }
        .frame(height: 48)
        .padding(.horizontal, 4)
        .buttonStyle(.plain)
        .background(Color.white)
    }

    private var controlStrip: some View {
        HStack(spacing: 6) {
            Menu {
                if controller.entries.isEmpty {
                    Text("未发现 SwiftUI / UIKit 入口")
                } else {
                    ForEach(controller.entries) { entry in
                        Button {
                            controller.selectEntry(entry.id)
                        } label: {
                            HStack {
                                Text(entry.displayName + " · " + entry.kind.badge)
                                if entry.id == controller.selectedEntry?.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                Divider()
                Button("重新扫描工作区", systemImage: "arrow.clockwise") {
                    controller.scanEntries()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "app.dashed")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(mint)
                    Text(verbatim: controller.selectedEntry?.displayName ?? (controller.scanning ? "扫描中…" : "选择入口"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(muted)
                }
                .padding(.horizontal, 9)
                .frame(height: 32)
                .background(surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("选择模拟器入口")
            .accessibilityIdentifier("simulator-entry-picker")

            Spacer(minLength: 4)

            if controller.isPreviewRunning {
                Button {
                    controller.rerunPreview()
                } label: {
                    Label(narrowHeader ? "" : "重跑", systemImage: "arrow.clockwise")
                        .labelStyle(CompactOptionalLabelStyle(hideTitle: narrowHeader))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .padding(.horizontal, narrowHeader ? 9 : 10)
                        .frame(height: 32)
                        .background(surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("重新读取代码并重跑预览")
                .accessibilityIdentifier("simulator-rerun")

                Button {
                    controller.stopPreview()
                } label: {
                    Label(narrowHeader ? "" : "停止", systemImage: "stop.fill")
                        .labelStyle(CompactOptionalLabelStyle(hideTitle: narrowHeader))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, narrowHeader ? 9 : 10)
                        .frame(height: 32)
                        .background(Color.orange, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("停止预览")
                .accessibilityIdentifier("simulator-stop")
            } else {
                Button {
                    controller.runPreview()
                } label: {
                    Label("运行", systemImage: "play.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .background(
                            controller.selectedEntry?.supportsInteractivePreview == true ? Color(white: 0.09) : Color(white: 0.65),
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .disabled(controller.scanning || controller.selectedEntry == nil)
                .accessibilityLabel("运行交互预览")
                .accessibilityIdentifier("simulator-run")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.white)
    }

    private var tabPickerStrip: some View {
        HStack(spacing: 6) {
            ForEach(SplitSimulatorController.PanelTab.allCases) { tab in
                let active = controller.selectedTab == tab
                Button {
                    controller.selectedTab = tab
                } label: {
                    HStack(spacing: 4) {
                        Text(tab.rawValue)
                            .font(.system(size: 12.5, weight: active ? .semibold : .medium))
                        if tab == .logs {
                            let issueCount = controller.diagnostics.filter { $0.severity != .info }.count
                            if issueCount > 0 {
                                Text("\(issueCount)")
                                    .font(.system(size: 10, weight: .bold))
                                    .monospacedDigit()
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(controller.diagnostics.contains { $0.severity == .error } ? Color.red : Color.orange, in: Capsule())
                            }
                        }
                    }
                    .foregroundStyle(active ? Color.primary : muted)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(active ? Color(white: 0.91) : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("simulator-tab-" + tab.rawValue)
            }
            Spacer(minLength: 0)
            if controller.selectedTab == .app && controller.isPreviewRunning {
                Menu {
                    ForEach(SplitSimulatorController.ViewportPreset.allCases) { preset in
                        Button {
                            controller.viewportPreset = preset
                        } label: {
                            HStack {
                                Text(preset.rawValue)
                                if controller.viewportPreset == preset { Image(systemName: "checkmark") }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: controller.viewportPreset == .phone ? "iphone" : (controller.viewportPreset == .pad ? "ipad" : "rectangle.inset.filled"))
                            .font(.system(size: 11))
                        Text(controller.viewportPreset.rawValue)
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(muted)
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(surface, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.white)
    }

    @ViewBuilder
    private var bodyContent: some View {
        VStack(spacing: 0) {
            if let error = controller.errorBanner {
                SettingsNotice(tone: .error, text: error)
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                    .accessibilityIdentifier("simulator-error-banner")
            } else if let status = controller.statusBanner {
                SettingsNotice(tone: .info, text: status)
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                    .accessibilityIdentifier("simulator-status-banner")
            }

            switch controller.selectedTab {
            case .app:
                appViewportTab
            case .logs:
                logsTab
            case .environment:
                environmentTab
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.white)
    }

    // MARK: - Tab 1: Interactive Preview Canvas

    private var appViewportTab: some View {
        Group {
            if controller.isPreviewRunning, let snap = controller.renderedSnapshot {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles.rectangle.stack")
                            .font(.system(size: 10.5))
                            .foregroundStyle(mint)
                        Text(verbatim: "\(controller.previewFrameworkLabel)（受支持子集 · 非原生 Mach-O 二进制执行）")
                            .font(.system(size: 11))
                            .foregroundStyle(muted)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Color(white: 0.975))
                    .overlay(alignment: .bottom) { Divider().opacity(0.6) }

                    GeometryReader { geo in
                        let targetWidth = viewportWidth(available: geo.size.width)
                        ZStack {
                            Color(white: 0.965)
                            Group {
                                switch snap {
                                case .swiftUI(let root, _):
                                    SimulatorSwiftUICanvas(node: root, controller: controller)
                                case .uikit(let scene):
                                    SimulatorUIKitCanvas(scene: scene, controller: controller)
                                }
                            }
                            .frame(maxWidth: targetWidth, maxHeight: .infinity)
                            .background(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: controller.viewportPreset == .fit ? 0 : 18, style: .continuous))
                            .overlay {
                                if controller.viewportPreset != .fit {
                                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .stroke(Color.black.opacity(0.12), lineWidth: 1)
                                }
                            }
                            .padding(controller.viewportPreset == .fit ? 0 : 10)
                        }
                        .frame(width: geo.size.width, height: geo.size.height)
                    }
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 10) {
                            Image(systemName: "apps.iphone")
                                .font(.system(size: 24, weight: .medium))
                                .foregroundStyle(Color(red: 0.44, green: 0.34, blue: 0.90))
                                .frame(width: 44, height: 44)
                                .background(Color(red: 0.44, green: 0.34, blue: 0.90).opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            VStack(alignment: .leading, spacing: 3) {
                                Text("本机应用交互预览与编译验证")
                                    .font(.system(size: 16, weight: .semibold))
                                Text("安全隔离 · 不会自动执行外部或未确认的文件")
                                    .font(.caption)
                                    .foregroundStyle(muted)
                            }
                        }

                        if let entry = controller.selectedEntry {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(verbatim: entry.displayName)
                                        .font(.subheadline.weight(.semibold))
                                    Spacer()
                                    SettingsBadge(text: entry.kind.badge, tone: entry.supportsInteractivePreview ? .positive : .neutral)
                                }
                                Text(verbatim: "入口文件：\(entry.entryFile)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(muted)
                                Text(verbatim: "目录：\(entry.folderPath == "." ? "工作区根目录" : entry.folderPath) · 共 \(entry.sourceFiles.count) 个源文件")
                                    .font(.caption)
                                    .foregroundStyle(muted)

                                HStack(spacing: 8) {
                                    if entry.supportsInteractivePreview {
                                        Button {
                                            controller.runPreview()
                                        } label: {
                                            Label("运行交互预览", systemImage: "play.fill")
                                                .font(.subheadline.weight(.semibold))
                                                .frame(maxWidth: .infinity, minHeight: 36)
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(Color(white: 0.09))
                                        .foregroundStyle(.white)
                                    }
                                    Button {
                                        controller.runNativeOperation(.typecheck)
                                    } label: {
                                        Label("原生检查", systemImage: "checkmark.shield")
                                            .font(.subheadline.weight(.medium))
                                            .frame(maxWidth: .infinity, minHeight: 36)
                                    }
                                    .buttonStyle(.bordered)
                                    .disabled(controller.isBuilding)
                                }
                                .padding(.top, 4)
                            }
                            .padding(12)
                            .background(surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        } else {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(controller.scanning ? "正在扫描当前工作区…" : "未发现 SwiftUI / UIKit 入口")
                                    .font(.subheadline.weight(.semibold))
                                Text("在当前项目或工作树中添加包含 SwiftUI App/View 或 UIKit UIViewController 的 Swift 文件后，点右上角刷新即可选择并运行。")
                                    .font(.caption)
                                    .foregroundStyle(muted)
                            }
                            .padding(12)
                            .background(surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("能力区分说明")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(muted)
                            Text("• 交互预览：使用公开 SwiftUI / UIKit 接口在 Sauger 内直接运行受支持的用户项目界面，支持修改后一键重跑。")
                            Text("• 原生检查与导出：调用内置 CoreCompiler / MDK 与 iPhoneOS 26.5 SDK 进行真实 arm64 类型检查、链接及未签名 IPA 导出。")
                            Text("• 平台边界：受 iOS 代码签名与沙盒保护限制，不能在应用内直接启动任意新编译的原生 Mach-O 二进制。")
                        }
                        .font(.caption)
                        .foregroundStyle(muted)
                        .padding(12)
                        .background(Color(white: 0.975), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .padding(14)
                }
            }
        }
    }

    private func viewportWidth(available: CGFloat) -> CGFloat {
        switch controller.viewportPreset {
        case .fit: return available
        case .phone: return min(available - 20, 390)
        case .pad: return min(available - 20, 768)
        }
    }

    // MARK: - Tab 2: Diagnostics & Runtime Logs

    private var logsTab: some View {
        VStack(spacing: 0) {
            HStack {
                Text("诊断、控制台与原生构建日志")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(muted)
                Spacer()
                Button("清空") { controller.clearLogs() }
                    .font(.caption.weight(.medium))
                    .disabled(controller.consoleLogs.isEmpty && controller.nativeBuildLog.isEmpty && controller.localPipelineLogs.isEmpty)
                    .accessibilityIdentifier("simulator-logs-clear")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(white: 0.98))
            Divider().opacity(0.6)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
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
                        HStack(spacing: 8) {
                            Button("手动未签名 IPA") { controller.runNativeOperation(.package) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .frame(maxWidth: .infinity)
                                .disabled(controller.isBuilding || controller.selectedEntry == nil)
                                .accessibilityIdentifier("simulator-export-unsigned-ipa")
                            Button("本机签名导出 IPA") { controller.runNativeOperation(.packageSigned) }
                                .buttonStyle(.borderedProminent)
                                .tint(Color(white: 0.09))
                                .foregroundStyle(.white)
                                .controlSize(.small)
                                .frame(maxWidth: .infinity)
                                .disabled(controller.isBuilding || controller.selectedEntry == nil || !controller.signingPreflight.allRequirementsMet)
                                .accessibilityIdentifier("simulator-export-signed-ipa")
                        }
                    }
                }
                .padding(12)
                .background(surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                // Card 3: Per-Project Auto-Signing & Provisioning Profile Preflight
                projectAutoSigningCard

                // Card 4: Pure On-Device Native Pipeline & Verified iOS Platform Blockers
                localNativePipelineCard

                // Card 5: Platform Boundary & Nyxian Comparison
                capabilityCard(
                    title: "原生二进制应用内运行边界",
                    badge: "受 iOS 平台限制",
                    tone: .warning,
                    body: cap.inAppNativeBinaryBoundary + "\n\n" + cap.nyxianPathComparison
                )
            }
            .padding(12)
        }
    }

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

            if controller.availableProfiles.isEmpty {
                Text("尚未导入 .mobileprovision 描述文件，请前往「设置 → 开发工具链」导入。")
                    .font(.caption)
                    .foregroundStyle(muted)
            } else {
                Picker("描述文件", selection: Binding(
                    get: { controller.signingConfig.selectedProfileID ?? "" },
                    set: { id in
                        controller.updateSigningConfig { $0.selectedProfileID = id.isEmpty ? nil : id }
                    }
                )) {
                    Text("未选择").tag("")
                    ForEach(controller.availableProfiles) { profile in
                        Text("\(profile.name) · \(profile.primaryTeamID ?? "")").tag(profile.id)
                    }
                }
                .font(.caption)
            }

            TextField("Bundle ID（留空使用 Info.plist：\(preflight.effectiveBundleID)）", text: Binding(
                get: { controller.signingConfig.bundleIdentifierOverride ?? "" },
                set: { value in controller.updateSigningConfig { $0.bundleIdentifierOverride = value } }
            ))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.caption.monospaced())
            .padding(.horizontal, 8)
            .frame(height: 32)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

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

            VStack(alignment: .leading, spacing: 4) {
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

private struct CompactOptionalLabelStyle: LabelStyle {
    let hideTitle: Bool
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
            if !hideTitle { configuration.title }
        }
    }
}

private struct SimulatorPaneWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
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
