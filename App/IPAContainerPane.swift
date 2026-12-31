import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Export a temporary, verified file by copy. The original library URL is
/// never handed to a file provider or loaded into a FileWrapper.
struct IPAExportPicker: UIViewControllerRepresentable {
    let snapshot: IPAExportSnapshot
    let completed: (Bool) -> Void

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let picker: IPAExportPicker
        init(_ picker: IPAExportPicker) { self.picker = picker }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            picker.completed(!urls.isEmpty)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            picker.completed(false)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [snapshot.url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}

/// Resolve the presenting window from the library sheet, not a different
/// foreground window when iPad multitasking is in use.
private struct IPAPickerAnchor: UIViewRepresentable {
    final class Reference { weak var view: UIView? }
    let reference: Reference
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        reference.view = view
        return view
    }
    func updateUIView(_ view: UIView, context: Context) { reference.view = view }
}

struct IPAContainerPane: View {
    @ObservedObject var controller: SplitSimulatorController
    private let store = IPAContainerStore.shared
    @State private var records = [IPAContainer]()
    @State private var products = [IPAContainerStore.Product]()
    @State private var selected: UUID?
    @State private var picking = false
    @State private var anchor = IPAPickerAnchor.Reference()
    @State private var exportSnapshot: IPAExportSnapshot?
    @State private var operation: Task<Void, Never>?
    @State private var progress = ""
    @State private var message = ""
    @State private var failed = false
    @State private var showCapabilities = false
    @State private var showProjectProducts = false
    #if SAUGER_LIVE_PROCESS
    @State private var liveProcessProbe: LiveProcessProbeReport?
    @State private var liveProcessPingResult: LiveProcessPingResult?
    @State private var pingingLiveProcess = false
    #endif

