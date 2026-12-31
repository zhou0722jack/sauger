import SwiftUI
import UIKit

/// In-panel Bot settings matching reference screenshots 6 & 7.
/// Every row connects to real local state (BotStore, BotGates, BotSchedules, BotUpkeep,
/// BotDocuments, BotFiles, BotConnectors, BotPreferences, ProjectSkills).
@MainActor
struct BotPanelSettingsView: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    let onBack: () -> Void
    let onDeleted: () -> Void
    var initialSubpage: Subpage? = nil

    enum Subpage: String, Identifiable {
        case identity
        case workspace
        case agentModel
        case permissions
        case device
        case patrol
        case staleDays
        case whoCanAsk
        case tools
        case share
        var id: String { rawValue }
    }

    private enum PresentedSheet: Identifiable {
        case upkeep
        case documents
        case connectors
        case skills
        case components
        case hub
        var id: String {
            switch self {
            case .upkeep: return "upkeep"
            case .documents: return "documents"
            case .connectors: return "connectors"
            case .skills: return "skills"
            case .components: return "components"
            case .hub: return "hub"
            }
        }
    }

    @State private var currentBot: BotIdentity
    @State private var workspaceResolution: BotWorkspaceResolution?
    @State private var showWorkspacePicker = false
    @State private var confirmUnbind = false
    @State private var policy = BotPolicy()
    @State private var prefs = BotPreferences()
    @State private var connectors = BotConnectors()
    @State private var schedules = [BotSchedule]()
    @State private var upkeepOverview: BotUpkeep.Overview?
    @State private var memoryFilesCount = 1
    @State private var skillFilesCount = 0
    @State private var projectSkillsCount = 0
    @State private var subpage: Subpage? = nil
    @State private var sheet: PresentedSheet? = nil
    @State private var confirmDelete = false
    @State private var issue = ""
    @State private var copiedNotice = false

    // Identity draft fields for the identity subpage
    @State private var draftName = ""
    @State private var draftPurpose = ""
    @State private var draftAvatar = ""
    @State private var draftAvatarColor: String? = nil
    @State private var showAvatarPicker = false

    private let panelSurface = Color(red: 0.955, green: 0.955, blue: 0.965)

    init(
        bot: BotIdentity,
        session: Session,
        onBack: @escaping () -> Void,
        onDeleted: @escaping () -> Void,
        initialSubpage: Subpage? = nil
    ) {
        self.bot = bot
        self.session = session
        self.onBack = onBack
        self.onDeleted = onDeleted
        self.initialSubpage = initialSubpage
        _currentBot = State(initialValue: bot)
        _subpage = State(initialValue: initialSubpage)
    }

    private var effectiveModelShort: String {
        if !currentBot.model.isEmpty { return currentBot.model }
        return session.model.isEmpty ? "默认模型" : session.model
    }

    private var permissionSummary: String {
        switch policy.mode {
        case .fullAccess: return "与聊天相同"
        case .review: return "按轮授权"
        case .readOnly: return "仅只读"
        }
    }

    private var patrolSchedule: BotSchedule? {
        if let id = prefs.patrolScheduleID, let found = schedules.first(where: { $0.id == id }) {
            return found
        }
        return schedules.first(where: { $0.title.contains("巡视") })
    }

    private var patrolSummary: String {
        if let schedule = patrolSchedule, schedule.enabled {
            return schedule.detail
        }
        return "未配置"
    }

    private var upkeepSummary: String {
        switch upkeepOverview?.frequency ?? .off {
        case .off: return "关闭"
        case .daily: return "每天 3:00 之后"
        case .weekly: return "每周一 3:00 之后"
        }
    }

    private var connectorSummary: String {
        var names = [String]()
        if connectors.github { names.append("GitHub") }
        if connectors.web { names.append("网页搜索") }
        let mcpCount = (try? connectors.servers().count) ?? 0
        if mcpCount > 0 { names.append("MCP (\(mcpCount))") }
        return names.isEmpty ? "未开启" : names.joined(separator: " · ")
    }

    private var toolsSummary: String {
        let baseTools = policy.canWrite ? "读写与命令" : "只读分析"
        let extras = [connectors.github ? 1 : 0, connectors.web ? 1 : 0, (try? connectors.servers().count) ?? 0].reduce(0, +)
        return extras > 0 ? "\(baseTools) · \(extras) 项扩展" : baseTools
    }

    private var totalSkillsCount: Int {
        skillFilesCount + projectSkillsCount
    }

    private var botComponentSummary: String {
        let counts = ComponentCore.shared.summaryCounts(botID: currentBot.id)
        return counts.total == 0 ? "未导入" : "\(counts.active)/\(counts.total) 激活"
    }

    var body: some View {
        VStack(spacing: 0) {
            settingsHeader
            Divider().opacity(0.45)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !issue.isEmpty {
                        SettingsNotice(tone: .warning, text: issue)
                    }
                    if let subpage {
                        subpageBody(subpage)
                    } else {
                        rootContent
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
        }
        .background(panelSurface)
        .onAppear { reload() }
        .onChange(of: bot) { _, latest in
            currentBot = latest
            reload()
        }
        .sheet(item: $sheet, onDismiss: reload) { item in
            NavigationStack {
                switch item {
                case .upkeep:
                    BotUpkeepView(bot: currentBot, session: session)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { sheet = nil } } }
                case .documents:
                    BotDocumentsView(bot: currentBot)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { sheet = nil } } }
                case .connectors:
                    BotConnectorsView(bot: currentBot, session: session)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { sheet = nil } } }
                case .skills:
                    if let folder = workspaceResolution?.executionRoot {
                        SkillsView(root: folder, embedded: false)
                    } else {
                        ContentUnavailableView("工作空间不可用", systemImage: "folder", description: Text(workspaceResolution?.issueMessage ?? "请在工作空间设置中修复或解除绑定，或在“文件 → skills”中维护专属技能。"))
                            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { sheet = nil } } }
                    }
                case .components:
                    ComponentCenterView(
                        scope: .bot(id: currentBot.id, name: currentBot.name),
                        embedded: true,
                        showDismissToolbar: false
                    )
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { sheet = nil } } }
                case .hub:
                    BotHub(session: session)
                }
            }
            .tint(Color(white: 0.09))
            .preferredColorScheme(.light)
        }
        .sheet(isPresented: $showAvatarPicker) {
            BotAvatarPickerSheet(avatar: $draftAvatar, colorHex: $draftAvatarColor)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showWorkspacePicker, onDismiss: reload) {
            BotWorkspacePickerSheet(
                session: session,
                selectedFolderID: workspaceResolution?.binding?.folderID,
                brokenResolution: workspaceResolution,
                onSelect: { target in
                    applyWorkspaceSelection(target)
                },
                onRebindReplaced: {
                    rebindReplacedWorkspace()
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .alert("解除项目绑定？", isPresented: $confirmUnbind) {
            Button("取消", role: .cancel) {}
            Button("解除绑定", role: .destructive) { applyWorkspaceSelection(nil) }
        } message: {
            Text("解除后，\(currentBot.name) 将切回自己的独立隔离工作空间。主聊天、专属文件、记忆和草稿会完整保留；原有任务组、自动化、群聊与审批保持原来的项目范围，不会转移。")
        }
        .alert("删除“\(currentBot.name)”？", isPresented: $confirmDelete) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { deleteCurrentBot() }
        } message: {
            Text("将删除该 Bot 的配置、人格记忆、专属文件、消息、自动化和 Worker 记录。此操作无法撤销。")
        }
    }

    private var settingsHeader: some View {
        ZStack {
            HStack {
                Button {
                    if subpage != nil {
                        withAnimation(.easeInOut(duration: 0.16)) { subpage = nil }
                    } else {
                        onBack()
                    }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .frame(width: 40, height: 44, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(subpage == nil ? "返回面板" : "返回设置")
                .accessibilityIdentifier("bot-panel-settings-back")
                Spacer()
            }
            Text(subpageTitle)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.primary)
                .lineLimit(1)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 14)
        .frame(height: 50)
    }

    private var subpageTitle: String {
        guard let subpage else { return "设置" }
        switch subpage {
        case .identity: return "身份与头像"
        case .workspace: return "工作空间与项目绑定"
        case .agentModel: return "智能体和模型"
        case .permissions: return "权限"
        case .device: return "本机"
        case .patrol: return "巡视"
        case .staleDays: return "长期无活动提醒"
        case .whoCanAsk: return "谁可以提问"
        case .tools: return "工具"
        case .share: return "分享与导出"
        }
    }

    // MARK: - Root Settings List (Screenshots 6 & 7)

    @ViewBuilder
    private var rootContent: some View {
        // 1. Identity summary card
        settingsCard {
            Button {
                draftName = currentBot.name
                draftPurpose = currentBot.purpose
                draftAvatar = currentBot.avatar
                draftAvatarColor = currentBot.avatarColor
                withAnimation(.easeInOut(duration: 0.16)) { subpage = .identity }
            } label: {
                HStack(spacing: 12) {
                    BotAvatarView(
                        avatar: currentBot.avatar,
                        colorHex: currentBot.avatarColor,
                        size: 42,
                        circular: true
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: currentBot.name)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                        Text(verbatim: "\(effectiveModelShort) · \(currentBot.enabled ? "启用" : "已停用") · \(BotDeviceInfo.currentName)")
                            .font(.caption)
                            .foregroundStyle(muted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    chevron
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("bot-settings-identity")
        }

        // 2. 智能体
        sectionHeader("智能体")
        settingsCard {
            drillRow(
                title: "工作空间",
                subtitle: workspaceResolution?.displayLocation ?? "独立工作空间（Bot 专属目录）",
                value: workspaceResolution?.isBrokenBinding == true ? "需处理" : (workspaceResolution?.isBoundHealthy == true ? "已绑定" : "独立"),
                id: "bot-settings-workspace"
            ) {
                withAnimation(.easeInOut(duration: 0.16)) { subpage = .workspace }
            }
            cardDivider
            drillRow(
                title: "智能体和模型",
                subtitle: currentBot.model.isEmpty ? "\(effectiveModelShort) · 跟随聊天默认" : currentBot.model,
                id: "bot-settings-agent"
            ) {
                withAnimation(.easeInOut(duration: 0.16)) { subpage = .agentModel }
            }
            cardDivider
            drillRow(title: "权限", value: permissionSummary, id: "bot-settings-permissions") {
                withAnimation(.easeInOut(duration: 0.16)) { subpage = .permissions }
            }
            cardDivider
            drillRow(title: "本机", value: BotDeviceInfo.currentName, id: "bot-settings-device") {
                withAnimation(.easeInOut(duration: 0.16)) { subpage = .device }
            }
            cardDivider
            switchRow(
                title: "启用",
                subtitle: "回复消息并运行自动化",
                isOn: Binding(
                    get: { currentBot.enabled },
                    set: { value in updateBot { $0.enabled = value } }
                ),
                id: "bot-settings-enabled"
            )
        }

        // 3. 计划
        sectionHeader("计划")
        settingsCard {
            drillRow(title: "巡视", subtitle: patrolSummary, id: "bot-settings-patrol") {
                withAnimation(.easeInOut(duration: 0.16)) { subpage = .patrol }
            }
            cardDivider
            drillRow(title: "记忆维护", subtitle: upkeepSummary, id: "bot-settings-upkeep") {
                sheet = .upkeep
            }
        }

        // 4. 事项
        sectionHeader("事项")
        settingsCard {
            drillRow(
                title: "多久后将事项标记为长期无活动",
                value: prefs.staleDays.title,
                id: "bot-settings-stale"
            ) {
                withAnimation(.easeInOut(duration: 0.16)) { subpage = .staleDays }
            }
        }

        // 5. 灵魂与记忆
        sectionHeader("灵魂与记忆")
        settingsCard {
            drillRow(title: "灵魂", id: "bot-settings-soul") {
                sheet = .documents
            }
            cardDivider
            drillRow(title: "记忆", value: "\(memoryFilesCount) 个文件", id: "bot-settings-memory") {
                sheet = .documents
            }
        }

        // 6. 访问权限
        sectionHeader("访问权限")
        settingsCard {
            drillRow(title: "连接器", subtitle: connectorSummary, id: "bot-settings-connectors") {
                sheet = .connectors
            }
            cardDivider
            drillRow(title: "谁可以提问", subtitle: prefs.whoCanAsk.title, id: "bot-settings-who-can-ask") {
                withAnimation(.easeInOut(duration: 0.16)) { subpage = .whoCanAsk }
            }
            cardDivider
            drillRow(title: "工具", subtitle: toolsSummary, id: "bot-settings-tools") {
                withAnimation(.easeInOut(duration: 0.16)) { subpage = .tools }
            }
            cardDivider
            drillRow(
                title: "技能",
                value: totalSkillsCount > 0 ? "\(totalSkillsCount) 个" : "无",
                id: "bot-settings-skills"
            ) {
                sheet = .skills
            }
            cardDivider
            drillRow(
                title: "组件装配",
                value: botComponentSummary,
                id: "bot-settings-components"
            ) {
                sheet = .components
            }
        }

        // 7. 分享
        settingsCard {
            drillRow(title: "分享", value: "本地导出", id: "bot-settings-share") {
                withAnimation(.easeInOut(duration: 0.16)) { subpage = .share }
            }
        }

        // 8. 通知
        sectionHeader("通知")
        settingsCard {
            switchRow(
                title: "需要权限",
                subtitle: "当它或工作者需要你批准时",
                isOn: Binding(
                    get: { prefs.notifications.needsPermission },
                    set: { val in updatePrefs { $0.notifications.needsPermission = val } }
                ),
                id: "bot-settings-notify-permission"
            )
            cardDivider
            switchRow(
                title: "任务完成",
                subtitle: "话题、自动化或工作者完成时",
                isOn: Binding(
                    get: { prefs.notifications.taskComplete },
                    set: { val in updatePrefs { $0.notifications.taskComplete = val } }
                ),
                id: "bot-settings-notify-complete"
            )
            cardDivider
            switchRow(
                title: "无法完成",
                subtitle: "当自动化运行或工作者失败时",
                isOn: Binding(
                    get: { prefs.notifications.couldNotFinish },
                    set: { val in updatePrefs { $0.notifications.couldNotFinish = val } }
                ),
                id: "bot-settings-notify-fail"
            )
        }

        // Legacy full BotHub management shortcut
        settingsCard {
            drillRow(title: "更多管理（任务组、收件箱、监控）", id: "bot-settings-open-hub") {
                session.focusedBotID = currentBot.id
                sheet = .hub
            }
        }

        // 9. 删除 bot...
        settingsCard {
            Button(role: .destructive) {
                confirmDelete = true
            } label: {
                HStack {
                    Text("删除 bot...")
                        .font(.system(size: 15.5, weight: .medium))
                        .foregroundStyle(Color(red: 0.82, green: 0.18, blue: 0.18))
                    Spacer()
                }
                .padding(.horizontal, 14)
                .frame(height: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(session.busy)
            .accessibilityIdentifier("bot-panel-delete")
        }
    }

    // MARK: - Subpages

    @ViewBuilder
    private func subpageBody(_ page: Subpage) -> some View {
        switch page {
        case .identity:
            identitySubpage
        case .workspace:
            workspaceSubpage
        case .agentModel:
            agentModelSubpage
        case .permissions:
            permissionsSubpage
        case .device:
            deviceSubpage
        case .patrol:
            patrolSubpage
        case .staleDays:
            staleDaysSubpage
        case .whoCanAsk:
            whoCanAskSubpage
        case .tools:
            toolsSubpage
        case .share:
            shareSubpage
        }
    }

    private var identitySubpage: some View {
        VStack(spacing: 14) {
            ZStack(alignment: .bottomTrailing) {
                Button { showAvatarPicker = true } label: {
                    BotAvatarView(avatar: draftAvatar, colorHex: draftAvatarColor, size: 78, circular: false)
                }
                .buttonStyle(.plain)
                Button {
                    draftAvatar = BotAvatar.randomMascot(excluding: draftAvatar)
                } label: {
                    Image(systemName: "shuffle")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 26, height: 26)
                        .background(Color.white, in: Circle())
                        .overlay(Circle().stroke(Color.black.opacity(0.09), lineWidth: 0.7))
                }
                .buttonStyle(.plain)
                .offset(x: 5, y: 5)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)

            settingsCard {
                TextField("Bot 名称", text: $draftName)
                    .font(.system(size: 15.5))
                    .padding(.horizontal, 14)
                    .frame(height: 46)
                cardDivider
                TextEditor(text: $draftPurpose)
                    .font(.system(size: 14.5))
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(minHeight: 110, maxHeight: 200)
            }

            Button {
                updateBot { bot in
                    bot.name = draftName
                    bot.purpose = draftPurpose
                    bot.avatar = draftAvatar
                    bot.avatarColor = draftAvatarColor
                }
                if issue.isEmpty {
                    withAnimation(.easeInOut(duration: 0.16)) { subpage = nil }
                }
            } label: {
                Text("保存身份修改")
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(Color(white: 0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(session.busy || draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var agentModelSubpage: some View {
        let choices = session.catalogModelChoices()
        let targetModel = currentBot.model.isEmpty ? session.activeModel : currentBot.model
        let reported = session.availableModels.first(where: { $0.id == targetModel })?.efforts
        let efforts = ReasoningEffort.allCases.filter { $0 == .automatic || reported?.contains($0) != false }

        return VStack(alignment: .leading, spacing: 14) {
            sectionHeader("选择模型")
            settingsCard {
                choiceRow(
                    title: "跟随当前模型",
                    subtitle: session.model.isEmpty ? "使用设置中的默认模型" : session.model,
                    selected: currentBot.model.isEmpty
                ) {
                    updateBot { $0.model = "" }
                }
                ForEach(choices, id: \.id) { item in
                    cardDivider
                    choiceRow(title: item.id, selected: currentBot.model == item.id) {
                        updateBot { $0.model = item.id }
                    }
                }
            }

            if Connection.detect(session.endpoint) != .anthropic {
                sectionHeader("思考强度")
                settingsCard {
                    ForEach(Array(efforts.enumerated()), id: \.element.rawValue) { idx, level in
                        if idx > 0 { cardDivider }
                        choiceRow(title: level.title, selected: currentBot.effort == level) {
                            updateBot { $0.effort = level }
                        }
                    }
                }
            }
        }
    }

    private var permissionsSubpage: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionHeader("执行权限")
            settingsCard {
                choiceRow(
                    title: "与聊天相同（完全访问）",
                    subtitle: "在当前权限与已启用范围内自动执行文件读写、命令及工具",
                    selected: policy.mode == .fullAccess
                ) {
                    updatePolicy { $0.mode = .fullAccess }
                }
                cardDivider
                choiceRow(
                    title: "按轮授权（审阅模式）",
                    subtitle: "写文件与敏感操作前提示授权，可选仅此操作或本轮已启用范围",
                    selected: policy.mode == .review
                ) {
                    updatePolicy { $0.mode = .review }
                }
                cardDivider
                choiceRow(
                    title: "仅只读",
                    subtitle: "只允许读取分析，禁止写入项目文件或更改决策",
                    selected: policy.mode == .readOnly
                ) {
                    updatePolicy { $0.mode = .readOnly }
                }
            }

            settingsCard {
                switchRow(
                    title: "允许派发子任务与工作者",
                    subtitle: "关闭后该 Bot 仅单轮独立回复，不启动 Worker",
                    isOn: Binding(
                        get: { policy.canDelegate },
                        set: { value in updatePolicy { $0.canDelegate = value } }
                    ),
                    id: "bot-settings-delegate"
                )
            }
        }
    }

    private var workspaceSubpage: some View {
        let resolution = workspaceResolution ?? session.resolveBotWorkspace(for: currentBot.id)
        return VStack(alignment: .leading, spacing: 14) {
            if resolution.isBrokenBinding {
                SettingsNotice(
                    tone: .warning,
                    text: resolution.issueMessage ?? "绑定目录状态异常，已阻止自动访问且未静默回落。"
                )
            }

            sectionHeader("当前工作位置")
            settingsCard {
                switch resolution {
                case .standalone(_, let botID):
                    infoRow("工作模式", value: "独立工作空间")
                    cardDivider
                    infoRow("真实位置", value: "BotWorkspaces/\(botID.prefix(8))…")
                    cardDivider
                    infoRow("隔离状态", value: "不借用任何项目 · 私有配置受保护")
                case .bound(let binding, _):
                    infoRow("工作模式", value: binding.isMainWorktree ? "已绑定主工作树" : "已绑定工作树")
                    cardDivider
                    infoRow("所属项目", value: binding.projectID)
                    cardDivider
                    infoRow("真实位置", value: "项目/\(binding.folderID)")
                    if let branch = session.branches[binding.folderID] ?? binding.branchHint, !branch.isEmpty {
                        cardDivider
                        infoRow("当前分支", value: branch)
                    }
                    cardDivider
                    infoRow("目录校验", value: "已校验（防同名替换）")
                case .missing(let binding, _):
                    infoRow("绑定状态", value: "目标目录丢失")
                    cardDivider
                    infoRow("原绑定位置", value: "项目/\(binding.folderID)")
                    cardDivider
                    infoRow("回落策略", value: "已阻止执行（不静默回落）")
                case .replaced(let binding, _, _):
                    infoRow("绑定状态", value: "已被同名目录替换")
                    cardDivider
                    infoRow("目录名", value: "项目/\(binding.folderID)")
                    cardDivider
                    infoRow("回落策略", value: "已阻止自动访问（需手动确认）")
                case .unavailable(let binding, _):
                    infoRow("绑定状态", value: "不可用")
                    if let binding {
                        cardDivider
                        infoRow("原绑定位置", value: "项目/\(binding.folderID)")
                    }
                }
            }

            sectionHeader("绑定操作")
            settingsCard {
                Button {
                    showWorkspacePicker = true
                } label: {
                    HStack {
                        Label(
                            resolution.binding == nil ? "绑定项目或工作树…" : "切换绑定的项目或工作树…",
                            systemImage: "folder.badge.gearshape"
                        )
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Color.primary)
                        Spacer()
                        chevron
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 46)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(session.busy)
                .accessibilityIdentifier("bot-settings-bind-project")

                if case .replaced(let binding, _, _) = resolution {
                    cardDivider
                    Button {
                        rebindReplacedWorkspace()
                    } label: {
                        HStack {
                            Label("确认重新绑定到当前「\(binding.folderID)」", systemImage: "checkmark.shield")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(mint)
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 46)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(session.busy)
                    .accessibilityIdentifier("bot-settings-rebind-replaced")
                }

                if resolution.binding != nil {
                    cardDivider
                    Button(role: .destructive) {
                        confirmUnbind = true
                    } label: {
                        HStack {
                            Label("解除绑定（切回独立工作空间）", systemImage: "link.badge.minus")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(Color(red: 0.82, green: 0.18, blue: 0.18))
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 46)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(session.busy)
                    .accessibilityIdentifier("bot-settings-unbind-project")
                }
            }

            if session.busy {
                SettingsNotice(tone: .info, text: "当前有会话或任务正在运行，完成后才可更改项目绑定。")
            }

            Text("说明：未绑定时，\(currentBot.name) 在自己的独立隔离目录中运行获准工具，不会借用当前打开的普通项目。绑定项目或指定工作树后，项目工具、终端与派工默认作用于所选目录；切换普通项目或其他 Bot 不会改变原绑定，旧任务、自动化、群聊和审批也会严格保持原来的范围。")
                .font(.caption)
                .foregroundStyle(muted)
                .padding(.horizontal, 4)
        }
    }

    private var deviceSubpage: some View {
        let resolution = workspaceResolution ?? session.resolveBotWorkspace(for: currentBot.id)
        return VStack(alignment: .leading, spacing: 14) {
            sectionHeader("当前运行设备")
            settingsCard {
                infoRow("设备名称", value: BotDeviceInfo.currentName)
                cardDivider
                infoRow("系统环境", value: BotDeviceInfo.systemDescription)
                cardDivider
                infoRow("工作位置", value: resolution.displayLocation)
                cardDivider
                infoRow("模型接口", value: URL(string: session.endpoint)?.host ?? "未配置")
            }
            Text("Sauger 的 Bot 完全在当前本机设备上运行，不连接或虚构未配对的远程电脑。")
                .font(.caption)
                .foregroundStyle(muted)
                .padding(.horizontal, 4)
        }
    }

    private var patrolSubpage: some View {
        let activePatrol = patrolSchedule
        return VStack(alignment: .leading, spacing: 14) {
            sectionHeader("定期巡视")
            settingsCard {
                choiceRow(title: "关闭巡视", selected: activePatrol == nil || activePatrol?.enabled == false) {
                    disablePatrol()
                }
                cardDivider
                choiceRow(
                    title: "每 4 小时（08:00–20:00）",
                    subtitle: "0 8-20/4 * * *",
                    selected: activePatrol?.enabled == true && activePatrol?.expression == "0 8-20/4 * * *"
                ) {
                    configurePatrol(expression: "0 8-20/4 * * *", frequency: .cron)
                }
                cardDivider
                choiceRow(
                    title: "每天 09:00",
                    selected: activePatrol?.enabled == true && activePatrol?.frequency == .daily && activePatrol?.hour == 9
                ) {
                    configurePatrol(expression: "", frequency: .daily, hour: 9)
                }
                cardDivider
                choiceRow(
                    title: "工作日 09:00",
                    selected: activePatrol?.enabled == true && activePatrol?.frequency == .weekdays && activePatrol?.hour == 9
                ) {
                    configurePatrol(expression: "", frequency: .weekdays, hour: 9)
                }
            }

            if let last = prefs.lastPatrolAt {
                Text("上次巡视：\(last.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(muted)
                    .padding(.horizontal, 4)
            }

            Button {
                triggerPatrolNow()
            } label: {
                Text("立即在聊天中发起巡视")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(Color(white: 0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(session.busy || !currentBot.enabled || workspaceResolution?.isHealthy != true)
            .accessibilityIdentifier("bot-settings-patrol-now")

            Text("巡视基于本机定时任务（BotSchedules），绑定原工作空间范围并在应用前台且配置 HTTPS 接口时排队触发；更改绑定不会令旧巡视跑到新目录。")
                .font(.caption)
                .foregroundStyle(muted)
                .padding(.horizontal, 4)
        }
    }

    private var staleDaysSubpage: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionHeader("多久后将事项标记为长期无活动")
            settingsCard {
                ForEach(Array(BotPreferences.StaleDays.allCases.enumerated()), id: \.element.id) { idx, choice in
                    if idx > 0 { cardDivider }
                    choiceRow(title: choice.title, selected: prefs.staleDays == choice) {
                        updatePrefs { $0.staleDays = choice }
                    }
                }
            }
            Text("超过该时长没有进展的待办事项会标记为长期无活动；“已计划”事项给予 3 倍宽限期。")
                .font(.caption)
                .foregroundStyle(muted)
                .padding(.horizontal, 4)
        }
    }

    private var whoCanAskSubpage: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionHeader("提问权限")
            settingsCard {
                ForEach(Array(BotPreferences.WhoCanAsk.allCases.enumerated()), id: \.element.id) { idx, option in
                    if idx > 0 { cardDivider }
                    choiceRow(title: option.title, subtitle: option.detail, selected: prefs.whoCanAsk == option) {
                        updatePrefs { $0.whoCanAsk = option }
                    }
                }
            }
        }
    }

    private var toolsSubpage: some View {
        let mcpServers = (try? connectors.servers()) ?? []
        return VStack(alignment: .leading, spacing: 14) {
            sectionHeader("可用工具范围")
            settingsCard {
                infoRow("项目文件与检索", value: policy.canWrite ? "读写" : "只读")
                cardDivider
                infoRow("本地单进程命令", value: policy.canWrite ? "已启用" : "仅只读")
                cardDivider
                infoRow("协作与子代理", value: policy.canDelegate ? "已启用" : "已关闭")
                cardDivider
                infoRow("GitHub 工具", value: connectors.github ? "已授权" : "未授权")
                cardDivider
                infoRow("网页与内置浏览器", value: connectors.web ? "已授权" : "未授权")
                cardDivider
                infoRow("已授权 MCP 服务", value: mcpServers.isEmpty ? "无" : "\(mcpServers.count) 个")
            }
            Button("配置连接器与 MCP") {
                sheet = .connectors
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 4)
        }
    }

    private var shareSubpage: some View {
        let exported = sanitizedProfileJSON()
        return VStack(alignment: .leading, spacing: 14) {
            sectionHeader("本地导出配置")
            settingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("导出该 Bot 的名称、头像、职责与偏好配置（不包含任何 API 密钥、令牌或聊天记录）。")
                        .font(.footnote)
                        .foregroundStyle(muted)
                    Text(verbatim: exported)
                        .font(.caption.monospaced())
                        .foregroundStyle(Color.primary)
                        .lineLimit(12)
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(panelSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    HStack(spacing: 10) {
                        Button {
                            UIPasteboard.general.string = exported
                            copiedNotice = true
                        } label: {
                            Label(copiedNotice ? "已复制" : "复制 JSON", systemImage: copiedNotice ? "checkmark" : "doc.on.doc")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity)
                                .frame(height: 38)
                                .background(panelSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        ShareLink(item: exported) {
                            Label("系统分享", systemImage: "square.and.arrow.up")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .frame(height: 38)
                                .background(Color(white: 0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                }
                .padding(14)
            }
        }
    }

    // MARK: - Helpers & Actions

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(muted)
            .padding(.horizontal, 6)
            .padding(.top, 2)
    }

    private func settingsCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0) {
            content()
        }
        .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var cardDivider: some View {
        Divider().padding(.leading, 14).opacity(0.55)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(muted.opacity(0.6))
    }

    private func drillRow(
        title: String,
        subtitle: String? = nil,
        value: String? = nil,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 15))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                    if let subtitle, !subtitle.isEmpty {
                        Text(verbatim: subtitle)
                            .font(.caption)
                            .foregroundStyle(muted)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                if let value, !value.isEmpty {
                    Text(verbatim: value)
                        .font(.subheadline)
                        .foregroundStyle(muted)
                        .lineLimit(1)
                }
                chevron
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private func switchRow(
        title: String,
        subtitle: String,
        isOn: Binding<Bool>,
        id: String
    ) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15))
                    .foregroundStyle(Color.primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(muted)
            }
        }
        .tint(Color(white: 0.1))
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .disabled(session.busy)
        .accessibilityIdentifier(id)
    }

    private func choiceRow(
        title: String,
        subtitle: String? = nil,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(.system(size: 15))
                        .foregroundStyle(Color.primary)
                    if let subtitle, !subtitle.isEmpty {
                        Text(verbatim: subtitle)
                            .font(.caption)
                            .foregroundStyle(muted)
                    }
                }
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color.primary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(session.busy)
    }

    private func infoRow(_ title: String, value: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 14.5))
                .foregroundStyle(Color.primary)
            Spacer(minLength: 8)
            Text(verbatim: value)
                .font(.subheadline)
                .foregroundStyle(muted)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private func reload() {
        issue = ""
        do {
            if let latest = try BotStore.shared.bots().first(where: { $0.id == bot.id }) {
                currentBot = latest
            }
            let liveResolution = session.resolveBotWorkspace(for: currentBot.id)
            workspaceResolution = liveResolution
            policy = try BotGates.policy(botID: currentBot.id)
            prefs = try BotPreferences.load(botID: currentBot.id)
            connectors = try BotConnectors.load(botID: currentBot.id)
            schedules = try BotSchedules().list(botID: currentBot.id)
            upkeepOverview = try BotUpkeep().overview(botID: currentBot.id)
            let files = try BotFiles(botID: currentBot.id)
            memoryFilesCount = (try? files.memoryFileCount()) ?? 1
            skillFilesCount = (try? files.skillFileCount()) ?? 0
            if let folder = liveResolution.boundProjectRoot,
               let ws = try? Workspace(folder),
               let catalog = try? ProjectSkills.catalog(ws) {
                projectSkillsCount = catalog.entries.count
            } else {
                projectSkillsCount = 0
            }
        } catch {
            issue = error.localizedDescription
        }
    }

    private func updateBot(_ mutate: (inout BotIdentity) -> Void) {
        guard !session.busy else { return }
        issue = ""
        do {
            let store = BotStore.shared
            let saved = try store.transaction { () throws -> BotIdentity in
                guard var latest = try store.bots().first(where: { $0.id == currentBot.id }) else {
                    throw Failure("Bot 已不存在，请刷新")
                }
                mutate(&latest)
                let checked = try latest.validated(among: try store.bots())
                try store.upsert(checked)
                return checked
            }
            currentBot = saved
            session.refreshBots()
        } catch {
            issue = error.localizedDescription
        }
    }

    private func updatePolicy(_ mutate: (inout BotPolicy) -> Void) {
        guard !session.busy else { return }
        issue = ""
        do {
            var next = policy
            mutate(&next)
            try BotGates.save(next, botID: currentBot.id)
            policy = next
            session.refreshBots()
        } catch {
            issue = error.localizedDescription
        }
    }

    private func updatePrefs(_ mutate: (inout BotPreferences) -> Void) {
        issue = ""
        do {
            var next = prefs
            mutate(&next)
            try next.save(botID: currentBot.id)
            prefs = next
        } catch {
            issue = error.localizedDescription
        }
    }

    private func disablePatrol() {
        issue = ""
        do {
            if var existing = patrolSchedule {
                existing.enabled = false
                _ = try BotSchedules().save(existing)
                schedules = try BotSchedules().list(botID: currentBot.id)
            }
        } catch {
            issue = error.localizedDescription
        }
    }

    private func applyWorkspaceSelection(_ target: BotWorkspaceTarget?) {
        issue = ""
        do {
            if let target {
                try session.bindBot(currentBot.id, to: target)
            } else {
                try session.unbindBot(currentBot.id)
            }
            reload()
        } catch {
            issue = error.localizedDescription
        }
    }

    private func rebindReplacedWorkspace() {
        issue = ""
        do {
            try session.rebindReplacedBot(currentBot.id)
            reload()
        } catch {
            issue = error.localizedDescription
        }
    }

    private func configurePatrol(expression: String, frequency: BotSchedule.Frequency, hour: Int = 9) {
        let live = session.resolveBotWorkspace(for: currentBot.id)
        guard let scopeID = live.scopeProjectID, let endpoint = try? session.connection().endpoint else {
            issue = live.issueMessage ?? "配置定时巡视需要先保存 HTTPS 模型接口并确保工作空间可用"
            return
        }
        issue = ""
        do {
            var schedule = patrolSchedule ?? BotSchedule(
                botID: currentBot.id,
                project: scopeID,
                endpoint: endpoint.absoluteString
            )
            schedule.title = "定期巡视"
            schedule.prompt = "巡视当前工作空间与待办事项，检查未处理改动、阻塞项与风险，简明汇报需要注意的内容。"
            schedule.frequency = frequency
            schedule.expression = expression
            schedule.hour = hour
            schedule.minute = 0
            schedule.enabled = true
            let saved = try BotSchedules().save(schedule)
            updatePrefs { $0.patrolScheduleID = saved.id }
            schedules = try BotSchedules().list(botID: currentBot.id)
        } catch {
            issue = error.localizedDescription
        }
    }

    private func triggerPatrolNow() {
        let live = session.resolveBotWorkspace(for: currentBot.id)
        guard !session.busy, currentBot.enabled, live.isHealthy else {
            issue = live.issueMessage ?? "当前工作空间不可用"
            return
        }
        updatePrefs { $0.lastPatrolAt = Date() }
        do {
            try session.openBot(currentBot, chatID: nil)
            session.draft = "请执行一次巡视：检查近期改动、待办事项与阻塞风险，并简要汇报。"
            onBack()
        } catch {
            issue = error.localizedDescription
        }
    }

    private func deleteCurrentBot() {
        guard !session.busy else { return }
        do {
            try BotStore.shared.deleteBot(currentBot.id)
            session.refreshBots()
            onDeleted()
        } catch {
            issue = error.localizedDescription
        }
    }

    private func sanitizedProfileJSON() -> String {
        let payload: [String: Any] = [
            "name": currentBot.name,
            "avatar": currentBot.avatar,
            "avatarColor": currentBot.avatarColor ?? BotAvatar.defaultColorHex,
            "purpose": currentBot.purpose,
            "model": currentBot.model,
            "effort": currentBot.effort.rawValue,
            "staleDays": prefs.staleDays.rawValue,
            "whoCanAsk": prefs.whoCanAsk.rawValue
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }
}
