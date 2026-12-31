import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct ComponentCenterView: View {
    enum Scope: Equatable, Sendable {
        case global
        case project(key: String, title: String)
        case bot(id: String, name: String)

        var projectKey: String? {
            if case .project(let key, _) = self { return key }
            return nil
        }

        var botID: String? {
            if case .bot(let id, _) = self { return id }
            return nil
        }

        var navigationTitle: String {
            switch self {
            case .global: return "组件中心"
            case .project(_, let title): return "组件 · \(title)"
            case .bot(_, let name): return "组件 · \(name)"
            }
        }
    }

    private struct PendingArchiveImport: Identifiable, Sendable {
        let id = UUID()
        let tempArchiveURL: URL
        let sourceFileName: String
        let report: ComponentInspectionReport
    }

    private enum ActiveSheet: Identifiable {
        case confirmImport(PendingArchiveImport)
        case detail(String)

        var id: String {
            switch self {
            case .confirmImport(let pending): return "import-\(pending.id.uuidString)"
            case .detail(let componentID): return "detail-\(componentID)"
            }
        }
    }

    var scope: Scope = .global
    var embedded: Bool = false
    var showDismissToolbar: Bool = true
    var core: ComponentCore = .shared

    @Environment(\.dismiss) private var dismiss
    @State private var hostStatuses: [HostCapabilityStatus] = []
    @State private var resolvedComponents: [ResolvedComponent] = []
    @State private var pickingArchive = false
    @State private var activeSheet: ActiveSheet?
    @State private var busyMessage = ""
    @State private var noticeText = ""
    @State private var noticeTone: SettingsNoticeTone = .info
    @State private var showHostCapabilities = false
    @State private var workTask: Task<Void, Never>?

    private var isBusy: Bool { workTask != nil }

    private var availableCapabilitiesCount: Int {
        hostStatuses.filter(\.available).count
    }

    private var activeCount: Int {
        resolvedComponents.filter(\.isActive).count
    }

    var body: some View {
        Group {
            if embedded {
                mainForm
            } else {
                NavigationStack { mainForm }
                    .settingsTheme()
            }
        }
        // Single `.fileImporter` at root avoids SwiftUI multi-fileImporter drop glitches on iOS.
        .fileImporter(
            isPresented: $pickingArchive,
            allowedContentTypes: [.zip, .archive, .item],
            allowsMultipleSelection: false
        ) { result in
            handlePickedArchive(result)
        }
        .sheet(item: $activeSheet, onDismiss: {
            reload()
        }) { sheet in
            switch sheet {
            case .confirmImport(let pending):
                ComponentImportConfirmSheet(
                    report: pending.report,
                    sourceFileName: pending.sourceFileName,
                    isInstalling: isBusy,
                    onCancel: {
                        try? FileManager.default.removeItem(at: pending.tempArchiveURL)
                        activeSheet = nil
                    },
                    onConfirm: {
                        performInstall(pending)
                    }
                )
                .settingsTheme()
            case .detail(let componentID):
                ComponentDetailSheet(
                    componentID: componentID,
                    scope: scope,
                    core: core,
                    onChanged: { message, tone in
                        reload()
                        if let message, !message.isEmpty {
                            noticeText = message
                            noticeTone = tone
                        }
                    },
                    onClose: {
                        activeSheet = nil
                    }
                )
                .settingsTheme()
            }
        }
    }

    private var mainForm: some View {
        Form {
            hostAndActionsSection

            if resolvedComponents.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("尚未安装任何组件")
                            .font(.subheadline.weight(.medium))
                        Text("点击上方「导入组件包（ZIP）」添加 Skill、MCP、语言运行时、工具链、工作台扩展或 Bot 预设；也可通过 iOS「文件」App 将组件目录放入 Sauger/Components/ 后点击「重新扫描」。")
                            .font(.caption)
                            .foregroundStyle(muted)
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("已安装组件")
                }
            } else {
                ForEach(ComponentDomain.allCases) { domain in
                    let items = resolvedComponents.filter { $0.domain == domain }
                    if !items.isEmpty {
                        Section {
                            ForEach(items) { item in
                                componentRow(item)
                            }
                        } header: {
                            HStack(spacing: 6) {
                                Image(systemName: domain.systemImage)
                                Text("\(domain.displayTitle) · \(items.filter(\.isActive).count)/\(items.count)")
                            }
                        }
                    }
                }
            }
        }
        .settingsFormSurface()
        .navigationTitle(scope.navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(embedded)
        .toolbar {
            if showDismissToolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        if embedded {
                            SettingsBackButtonLabel(title: "返回")
                        } else {
                            Text("完成")
                        }
                    }
                    .accessibilityIdentifier("component-center-done")
                }
            }
        }
        .onAppear { reload() }
        .onDisappear { workTask?.cancel() }
    }

    // MARK: - Top Section: Host Capabilities & Actions

    private var hostAndActionsSection: some View {
        Section {
            if scope != .global {
                SettingsNotice(
                    tone: .info,
                    text: scopeHintText
                )
            }

            DisclosureGroup(isExpanded: $showHostCapabilities) {
                ForEach(hostStatuses) { status in
                    HStack(spacing: 10) {
                        SettingsRowIcon(systemName: status.capability.systemImage, active: status.available)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(status.capability.displayTitle)
                                .font(.subheadline.weight(.medium))
                            Text(status.detail)
                                .font(.caption)
                                .foregroundStyle(muted)
                        }
                        Spacer(minLength: 6)
                        SettingsBadge(
                            text: status.available ? "可用" : "未启用",
                            tone: status.available ? .positive : .neutral
                        )
                    }
                    .padding(.vertical, 2)
                }
            } label: {
                HStack(spacing: 10) {
                    SettingsRowIcon(systemName: "cpu", active: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("宿主底座能力")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(ComponentCore.isLiteBuild ? "轻量化核心构建" : "标准构建")
                            .font(.caption)
                            .foregroundStyle(muted)
                    }
                    Spacer(minLength: 8)
                    SettingsBadge(
                        text: "\(availableCapabilitiesCount)/\(max(hostStatuses.count, 1)) 就绪",
                        tone: .positive
                    )
                }
            }
            .accessibilityIdentifier("component-host-capabilities")

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(muted)
                    Text("文稿组件目录")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(muted)
                    Spacer()
                    Text("已激活 \(activeCount)/\(resolvedComponents.count)")
                        .font(.caption)
                        .foregroundStyle(activeCount > 0 ? mint : muted)
                }
                Text(verbatim: "文件 App → 我的 iPhone / iPad → Sauger → Components")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(.vertical, 2)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    importButton
                    rescanButton
                }
                VStack(spacing: 10) {
                    importButton
                    rescanButton
                }
            }
            .padding(.vertical, 2)

            if isBusy && !busyMessage.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: busyMessage)
                        .font(.footnote)
                        .foregroundStyle(muted)
                }
            }

            if !noticeText.isEmpty {
                SettingsNotice(tone: noticeTone, text: noticeText)
            }
        } header: {
            Text("底座与导入")
        } footer: {
            Text("组件本体解压于 Documents/Components/，信任指纹与权限审批存于应用私有目录；密钥仅写入系统钥匙串。")
        }
    }

    private var scopeHintText: String {
        switch scope {
        case .global:
            return ""
        case .project(_, let title):
            return "当前正在为项目「\(title)」单独装配组件。未单独设置的组件默认沿用全局开关。"
        case .bot(_, let name):
            return "当前正在为 Bot「\(name)」单独装配组件。Bot 覆盖优先于项目与全局设置。"
        }
    }

    private var importButton: some View {
        Button {
            noticeText = ""
            pickingArchive = true
        } label: {
            Label("导入组件包（ZIP）", systemImage: "square.and.arrow.down")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 34)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(white: 0.09))
        .foregroundStyle(.white)
        .disabled(isBusy)
        .accessibilityIdentifier("component-import-zip")
    }

    private var rescanButton: some View {
        Button {
            performRescan()
        } label: {
            Label("重新扫描文稿目录", systemImage: "arrow.clockwise")
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 34)
        }
        .buttonStyle(.bordered)
        .disabled(isBusy)
        .accessibilityIdentifier("component-rescan")
    }

    // MARK: - Component Row

    private func componentRow(_ item: ResolvedComponent) -> some View {
        let hasOverride = scope != .global && core.overrideState(
            componentID: item.id,
            projectKey: scope.projectKey,
            botID: scope.botID
        ) != nil

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Button {
                    activeSheet = .detail(item.id)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(verbatim: item.manifest.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(verbatim: "v\(item.manifest.version)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(muted)
                            trustBadge(for: item)
                        }
                        Text(verbatim: item.id)
                            .font(.caption2.monospaced())
                            .foregroundStyle(muted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(verbatim: item.manifest.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Toggle("", isOn: Binding(
                    get: { item.isEffectiveEnabled },
                    set: { newValue in toggleComponent(item, enabled: newValue) }
                ))
                .labelsHidden()
                .disabled(item.trustState != .trusted && !item.isEffectiveEnabled)
                .accessibilityLabel("启用 \(item.manifest.name)")
            }

            if let reason = item.inactiveReason, item.trustState != .trusted || !item.missingHostCapabilities.isEmpty || !item.missingDependencies.isEmpty {
                Text(verbatim: reason)
                    .font(.caption2)
                    .foregroundStyle(item.trustState == .tamperedSuspended ? Color(red: 0.76, green: 0.14, blue: 0.14) : Color(red: 0.72, green: 0.34, blue: 0.0))
            }

            HStack(spacing: 12) {
                Button("详情与安全") {
                    activeSheet = .detail(item.id)
                }
                .font(.caption.weight(.medium))
                .buttonStyle(.borderless)

                if item.trustState == .dataModified {
                    Button("刷新指纹") {
                        performRefreshFingerprint(item.id)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(mint)
                    .buttonStyle(.borderless)
                } else if item.trustState == .tamperedSuspended || item.trustState == .pendingApproval {
                    Button("审核并信任") {
                        activeSheet = .detail(item.id)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color(red: 0.72, green: 0.34, blue: 0.0))
                    .buttonStyle(.borderless)
                }

                if hasOverride {
                    Spacer(minLength: 4)
                    Button("跟随全局") {
                        clearScopeOverride(item.id)
                    }
                    .font(.caption)
                    .foregroundStyle(muted)
                    .buttonStyle(.borderless)
                }
            }
        }
        .padding(.vertical, 3)
    }

    private func trustBadge(for item: ResolvedComponent) -> SettingsBadge {
        switch item.trustState {
        case .trusted:
            return SettingsBadge(
                text: item.isActive ? "已激活" : "已信任",
                tone: item.isActive ? .positive : .neutral
            )
        case .pendingApproval:
            return SettingsBadge(text: "待审核", tone: .warning)
        case .dataModified:
            return SettingsBadge(text: "已本地编辑", tone: .warning)
        case .tamperedSuspended:
            return SettingsBadge(text: "已暂停", tone: .danger)
        }
    }

    // MARK: - Actions

    private func reload() {
        hostStatuses = core.hostCapabilityStatuses()
        resolvedComponents = core.allComponents(
            projectKey: scope.projectKey,
            botID: scope.botID
        )
    }

    private func syncEngineAsync() {
        let capturedCore = core
        let projectKey = scope.projectKey
        let botID = scope.botID
        Task.detached(priority: .userInitiated) {
            capturedCore.syncEngineAssets(projectKey: projectKey, botID: botID)
        }
    }

    private func toggleComponent(_ item: ResolvedComponent, enabled: Bool) {
        do {
            switch scope {
            case .global:
                try core.setGloballyEnabled(enabled, componentID: item.id)
            case .project(let key, _):
                try core.setProjectEnabled(enabled, projectKey: key, componentID: item.id)
            case .bot(let id, _):
                try core.setBotEnabled(enabled, botID: id, componentID: item.id)
            }
            reload()
            syncEngineAsync()
        } catch {
            noticeText = error.localizedDescription
            noticeTone = .error
        }
    }

    private func clearScopeOverride(_ componentID: String) {
        do {
            switch scope {
            case .global:
                break
            case .project(let key, _):
                try core.setProjectEnabled(nil, projectKey: key, componentID: componentID)
            case .bot(let id, _):
                try core.setBotEnabled(nil, botID: id, componentID: componentID)
            }
            reload()
            syncEngineAsync()
        } catch {
            noticeText = error.localizedDescription
            noticeTone = .error
        }
    }

    private func handlePickedArchive(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            noticeText = "选择压缩包失败：\(error.localizedDescription)"
            noticeTone = .warning
        case .success(let urls):
            guard let pickedURL = urls.first else { return }
            busyMessage = "正在免解压预检组件包…"
            noticeText = ""
            let capturedCore = core
            workTask = Task {
                defer {
                    workTask = nil
                    busyMessage = ""
                }
                do {
                    let pending = try await Task.detached(priority: .userInitiated) { () -> PendingArchiveImport in
                        let accessed = pickedURL.startAccessingSecurityScopedResource()
                        defer { if accessed { pickedURL.stopAccessingSecurityScopedResource() } }
                        let staged = FileManager.default.temporaryDirectory
                            .appendingPathComponent("sauger-picked-\(UUID().uuidString).zip")
                        if FileManager.default.fileExists(atPath: staged.path) {
                            try? FileManager.default.removeItem(at: staged)
                        }
                        try FileManager.default.copyItem(at: pickedURL, to: staged)
                        do {
                            let report = try capturedCore.inspectArchive(at: staged)
                            return PendingArchiveImport(
                                tempArchiveURL: staged,
                                sourceFileName: pickedURL.lastPathComponent,
                                report: report
                            )
                        } catch {
                            try? FileManager.default.removeItem(at: staged)
                            throw error
                        }
                    }.value
                    activeSheet = .confirmImport(pending)
                } catch is CancellationError {
                    noticeText = "已取消导入"
                    noticeTone = .info
                } catch {
                    noticeText = error.localizedDescription
                    noticeTone = .error
                }
            }
        }
    }

    private func performInstall(_ pending: PendingArchiveImport) {
        guard !isBusy else { return }
        busyMessage = "正在校验并安装 \(pending.report.manifest.name)…"
        let capturedCore = core
        let capturedScope = scope
        workTask = Task {
            defer {
                try? FileManager.default.removeItem(at: pending.tempArchiveURL)
                workTask = nil
                busyMessage = ""
            }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try capturedCore.installArchive(
                        at: pending.tempArchiveURL,
                        sourceLabel: pending.sourceFileName,
                        autoEnable: true
                    )
                }.value
                for installed in result.installed {
                    if case .project(let key, _) = capturedScope {
                        try? capturedCore.setProjectEnabled(true, projectKey: key, componentID: installed.id)
                    } else if case .bot(let id, _) = capturedScope {
                        try? capturedCore.setBotEnabled(true, botID: id, componentID: installed.id)
                    }
                }
                _ = await Task.detached(priority: .userInitiated) {
                    capturedCore.syncEngineAssets(projectKey: capturedScope.projectKey, botID: capturedScope.botID)
                }.value
                activeSheet = nil
                reload()
                let names = result.installed.map(\.manifest.name).joined(separator: "、")
                noticeText = "已安装组件：\(names)"
                noticeTone = .success
            } catch {
                activeSheet = nil
                reload()
                noticeText = error.localizedDescription
                noticeTone = .error
            }
        }
    }

    private func performRescan() {
        guard !isBusy else { return }
        busyMessage = "正在校验 Documents/Components/ 指纹…"
        noticeText = ""
        let capturedCore = core
        let projectKey = scope.projectKey
        let botID = scope.botID
        workTask = Task {
            defer {
                workTask = nil
                busyMessage = ""
            }
            do {
                let summary = try await Task.detached(priority: .userInitiated) {
                    let result = try capturedCore.rescan()
                    capturedCore.syncEngineAssets(projectKey: projectKey, botID: botID)
                    return result
                }.value
                reload()
                var parts = [String]()
                parts.append("正常 \(summary.verifiedTrusted.count)")
                if !summary.dataModified.isEmpty { parts.append("本地编辑 \(summary.dataModified.count)") }
                if !summary.tamperedSuspended.isEmpty { parts.append("已暂停 \(summary.tamperedSuspended.count)") }
                if !summary.newlyDiscoveredPending.isEmpty { parts.append("新发现待审核 \(summary.newlyDiscoveredPending.count)") }
                noticeText = "扫描完成：" + parts.joined(separator: " · ")
                noticeTone = summary.tamperedSuspended.isEmpty
                    ? (summary.dataModified.isEmpty && summary.newlyDiscoveredPending.isEmpty ? .success : .warning)
                    : .error
            } catch {
                noticeText = "扫描失败：\(error.localizedDescription)"
                noticeTone = .error
            }
        }
    }

    private func performRefreshFingerprint(_ componentID: String) {
        do {
            try core.refreshDataFingerprint(componentID: componentID)
            reload()
            syncEngineAsync()
            noticeText = "已刷新 \(componentID) 的本地编辑指纹并恢复信任"
            noticeTone = .success
        } catch {
            noticeText = error.localizedDescription
            noticeTone = .error
        }
    }
}

