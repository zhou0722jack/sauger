import SwiftUI

@MainActor
struct ToolchainView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var state = [Toolchains.Pack: Toolchains.State]()
    @State private var inspecting = false
    @State private var task: Task<Void,Never>?
    @State private var current: Toolchains.Pack?
    @State private var removal: Toolchains.Pack?
    @State private var progress: Double = 0
    @State private var problem = ""

    var body: some View {
        NavigationStack {
            List {
                Section("随应用安装") {
                    Label("Python、JavaScript、C / C++、Go",systemImage:"checkmark.circle.fill")
                        .foregroundStyle(Color.mint)
                }
                Section {
                    ForEach(Toolchains.Pack.allCases) { pack in
                        row(pack)
                    }
                } header: { Text("按需安装") } footer: {
                    Text("资源来自 registry.npmjs.org。下载后验证 SHA-256，存储在应用私有目录，可离线运行。移除工具链会释放空间，保留项目文件。")
                }
                if inspecting { ProgressView("正在检查本机工具链…") }
                if !problem.isEmpty { Text(problem).foregroundStyle(.orange).textSelection(.enabled) }
                Section("运行环境") {
                    Text("预计可用内存最低要求为 Swift 4400 MiB、Objective-C 和 Rust 2050 MiB。安装后仍需满足运行内存要求。")
                    Text("Swift 与 Objective-C 支持单文件 WASI 编译，Rust 使用 Miri 解释执行。未包含 Apple 平台 SDK 或 Cargo。")
                }.font(.footnote).foregroundStyle(.secondary)
            }
            .navigationTitle("开发工具链").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button("完成") { dismiss() }.disabled(task != nil).accessibilityIdentifier("toolchains-done")
                }
                ToolbarItem(placement:.primaryAction) {
                    Button("检查",systemImage:"arrow.clockwise") { Task { await inspect() } }
                        .disabled(inspecting || task != nil)
                }
            }
            .alert(item:$removal) { pack in
                Alert(title:Text("移除 \(pack.title) 工具链？"),
                      message:Text("再次运行此语言需要重新下载。"),
                      primaryButton:.destructive(Text("移除")) { start(pack,removing:true) },
                      secondaryButton:.cancel(Text("取消")))
            }
            .task { await inspect() }
        }
        .interactiveDismissDisabled(task != nil)
    }

    private func row(_ pack: Toolchains.Pack) -> some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Text(pack.title).font(.headline)
                Spacer()
                if current != pack {
                    if state[pack] == .available {
                        Button("移除",role:.destructive) { removal = pack }
                            .accessibilityIdentifier("toolchain-remove-" + pack.id)
                    } else {
                        Button(state[pack] == .corrupted ? "重新下载" : "下载") { start(pack) }
                            .accessibilityIdentifier("toolchain-install-" + pack.id)
                    }
                }
            }
            .disabled(task != nil || inspecting || state[pack] == nil)
            if current == pack {
                if progress < 1 {
                    ProgressView(value:progress)
                    HStack {
                        Text(progress.formatted(.percent.precision(.fractionLength(0))))
                        Spacer()
                        Button("取消下载") { task?.cancel() }
                    }
                } else {
                    ProgressView("正在处理离线文件…")
                }
            } else {
                let size = ByteCountFormatter.string(fromByteCount:pack.bytes,countStyle:.file)
                let status = state[pack] == .available ? "已安装" : state[pack] == .corrupted ? "校验失败" : "未安装"
                Text("v\(pack.version) · 下载 \(size) · \(status)")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }.buttonStyle(.borderless).padding(.vertical,4)
    }

    private func inspect() async {
        guard !inspecting, task == nil else { return }
        inspecting = true
        defer { inspecting = false }
        problem = ""
        do {
            guard Toolchains.activate() else { throw Failure("工具链目录暂不可用，请在程序结束后重试") }
            for pack in Toolchains.Pack.allCases {
                state[pack] = try await Toolchains.state(for:pack)
            }
        } catch { problem = error.localizedDescription }
    }

    private func start(_ pack: Toolchains.Pack, removing: Bool = false) {
        guard !inspecting, task == nil else { return }
        current = pack
        progress = removing ? 1 : 0
        problem = ""
        task = Task {
            defer { task = nil; current = nil }
            do {
                if removing {
                    try await Toolchains.remove(pack)
                } else {
                    try await Toolchains.install(pack) { fraction in
                        Task { @MainActor in
                            if current == pack { progress = max(progress,fraction) }
                        }
                    }
                }
                state[pack] = try await Toolchains.state(for:pack)
            } catch is CancellationError {
                problem = "已取消下载"
            } catch { problem = error.localizedDescription }
        }
    }
}