    private let cardBackground = Color(white: 0.965)
    private let cardCornerRadius: CGFloat = 14

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                addCopyCard
                copiesSectionCard
                DisclosureGroup("运行环境详情") { statusAndCapabilitiesCard }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color.white)
        .font(.subheadline)
        .background(IPAPickerAnchor(reference: anchor))
        .safeAreaInset(edge: .bottom) {
            if operation != nil || !message.isEmpty {
                HStack(spacing: 8) {
                    if operation != nil {
                        ProgressView()
                        Text(progress)
                            .font(.footnote)
                        Spacer(minLength: 0)
                    } else {
                        Label(message, systemImage: failed ? "exclamationmark.triangle" : "checkmark.circle")
                            .font(.footnote)
                            .foregroundStyle(failed ? Color.red : Color.secondary)
                            .lineLimit(4)
                            .accessibilityIdentifier("simulator-ipa-result")
                        Spacer(minLength: 0)
                        Button("关闭提示", systemImage: "xmark.circle") { message = "" }
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity)
                .background(Color(white: 0.97))
                .overlay(alignment: .top) {
                    Divider()
                }
            }
        }
        .task(id: controller.activeLocalRun?.artifactPath) {
            reload()
            #if SAUGER_LIVE_PROCESS
            refreshLiveProcessProbe()
            #endif
        }
        .task {
            guard let request = controller.pendingRequest else { return }
            controller.pendingRequest = nil
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            if let operation { await operation.value }
            guard !Task.isCancelled, request.isCurrent(), controller.workspaceIsCurrent, controller.detail == .library else { return }
            if request.action == "import_request" { pickIPA(request:request) }
        }
        .onDisappear { operation?.cancel() }
        .sheet(item: $exportSnapshot) { snapshot in
            IPAExportPicker(snapshot: snapshot) { saved in
                exportSnapshot = nil
                if saved { failed = false; message = "已重新导出原始 IPA" }
            }
        }
    }

    // MARK: - Card 1: LiveProcess Status & Local Capabilities

    private var statusAndCapabilitiesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            #if SAUGER_LIVE_PROCESS
            if let preflight = controller.liveProcessPreflight {
                if preflight.allPassed {
                    Label("LiveProcess 宿主预检通过", systemImage: "play.rectangle.on.rectangle.fill")
                        .font(.subheadline.bold())
                        .foregroundStyle(.green)
                    Text(verbatim: preflight.summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Label("LiveProcess 容器待就绪（缺少前置条件）", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.bold())
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(preflight.blockingReasons, id: \.self) { reason in
                            Text("• " + reason)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                Label("正在检测 LiveProcess 容器环境…", systemImage: "puzzlepiece.extension")
                    .font(.subheadline.bold())
            }
            #else
            Label("仅管理 IPA · 无法在此启动", systemImage: "archivebox")
                .font(.subheadline.bold())
            Text("开发签名不会授予安装权限。当前默认构建未启用 LiveProcess 容器；如需在本机分屏直接运行 IPA，请使用 -LiveProcess 侧载构建。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            #endif

            Divider()

            DisclosureGroup("本机能力", isExpanded: $showCapabilities) {
                let cap = controller.capabilityReport
                VStack(alignment: .leading, spacing: 6) {
                    Text(ProcessInfo.processInfo.operatingSystemVersionString)
                    Text("原生编译器\(cap.nativeCompilerLinked ? "已就绪" : "未就绪") · SDK \(cap.sdkShortStatus)")
                    #if !SAUGER_LIVE_PROCESS
                    ForEach(NativeRunBlocker.iosOnDeviceBlockers.filter { $0.stage == "sandbox_amfi" || $0.stage == "app_extension" }) {
                        Text("• " + $0.title)
                    }
                    #endif
                    #if SAUGER_LIVE_PROCESS
                    liveProcessProbeSection(cap)
                    #endif
                    Text("上次检测 \(cap.checkedAt.formatted())")
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Button("重新检测") {
                            controller.refreshCapabilities()
                            #if SAUGER_LIVE_PROCESS
                            refreshLiveProcessProbe()
                            #endif
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Button("返回源码交互预览") {
                            controller.detail = nil
                            controller.runPreview()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.top, 2)
                }
                .font(.footnote)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            }
            .font(.footnote.weight(.medium))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: cardCornerRadius, style: .continuous))
    }

    private func pickIPA(request: SplitSimulatorController.PanelRequest? = nil) {
        guard !picking, operation == nil, controller.detail == .library else { return }
        guard let window = anchor.view?.window else {
            showError(Failure("项目窗口尚未就绪，请重试。"))
            return
        }
        picking = true
        ToolchainSystemFilePicker.present(
            contentTypes: [.item], asCopy: true, window: window,
            onPick: { url in
                picking = false
                guard controller.detail == .library, request?.isCurrent() != false, controller.workspaceIsCurrent else { return }
                perform("正在导入并复核 IPA") { workspace in
                    let item = try await store.importPickedFile(url, in: workspace)
                    selected = item.id
                    return "已保存 IPA 副本，未运行"
                }
            },
            onCancel: {
                picking = false
                if controller.detail == .library { reload() }
            },
            onError: { reason in picking = false; showError(Failure(reason)) }
        )
    }

    // MARK: - Card 2: Add IPA Copy

    private var addCopyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("添加应用副本")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button {
                    pickIPA()
                } label: {
                    Label("从文件导入 IPA", systemImage: "square.and.arrow.down")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(white: 0.12))
                .foregroundStyle(.white)
                .controlSize(.small)
                .accessibilityIdentifier("simulator-ipa-import")

                Button {
                    reload()
                } label: {
                    Label("刷新列表", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Divider()

            DisclosureGroup("本项目构建产物（\(products.count)）", isExpanded: $showProjectProducts) {
                VStack(alignment: .leading, spacing: 8) {
                    if products.isEmpty {
                        Text("暂无 IPA。可在签名与导出面板导出后刷新，或直接从源码运行。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(products) { product in
                            Button {
                                perform("正在校验项目产物") { workspace in
                                    let item = try await store.add(product, in: workspace)
                                    selected = item.id
                                    return "已保存项目副本，未运行"
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Label(URL(fileURLWithPath: product.id).lastPathComponent, systemImage: "plus.circle")
                                        .font(.footnote.weight(.medium))
                                    Text(verbatim: product.id)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Text(product.modified.formatted())
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.top, 6)
            }
            .font(.footnote.weight(.medium))

            Text("只选择你有权管理的 IPA。支持单架构或含 arm64 切片的 Fat IPA，压缩包 512 MiB、单文件 256 MiB、解包总量 1 GiB。准备运行容器仅在独立 Runtime 目录内完成解包、Dylib 化与本机重签，原始 IPA 保持只读不变。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .disabled(operation != nil || picking || controller.isBuilding)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: cardCornerRadius, style: .continuous))
    }

    // MARK: - Card 3: Current Project App Copies

    private var copiesSectionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("当前项目的应用副本（\(records.count)）")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if records.isEmpty {
                Text("还没有应用副本")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                VStack(spacing: 10) {
                    ForEach(records) { item in
                        copyCard(item)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: cardCornerRadius, style: .continuous))
    }

    private func copyCard(_ item: IPAContainer) -> some View {
        let isExpanded = Binding<Bool>(
            get: { selected == item.id },
            set: { selected = $0 ? item.id : nil }
        )
        return VStack(alignment: .leading, spacing: 8) {
            DisclosureGroup(isExpanded: isExpanded) {
                VStack(alignment: .leading, spacing: 8) {
                    details(item)
                }
                .padding(.top, 8)
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: item.name)
                            .font(.subheadline.bold())
                            .foregroundStyle(.primary)
                        Text(verbatim: item.bundleID)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("\(item.version) (\(item.build)) · \(item.importedAt.formatted()) · \(item.id.uuidString.prefix(8))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    #if SAUGER_LIVE_PROCESS
                    Button {
                        selected = item.id
                        controller.launchIPAContainer(item)
                    } label: {
                        Label("运行", systemImage: "play.fill")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.green.opacity(0.15), in: Capsule())
                            .foregroundStyle(.green)
                    }
                    .buttonStyle(.plain)
                    .disabled(operation != nil || controller.isBuilding)
                    .accessibilityIdentifier("simulator-ipa-quick-run-\(item.id.uuidString)")
                    #endif
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Copy Details & Actions

    @ViewBuilder private func details(_ item: IPAContainer) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.origin == .picker ? "来自系统文件选择器" : "来自项目构建目录")
            Text("主程序 \(item.executable) · arm64 · 最低 iOS \(item.minimumLabel)")
            Text("\(item.fileCount) 个文件 · \(ByteCountFormatter.string(fromByteCount: Int64(item.byteCount), countStyle: .file))")
            Text(item.hasSignatureCommand ? "检测到签名字段，未验证签名" : "主程序无签名字段")
            Text(item.matchesBuildRecord ? "导入时 CRC32 通过，SHA-256 与构建记录一致" : "导入时 CRC32 通过，已记录 SHA-256")
            Text(verbatim: item.sha256)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .font(.footnote)

        runtimeStatusSection(item)

        VStack(alignment: .leading, spacing: 8) {
            #if SAUGER_LIVE_PROCESS
            Button {
                selected = item.id
                controller.launchIPAContainer(item)
            } label: {
                Label("运行原生 App", systemImage: "play.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.green)
            .foregroundStyle(.white)
            .controlSize(.small)
            .disabled(operation != nil || controller.isBuilding)
            .accessibilityIdentifier("simulator-ipa-run-native")
            #endif

            HStack(spacing: 8) {
                Button {
                    perform("正在校验副本") { workspace in
                        try await store.verify(item, in: workspace)
                        return "副本 SHA-256 与导入时一致"
                    }
                } label: {
                    Label("校验副本", systemImage: "checkmark.shield")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(operation != nil)

                Button {
                    perform("正在核对导出内容") { workspace in
                        let snapshot = try await store.export(item, in: workspace)
                        try Task.checkCancellation()
                        exportSnapshot = snapshot
                        return ""
                    }
                } label: {
                    Label("重新导出 IPA", systemImage: "square.and.arrow.up")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(operation != nil)

                Button(role: .destructive) {
                    perform("正在删除副本") { workspace in
                        guard controller.activeGuestSession?.containerID != item.id, !controller.isBuilding,
                              try await store.list(in:workspace).contains(where:{ $0.id == item.id && $0.sha256 == item.sha256 })
                        else { throw Failure("此副本已变化或正在使用，无法删除。") }
                        try Task.checkCancellation()
                        guard controller.workspaceIsCurrent, controller.activeGuestSession?.containerID != item.id,
                              !controller.isBuilding else { throw Failure("工作区或运行状态已变化。") }
                        try await store.delete(item.id, in: workspace)
                        selected = nil
                        return "已删除副本，原文件未更改"
                    }
                } label: {
                    Label("删除此副本", systemImage: "trash")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(operation != nil || controller.isBuilding || controller.activeGuestSession?.containerID == item.id)
            }
            Text("删除此副本会同时移除其运行数据，原始 IPA、源码与签名资料保留。")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func runtimeStatusSection(_ item: IPAContainer) -> some View {
        Divider()
        if let rt = item.runtime, rt.patchedToDylib {
            VStack(alignment: .leading, spacing: 4) {
                Label("上次宿主准备记录", systemImage: "doc.text")
                    .font(.footnote.bold())
                    .foregroundStyle(.green)
                Text("重签 Team ID：\(rt.resignedTeamID ?? "未知") · 嵌套重签：\(rt.nestedBinariesSigned) 项")
                    .font(.caption)
                if let cd = rt.resignedCDHashSHA256, !cd.isEmpty {
                    Text("CDHash：\(String(cd.prefix(16)))…")
                        .font(.caption.monospaced())
                }
                if let lv = rt.kernelLVVerified {
                    Text("宿主 F_CHECK_LV：\(lv ? "通过" : "未通过")")
                        .font(.caption)
                        .foregroundStyle(lv ? Color.green : Color.orange)
                } else {
                    Text("宿主 F_CHECK_LV：未评估")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                #if SAUGER_LIVE_PROCESS
                Text("以上为宿主检查结果。扩展能否加载此应用仍由系统决定。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                #else
                Text("已完成解包、Dylib 化补丁与本机重签；需使用 -LiveProcess 构建以在分屏拉起原生界面。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                #endif
            }
        } else {
            Text("运行容器：未准备（尚未解包、Dylib 化或本机重签）")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func reload() {
        perform("正在读取列表") { _ in "" }
    }

    private func perform(_ title: String, _ action: @escaping @MainActor (Workspace) async throws -> String) {
        guard operation == nil, !picking else { return }
        progress = title
        message = ""
        failed = false
        operation = Task { @MainActor in
            defer { operation = nil }
            do {
                try Task.checkCancellation()
                guard controller.workspaceIsCurrent, controller.detail == .library else {
                    throw Failure("项目目录已更换，请重新打开模拟器。")
                }
                let workspace = try Workspace(controller.root, mode: controller.workspaceMode)
                message = try await action(workspace)
                records = try await store.list(in: workspace)
                products = try await store.products(in: workspace)
            } catch is CancellationError {
            } catch { showError(error) }
        }
    }

    private func showError(_ error: Error) {
        failed = true
        message = GuestDiagnostic.clean(error.localizedDescription, workspace: controller.root)
    }

    #if SAUGER_LIVE_PROCESS
    @ViewBuilder
    private func liveProcessProbeSection(_ cap: SimulatorCapabilityReport) -> some View {
        Divider()
        Label("LiveProcess 扩展诊断探针", systemImage: "puzzlepiece.extension")
            .font(.footnote.bold())
        Text("用于检测 PlugIns/LiveProcess.appex 签名、get-task-allow、Team ID 匹配及扩展通信连通性。")
            .foregroundStyle(.secondary)
        if let probe = liveProcessProbe {
            let teamCheck = probe.compareTeamID(certificateStatus: cap.signingStatus)
            Text("LiveProcess.appex：\(probe.isExtensionPresent ? "已内嵌" : "缺失")\(probe.extensionBundleID.isEmpty ? "" : " · \(probe.extensionBundleID)")")
            Text("NSExtension 解析：\(probe.extensionResolved ? "已解析" : "未解析")\(probe.extensionResolveError.map { "（\(GuestDiagnostic.clean($0))）" } ?? "")")
            Text("get-task-allow：宿主 \(Self.boolBadge(probe.hostGetTaskAllow)) · 扩展 \(Self.boolBadge(probe.extensionGetTaskAllow))")
            Text("Team ID 校验：\(teamCheck.summary)")
                .foregroundStyle(teamCheck.status == .mismatched ? Color.orange : Color.primary)
            if let ping = liveProcessPingResult {
                Text(GuestDiagnostic.clean(ping.summaryLine))
                    .foregroundStyle(ping.ok ? Color.green : Color.red)
            }
        } else {
            Text("正在探测 LiveProcess.appex…").foregroundStyle(.secondary)
        }
        Button {
            runLiveProcessPing()
        } label: {
            if pingingLiveProcess {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("正在拉起 LiveProcess 扩展探针…")
                }
            } else {
                Label("测试拉起 LiveProcess 扩展（阶段 0 探针）", systemImage: "bolt.horizontal.circle")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(pingingLiveProcess)
    }

    private static func boolBadge(_ value: Bool?) -> String {
        guard let value else { return "未知" }
        return value ? "true" : "false"
    }

    private func refreshLiveProcessProbe() {
        Task.detached(priority: .userInitiated) {
            let report = LiveProcessProbe.probe()
            await MainActor.run {
                liveProcessProbe = report
            }
        }
    }

    private func runLiveProcessPing() {
        guard !pingingLiveProcess else { return }
        pingingLiveProcess = true
        Task.detached(priority: .userInitiated) {
            let result = LiveProcessProbe.ping()
            let report = LiveProcessProbe.probe()
            await MainActor.run {
                liveProcessPingResult = result
                liveProcessProbe = report
                pingingLiveProcess = false
            }
        }
    }
    #endif
}
