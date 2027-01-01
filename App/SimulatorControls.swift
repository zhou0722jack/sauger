import SwiftUI

struct SimulatorControls: View {
    @ObservedObject var controller: SplitSimulatorController
    let diameter: CGFloat

    var body: some View {
        control("device", controller.device.pad ? "切换为 iPhone" : "切换为 iPad",
                controller.device.pad ? "iphone" : "ipad") {
            controller.deviceID = controller.device.pad ? "iphone" : "ipad"
            controller.selectedCustomDevice = nil
        }
        control("rotate", "旋转设备", "rotate.right") { controller.landscapeViewport.toggle() }
        control("preview", "交互预览", "hand.tap") { controller.detail = .pages }
        control("test", "IPA 测试", "play.fill") { controller.detail = .tests }
        control("install", "安装 IPA", "arrow.down.to.line") { controller.detail = .install }
    }

    private func control(_ id: String, _ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: diameter * 0.42, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: diameter, height: diameter)
                .modifier(SimulatorGlass())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier("simulator-control-" + id)
    }
}

private struct SimulatorGlass: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Circle())
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    private func fallback(_ content: Content) -> some View {
        content.background(.ultraThinMaterial, in: Circle())
            .overlay(Circle().strokeBorder(.white.opacity(0.6), lineWidth: 1))
            .shadow(color: .black.opacity(0.11), radius: 5, y: 2)
    }
}

struct SimulatorTargetList: View {
    @ObservedObject var controller: SplitSimulatorController
    let detail: SplitSimulatorController.Detail
    @State private var pages = [SimulatorTargets.Page]()
    @State private var tests = [SimulatorTargets.Test]()
    @State private var query = ""
    @State private var error = ""
    @State private var selection: Task<Void, Never>?

    var body: some View {
        List {
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            if selection != nil { ProgressView("正在复核目标…") }
            if detail == .pages {
                ForEach(pages.filter { matches($0.name) }) { page in
                    row(page.name, page.rootType) { try await controller.choosePage(page) }
                }
            } else {
                ForEach(tests.filter { matches($0.name) }) { test in
                    row(test.name, "\(test.bundleID) · \(test.version) (\(test.build)) · \(test.sha256.prefix(12))") {
                        try await controller.chooseTest(test)
                    }
                }
            }
        }
        .overlay {
            if error.isEmpty && pages.isEmpty && tests.isEmpty {
                ContentUnavailableView(detail == .pages ? "暂无预览页面" : "暂无 IPA 测试包",
                                       systemImage: detail == .pages ? "hand.tap" : "archivebox",
                                       description: Text("请让助手将要展示的目标添加到当前项目清单。"))
            } else if error.isEmpty && !pages.contains(where: { matches($0.name) }) && !tests.contains(where: { matches($0.name) }) {
                ContentUnavailableView.search(text: query)
            }
        }
        .searchable(text: $query, prompt: "按名称查找")
        .task(id: controller.targetRevision) {
            error = ""
            do {
                guard controller.workspaceMode == .project, controller.workspaceIsCurrent else {
                    throw Failure("请先打开有效的本机项目。")
                }
                if detail == .pages { pages = try controller.targets.pages() }
                else { tests = try controller.targets.tests() }
            } catch { self.error = error.localizedDescription }
        }
        .onDisappear { selection?.cancel() }
    }

    private func matches(_ name: String) -> Bool { query.isEmpty || name.localizedCaseInsensitiveContains(query) }

    private func row(_ name: String, _ subtitle: String, choose: @escaping @MainActor () async throws -> Void) -> some View {
        Button {
            error = ""
            selection = Task { @MainActor in
                defer { selection = nil }
                do { try await choose() }
                catch is CancellationError { return }
                catch { self.error = GuestDiagnostic.clean(error.localizedDescription, workspace: controller.root) }
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.headline)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(selection != nil || controller.isBuilding)
    }
}
