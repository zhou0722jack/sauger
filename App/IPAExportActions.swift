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
    @StateObject private var installer = LocalIPAInstaller()
    @State private var saveFile: IPAExportSnapshot?
    @State private var shareFile: IPAExportSnapshot?
    @State private var preparing = false
    @State private var notice = ""
    @State private var buildProgress = ""
    @State private var package: LocalInstallPackage?
    @State private var password = ""
    @State private var externalIdentity = false
    @State private var identity: URL?
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button("核验、编译并签名打包", systemImage: "signature") {
                notice = ""
                buildProgress = "正在核验项目签名…"
                controller.runNativeOperation(.packageSigned)
            }
            .accessibilityIdentifier("simulator-export-signed-ipa")
            .buttonStyle(.borderedProminent)
            .disabled(busy || !controller.signingPreflight.allRequirementsMet)
            Button("导出未签名 IPA", systemImage: "archivebox") {
                notice = ""
                buildProgress = "正在启动编译器…"
                controller.runNativeOperation(.package)
            }
            .accessibilityIdentifier("simulator-export-unsigned-ipa")
            .buttonStyle(.bordered)
            .disabled(busy)
            if let operation = controller.activeNativeOp {
                ProgressView(buildProgress.isEmpty ? operation.rawValue : buildProgress)
            } else if preparing {
                ProgressView("复核构建记录和 IPA 内容…")
            }
            LocalHTTPSSetup(external: $externalIdentity).disabled(preparing || installer.active)
            if let record = controller.exportResult {
                Divider()
                Text(record.signingVerified ? "已签名并通过独立验签" : "未签名 IPA").font(.headline)
                Text(record.artifactPath ?? "").font(.caption).textSelection(.enabled)
                Text("SHA-256  " + (record.artifactSHA256 ?? "")).font(.caption2.monospaced()).textSelection(.enabled)
                HStack {
                    Button("保存至文件", systemImage: "folder") { export(record, share: false) }
                    Button("分享", systemImage: "square.and.arrow.up") { export(record, share: true) }
                }.buttonStyle(.bordered).disabled(busy)
                if record.mode == .signedExport && record.signed && record.signingVerified {
                    Button("安装到本机…", systemImage: "iphone.and.arrow.forward") {
                        beginInstall(record)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)
                    .accessibilityIdentifier("simulator-install-local")
                    Text("需先配置受本机信任的 HTTPS 身份。开发签名还需设备在描述文件内、开启开发者模式，系统可能拒绝无线安装。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if installer.active {
                Button("停止本机服务", role: .destructive) { installer.stop() }
            }
            if !installer.status.isEmpty { Text(installer.status).font(.footnote) }
            if !notice.isEmpty { Text(notice).font(.footnote).textSelection(.enabled) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onReceive(NotificationCenter.default.publisher(for: .nativePackageProgress)) { event in
            guard event.userInfo?["root"] as? String == controller.canonicalRootPath,
                  controller.activeNativeOp != nil, let title = event.object as? String else { return }
            buildProgress = title
        }
        .task {
            guard let request = controller.pendingRequest, let record = controller.exportResult else { return }
            controller.pendingRequest = nil
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            guard controller.exportResult?.id == record.id, !busy else { return }
            switch request {
            case "save_request", "share_request": export(record, share: request == "share_request")
            case "install_request": beginInstall(record)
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
        .alert("确认提交给 iOS 安装？", isPresented: $confirming) {
            if externalIdentity { SecureField("本机 HTTPS 身份密码", text: $password) }
            Button("取消", role: .cancel) { clearPending() }
            Button("确认安装") {
                defer { clearPending() }
                if let package, !externalIdentity || identity != nil {
                    installer.start(package: package, url: identity, password: password)
                }
            }
        } message: {
            if let package {
                Text("\(package.name) · \(package.bundleID) · \(package.kind.displayTitle)\n将通过临时本机 HTTPS 提供清单和 IPA，最多两分钟。此操作仅提交安装请求，最终由 iOS 决定。")
            }
        }
        .onDisappear {
            clearPending()
            if installer.active { installer.stop() }
        }
    }

    private var busy: Bool {
        preparing || installer.active || controller.isBuilding || controller.scanning || controller.selectedEntry == nil
    }

    private func clearPending() {
        identity = nil
        package = nil
        password = ""
        preparing = false
    }

    private func export(_ record: LocalRunRecord, share: Bool) {
        preparing = true
        notice = ""
        Task {
            defer { preparing = false }
            do {
                let workspace = try Workspace(controller.root, mode: controller.workspaceMode)
                let snapshot = try await IPAContainerStore.shared.snapshot(record, in: workspace)
                if share { shareFile = snapshot } else { saveFile = snapshot }
            } catch { notice = NativeRunRedactor.redact(error.localizedDescription, workspaceRoot: controller.root) }
        }
    }

    private func beginInstall(_ record: LocalRunRecord) {
        preparing = true
        notice = ""
        Task {
            do {
                let workspace = try Workspace(controller.root, mode: controller.workspaceMode)
                let verified = try await LocalInstallPackage.verified(record, in: workspace)
                guard preparing, controller.exportResult?.id == record.id else { clearPending(); return }
                package = verified
                if !externalIdentity {
                    confirming = true
                    return
                }
                ToolchainSystemFilePicker.present(contentTypes: [.item], asCopy: false, onPick: { url in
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
                notice = NativeRunRedactor.redact(error.localizedDescription, workspaceRoot: controller.root)
                clearPending()
            }
        }
    }

    private func presentAfterPicker(_ attempts: Int = 15) {
        guard package != nil else { return }
        if ToolchainSystemFilePicker.isModalTransitionInProgress() {
            guard attempts > 0 else { notice = "文件选择器尚未关闭，请重试。"; clearPending(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { presentAfterPicker(attempts - 1) }
        } else { confirming = true }
    }
}
