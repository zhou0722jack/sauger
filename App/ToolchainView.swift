import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct ToolchainView: View {
    @Environment(\.dismiss) private var dismiss

    // WASI on-demand packs
    @State private var state = [Toolchains.Pack: Toolchains.State]()
    @State private var inspecting = false
    @State private var task: Task<Void, Never>?
    @State private var current: Toolchains.Pack?
    @State private var removal: Toolchains.Pack?
    @State private var progress: Double = 0
    @State private var problem = ""
    @State private var showRequirements = false

    // Native iPhoneOS SDK 26.5 state
    private let sdkManager = NativeSDKManager()
    @State private var sdkState: NativeSDKManager.State = .missing
    @State private var sdkSourceConfig = NativeSDKManager.SourceConfig()
    @State private var sdkTask: Task<Void, Never>?
    @State private var sdkStage: NativeSDKManager.Stage?
    @State private var sdkNotice = ""
    @State private var sdkError = ""
    @State private var sdkFailedLast = false
    @State private var confirmSDKRemove = false
    @State private var showSDKImporter = false
    @State private var showSDKSourceNotes = false

    private var busy: Bool { task != nil || sdkTask != nil }

    var body: some View {
        NavigationStack {
            List {
                nativeSDKSection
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
                    Text("WASI 按需安装")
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
                        .disabled(busy)
                        .accessibilityIdentifier("toolchains-done")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("检查", systemImage: "arrow.clockwise") { Task { await inspect() } }
                        .disabled(inspecting || busy)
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
            .alert("安全移除 iPhoneOS SDK？", isPresented: $confirmSDKRemove) {
                Button("取消", role: .cancel) {}
                Button("移除", role: .destructive) { removeSDK() }
            } message: {
                Text("将移除 Documents/iPhoneOS.sdk，保留所有项目文件与代码。之后可重新下载或手动导入。")
            }
            .fileImporter(
                isPresented: $showSDKImporter,
                allowedContentTypes: [.zip, .folder],
                allowsMultipleSelection: false
            ) { result in
                handleSDKImport(result)
            }
            .task {
                loadSDKConfig()
                await inspect()
            }
        }
        .settingsTheme()
        .interactiveDismissDisabled(busy)
    }

    // MARK: - iPhoneOS SDK 26.5 Section

    private var sdkBadge: (String, SettingsBadgeTone) {
        switch sdkState {
        case .installed(let info):
            if info.compatibility.isCompatible {
                return ("已安装 · \(info.version)", .positive)
            } else if info.compatibility.isIncompatible {
                return ("不兼容 · \(info.version)", .danger)
            } else {
                return ("已安装 · \(info.version)", .warning)
            }
        case .invalid:
            return ("校验异常", .warning)
        case .missing:
            return ("未安装", .neutral)
        }
    }

    private var nativeSDKSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    SettingsRowIcon(
                        systemName: "hammer.fill",
                        active: {
                            if case .installed(let info) = sdkState { return info.compatibility.isCompatible }
                            return false
                        }()
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text("iPhoneOS SDK 26.5")
                            .font(.headline)
                        Text("安装路径：Documents/iPhoneOS.sdk（供 native_build 识别）")
                            .font(.caption)
                            .foregroundStyle(muted)
                    }
                    Spacer(minLength: 4)
                    SettingsBadge(text: sdkBadge.0, tone: sdkBadge.1)
                }

                sdkInstalledDetails

                if !sdkNotice.isEmpty {
                    SettingsNotice(tone: .success, text: sdkNotice)
                }
                if !sdkError.isEmpty {
                    SettingsNotice(tone: .warning, text: sdkError)
                }

                // Active transfer / extraction / validation progress
                if let stage = sdkStage {
                    VStack(alignment: .leading, spacing: 6) {
                        if let fraction = stage.fraction {
                            ProgressView(value: fraction)
                        } else {
                            ProgressView()
                        }
                        HStack {
                            Text(verbatim: stage.label)
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(muted)
                            Spacer()
                            Button("取消") { sdkTask?.cancel() }
                                .font(.footnote.weight(.medium))
                                .accessibilityIdentifier("sdk-cancel")
                        }
                    }
                    .padding(.top, 2)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("下载来源（HTTPS ZIP）")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(muted)
                        TextField("输入获准使用的 HTTPS 地址", text: Binding(
                            get: { sdkSourceConfig.urlString },
                            set: { sdkSourceConfig.editURL($0); persistSDKConfig() }
                        ))
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.subheadline)
                            .padding(.horizontal, 10)
                            .frame(height: 38)
                            .background(surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .accessibilityIdentifier("sdk-source-url")

                        TextField("可选 SHA-256 校验值（64 位十六进制）", text: $sdkSourceConfig.expectedSHA256)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.caption.monospaced())
                            .padding(.horizontal, 10)
                            .frame(height: 36)
                            .background(surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .onChange(of: sdkSourceConfig.expectedSHA256) { _, _ in persistSDKConfig() }
                            .accessibilityIdentifier("sdk-source-sha256")

                        Button("恢复默认来源并清除自定义校验值") {
                            sdkSourceConfig = .init()
                            persistSDKConfig()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .disabled(busy || sdkSourceConfig == .init())
                        .accessibilityIdentifier("sdk-source-reset")

                        if sdkSourceConfig.isNyxian {
                            Text("Nyxian 第三方来源 · iPhoneOS 26.5 · 约 33.88 MB。非 Apple 官方分发，仅在有权使用时手动下载。校验值留空时，下载将使用预设 SHA-256。")
                                .font(.caption)
                                .foregroundStyle(muted)
                        } else if let host = sdkSourceConfig.displayHost {
                            Text(verbatim: "自定义来源：\(host) · 请确认有权使用。")
                                .font(.caption2)
                                .foregroundStyle(muted)
                        }
                    }

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            sdkDownloadButton
                            sdkImportButton
                        }
                        VStack(spacing: 8) {
                            sdkDownloadButton
                            sdkImportButton
                        }
                    }
                    .padding(.top, 2)

                    if case .installed = sdkState {
                        Button("安全移除已安装的 SDK", role: .destructive) {
                            confirmSDKRemove = true
                        }
                        .font(.subheadline)
                        .disabled(busy)
                        .accessibilityIdentifier("sdk-remove")
                    } else if case .invalid = sdkState {
                        Button("安全清理异常 SDK 目录", role: .destructive) {
                            confirmSDKRemove = true
                        }
                        .font(.subheadline)
                        .disabled(busy)
                        .accessibilityIdentifier("sdk-remove")
                    }
                }

                DisclosureGroup("来源许可与 26.5 校验标准", isExpanded: $showSDKSourceNotes) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("• 应用不会自动下载 SDK，所有下载与导入均由你手动触发，应用不捆绑也不上传任何 SDK。")
                        Text("• 默认地址来自 Nyxian 0.11.4（NXBootstrap.m 第 325 行）。更换地址将清除旧校验值。自填校验值也用于手动导入 ZIP，预设值仅用于默认下载。")
                        Text("• 安装校验标准（参照本机已核验官方 26.5 SDK 元数据）：Version=26.5、CanonicalName=iphoneos26.5、arm64 架构、usr/include 与 libSystem.tbd、Swift/SwiftUI arm64/arm64e 接口（兼容 CoreCompiler Swift 6.3.3，拒绝不兼容的 Swift 6.4 接口）。")
                        Text("• 安全防护：仅允许 HTTPS 下载与重定向、单包上限 512 MiB、防 Zip Slip 路径穿越、拒绝逃逸符号链接、CRC32 校验与原子替换，失败时自动回滚保留原有 SDK。")
                    }
                    .font(.caption)
                    .foregroundStyle(muted)
                    .padding(.top, 4)
                }
            }
            .buttonStyle(.borderless)
            .padding(.vertical, 4)
        } header: {
            Text("iOS 原生编译 SDK")
        } footer: {
            Text("仅使用你有权部署的 iPhoneOS 26.5 SDK（详见 Apple Xcode 与 SDK 协议）。安装成功后可在 native_build probe 中看到 Documents/iPhoneOS.sdk=26.5。")
        }
    }

    @ViewBuilder
    private var sdkInstalledDetails: some View {
        switch sdkState {
        case .installed(let info):
            VStack(alignment: .leading, spacing: 5) {
                LabeledContent("已安装版本", value: "\(info.displayName)（\(info.canonicalName)）")
                LabeledContent("Swift / SwiftUI 接口", value: "\(info.swiftInterface) / \(info.swiftUIInterface)")
                LabeledContent("磁盘占用", value: "\(ByteCountFormatter.string(fromByteCount: info.diskBytes, countStyle: .file)) · \(info.fileCount) 项")
                LabeledContent("来源", value: info.sourceLabel)
                if info.matchesVerified265Settings {
                    Text("SDKSettings.json 与已核验的 26.5 官方元数据哈希一致。")
                        .font(.caption2)
                        .foregroundStyle(mint)
                }
                SettingsNotice(
                    tone: info.compatibility.isCompatible ? .success : (info.compatibility.isIncompatible ? .error : .warning),
                    text: info.compatibility.message
                )
            }
            .font(.caption)
            .padding(10)
            .background(surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityIdentifier("sdk-installed-details")

        case .invalid(let reason):
            SettingsNotice(tone: .warning, text: "已存在 Documents/iPhoneOS.sdk，但校验未通过：\(reason)")

        case .missing:
            Text("尚未安装 Documents/iPhoneOS.sdk。请确认下载来源，或手动导入本机 ZIP / SDK 文件夹。")
                .font(.caption)
                .foregroundStyle(muted)
        }
    }

    private var sdkDownloadButton: some View {
        Button {
            startSDKDownload()
        } label: {
            Label(
                sdkFailedLast ? "重试下载并安装" : ({
                    if case .installed = sdkState { return "重新下载并替换" }
                    return "下载并安装 26.5"
                }()),
                systemImage: "arrow.down.circle.fill"
            )
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 34)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(white: 0.1))
        .foregroundStyle(.white)
        .disabled(busy || sdkSourceConfig.urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .accessibilityIdentifier("sdk-download")
    }

    private var sdkImportButton: some View {
        Button {
            showSDKImporter = true
        } label: {
            Label("手动导入", systemImage: "folder.badge.plus")
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 34)
        }
        .buttonStyle(.bordered)
        .disabled(busy)
        .accessibilityIdentifier("sdk-import")
    }

    // MARK: - WASI Pack Row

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
            .disabled(busy || inspecting || packState == nil)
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

    // MARK: - Actions

    private func loadSDKConfig() {
        sdkSourceConfig = sdkManager.loadSourceConfig()
    }

    private func persistSDKConfig() {
        sdkManager.saveSourceConfig(sdkSourceConfig)
    }

    private func inspectSDK() async {
        let manager = sdkManager
        let result = await Task.detached(priority: .userInitiated) {
            manager.inspectInstalled()
        }.value
        sdkState = result
    }

    private func startSDKDownload() {
        guard !busy else { return }
        let config = sdkSourceConfig
        persistSDKConfig()
        sdkNotice = ""
        sdkError = ""
        sdkFailedLast = false
        sdkStage = .downloading(received: 0, total: nil)
        let manager = sdkManager
        sdkTask = Task {
            defer { sdkTask = nil; sdkStage = nil }
            do {
                let info = try await manager.downloadAndInstall(
                    config: config,
                    requireVersion: NativeSDKManager.Reference.targetVersion
                ) { stage in
                    Task { @MainActor in
                        if sdkTask != nil { sdkStage = stage }
                    }
                }
                sdkState = .installed(info)
                sdkNotice = "已安装 iPhoneOS \(info.version) SDK 到 Documents/iPhoneOS.sdk（\(info.swiftInterface)）。"
            } catch is CancellationError {
                sdkError = "已取消下载，原有 SDK 未受影响。"
                sdkFailedLast = true
            } catch {
                sdkError = error.localizedDescription
                sdkFailedLast = true
            }
        }
    }

    private func handleSDKImport(_ result: Result<[URL], Error>) {
        guard !busy else { return }
        switch result {
        case .failure(let error):
            sdkError = "无法读取所选文件：\(error.localizedDescription)"
        case .success(let urls):
            guard let picked = urls.first else { return }
            sdkNotice = ""
            sdkError = ""
            sdkFailedLast = false
            sdkStage = .extracting(entries: 0)
            let expectedSHA = sdkSourceConfig.expectedSHA256
            let manager = sdkManager
            sdkTask = Task {
                defer { sdkTask = nil; sdkStage = nil }
                do {
                    let importing = Task.detached(priority: .userInitiated) {
                        let granted = picked.startAccessingSecurityScopedResource()
                        defer { if granted { picked.stopAccessingSecurityScopedResource() } }
                        return try manager.importLocal(
                            from: picked,
                            expectedSHA256: expectedSHA,
                            requireVersion: NativeSDKManager.Reference.targetVersion
                        ) { stage in
                            Task { @MainActor in
                                if sdkTask != nil { sdkStage = stage }
                            }
                        }
                    }
                    let info = try await withTaskCancellationHandler {
                        try await importing.value
                    } onCancel: { importing.cancel() }
                    sdkState = .installed(info)
                    sdkNotice = "已导入并安装 iPhoneOS \(info.version) SDK 到 Documents/iPhoneOS.sdk。"
                } catch is CancellationError {
                    sdkError = "已取消导入，原有 SDK 未受影响。"
                } catch {
                    sdkError = error.localizedDescription
                }
            }
        }
    }

    private func removeSDK() {
        guard !busy else { return }
        sdkNotice = ""
        sdkError = ""
        let manager = sdkManager
        sdkTask = Task {
            defer { sdkTask = nil }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try manager.removeInstalledSDK()
                }.value
                sdkState = .missing
                sdkNotice = "已安全移除 Documents/iPhoneOS.sdk。"
            } catch {
                sdkError = error.localizedDescription
            }
        }
    }

    private func inspect() async {
        guard !inspecting, !busy else { return }
        inspecting = true
        defer { inspecting = false }
        problem = ""
        await inspectSDK()
        do {
            guard Toolchains.activate() else { throw Failure("工具链目录暂不可用，请在程序结束后重试") }
            for pack in Toolchains.Pack.allCases {
                state[pack] = try await Toolchains.state(for: pack)
            }
        } catch { problem = error.localizedDescription }
    }

    private func start(_ pack: Toolchains.Pack, removing: Bool = false) {
        guard !inspecting, !busy else { return }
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