// MARK: - Import Pre-Inspection Confirmation Sheet

@MainActor
private struct ComponentImportConfirmSheet: View {
    let report: ComponentInspectionReport
    let sourceFileName: String
    let isInstalling: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 8) {
                        SettingsBadge(text: report.kind.displayTitle, tone: .positive)
                        if report.isLegacyFallback {
                            SettingsBadge(text: "兼容兜底", tone: .warning)
                        }
                        if report.hasChecksumsFile {
                            SettingsBadge(text: "含 SHA-256 校验", tone: .positive)
                        }
                        Spacer()
                    }
                    LabeledContent("名称", value: report.manifest.name)
                    LabeledContent("组件 ID", value: report.manifest.id)
                    LabeledContent("版本", value: report.manifest.version)
                    if let author = report.manifest.author, !author.isEmpty {
                        LabeledContent("作者", value: author)
                    }
                    if let license = report.manifest.license, !license.isEmpty {
                        LabeledContent("许可协议", value: license)
                    }
                    LabeledContent("文件统计", value: "\(report.fileCount) 个文件 · \(ByteCountFormatter.string(fromByteCount: report.uncompressedByteCount, countStyle: .file))")
                    Text(verbatim: report.manifest.summary)
                        .font(.footnote)
                        .foregroundStyle(muted)
                    if let fallbackReason = report.legacyFallbackReason {
                        SettingsNotice(tone: .info, text: fallbackReason)
                    }
                } header: {
                    Text("预检识别结果 · \(sourceFileName)")
                }

                if !report.subcomponents.isEmpty {
                    Section("包含的子组件（\(report.subcomponents.count)）") {
                        ForEach(report.subcomponents) { sub in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: "\(sub.manifest.name) v\(sub.manifest.version)")
                                        .font(.subheadline.weight(.medium))
                                    Text(verbatim: "\(sub.manifest.domain?.displayTitle ?? "") · \(sub.manifest.id)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(muted)
                                }
                                Spacer()
                                SettingsBadge(text: sub.optional ? "可选" : "必需", tone: sub.optional ? .neutral : .positive)
                            }
                        }
                    }
                }

                Section("所需宿主能力") {
                    if report.requiredHostCapabilities.isEmpty {
                        Text("无额外宿主底座要求")
                            .font(.footnote)
                            .foregroundStyle(muted)
                    } else {
                        ForEach(report.requiredHostCapabilities) { cap in
                            let missing = report.missingHostCapabilities.contains(cap)
                            HStack {
                                Label(cap.displayTitle, systemImage: cap.systemImage)
                                    .font(.subheadline)
                                Spacer()
                                SettingsBadge(text: missing ? "当前缺失" : "已就绪", tone: missing ? .danger : .positive)
                            }
                        }
                    }
                    if !report.canInstallOnCurrentHost {
                        SettingsNotice(tone: .error, text: "当前安装的 Sauger 变体缺少上述必需宿主能力，无法导入该组件。")
                    }
                }

                Section("权限声明") {
                    if report.permissions.isEmpty {
                        Text("无额外敏感权限（纯静态知识/配置）")
                            .font(.footnote)
                            .foregroundStyle(muted)
                    } else {
                        ForEach(report.permissions) { perm in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(perm.displayTitle)
                                        .font(.subheadline.weight(.medium))
                                    Spacer()
                                    if perm.isHighRisk {
                                        SettingsBadge(text: "需留意", tone: .warning)
                                    }
                                }
                                Text(perm.detailDescription)
                                    .font(.caption)
                                    .foregroundStyle(muted)
                            }
                        }
                    }
                }

                if !report.dependencies.isEmpty {
                    Section("依赖组件") {
                        ForEach(report.dependencies, id: \.self) { dep in
                            let missing = report.missingDependencies.contains(dep)
                            HStack {
                                Text(verbatim: dep)
                                    .font(.caption.monospaced())
                                Spacer()
                                SettingsBadge(text: missing ? "未安装" : "已就绪", tone: missing ? .warning : .positive)
                            }
                        }
                        if !report.missingDependencies.isEmpty {
                            SettingsNotice(tone: .warning, text: "存在未安装依赖；组件可先落盘，补齐依赖后自动激活。")
                        }
                    }
                }

                if !report.secretSlots.isEmpty {
                    Section("密钥槽位（安装后于系统钥匙串填写）") {
                        ForEach(report.secretSlots) { slot in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: slot.label).font(.subheadline)
                                    Text(verbatim: slot.key).font(.caption2.monospaced()).foregroundStyle(muted)
                                }
                                Spacer()
                                SettingsBadge(text: slot.required ? "必填" : "可选", tone: slot.required ? .warning : .neutral)
                            }
                        }
                    }
                }
            }
            .settingsFormSurface()
            .navigationTitle("确认导入组件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                        .disabled(isInstalling)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isInstalling ? "安装中…" : "确认安装", action: onConfirm)
                        .disabled(isInstalling || !report.canInstallOnCurrentHost)
                        .accessibilityIdentifier("component-confirm-install")
                }
            }
        }
    }
}

