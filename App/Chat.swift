import SwiftUI
import UIKit

struct ChatHeader: View {
    @EnvironmentObject var app: Session
    let sidebar: () -> Void
    let sidebarVisible: Bool
    let tabCount: Int
    let trayVisible: Bool
    let toggleTray: () -> Void
    var botPanelVisible: Bool = false
    var toggleBotPanel: () -> Void = {}
    var terminalVisible: Bool = false
    var openTerminal: () -> Void = {}
    var simulatorVisible: Bool = false
    var openSimulator: () -> Void = {}
    var browserInline: Bool = false
    var tabBar: WorkspaceChatTabBar?
    @State private var panel = false
    @State private var showPalette = false
    @State private var pendingPalette: PendingPaletteAction?
    @State private var paletteTask: Task<Void, Never>?

    private enum PendingPaletteAction {
        case sidebar, tray, inspector
        case palette(ChatPaletteAction, URL?)

        func presentsSheet(browserInline: Bool) -> Bool {
            switch self {
            case .palette(let action, _): return action == .browser && !browserInline
            case .sidebar, .tray, .inspector: return true
            }
        }
    }

    private var canOpenSplitChat: Bool {
        app.currentBot == nil && app.folder != nil && app.currentID != nil && !app.busy && app.splitSession == nil
    }

    private var canOpenTerminal: Bool {
        app.canOpenSplitTerminal
    }

    private var canOpenSimulator: Bool {
        app.canOpenSimulator
    }

    private var canOpenBrowser: Bool {
        #if canImport(WebKit) && os(iOS)
        return true
        #else
        return false
        #endif
    }

    private var sidebarButton: some View {
        Button(action:sidebar) {
            Image(systemName:sidebarVisible ? "chevron.left" : "sidebar.left")
                .font(.system(size:16,weight:.semibold))
                .frame(width:44,height:44)
                .contentShape(Rectangle())
        }.accessibilityLabel("切换会话列表").accessibilityIdentifier("open-sessions")
    }

    private var trayButton: some View {
        Button(action:toggleTray) {
            Text("\(tabCount)").font(.system(size:11,weight:.bold)).monospacedDigit()
                .padding(.horizontal,4).frame(minWidth:20,minHeight:20)
                .overlay(RoundedRectangle(cornerRadius:4).stroke(Color.primary,lineWidth:1.8))
                .frame(minWidth:35,minHeight:35)
                .background(trayVisible ? Color(white:0.915) : .clear,in:RoundedRectangle(cornerRadius:11))
                .frame(minWidth:44,minHeight:44)
                .contentShape(Rectangle())
        }.accessibilityLabel("工作区，共 \(tabCount) 个标签页").accessibilityIdentifier("workspace-tray")
    }

