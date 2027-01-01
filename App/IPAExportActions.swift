import SwiftUI
import UIKit
import UniformTypeIdentifiers

private struct IPAActivitySheet: UIViewControllerRepresentable {
    let snapshot: IPAExportSnapshot

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [snapshot.url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct IPAExportActions: View {
    @ObservedObject var controller: SplitSimulatorController
    var installOnly = false
    @ObservedObject private var installer = LocalIPAInstaller.shared
    private var mode: InstallMode { controller.targets.installMode }
    private var panel: SplitSimulatorController.Detail { installOnly ? .install : .signing }
    @State private var candidates: [(target: SimulatorTargets.Install, valid: Bool)] = []
    @State private var loading = true
    @State private var listError = ""
    @State private var pendingInstall: SimulatorTargets.Install?
    @State private var pendingRecord: LocalRunRecord?
    @State private var eviction = 0
    @State private var verification: Task<Void, Never>?
    @State private var saveFile: IPAExportSnapshot?
    @State private var shareFile: IPAExportSnapshot?
    @State private var preparing = false
    @State private var notice = ""
    @State private var buildProgress = ""
    @State private var package: LocalInstallPackage?
    @State private var password = ""
    @State private var externalIdentity = false
    @State private var identity: URL?
    @State private var enteringPassword = false
    @State private var pendingRequest: SplitSimulatorController.PanelRequest?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !installOnly { buildActions }
            if let operation = controller.activeNativeOp {
                ProgressView(buildProgress.isEmpty ? operation.rawValue : buildProgress)
            } else if preparing {
                ProgressView("复核构建记录和 IPA 内容…")
            }
            if !installOnly || candidates.contains(where: { $0.valid }) {
                installSettings.disabled(preparing || installer.active)
            }
            if installOnly {
                installChoices
            } else if let record = controller.exportResult {
                Divider()
                Text(record.signingVerified ? "已签名并通过独立验签" : "未签名 IPA").font(.headline)
                Text(record.artifactPath ?? "").font(.caption).textSelection(.enabled)
                Text("SHA-256  " + (record.artifactSHA256 ?? "")).font(.caption2.monospaced()).textSelection(.enabled)
                HStack {
                    Button("保存至文件", systemImage: "folder") { export(record, share: false) }
                    Button("分享", systemImage: "square.and.arrow.up") { export(record, share: true) }
                }.buttonStyle(.bordered).disabled(busy)
                if record.mode == .signedExport && record.signed && record.signingVerified {
                    if current(record) {
                        Button(installTitle(record), systemImage: "iphone.and.arrow.forward") {
                            beginInstall(record)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || installer.active)
                        .accessibilityIdentifier("simulator-install-local")
                        Text("开发签名还需设备在描述文件内、开启开发者模式，系统可能拒绝无线安装。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        expiredExport(record.bundleID)
                    }
                }
            }
            installState
            if !notice.isEmpty { Text(notice).font(.footnote).textSelection(.enabled) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onReceive(NotificationCenter.default.publisher(for: .nativePackageProgress)) { event in
            guard event.userInfo?["root"] as? String == controller.canonicalRootPath,
                  controller.activeNativeOp != nil, let title = event.object as? String else { return }
            buildProgress = title
        }
        .onReceive(NotificationCenter.default.publisher(for: LocalRunSessionRegistry.didEvict)
            .receive(on: DispatchQueue.main)) { _ in eviction += 1 }
        .task(id: installOnly ? [controller.targetRevision, eviction] : []) {
            if installOnly {
                let revision = controller.targetRevision
                let generation = eviction
                @MainActor func stillCurrent() -> Bool {
                    !Task.isCancelled && controller.detail == .install &&
                        controller.targetRevision == revision && eviction == generation
                }
                guard stillCurrent() else { return }
                loading = true
                listError = ""
                candidates = []
                do {
                    guard controller.workspaceMode == .project, controller.workspaceIsCurrent else {
                        throw Failure("请先打开有效的本机项目。")
                    }
                    let workspace = try Workspace(controller.root, mode: controller.workspaceMode)
                    let items = try await controller.targets.checkedInstalls(in: workspace)
                    guard stillCurrent() else { return }
                    guard controller.workspaceIsCurrent else { throw Failure("当前项目已变化，请重新打开模拟器。") }
                    candidates = items
                } catch is CancellationError { return }
                catch {
                    guard stillCurrent() else { return }
                    listError = error.localizedDescription
                }
                loading = false
                return
            }
            guard let request = controller.pendingRequest, let record = controller.exportResult else { return }
            controller.pendingRequest = nil
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            guard request.isCurrent(), controller.detail == .signing, controller.workspaceIsCurrent,
                  controller.exportResult == record, !busy else { return }
            switch request.action {
            case "save_request", "share_request": export(record, share: request.action == "share_request", request: request)
            case "install_request" where !installer.active: beginInstall(record, request: request)
            default: break
            }
        }
        .sheet(item: $saveFile) { file in
            IPAExportPicker(snapshot: file) { saved in
                saveFile = nil
                notice = saved ? "已保存 IPA。" : "已取消保存。"
            }
        }
        .sheet(item: $shareFile) { file in IPAActivitySheet(snapshot: file) }
        .alert("本机 HTTPS 身份密码", isPresented: $enteringPassword) {
            SecureField("P12 或 PFX 密码", text: $password)
            Button("取消", role: .cancel) { clearPending() }
            Button("使用此身份安装") { submitInstall() }
        } message: {
            if let package {
                Text("\(package.name) · \(package.bundleID) · \(package.version)\n密码只用于读取所选 HTTPS 身份。安装结果由 iOS 决定。")
            }
        }
        .onDisappear { clearPending() }
    }

    @ViewBuilder private var buildActions: some View {
        Button("核验、编译并签名打包", systemImage: "signature") {
            notice = ""
            buildProgress = "正在核验项目签名…"
            controller.runNativeOperation(.packageSigned)
        }
        .accessibilityIdentifier("simulator-export-signed-ipa")
        .buttonStyle(.borderedProminent)
        .disabled(busy || installer.active || controller.selectedEntry == nil || !controller.signingPreflight.allRequirementsMet)
        Button("导出未签名 IPA", systemImage: "archivebox") {
            notice = ""
            buildProgress = "正在启动编译器…"
            controller.runNativeOperation(.package)
        }
        .accessibilityIdentifier("simulator-export-unsigned-ipa")
        .buttonStyle(.bordered)
        .disabled(busy || installer.active || controller.selectedEntry == nil)
    }

    private func current(_ record: LocalRunRecord) -> Bool {
        record.isVerifiedSignedExport &&
            (try? LocalRunSessionRegistry.shared.record(runID: record.id, workspaceRoot: controller.root)) == record
    }

    private func expiredExport(_ name: String) -> some View {
        Text("\(name) · 签名导出记录已失效，请重新签名导出。")
            .font(.footnote).foregroundStyle(.secondary)
    }

    @ViewBuilder private var installChoices: some View {
        if loading {
            ProgressView("正在核对安装清单…")
        } else if !listError.isEmpty {
            Text(listError).foregroundStyle(.red)
        } else if candidates.isEmpty {
            ContentUnavailableView("安装清单为空", systemImage: "arrow.down.to.line",
                description: Text("请让助手将本项目已验签的 IPA 加入安装清单。"))
        } else {
            ForEach(candidates, id: \.target.id) { item in
                let target = item.target
                let title = "\(target.name) · \(target.version) (\(target.build))"
                if item.valid {
                    Button {
                        do {
                            guard controller.workspaceIsCurrent, try controller.targets.installs().contains(target) else {
                                throw Failure("安装清单已变化，请重新选择。")
                            }
                            let workspace = try Workspace(controller.root, mode: controller.workspaceMode)
                            beginInstall(try target.record(in: workspace), target: target)
                        } catch { notice = GuestDiagnostic.clean(error.localizedDescription, workspace: controller.root) }
                    } label: {
                        VStack(alignment: .leading) {
                            Text("安装 \(title)")
                            Text("\(target.bundleID) · \(target.sha256.prefix(12))").font(.caption)
                        }
                    }
                    .buttonStyle(.bordered).disabled(busy || installer.active)
                } else {
                    Text("\(title) · 文件或签名导出记录已失效，请让助手重新导出并更新安装清单。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var modeExplanation: String {
        mode == .local
            ? "清单与 IPA 仅在本机通过 HTTPS 提供。系统可能联网查询回环主机名，不会改用外部清单。"
            : "需要联网。点按外部清单安装后，系统会向 https://api.palera.in/genPlist 提交应用名、包名、版本和含随机令牌的本机临时 URL。该第三方生成并控制安装清单，可能记录这些信息，请核对系统提示。IPA 仅由本机 HTTP 回环服务提供，不上传 IPA、证书或密钥。"
    }

    private var installSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(modeExplanation).font(.caption).foregroundStyle(.secondary)
            if mode == .local {
                Text("旧版 IP 证书请先在下方 HTTPS 设置中更新。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if mode == .local { LocalHTTPSSetup(external: $externalIdentity) }
        }
    }

    private func installTitle(_ record: LocalRunRecord) -> String {
        if installer.recordID == record.id && !installer.active {
            return mode == .local ? "重新核验并重试本机安装…" : "重新核验并请求外部清单…"
        }
        return mode == .local ? "使用本机证书安装" : "使用外部清单安装"
    }

    private var showingSession: Bool {
        guard let id = installer.recordID else { return false }
        return installOnly ? candidates.contains { $0.target.runID == id } : controller.exportResult?.id == id
    }

    @ViewBuilder private var installState: some View {
        if installer.active, showingSession {
            Button("停止本机服务", role: .destructive) { installer.stop() }
        }
        if installer.active && !showingSession {
            Text("另一个安装会话正在使用本机服务，最长三分钟。").font(.footnote)
        } else if showingSession {
            Text(installer.status).font(.footnote)
            if installer.total > 0 {
                ProgressView(value: Double(installer.transferred), total: Double(installer.total)) {
                    Text("IPA 已发送 \(installer.transferred) / \(installer.total) B").font(.caption)
                }
            }
            DisclosureGroup("本机服务诊断") {
                Text(installer.diagnostics.joined(separator: "\n"))
                    .font(.caption.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("提交后的回环请求不含自检，无法确认请求方身份或最终安装结果。停止后可重试，本机证书模式会优先尝试其他受信回环主机名。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var busy: Bool {
        preparing || controller.isBuilding || controller.scanning
    }

    private func clearPending() {
        enteringPassword = false
        verification?.cancel()
        verification = nil
        pendingRecord = nil
        pendingInstall = nil
        pendingRequest = nil
        identity = nil
        package = nil
        password = ""
        preparing = false
    }

    private func export(_ record: LocalRunRecord, share: Bool, request: SplitSimulatorController.PanelRequest? = nil) {
        guard !busy, controller.workspaceIsCurrent, controller.exportResult == record else { return }
        preparing = true
        notice = ""
        verification = Task {
            defer { preparing = false; verification = nil }
            do {
                let workspace = try Workspace(controller.root, mode: controller.workspaceMode)
                let snapshot = try await IPAContainerStore.shared.snapshot(record, in: workspace)
                guard !Task.isCancelled, request?.isCurrent() != false, controller.detail == .signing,
                      controller.workspaceIsCurrent, controller.exportResult == record else { return }
                if share { shareFile = snapshot } else { saveFile = snapshot }
            } catch { notice = NativeRunRedactor.redact(error.localizedDescription, workspaceRoot: controller.root) }
        }
    }

    private func beginInstall(_ record: LocalRunRecord, request: SplitSimulatorController.PanelRequest? = nil,
                              target: SimulatorTargets.Install? = nil) {
        guard !busy, !installer.active, controller.workspaceIsCurrent, controller.detail == panel,
              installOnly ? target != nil : controller.exportResult == record else { return }
        let step = IPAInstallAuthorization.next(mode:mode,externalIdentity:externalIdentity,userInitiated:request == nil)
        guard step != .requireUserSelection else {
            notice = "外部清单涉及第三方服务，请核对上方导出信息后点按安装。"
            return
        }
        preparing = true
        notice = ""
        pendingRecord = record
        pendingInstall = target
        pendingRequest = request
        verification = Task {
            do {
                let workspace = try Workspace(controller.root, mode: controller.workspaceMode)
                let verified = try await LocalInstallPackage.verified(record, in: workspace, target: target)
                guard !Task.isCancelled else { return }
                guard preparing, request?.isCurrent() != false, controller.detail == panel,
                      controller.workspaceIsCurrent, pendingRecord == record,
                      selectionIsCurrent(record) else {
                    notice = "项目、安装清单或导出记录已变化，未提交安装。"
                    clearPending()
                    return
                }
                package = verified
                if step == .submit {
                    submitInstall()
                    return
                }
                ToolchainSystemFilePicker.present(contentTypes: [.item], asCopy: false, onPick: { url in
                    guard preparing, pendingRecord == record, package != nil else { return }
                    guard ["p12", "pfx"].contains(url.pathExtension.lowercased()) else {
                        notice = "请为本机 HTTPS 选择 .p12 或 .pfx 身份。"
                        clearPending()
                        return
                    }
                    identity = url
                    presentAfterPicker()
                }, onCancel: { clearPending() }, onError: { reason in
                    notice = reason
                    clearPending()
                })
            } catch {
                guard !Task.isCancelled else { return }
                notice = NativeRunRedactor.redact(error.localizedDescription, workspaceRoot: controller.root)
                clearPending()
            }
        }
    }

    private func selectionIsCurrent(_ record: LocalRunRecord) -> Bool {
        guard current(record) else { return false }
        if !installOnly { return controller.exportResult == record }
        guard let target = pendingInstall, target.runID == record.id else { return false }
        return (try? controller.targets.installs().contains(target)) == true
    }

    private func submitInstall() {
        defer { clearPending() }
        guard !Task.isCancelled, !installer.active, controller.detail == panel, controller.workspaceIsCurrent,
              let package, let record = pendingRecord, selectionIsCurrent(record),
              pendingRequest?.isCurrent() != false, mode != .oneTap || pendingRequest == nil,
              mode != .local || !externalIdentity || identity != nil else {
            notice = "项目、导出记录或安装身份已变化，未提交安装。"
            return
        }
        installer.start(package: package, recordID: record.id, mode: mode, url: identity, password: password)
    }

    private func presentAfterPicker(_ attempts: Int = 15) {
        guard package != nil, identity != nil, mode == .local, externalIdentity else { return }
        if ToolchainSystemFilePicker.isModalTransitionInProgress() {
            guard attempts > 0 else { notice = "文件选择器尚未关闭，请重试。"; clearPending(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { presentAfterPicker(attempts - 1) }
        } else { enteringPassword = true }
    }
}
