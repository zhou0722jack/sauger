import SwiftUI
import UniformTypeIdentifiers

import UIKit

/// Export a temporary, verified file by copy. The original library URL is
/// never handed to a file provider or loaded into a FileWrapper.
private struct IPAExportPicker: UIViewControllerRepresentable {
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

struct IPAContainerPane: View {
    @ObservedObject var controller: SplitSimulatorController
    private let store = IPAContainerStore.shared
    @State private var records = [IPAContainer]()
    @State private var products = [IPAContainerStore.Product]()
    @State private var selected: UUID?
    @State private var pendingDelete: IPAContainer?
    @State private var picking = false
    @State private var exportSnapshot: IPAExportSnapshot?
    @State private var operation: Task<Void, Never>?
    @State private var progress = ""
    @State private var message = ""
    @State private var failed = false
    #if SAUGER_LIVE_PROCESS
    @State private var liveProcessProbe: LiveProcessProbeReport?
    @State private var liveProcessPingResult: LiveProcessPingResult?
    @State private var pingingLiveProcess = false
    #endif

    var body: some View {
        List {
            Section {
                #if SAUGER_LIVE_PROCESS
                if let preflight = controller.liveProcessPreflight {
                    if preflight.allPassed {
                        Label("支持本机容器运行 · LiveProcess", systemImage: "play.rectangle.on.rectangle.fill")
                            .font(.subheadline.bold())
                            .foregroundStyle(.green)
                        Text(verbatim: preflight.summary)
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Label("LiveProcess 容器待就绪（缺少前置条件）", systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline.bold())
                            .foregroundStyle(.orange)
                        ForEach(preflight.blockingReasons, id: \.self) { reason in
                            Text("• " + reason)
                                .font(.footnote).foregroundStyle(.secondary)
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
                    .font(.footnote).foregroundStyle(.secondary)
                #endif
                DisclosureGroup("本机能力") {
                    let cap = controller.capabilityReport
                    Text(ProcessInfo.processInfo.operatingSystemVersionString)
                    Text("原生编译器\(cap.nativeCompilerLinked ? "已链接" : "未链接") · SDK \(cap.sdkShortStatus)")
                    ForEach(NativeRunBlocker.iosOnDeviceBlockers.filter { $0.stage == "sandbox_amfi" || $0.stage == "app_extension" }) {
                        Text($0.title)
                    }
                    #if SAUGER_LIVE_PROCESS
                    liveProcessProbeSection(cap)
                    #endif
                    Text("上次检测 \(cap.checkedAt.formatted())")
                    Button("重新检测") {
                        controller.refreshCapabilities()
                        #if SAUGER_LIVE_PROCESS
                        refreshLiveProcessProbe()
                        #endif
                    }
                    Button("返回源码交互预览") { controller.selectedTab = .app }
                }
                .font(.footnote)
            }
            Section {
                Button("从文件导入 IPA", systemImage: "square.and.arrow.down") { picking = true }
                    .accessibilityIdentifier("simulator-ipa-import")
                DisclosureGroup("本项目构建产物（\(products.count)）") {
                    if products.isEmpty {
                        Text("暂无 IPA。可在「环境」中手动打包项目，然后刷新。").foregroundStyle(.secondary)
                    }
                    ForEach(products) { product in
                        Button {
                            perform("正在校验项目产物") { workspace in
                                let item = try await store.add(product, in: workspace)
                                selected = item.id
                                return "已保存项目副本"
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Label(URL(fileURLWithPath: product.id).lastPathComponent, systemImage: "plus.circle")
                                Text(verbatim: product.id).font(.caption2).foregroundStyle(.secondary)
                                Text(product.modified.formatted()).font(.caption2)
                            }
                        }
                    }
                }
                Button("刷新列表", systemImage: "arrow.clockwise") { reload() }
            } header: {
                Text("添加应用副本")
            } footer: {
                Text("只选择你有权管理的 IPA。支持单架构或含 arm64 切片的 Fat IPA，压缩包 512 MiB、单文件 256 MiB、解包总量 1 GiB。准备运行容器仅在独立 Runtime 目录内完成解包、Dylib 化与本机重签，原始 IPA 保持只读不变。")
            }
            .disabled(operation != nil)

            Section("当前项目的应用副本（\(records.count)）") {
                if records.isEmpty { Text("还没有应用副本").foregroundStyle(.secondary) }
                ForEach(records) { item in
                    DisclosureGroup(isExpanded: Binding(
                        get: { selected == item.id },
                        set: { selected = $0 ? item.id : nil }
                    )) {
                        details(item)
                    } label: {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: item.name).font(.subheadline.bold())
                                Text(verbatim: item.bundleID).font(.caption)
                                Text("\(item.version) (\(item.build)) · \(item.importedAt.formatted())")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            #if SAUGER_LIVE_PROCESS
                            Button {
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
                            .accessibilityIdentifier("simulator-ipa-quick-run")
                            #endif
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .font(.subheadline)
        .safeAreaInset(edge: .bottom) {
            if operation != nil || !message.isEmpty {
                HStack {
                    if operation != nil {
                        ProgressView()
                        Text(progress)
                    } else {
                        Label(message, systemImage: failed ? "exclamationmark.triangle" : "checkmark.circle")
                            .foregroundStyle(failed ? Color.red : Color.secondary)
                            .lineLimit(4)
                            .accessibilityIdentifier("simulator-ipa-result")
                        Spacer(minLength: 0)
                        Button("关闭提示", systemImage: "xmark.circle") { message = "" }
                            .labelStyle(.iconOnly)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity)
                .background(.regularMaterial)
            }
        }
        .task(id: controller.activeLocalRun?.artifactPath) {
            reload()
            #if SAUGER_LIVE_PROCESS
            refreshLiveProcessProbe()
            #endif
        }
        .onDisappear { operation?.cancel() }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url):
                perform("正在校验并复制 IPA") { workspace in
                    let item = try await store.importPickedFile(url, in: workspace)
                    selected = item.id
                    return "已导入副本，未安装或启动"
                }
            case .failure(let error): showError(error)
            }
        }
        .sheet(item: $exportSnapshot) { snapshot in
            IPAExportPicker(snapshot: snapshot) { saved in
                exportSnapshot = nil
                if saved { failed = false; message = "已重新导出原始 IPA" }
            }
        }
        .alert("删除应用副本？", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { item in
            Button("删除此副本", role: .destructive) {
                perform("正在删除副本") { workspace in
                    try await store.delete(item.id, in: workspace)
                    selected = nil
                    return "已删除副本，原文件未更改"
                }
            }
            Button("取消", role: .cancel) {}
        } message: { item in
            Text("仅删除 \(item.name) \(item.version) (\(item.build)) 于 \(item.importedAt.formatted()) 导入的副本。原 IPA、源码及签名资料将保留。")
        }
    }

    @ViewBuilder private func details(_ item: IPAContainer) -> some View {
        Text(item.origin == .picker ? "来自系统文件选择器" : "来自项目构建目录")
        Text("主程序 \(item.executable) · arm64 · 最低 iOS \(item.minimumLabel)")
        Text("\(item.fileCount) 个文件 · \(ByteCountFormatter.string(fromByteCount: Int64(item.byteCount), countStyle: .file))")
        Text(item.hasSignatureCommand ? "检测到签名字段，未验证签名" : "主程序无签名字段")
        Text(item.matchesBuildRecord ? "导入时 CRC32 通过，SHA-256 与构建记录一致" : "导入时 CRC32 通过，已记录 SHA-256")
        Text(verbatim: item.sha256).font(.caption.monospaced()).textSelection(.enabled)
        runtimeStatusSection(item)
        #if SAUGER_LIVE_PROCESS
        Button {
            controller.launchIPAContainer(item)
        } label: {
            Label("运行原生 App", systemImage: "play.fill")
                .font(.subheadline.weight(.semibold))
        }
        .foregroundStyle(.green)
        .disabled(operation != nil || controller.isBuilding)
        .accessibilityIdentifier("simulator-ipa-run-native")
        #endif
        Button(
            item.runtime?.patchedToDylib == true
                ? "重新准备运行容器（Dylib 化 + 本机重签）"
                : "准备运行容器（Dylib 化 + 本机重签）",
            systemImage: "wrench.and.screwdriver"
        ) {
            let expectedHostTeamID: String? = {
                #if SAUGER_LIVE_PROCESS
                return liveProcessProbe?.hostTeamID
                #else
                return nil
                #endif
            }()
            perform("正在解包、Dylib 化并本机重签") { workspace in
                let prepared = try await store.prepareForRuntime(
                    item,
                    in: workspace,
                    expectedHostTeamID: expectedHostTeamID,
                    certificateManager: .makeDefault()
                )
                let state = prepared.runtimeState
                let cdShort = state.resignedCDHashSHA256.map { String($0.prefix(16)) + "…" } ?? "未知"
                let lvText: String
                if let lv = state.kernelLVVerified {
                    lvText = lv ? " · 内核 F_CHECK_LV 通过" : " · 内核 F_CHECK_LV 未通过"
                } else {
                    lvText = ""
                }
                #if SAUGER_LIVE_PROCESS
                return "运行容器已就绪（Dylib · Team \(state.resignedTeamID ?? "未知") · CDHash \(cdShort) · 嵌套 \(state.nestedBinariesSigned) 项\(lvText)），可点击「运行原生 App」直接拉起"
                #else
                return "运行容器已就绪（Dylib · Team \(state.resignedTeamID ?? "未知") · CDHash \(cdShort) · 嵌套 \(state.nestedBinariesSigned) 项\(lvText)）；需使用 -LiveProcess 构建拉起原生界面"
                #endif
            }
        }.disabled(operation != nil)
        Button("校验副本", systemImage: "checkmark.shield") {
            perform("正在校验副本") { workspace in
                try await store.verify(item, in: workspace)
                return "副本 SHA-256 与导入时一致"
            }
        }.disabled(operation != nil)
        Button("重新导出 IPA", systemImage: "square.and.arrow.up") {
            perform("正在核对导出内容") { workspace in
                let snapshot = try await store.export(item, in: workspace)
                try Task.checkCancellation()
                exportSnapshot = snapshot
                return ""
            }
        }.disabled(operation != nil)
        Button("删除副本", systemImage: "trash", role: .destructive) {
            pendingDelete = item
        }.disabled(operation != nil)
    }

    @ViewBuilder private func runtimeStatusSection(_ item: IPAContainer) -> some View {
        Divider()
        if let rt = item.runtime, rt.patchedToDylib {
            Label("运行容器已准备（已转为 Dylib）", systemImage: "checkmark.seal")
                .font(.footnote.bold())
                .foregroundStyle(.green)
            Text("重签 Team ID：\(rt.resignedTeamID ?? "未知") · 嵌套重签：\(rt.nestedBinariesSigned) 项")
                .font(.caption)
            if let cd = rt.resignedCDHashSHA256, !cd.isEmpty {
                Text("CDHash：\(String(cd.prefix(16)))…")
                    .font(.caption.monospaced())
            }
            if let lv = rt.kernelLVVerified {
                Text("内核 F_CHECK_LV：\(lv ? "通过" : "未通过")")
                    .font(.caption)
                    .foregroundStyle(lv ? Color.green : Color.orange)
            } else {
                Text("内核 F_CHECK_LV：未评估")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            #if SAUGER_LIVE_PROCESS
            Text("容器已准备完成，可直接点击「运行原生 App」在右侧分屏拉起。")
                .font(.caption2)
                .foregroundStyle(.secondary)
            #else
            Text("已完成解包、Dylib 化补丁与本机重签；需使用 -LiveProcess 构建以在分屏拉起原生界面。")
                .font(.caption2)
                .foregroundStyle(.secondary)
            #endif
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
        guard operation == nil else { return }
        progress = title
        message = ""
        failed = false
        operation = Task { @MainActor in
            defer { operation = nil }
            do {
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
        message = NativeRunRedactor.redact(error.localizedDescription, workspaceRoot: controller.root)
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
            Text("NSExtension 解析：\(probe.extensionResolved ? "已解析" : "未解析")\(probe.extensionResolveError.map { "（\($0)）" } ?? "")")
            Text("get-task-allow：宿主 \(Self.boolBadge(probe.hostGetTaskAllow)) · 扩展 \(Self.boolBadge(probe.extensionGetTaskAllow))")
            Text("Team ID 校验：\(teamCheck.summary)")
                .foregroundStyle(teamCheck.status == .mismatched ? Color.orange : Color.primary)
            if let ping = liveProcessPingResult {
                Text(ping.summaryLine)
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
                    ProgressView()
                    Text("正在拉起 LiveProcess 扩展探针…")
                }
            } else {
                Label("测试拉起 LiveProcess 扩展（阶段 0 探针）", systemImage: "bolt.horizontal.circle")
            }
        }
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