    private var legacyHeader: some View {
        HStack(spacing: 2) {
            sidebarButton

            Button { if app.workerChat != nil { app.leaveWorkerChat() } else { panel = true } } label: {
                VStack(spacing:2) {
                    if let worker = app.workerChat {
                        HStack(spacing: 6) {
                            ModelFamilyIcon(modelID: worker.model).frame(width: 16, height: 16)
                            Text(verbatim: worker.taskName).fontWeight(.semibold)
                        }.font(.system(size: 15)).lineLimit(1)
                        Text(verbatim: (worker.route.project == app.activeWorkspaceScopeID ? app.activeWorkspaceTitle : worker.route.project) + " · " + (worker.writable ? "隔离副本" : "只读"))
                            .font(.caption).foregroundStyle(muted).lineLimit(1)
                    } else if let bot = app.currentBot {
                        HStack(spacing:6) {
                            BotAvatarView(avatar:bot.avatar,colorHex:bot.avatarColor,size:19,circular:true)
                            Text(app.isCurrentBotHomeChat() ? "主聊天" : app.currentTitle)
                                .fontWeight(.semibold)
                        }.font(.system(size:15)).lineLimit(1)
                        Text(verbatim:"\(bot.name) · \(app.botHeaderLocationBadge) · \(app.busy ? "工作中" : (bot.enabled ? "空闲" : "已暂停"))")
                            .font(.system(size:12))
                            .foregroundStyle(app.botWorkspaceResolution?.isBrokenBinding == true ? Color.orange : muted)
                            .lineLimit(1)
                    } else {
                        HStack(spacing:5) {
                            ModelEmblem().frame(width:15,height:15)
                            if app.branch != nil { Text("分支 ·").foregroundStyle(muted).fixedSize() }
                            Text(app.currentTitle).fontWeight(.semibold)
                        }.font(.system(size:15)).lineLimit(1)
                        Text(app.branch ?? (app.isActiveWorktreeDetached ? "分离 HEAD" : (app.activeProjectID ?? "Sauger")))
                            .font(.system(size:12.5)).foregroundStyle(muted).lineLimit(1)
                    }
                }
                .frame(maxWidth:.infinity,minHeight:44,alignment:.center)
                .contentShape(Rectangle())
            }
            .layoutPriority(-1)
            .accessibilityLabel(app.workerChat == nil ? "协作与变更 · " + app.currentTitle : "返回来源聊天")

            HStack(spacing: 0) {
                ChatHeaderSearchButton(history: app.chatHistory, disabled: app.currentID == nil) {
                    app.toggleChatSearch()
                }
                actions()
                if app.currentBot != nil {
                    Button(action:toggleBotPanel) {
                        Image(systemName:"sidebar.right")
                            .font(.system(size:15,weight:.semibold))
                            .frame(minWidth:35,minHeight:35)
                            .background(botPanelVisible ? Color(white:0.915) : .clear,in:RoundedRectangle(cornerRadius:11))
                            .frame(minWidth:44,minHeight:44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(botPanelVisible ? "关闭 Bot 面板" : "打开 Bot 面板")
                    .accessibilityIdentifier("bot-panel-toggle")
                }
                trayButton
            }
        }
    }

    var body: some View {
        Group {
            if let tabBar {
                GeometryReader { proxy in
                    let compact = proxy.size.width < 300
                    HStack(spacing: 0) {
                        if !compact { sidebarButton }
                        tabBar
                        if proxy.size.width >= 440 {
                            ChatHeaderSearchButton(history: app.chatHistory, disabled: app.currentID == nil) {
                                app.toggleChatSearch()
                            }
                        }
                        if !compact { trayButton }
                        actions(compact: compact)
                    }
                }
                .overlay(alignment: .bottom) { Divider() }
            } else {
                legacyHeader
            }
        }
        .frame(height:48)
        .padding(.horizontal,2)
        .buttonStyle(.plain)
        .background(Color.white, ignoresSafeAreaEdges: .top)
        .sheet(isPresented:$panel) { Inspector().presentationDragIndicator(.visible) }
        .onChange(of:showPalette) { _,shown in
            if !shown, let next = pendingPalette {
                let plan = MainInterfaceLayout.paletteDispatchPlan(
                    presentsSheetOnCompact: next.presentsSheet(browserInline: browserInline)
                )
                paletteTask?.cancel()
                paletteTask = Task { @MainActor in
                    try? await Task.sleep(for:.milliseconds(plan.fallbackTimeoutMilliseconds))
                    guard !Task.isCancelled, !showPalette else { return }
                    performPendingPalette()
                }
            }
        }
        .onChange(of:app.showControls) { _,shown in
            if shown { showPalette = false; pendingPalette = nil; paletteTask?.cancel(); paletteTask = nil }
        }
        .onChange(of:app.showBots) { _,shown in
            if shown { showPalette = false; pendingPalette = nil; paletteTask?.cancel(); paletteTask = nil }
        }
        .onDisappear {
            paletteTask?.cancel()
            paletteTask = nil
            pendingPalette = nil
        }
    }

    private func actions(compact: Bool = false) -> some View {
        Button {
            if showPalette {
                showPalette = false
                return
            }
            guard !panel, !app.showControls, !app.showBots else { return }
            paletteTask?.cancel()
            paletteTask = nil
            pendingPalette = nil
            showPalette = true
        } label: {
            Image(systemName:"ellipsis")
                .font(.system(size:16,weight:.semibold))
                .frame(width:44,height:44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("会话操作").accessibilityIdentifier("chat-actions")
        .popover(isPresented:$showPalette,attachmentAnchor:.rect(.bounds),arrowEdge:.top) {
            VStack(spacing: 0) {
                if tabBar != nil {
                    HStack(spacing: 0) {
                        if compact {
                            Button { pendingPalette = .sidebar; showPalette = false } label: {
                                Image(systemName: "sidebar.left").frame(width: 44, height: 44)
                            }.accessibilityLabel("切换会话列表")
                            Button { pendingPalette = .tray; showPalette = false } label: {
                                Image(systemName: "square.stack").frame(width: 44, height: 44)
                            }.accessibilityLabel("工作区")
                        }
                        Button { pendingPalette = .inspector; showPalette = false } label: {
                            Label(app.branch ?? app.activeProjectID ?? "协作与变更", systemImage: "sidebar.right")
                                .lineLimit(1).frame(maxWidth: .infinity, minHeight: 44)
                        }.accessibilityLabel("协作与变更")
                    }
                    .buttonStyle(.plain)
                    .font(.subheadline)
                    Divider()
                }
                palette
            }
            .presentationCompactAdaptation(.popover)
            .presentationCornerRadius(16)
            .presentationBackground(ChatActionPalette.background)
            .onDisappear { flushPendingPaletteAfterDismiss() }
        }
    }

    private var palette: some View {
        ChatActionPalette(
            canSearchHistory:app.currentID != nil,
            canNewChat:canOpenSplitChat,
            canOpenTerminal:canOpenTerminal,
            canOpenSimulator:canOpenSimulator,
            canOpenBrowser:canOpenBrowser
        ) { action, url in
            pendingPalette = .palette(action, url)
            showPalette = false
        }
    }

    private func flushPendingPaletteAfterDismiss() {
        guard let next = pendingPalette else { return }
        let plan = MainInterfaceLayout.paletteDispatchPlan(
            presentsSheetOnCompact: next.presentsSheet(browserInline: browserInline)
        )
        paletteTask?.cancel()
        paletteTask = Task { @MainActor in
            if plan.delayMillisecondsAfterDisappear > 0 {
                try? await Task.sleep(for:.milliseconds(plan.delayMillisecondsAfterDisappear))
            } else {
                await Task.yield()
            }
            guard !Task.isCancelled, !showPalette else { return }
            performPendingPalette()
        }
    }

    private func performPendingPalette() {
        guard let next = pendingPalette else { return }
        pendingPalette = nil
        paletteTask = nil
        switch next {
        case .sidebar: sidebar()
        case .tray: toggleTray()
        case .inspector: panel = true
        case .palette(.searchHistory, _):
            guard app.currentID != nil else { return }
            app.openChatSearch()
        case .palette(.newChat, _):
            guard canOpenSplitChat else { return }
            app.openSplitChat()
        case .palette(.terminal, _):
            guard !panel, !app.showControls, !app.showBots else { return }
            openTerminal()
        case .palette(.simulator, _):
            guard !panel, !app.showControls, !app.showBots else { return }
            openSimulator()
        case .palette(.browser, let url):
            #if canImport(WebKit) && os(iOS)
            if let term = app.splitTerminal, !term.isRunning {
                app.closeSplitTerminal()
            }
            if let sim = app.splitSimulator, !sim.isBuilding {
                app.closeSplitSimulator()
            }
            let browser = app.openBrowser()
            if let url {
                do { try browser.navigate(url) }
                catch { app.error = error.localizedDescription }
            }
            #endif
        }
    }
}

struct Chat: View {
    @EnvironmentObject var app: Session
    var openBotWorkspaceSettings: () -> Void = {}
    var bottomPadding: CGFloat = 8
    @State private var showingReports = false
    @State private var paneWidth: CGFloat = 0
    @State private var hasStagedQuotes = false
    @StateObject private var voice = DictationInput()
    @Environment(\.scenePhase) private var phase
    @FocusState private var typing: Bool

    private var compact: Bool {
        paneWidth > 0 && paneWidth < 310
    }

    var body: some View {
        VStack(spacing:0) {
            if let worker = app.workerChat {
                workerConversation(worker).id(worker.route)
            } else {
                parentConversation
            }
        }
        .onChange(of: app.workerChat?.route) { _,_ in voice.stop(); typing = false }
        .onAppear {
            hasStagedQuotes = app.chatHistory.hasStagedQuotes
            app.syncChatHistoryContext()
        }
        .onReceive(app.chatHistory.$stagedQuotes) { quotes in
            hasStagedQuotes = !quotes.isEmpty
        }
        .onReceive(app.chatHistory.$composerFocusNonce.dropFirst()) { _ in
            typing = true
        }
    }

    private func workerConversation(_ worker: ConversationSubagent) -> some View {
        let workerSendDisabled = app.busy || worker.isRunning || (!hasStagedQuotes && app.workerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    app.leaveWorkerChat()
                } label: {
                    Label("返回来源聊天", systemImage: "chevron.left")
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("worker-back")
                Spacer()
                Text(verbatim: worker.model).foregroundStyle(muted).lineLimit(1)
                Button {
                    app.toggleChatSearch()
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("搜索子代理聊天历史")
                .accessibilityIdentifier("worker-chat-search")
            }.font(.caption).padding(.horizontal, 16)
            ChatHistorySearchBar(history: app.chatHistory, compact: compact)
            ChatQuoteJumpBanner(history: app.chatHistory, compact: compact)
            ConversationFeed()
            VStack(alignment: .leading, spacing: 2) {
                ChatQuoteComposerStrip(history: app.chatHistory, compact: compact)
                HStack(alignment: .bottom, spacing: 6) {
                    TextField("随心输入", text: $app.workerDraft, axis: .vertical)
                        .lineLimit(1...6).font(.system(size: 14.5)).focused($typing)
                        .padding(.vertical, 9).accessibilityIdentifier("chat-input")
                    if app.sendingToWorker == worker.route {
                        Button { app.stop() } label: {
                            Image(systemName: "stop.circle.fill")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("停止")
                    } else {
                        Button { app.sendToWorker() } label: {
                            Image(systemName: "arrow.up.circle.fill")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .disabled(workerSendDisabled)
                        .opacity(workerSendDisabled ? 0.35 : 1)
                        .accessibilityLabel("发送").accessibilityIdentifier("worker-send")
                    }
                }.font(.title).buttonStyle(.plain)
                .padding(.leading, 14).padding(.trailing, 4).padding(.vertical, 4)
            }
            .overlay(RoundedRectangle(cornerRadius: 24).stroke(Color.black.opacity(0.12)))
            .padding(.horizontal, 15).padding(.top, 9).padding(.bottom, bottomPadding)
        }
    }

    private var parentConversation: some View {
        VStack(spacing:0) {
            ChatHistorySearchBar(history: app.chatHistory, compact: compact)
            ChatQuoteJumpBanner(history: app.chatHistory, compact: compact)
            if let recovery = app.recovery, !app.busy, let box = app.outbox, box.active != nil {
                ChatResumePanel(box:box,recovery:recovery).id(box.conversation)
            } else if let recovery = app.recovery, !app.busy {
                VStack(alignment:.leading,spacing:6) {
                    Text(recovery.reason.title + " · 已保存 \(recovery.checkpoints) 组工具结果").font(.subheadline.bold())
                    Text(recovery.prompt).font(.caption).lineLimit(2)
                    ViewThatFits(in:.horizontal) {
                        HStack {
                            Button {
                                app.prepareResume(); typing = true
                            } label: {
                                Text("准备继续").frame(minHeight:38).contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("prepare-resume")
                            Spacer()
                            Text("核对后发送，附件需重选").font(.caption2).foregroundStyle(muted)
                            Button {
                                app.dismissResume()
                            } label: {
                                Text("忽略").padding(.horizontal,6).frame(minHeight:38).contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                        }
                        VStack(alignment:.leading,spacing:4) {
                            Text("核对后发送，附件需重选").font(.caption2).foregroundStyle(muted)
                            HStack {
                                Button {
                                    app.prepareResume(); typing = true
                                } label: {
                                    Text("准备继续").frame(minHeight:38).contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .accessibilityIdentifier("prepare-resume")
                                Spacer()
                                Button {
                                    app.dismissResume()
                                } label: {
                                    Text("忽略").padding(.horizontal,6).frame(minHeight:38).contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }.padding(compact ? 10 : 12).background(surface,in:RoundedRectangle(cornerRadius:12))
                    .padding(.horizontal,compact ? 8 : 15)
            }
            if app.entries.isEmpty {
                GeometryReader { area in
                    ScrollView {
                        welcome.frame(maxWidth:510)
                            .frame(maxWidth:.infinity,minHeight:area.size.height)
                    }.scrollBounceBehavior(.basedOnSize).scrollDismissesKeyboard(.interactively)
                }
            } else {
                ConversationFeed()
            }
            if !app.workers.isEmpty {
                Button {
                    app.showTeam = true
                    showingReports = true
                } label: {
                    HStack {
                        ForEach(app.workers) { worker in WorkerBadge(role:worker.role) }
                        Text("协作进度 \(app.workers.filter { $0.phase != .running }.count)/\(app.workers.count)").lineLimit(1)
                        Spacer()
                        Image(systemName:"chevron.right")
                    }
                    .font(.caption)
                    .padding(.horizontal,compact ? 10 : 20)
                    .frame(maxWidth:.infinity,minHeight:44)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            if !app.currentConversationSubagents.isEmpty {
                SubagentRunningBar(compact: compact)
            } else if !app.agentStates.isEmpty {
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack {
                        ForEach(app.agentStates.keys.sorted(),id:\.self) { name in
                            Label(name + " · " + (app.agentStates[name] ?? ""),systemImage:"person.crop.circle")
                                .font(.caption).padding(8).background(surface,in:Capsule())
                        }
                    }.padding(.horizontal)
                }.frame(height:40)
            }
            if let box = app.outbox {
                ChatQueueStrip(box:box).id(box.conversation)
                if box.goal != nil || box.plan != nil {
                    ChatWorkflowStrip(box:box).id(box.conversation)
                }
            }
            ChatDraftControls { draftControls }
        }
        .background {
            GeometryReader { proxy in
                Color.clear
                    .preference(key:ChatWidthKey.self,value:proxy.size.width)
            }
        }
        .onPreferenceChange(ChatWidthKey.self) { width in
            if abs(paneWidth - width) > 0.5 { paneWidth = width }
        }
        .sheet(isPresented:$showingReports) { Inspector().presentationDragIndicator(.visible) }
        .sheet(isPresented:$app.showControls) { ConversationControls() }
        .onDisappear { voice.stop() }
        .onChange(of:phase) { _,value in if value == .background { voice.stop() } }
        .onChange(of:app.busy) { _,busy in
            if busy { voice.stop() }
        }
        .onChange(of:app.review?.id) { _,item in
            if item != nil { app.showControls = false; showingReports = false; voice.stop() }
        }
        .onChange(of:voice.problem) { _,issue in if let issue { app.error = issue } }
    }

    private var draftControls: some View {
        VStack(spacing:0) {
            if let slashQuery = ChatSlashMenuQuery.parse(app.draft) {
                ChatSlashMenuView(
                    query: slashQuery.query,
                    compact: compact,
                    onSelectCommand: { command in
                        typing = app.selectSlashMenuCommand(command)
                    },
                    onSelectSkill: { skill in
                        if app.selectSlashMenuSkill(skill) {
                            typing = true
                        }
                    }
                )
            }
            if let notice = app.slashCommandNotice {
                ChatSlashNoticeBanner(notice: notice, compact: compact) {
                    app.slashCommandNotice = nil
                }
            }
            composer
        }
        .onChange(of:app.draft) { old,new in
            if old != new && !new.isEmpty && app.slashCommandNotice != nil {
                app.slashCommandNotice = nil
            }
        }
    }

    private var welcome: some View {
        VStack(alignment:.leading,spacing:14) {
            if let bot = app.currentBot {
                let resolution = app.botWorkspaceResolution ?? app.resolveBotWorkspace(for: bot.id)
                HStack(spacing:12) {
                    BotAvatarView(avatar:bot.avatar,colorHex:bot.avatarColor,size:52,circular:false)
                    VStack(alignment:.leading,spacing:3) {
                        Text(verbatim:bot.name)
                            .font(.system(size:compact ? 20 : 24,weight:.semibold))
                            .accessibilityIdentifier("bot-chat-welcome")
                        Text(verbatim:resolution.displayLocation)
                            .font(.caption)
                            .foregroundStyle(resolution.isBrokenBinding ? Color.orange : muted)
                            .lineLimit(2)
                    }
                }
                if !bot.purpose.isEmpty {
                    Text(verbatim:bot.purpose)
                        .font(.subheadline)
                        .foregroundStyle(muted)
                        .lineLimit(4)
                }
                if !bot.enabled {
                    SettingsNotice(tone:.warning,text:"该 Bot 当前已暂停，可在右侧栏设置中重新启用。")
                }
                if resolution.isBrokenBinding {
                    VStack(alignment:.leading,spacing:10) {
                        SettingsNotice(tone:.warning,text:resolution.issueMessage ?? "绑定目录状态异常，已阻止自动访问且未静默回落。")
                        HStack(spacing:10) {
                            Button("管理工作空间",systemImage:"folder.badge.gearshape") {
                                openBotWorkspaceSettings()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Color(white:0.1))
                            .foregroundStyle(.white)
                            .accessibilityIdentifier("bot-broken-binding-settings")

                            Button("解除绑定") {
                                do { try app.unbindBot(bot.id) }
                                catch { app.error = error.localizedDescription }
                            }
                            .buttonStyle(.bordered)
                            .disabled(app.busy)
                            .accessibilityIdentifier("bot-broken-binding-unbind")
                        }
                    }
                    .padding(14)
                    .background(surface,in:RoundedRectangle(cornerRadius:14,style:.continuous))
                } else if bot.enabled {
                    let prompts: [String] = resolution.isBoundHealthy
                        ? ["梳理绑定项目的关键模块与近期改动","检查尚未提交的变更并列出风险","协助拆解下一步任务计划"]
                        : ["在我的独立工作空间列出当前文件并整理目录","帮我起草一份计划并保存到工作空间文件","拆解下一步任务并记录到待办事项"]
                    ForEach(prompts,id:\.self) { prompt in
                        Button {
                            app.draft = prompt
                            typing = true
                        } label: {
                            HStack {
                                Text(prompt)
                                Spacer()
                                Image(systemName:"arrow.up.left").foregroundStyle(muted)
                            }
                            .font(.subheadline)
                            .padding(.vertical,9)
                            .frame(maxWidth:.infinity,minHeight:44,alignment:.leading)
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Divider()
                    }
                    if resolution.isStandalone {
                        Button {
                            openBotWorkspaceSettings()
                        } label: {
                            HStack(spacing:8) {
                                Image(systemName:"folder.badge.plus").foregroundStyle(muted)
                                Text("可选：绑定本地项目或指定工作树")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(muted)
                                Spacer()
                                Image(systemName:"chevron.right").font(.caption2).foregroundStyle(muted)
                            }
                            .frame(maxWidth:.infinity,minHeight:44,alignment:.leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("bot-welcome-bind-optional")
                    }
                }
            } else {
                HStack(spacing:10) {
                    ModelEmblem().frame(width:19,height:19)
                    Text(app.activeProjectID ?? "Sauger").lineLimit(1)
                }.font(.callout.weight(.medium)).foregroundStyle(muted)
                Text(app.folder == nil ? "选择工作项目" : "今天想做什么？")
                    .font(.system(size:compact ? 22 : 29,weight:.semibold)).accessibilityIdentifier("chat-welcome")
                if app.folder == nil {
                    Button("打开项目",systemImage:"folder") { app.tab = 1 }.buttonStyle(.bordered)
                } else {
                    ForEach(["梳理这个项目的目录结构","审查尚未提交的改动","运行测试并修复失败用例"],id:\.self) { prompt in
                        Button {
                            app.draft = prompt
                            typing = true
                        } label: {
                            HStack {
                                Text(prompt)
                                Spacer()
                                Image(systemName:"arrow.up.left").foregroundStyle(muted)
                            }
                            .font(.subheadline)
                            .padding(.vertical,9)
                            .frame(maxWidth:.infinity,minHeight:44,alignment:.leading)
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Divider()
                    }
                }
            }
        }.padding(compact ? 16 : 26)
    }

    private var composer: some View {
        let empty = app.selectedBuiltInSkills.isEmpty && app.selectedChatSkills.isEmpty && app.attachments.isEmpty && !hasStagedQuotes && app.draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
        let layout = ComposerLayout(width: paneWidth, busy: app.busy && app.outbox != nil)
        return VStack(alignment:.leading,spacing:2) {
            if app.outbox?.sideQuestion == true {
                Label("只读旁支 · 追问不会写回主聊天",systemImage:"text.bubble")
                    .font(.caption).foregroundStyle(muted).padding(.horizontal,8)
            }
            if !app.selectedBuiltInSkills.isEmpty || !app.selectedChatSkills.isEmpty {
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack(spacing:6) {
                        ForEach(app.selectedBuiltInSkills,id:\.self) { skillID in
                            let skill = ChatSlashMenuCatalog.skill(forID: skillID)
                            Button {
                                app.removeSelectedBuiltInSkill(skillID)
                            } label: {
                                HStack(spacing:4) {
                                    Image(systemName: skill?.symbol ?? "sparkles")
                                        .font(.caption2)
                                    Text(verbatim: (skill?.title ?? skillID) + " ×")
                                }
                                .font(.caption)
                                .foregroundStyle(mint)
                                .padding(.horizontal,8).padding(.vertical,4)
                                .background(mint.opacity(0.10),in:Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("移除内置技能 \(skill?.title ?? skillID)")
                            .accessibilityIdentifier("selected-builtin-skill-\(skillID)")
                        }
                        ForEach(app.selectedChatSkills,id:\.self) { skill in
                            Button("$" + skill + " ×") { app.selectedChatSkills.removeAll { $0 == skill } }
                                .font(.caption).buttonStyle(.bordered)
                        }
                    }
                }.padding(.horizontal,8).padding(.top,2)
            }
            if !app.attachments.isEmpty {
                AttachedFiles(attachments:$app.attachments).disabled(app.busy && app.outbox == nil)
                    .padding(.horizontal,7).padding(.top,5)
            }
            ChatQuoteComposerStrip(history: app.chatHistory, compact: compact)
            TextField("随心输入",text:$app.draft,axis:.vertical)
                .focused($typing).lineLimit(1...6).font(.system(size:15))
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .padding(.horizontal,10).padding(.top,10).padding(.bottom,6)
                .accessibilityIdentifier("chat-input")
                .disabled(voice.listening)
            if layout.separateModels {
                ComposerModelControls()
                    .padding(.horizontal,4)
            }
            if layout.separateActions {
                runningActions(empty:empty)
                    .frame(maxWidth:.infinity,alignment:.trailing)
            }
            HStack(spacing:0) {
                AttachmentPicker(attachments:$app.attachments,settings:{ app.showControls = true })
                    .id(app.currentID)
                    .disabled(app.outbox?.sideQuestion == true)
                if !layout.separateModels {
                    ComposerModelControls()
                        .padding(.leading,2)
                }
                Spacer(minLength:0)
                voiceButton(compact:compact)
                if !layout.separateActions { runningActions(empty:empty) }
                sendButton(empty:empty,compact:compact)
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal,4).padding(.top,3).padding(.bottom,4)
        .background(Color.white,in:RoundedRectangle(cornerRadius:24,style:.continuous))
        .overlay(RoundedRectangle(cornerRadius:24,style:.continuous)
            .strokeBorder(Color.black.opacity(typing ? 0.19 : 0.105),lineWidth:1))
        .padding(.horizontal,layout.inset).padding(.top,9).padding(.bottom,bottomPadding)
    }

    private func voiceButton(compact: Bool) -> some View {
        Button {
            if voice.listening { voice.stop() }
            else {
                typing = false
                let initial = app.draft
                let thread = app.currentID
                voice.start { result in
                    guard app.currentID == thread else { return }
                    app.draft = initial + result
                }
            }
        } label: {
            Image(systemName:voice.listening ? "waveform" : "mic")
                .font(.system(size:compact ? 15 : 16,weight:.medium))
                .foregroundStyle(voice.listening ? Color.red : Color(white:0.18))
                .frame(width:compact ? 32 : 34,height:compact ? 32 : 34).background(surface,in:Circle())
                .frame(width:44,height:44)
                .contentShape(Rectangle())
        }.accessibilityLabel(voice.listening ? "结束听写" : "语音输入")
    }

    private var localCommand: Bool {
        if case .command = ChatSlashCommandParser.parseSubmission(app.draft) { return true }
        return false
    }

    @ViewBuilder private func runningActions(empty: Bool) -> some View {
        if app.outbox != nil && app.busy {
            HStack(spacing:0) {
                Button { voice.stop(); app.stop() } label: {
                    Image(systemName:"stop.fill").font(.caption).frame(width:44,height:44)
                }.accessibilityLabel("停止")
                if app.acceptingSteering && !empty && !localCommand {
                    Button {
                        voice.stop(); typing = false
                        app.submitComposerInput(delivery:.steer)
                    } label: {
                        Text("插话").font(.system(size:13,weight:.bold)).foregroundStyle(Color.accentColor)
                            .frame(width:44,height:44)
                    }.accessibilityIdentifier("chat-steer")
                }
            }
        }
    }

    private func sendButton(empty: Bool, compact: Bool) -> some View {
        let ordinary = app.outbox != nil
        let queued = ordinary && !localCommand && (app.busy || app.outbox?.active != nil || app.outbox?.waiting.isEmpty == false)
        let stop = app.busy && !ordinary
        return Button {
            voice.stop()
            if stop { app.stop() }
            else if app.currentBot == nil && app.folder == nil { app.tab = 1 }
            else { typing = false; app.send() }
        } label: {
            Group {
                if queued { Text("排队").font(.footnote.bold()) }
                else {
                    Image(systemName:stop ? "stop.fill" : "arrow.up")
                        .font(.system(size:stop ? 12 : (compact ? 16 : 17),weight:.semibold))
                }
            }
            .foregroundStyle(stop ? Color.black : Color.white)
            .frame(width:queued ? 46 : (compact ? 32 : 34),height:compact ? 32 : 34)
            .background(stop ? surface : Color(white:0.09),in:Capsule())
            .frame(width:queued ? 50 : 44,height:44)
            .contentShape(Rectangle())
        }.accessibilityLabel(stop ? "停止" : queued ? "加入队列" : "发送")
            .disabled(!stop && empty)
            .keyboardShortcut(typing && !stop ? KeyboardShortcut(.return,modifiers:.command) : nil)
    }
}

/// Evaluate the draft reads inside this view's Observation scope, so typing
/// does not rebuild the welcome screen, history or queue above the composer.
private struct ChatDraftControls<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

private struct ChatWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

private struct ConversationControls: View {
    @EnvironmentObject var app: Session
    @Environment(\.dismiss) private var dismiss
    @State private var activeSheet: ControlSheet?
    @State private var clear = false
    @AppStorage("showSummary") private var showSummary = true

    private enum ControlSheet: String, Identifiable {
        case profiles, undo
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("模型与协作") {
                    Button { activeSheet = .profiles } label: {
                        LabeledContent("中转站与模型",value:app.composerModel.isEmpty ? "连接模型" : app.composerModel)
                    }.disabled(app.busy).accessibilityIdentifier("switch-relay")
                    if !app.model.isEmpty { ContextBar().buttonStyle(.borderless) }
                    VStack(alignment:.leading,spacing:4) {
                        Toggle("显示模型思考摘要",isOn:$showSummary).disabled(app.busy)
                            .accessibilityIdentifier("reasoning-summaries")
                        Text("仅显示服务返回的公开摘要，无摘要时仅展示已知推理用量或计时。")
                            .font(.caption).foregroundStyle(muted)
                    }
                    TeamMenu().accessibilityIdentifier("composer-team")
                    if app.workerCount > 0 && app.workerCount < 4 {
                        ForEach(WorkerRole.allCases.prefix(app.workerCount)) { role in
                            Label(role.title,systemImage:role.icon).font(.subheadline).foregroundStyle(muted)
                        }
                    }
                }
                Section("会话操作") {
                    if let bot = app.currentBot, let chat = app.currentID {
                        BotDeliveryBacklinks(session:app,source:.chat(bot.id,chat))
                    }
                    Button("搜索当前聊天历史", systemImage: "magnifyingglass") {
                        dismiss()
                        app.openChatSearch()
                    }
                    .disabled(app.currentID == nil)
                    .accessibilityIdentifier("controls-search-history")
                    Toggle("任务完成后自动复核（额外调用模型）",isOn:Binding(
                        get:{ app.autoReview },set:{ app.setAutoReview($0) }))
                        .disabled(app.busy || app.currentID == nil)
                        .accessibilityIdentifier("auto-review-toggle")
                    Button("撤销 AI 修改",systemImage:"arrow.uturn.backward") { activeSheet = .undo }
                        .disabled(app.busy || app.currentID == nil)
                        .accessibilityIdentifier("undo-ai-changes")
                    Button("准备修复云构建",systemImage:"hammer") {
                        app.draft = "检查当前项目 origin 和当前分支的 GitHub Actions 构建。核实失败运行的提交与本地 HEAD 一致，读取失败日志，修复并测试。只暂存与本任务有关的文件，核对差异后提交和推送，按新提交追踪构建。最多修复两次，结果不明时不要重复触发。成功后给出产物链接。"
                        dismiss()
                    }.disabled(app.busy || app.activeBoundProjectURL == nil || !app.draft.isEmpty || !app.attachments.isEmpty)
                    Button("清空当前会话",systemImage:"trash",role:.destructive) { clear = true }
                        .disabled(app.busy || app.entries.isEmpty)
                        .accessibilityIdentifier("clear-chat")
                }
                Section {
                    if app.currentBot != nil && app.botPolicy.mode == .review {
                        Label("按轮授权 · 审阅模式",systemImage:"hand.raised.fill")
                            .foregroundStyle(.orange).accessibilityIdentifier("automatic-approval-note")
                    } else if app.currentBot != nil && app.botPolicy.mode == .readOnly {
                        Label("仅只读",systemImage:"lock.fill")
                            .foregroundStyle(muted).accessibilityIdentifier("automatic-approval-note")
                    } else {
                        Label("完全访问 · 自动执行",systemImage:"lock.open.fill")
                            .foregroundStyle(.orange).accessibilityIdentifier("automatic-approval-note")
                    }
                } header: {
                    Text("执行权限")
                } footer: {
                    if app.currentBot != nil && app.botPolicy.mode == .review {
                        Text("当前 Bot 处于按轮授权（审阅模式），写文件与敏感操作前提示授权，可选仅此操作或本轮已启用范围，操作可能产生费用。")
                    } else if app.currentBot != nil && app.botPolicy.mode == .readOnly {
                        Text("当前 Bot 仅允许读取分析，禁止写入项目文件或更改决策。")
                    } else {
                        Text("在当前权限与已启用范围内自动执行文件修改、命令、派发任务及已启用服务；若 Bot 选择了按轮授权或仅只读，仍按对应策略受限，操作可能产生费用。")
                    }
                }
            }
            .settingsFormSurface()
            .navigationTitle("会话设置").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() }.accessibilityIdentifier("controls-done") }
            .sheet(item:$activeSheet) { sheet in
                switch sheet {
                case .profiles: RelayProfileView(session:app)
                case .undo: TurnUndoView(session:app)
                }
            }
            .alert("清空当前会话？",isPresented:$clear) {
                Button("取消",role:.cancel) {}
                Button("清空",role:.destructive) { app.clear(); dismiss() }
            }
            .onChange(of:app.tab) { _,_ in dismiss() }
            .onChange(of:app.busy) { _,busy in if busy && activeSheet == nil { dismiss() } }
        }
        .settingsTheme()
    }
}

struct TeamMenu: View {
    @EnvironmentObject private var app: Session
    var body: some View {
        Menu {
            Picker("协作方式",selection:$app.workerCount) {
                Text("单 Agent").tag(0)
                Text("双人 · 主 Agent + 代码分析").tag(1)
                Text("三人 · 加入风险审查").tag(2)
                Text("四人 · 加入测试设计").tag(3)
                Text("自主协作 · 并行改码").tag(4)
            }
            Text("固定团队并行只读。自主协作最多同时运行 3 个子代理，在独立副本中改码。协作会额外计费。")
        } label: {
            HStack(spacing:6) {
                Image(systemName:app.workerCount == 0 ? "person" : "person.2.fill")
                Text(app.workerCount == 4 ? "自主协作" : app.workerCount == 0 ? "单 Agent" : "\(app.workerCount+1) 人协作")
                Image(systemName:"chevron.down").font(.caption2)
            }.foregroundStyle(app.workerCount == 0 ? muted : mint)
        }.disabled(app.busy)
    }
}

private struct ChatHeaderSearchButton: View {
    @ObservedObject var history: ChatHistoryController
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(history.isSearchPresented ? mint : Color.primary)
                .frame(minWidth: 35, minHeight: 35)
                .background(history.isSearchPresented ? Color(white: 0.915) : .clear, in: RoundedRectangle(cornerRadius: 11))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1)
        .accessibilityLabel(history.isSearchPresented ? "关闭聊天历史搜索" : "搜索聊天历史")
        .accessibilityIdentifier("chat-search-toggle")
        .keyboardShortcut("f", modifiers: .command)
    }
}
