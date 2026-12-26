import SwiftUI

@MainActor
struct ToolchainView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var state = [Toolchains.Pack: Toolchains.State]()
    @State private var inspecting = false
    @State private var task: Task<Void, Never>?
    @State private var current: Toolchains.Pack?
    @State private var removal: Toolchains.Pack?
    @State private var progress: Double = 0
    @State private var problem = ""
    @State private var showRequirements = false

    var body: some View {
        NavigationStack {
            List {
                Section("随应用内置") {
                    HStack(spacing: 10) {
                        SettingsRowIcon(systemName: "checkmark.circle.fill", active: true)
                        Text("Python、JavaScript、C / C++、Go")
                            .font(.subheadline.weight(.medium))
                        Spacer(minLength: 4)
                        SettingsBadge(text: "已内置", tone: .positive)
                    }
                }
                Section {
                    if inspecting {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在检查本机工具链…").font(.footnote).foregroundStyle(muted)
                        }
                    }
                    if !problem.isEmpty {
                        SettingsNotice(tone: .warning, text: problem)
                    }
                    ForEach(Toolchains.Pack.allCases) { pack in
                        row(pack)
                    }
                } header: {
                    Text("按需安装")
                } footer: {
                    Text("下载自 registry.npmjs.org 并验证 SHA-256，存储在应用私有目录，支持离线运行；移除后保留项目文件。")
                }
                Section {
                    DisclosureGroup("运行环境与内存要求", isExpanded: $showRequirements) {
                        LabeledContent("内存要求", value: "Swift 4400 MiB · OC/Rust 2050 MiB")
                        Text("Swift 与 Objective-C 支持单文件 WASI 编译，Rust 使用 Miri 解释执行，不含 Apple 平台 SDK 或 Cargo。")
                            .font(.caption)
                            .foregroundStyle(muted)
                    }
                } header: {
                    Text("说明")
                }
            }
            .settingsFormSurface()
            .navigationTitle("开发工具链")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                        .disabled(task != nil)
                        .accessibilityIdentifier("toolchains-done")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("检查", systemImage: "arrow.clockwise") { Task { await inspect() } }
                        .disabled(inspecting || task != nil)
                }
            }
            .alert(item: $removal) { pack in
                Alert(
                    title: Text("移除 \(pack.title) 工具链？"),
                    message: Text("再次运行此语言需要重新下载。"),
                    primaryButton: .destructive(Text("移除")) { start(pack, removing: true) },
                    secondaryButton: .cancel(Text("取消"))
                )
            }
            .task { await inspect() }
        }
        .settingsTheme()
        .interactiveDismissDisabled(task != nil)
    }

    private func row(_ pack: Toolchains.Pack) -> some View {
        let packState = state[pack]
        let badge: (String, SettingsBadgeTone) = {
            switch packState {
            case .available: return ("已安装", .positive)
            case .corrupted: return ("校验失败", .warning)
            case .missing: return ("未安装", .neutral)
            case nil: return ("检查中", .neutral)
            }
        }()
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(pack.title)
                    .font(.headline)
                    .lineLimit(2)
                SettingsBadge(text: badge.0, tone: badge.1)
                Spacer(minLength: 4)
                if current != pack {
                    if packState == .available {
                        Button("移除", role: .destructive) { removal = pack }
                            .accessibilityIdentifier("toolchain-remove-" + pack.id)
                    } else {
                        Button(packState == .corrupted ? "重新下载" : "下载") { start(pack) }
                            .accessibilityIdentifier("toolchain-install-" + pack.id)
                    }
                }
            }
            .disabled(task != nil || inspecting || packState == nil)
            if current == pack {
                if progress < 1 {
                    ProgressView(value: progress)
                    HStack {
                        Text(progress.formatted(.percent.precision(.fractionLength(0))))
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(muted)
                        Spacer()
                        Button("取消下载") { task?.cancel() }
                    }
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在处理离线文件…").font(.footnote).foregroundStyle(muted)
                    }
                }
            } else {
                let size = ByteCountFormatter.string(fromByteCount: pack.bytes, countStyle: .file)
                Text("v\(pack.version) · 下载 \(size)")
                    .font(.caption)
                    .foregroundStyle(muted)
            }
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 4)
    }

    private func inspect() async {
        guard !inspecting, task == nil else { return }
        inspecting = true
        defer { inspecting = false }
        problem = ""
        do {
            guard Toolchains.activate() else { throw Failure("工具链目录暂不可用，请在程序结束后重试") }
            for pack in Toolchains.Pack.allCases {
                state[pack] = try await Toolchains.state(for: pack)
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
                            if current == pack { progress = max(progress, fraction) }
                        }
                    }
                }
                state[pack] = try await Toolchains.state(for: pack)
            } catch is CancellationError {
                problem = "已取消下载"
            } catch { problem = error.localizedDescription }
        }
    }
}