// MARK: - Component Detail, Secrets & Tamper Resolution Sheet

@MainActor
private struct ComponentDetailSheet: View {
    let componentID: String
    let scope: ComponentCenterView.Scope
    let core: ComponentCore
    let onChanged: (String?, SettingsNoticeTone) -> Void
    let onClose: () -> Void

    @State private var item: ResolvedComponent?
    @State private var secretDrafts: [String: String] = [:]
    @State private var secretSavedFlags: [String: Bool] = [:]
    @State private var showDigests = false
    @State private var confirmReapprove = false
    @State private var confirmUninstall = false
    @State private var localNotice = ""
    @State private var localTone: SettingsNoticeTone = .info

    var body: some View {
        NavigationStack {
            Form {
                if let item {
                    Section("基本信息") {
                        LabeledContent("名称", value: item.manifest.name)
                        LabeledContent("组件 ID", value: item.id)
                        LabeledContent("类别", value: item.domain.displayTitle)
                        LabeledContent("版本", value: item.manifest.version)
                        LabeledContent("信任状态", value: item.trustState.displayTitle)
                        LabeledContent("存储路径", value: "Documents/Components/\(item.record.relativeDirectory)")
                        LabeledContent("文件统计", value: "\(item.record.fileCount) 个文件 · \(ByteCountFormatter.string(fromByteCount: item.record.totalBytes, countStyle: .file))")
                        if let reason = item.inactiveReason {
                            SettingsNotice(
                                tone: item.trustState == .tamperedSuspended ? .error : .warning,
                                text: reason
                            )
                        }
                    }

                    if item.trustState == .dataModified {
                        Section("本地编辑处理") {
                            SettingsNotice(
                                tone: .warning,
                                text: item.trust?.statusReason ?? "检测到纯数据文件已在文稿目录中修改。"
                            )
                            Button {
                                do {
                                    try core.refreshDataFingerprint(componentID: item.id)
                                    let capturedCore = core
                                    let projectKey = scope.projectKey
                                    let botID = scope.botID
                                    Task.detached(priority: .userInitiated) {
                                        capturedCore.syncEngineAssets(projectKey: projectKey, botID: botID)
                                    }
                                    load()
                                    onChanged("已刷新 \(item.manifest.name) 的指纹并恢复信任", .success)
                                } catch {
                                    localNotice = error.localizedDescription
                                    localTone = .error
                                }
                            } label: {
                                Label("刷新指纹并信任本次编辑", systemImage: "checkmark.shield")
                            }
                            .accessibilityIdentifier("component-refresh-fingerprint")
                        }
                    } else if item.trustState == .tamperedSuspended || item.trustState == .pendingApproval {
                        Section("安全审核") {
                            SettingsNotice(
                                tone: item.trustState == .tamperedSuspended ? .error : .warning,
                                text: item.trust?.statusReason ?? "该组件需要用户确认后才能启用。"
                            )
                            Button {
                                confirmReapprove = true
                            } label: {
                                Label("重新审核并信任", systemImage: "checkmark.seal")
                            }
                            .accessibilityIdentifier("component-reapprove-trust")
                        }
                    }

                    if !item.manifest.secrets.isEmpty {
                        Section {
                            ForEach(item.manifest.secrets) { slot in
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text(verbatim: slot.label)
                                            .font(.subheadline.weight(.medium))
                                        Spacer()
                                        SettingsBadge(
                                            text: (secretSavedFlags[slot.key] ?? false) ? "已存钥匙串" : (slot.required ? "未填写" : "可选"),
                                            tone: (secretSavedFlags[slot.key] ?? false) ? .positive : (slot.required ? .warning : .neutral)
                                        )
                                    }
                                    SecureField("输入 \(slot.key)", text: Binding(
                                        get: { secretDrafts[slot.key] ?? "" },
                                        set: { secretDrafts[slot.key] = $0 }
                                    ))
                                    HStack(spacing: 14) {
                                        Button("保存到钥匙串") {
                                            saveSecret(slot.key)
                                        }
                                        .disabled((secretDrafts[slot.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                        if secretSavedFlags[slot.key] == true {
                                            Button("清除", role: .destructive) {
                                                clearSecret(slot.key)
                                            }
                                        }
                                    }
                                    .font(.caption.weight(.medium))
                                    .buttonStyle(.borderless)
                                }
                                .padding(.vertical, 3)
                            }
                        } header: {
                            Text("密钥槽位（系统钥匙串隔离）")
                        } footer: {
                            Text("密钥仅保存在系统 Keychain，绝不写入 Documents/Components/。")
                        }
                    }

                    Section("权限与完整性指纹") {
                        if item.manifest.permissions.isEmpty {
                            Text("无额外敏感权限")
                                .font(.footnote)
                                .foregroundStyle(muted)
                        } else {
                            ForEach(item.manifest.permissions) { perm in
                                LabeledContent(perm.displayTitle, value: perm.rawValue)
                            }
                        }
                        if let digests = item.trust?.fileDigests, !digests.isEmpty {
                            DisclosureGroup("文件 SHA-256 指纹（\(digests.count) 项）", isExpanded: $showDigests) {
                                ForEach(digests.keys.sorted(), id: \.self) { path in
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: path)
                                            .font(.caption.monospaced())
                                        Text(verbatim: digests[path] ?? "")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(muted)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                            }
                        }
                    }

                    if !localNotice.isEmpty {
                        Section {
                            SettingsNotice(tone: localTone, text: localNotice)
                        }
                    }

                    Section {
                        Button("卸载该组件", role: .destructive) {
                            confirmUninstall = true
                        }
                        .accessibilityIdentifier("component-uninstall")
                    } footer: {
                        Text("卸载会删除 Documents/Components/ 下对应目录并清理钥匙串密钥，不会触碰任何项目文件。")
                    }
                } else {
                    Text("组件不存在或已被移除")
                        .foregroundStyle(muted)
                }
            }
            .settingsFormSurface()
            .navigationTitle(item?.manifest.name ?? "组件详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成", action: onClose)
                }
            }
            .alert("确认重新审核并信任？", isPresented: $confirmReapprove) {
                Button("取消", role: .cancel) {}
                Button("确认信任") {
                    do {
                        _ = try core.reapprove(componentID: componentID, enableAfterApproval: true)
                        let capturedCore = core
                        let projectKey = scope.projectKey
                        let botID = scope.botID
                        Task.detached(priority: .userInitiated) {
                            capturedCore.syncEngineAssets(projectKey: projectKey, botID: botID)
                        }
                        load()
                        onChanged("已重新审核并信任 \(componentID)", .success)
                    } catch {
                        localNotice = error.localizedDescription
                        localTone = .error
                    }
                }
            } message: {
                Text("系统将按当前磁盘上的文件与清单权限重新建立 SHA-256 信任基线并允许启用该组件。")
            }
            .alert("卸载组件「\(item?.manifest.name ?? componentID)」？", isPresented: $confirmUninstall) {
                Button("取消", role: .cancel) {}
                Button("卸载", role: .destructive) {
                    do {
                        try core.uninstall(componentID: componentID)
                        let capturedCore = core
                        let projectKey = scope.projectKey
                        let botID = scope.botID
                        Task.detached(priority: .userInitiated) {
                            capturedCore.syncEngineAssets(projectKey: projectKey, botID: botID)
                        }
                        onChanged("已卸载组件 \(componentID)", .success)
                        onClose()
                    } catch {
                        localNotice = error.localizedDescription
                        localTone = .error
                    }
                }
            } message: {
                Text("将移除 Documents/Components/ 下该组件文件、信任记录及关联钥匙串密钥。你的项目源码不受影响。")
            }
            .onAppear { load() }
        }
    }

    private func load() {
        let latest = core.allComponents(projectKey: scope.projectKey, botID: scope.botID)
            .first(where: { $0.id == componentID })
        item = latest
        if let latest {
            var flags = [String: Bool]()
            for slot in latest.manifest.secrets {
                flags[slot.key] = core.secretVault.hasSecret(componentID: latest.id, key: slot.key)
            }
            secretSavedFlags = flags
        }
    }

    private func saveSecret(_ key: String) {
        let value = (secretDrafts[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        do {
            try core.secretVault.save(value, componentID: componentID, key: key)
            secretDrafts[key] = ""
            secretSavedFlags[key] = true
            localNotice = "已将 \(key) 安全存入系统钥匙串"
            localTone = .success
        } catch {
            localNotice = error.localizedDescription
            localTone = .error
        }
    }

    private func clearSecret(_ key: String) {
        do {
            try core.secretVault.delete(componentID: componentID, key: key)
            secretDrafts[key] = ""
            secretSavedFlags[key] = false
            localNotice = "已从系统钥匙串移除 \(key)"
            localTone = .info
        } catch {
            localNotice = error.localizedDescription
            localTone = .error
        }
    }
}
