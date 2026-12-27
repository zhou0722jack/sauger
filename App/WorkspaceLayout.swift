import SwiftUI

struct WorkspaceLayout: View {
    @EnvironmentObject private var app: Session
    @ObservedObject private var chatStatus = ProjectChatStatus.shared
    @State private var collapsed = false
    @State private var tray = false
    @State private var tool: WorkspaceTool?
    @State private var botPanel = false
    @State private var botPanelTab: BotPanelTab = .items
    @State private var botPanelInSettings = false
    @State private var botPanelSettingsSubpage: BotPanelSettingsView.Subpage?
    @State private var showingNewBot = false
    @State private var showingNewGroup = false
    @State private var activeGroupRoom: BotGroup?
    @State private var hiddenTabs = [String:Set<String>]()
    @State private var search = ""
    @Environment(\.scenePhase) private var scenePhase
    @State private var folded = Set<String>()
    @State private var expandedWorktrees = Set<String>()
    @State private var expandedBotSubagents = Set<String>()
    @State private var expandedChatSubagents = Set<String>()
    @State private var inspectingSubagent: ConversationSubagent?
    @State private var relativeClock = Date()
    @State private var sidebarSheet: SidebarSheet?

    private enum SidebarSheet: Identifiable {
        case newProject
        case newWorktree(SidebarProjectGroup)

        var id: String {
            switch self {
            case .newProject: return "new-project"
            case .newWorktree(let group): return "new-worktree:" + group.id
            }
        }
    }

    private var tabs: [Conversation] {
        let hidden = hiddenTabs[app.scope] ?? []
        return app.conversations.filter { !hidden.contains($0.id) || $0.id == app.currentID }
    }

    private var displayedGroups: [SidebarProjectGroup] {
        if !app.projectGroups.isEmpty || app.projects.isEmpty {
            return app.projectGroups
        }
        return ProjectWorktreeGrouper.provisionalGroups(
            projects: app.projects,
            previous: [],
            branches: app.branches,
            cachedParents: WorkspaceModelDefaults.allCachedParentProjects()
        )
    }

    private func closeTab(_ id:String) {
        guard !app.busy else { return }
        if app.currentBot != nil {
            guard id != app.botSummaries[app.currentBot?.id ?? ""]?.homeID else { return }
        } else {
            guard let project = app.folder?.lastPathComponent,
                  !chatStatus.isRunning(chatID:id,project:project) else { return }
        }
        let scope = app.scope
        if id == app.currentID {
            if let next = tabs.first(where:{ $0.id != id && $0.id != app.splitSession?.currentID }) { app.switchChat(next.id) }
            else { app.newChat() }
            guard app.currentID != id else { return }
        }
        if app.splitSession?.currentID == id { app.closeSplitChat() }
        hiddenTabs[scope,default:[]].insert(id)
    }

    private func sideTray(compact:Bool) -> some View {
        WorkspaceTray(tabs:tabs,selection:$tool,compact:compact,closeTab:closeTab) {
            withAnimation(.easeInOut(duration:0.18)) { tray = false; tool = nil }
        }
    }

    @ViewBuilder
    private func botSidePanel(compact:Bool) -> some View {
        if let bot = app.currentBot {
            BotPanelView(
                bot: bot,
                session: app,
                tab: $botPanelTab,
                showingSettings: $botPanelInSettings,
                settingsInitialSubpage: $botPanelSettingsSubpage,
                compact: compact
            ) {
                withAnimation(.easeInOut(duration:0.18)) {
                    botPanel = false
                    botPanelInSettings = false
                    botPanelSettingsSubpage = nil
                }
            }
        }
    }

    @ViewBuilder
    private func chatWorkspaceArea(
        metrics: WorkspaceLayoutMetrics,
        inline: Bool,
        inspector: CGFloat,
        browserInline: Bool
    ) -> some View {
        ZStack {
            HStack(spacing:0) {
                Chat(openBotWorkspaceSettings:{
                    guard app.currentBot != nil else { return }
                    withAnimation(.easeInOut(duration:0.18)) {
                        app.browserPresented = false
                        tray = false
                        tool = nil
                        botPanelSettingsSubpage = .workspace
                        botPanelInSettings = true
                        botPanel = true
                    }
                }).id(app.currentID ?? app.currentBot?.id ?? "empty")
                    .frame(minWidth:0,maxWidth:.infinity).clipped()
                if let secondary = app.splitSession {
                    Divider()
                    SplitChatPane(session:secondary) { app.closeSplitChat() }
                        .frame(minWidth:0,maxWidth:.infinity).clipped()
                } else if let terminal = app.splitTerminal {
                    Divider()
                    SplitTerminalPane(controller:terminal) { app.closeSplitTerminal() }
                        .frame(minWidth:0,maxWidth:.infinity).clipped()
                } else if !metrics.simulatorFullScreenCompact, let simulator = app.splitSimulator {
                    Divider()
                    SplitSimulatorPane(controller:simulator,compactBackButton:false) { app.closeSplitSimulator() }
                        .frame(minWidth:0,maxWidth:.infinity).clipped()
                } else if browserInline, let browser = app.browser {
                    Divider()
                    BrowserWorkspace(browser:browser,close:{ app.browserPresented = false })
                        .frame(minWidth:0,maxWidth:.infinity).clipped()
                }
                if inline, let tool {
                    Divider()
                    WorkspaceInspector(tool:tool) { self.tool = nil }
                        .id(app.activeWorkspaceRoot).frame(width:inspector)
                }
            }
            if metrics.simulatorFullScreenCompact, let simulator = app.splitSimulator {
                SplitSimulatorPane(controller:simulator,compactBackButton:true) { app.closeSplitSimulator() }
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                    .background(Color.white)
                    .transition(.move(edge:.trailing))
            }
        }
    }

    private var mainGeometryContent: some View {
        GeometryReader { proxy in
            let expanded = tray && app.tab == 0
            let botPanelWanted = botPanel && app.currentBot != nil && app.tab == 0
            let metrics = WorkspaceLayoutMetrics.compute(
                width: Double(proxy.size.width),
                collapsed: collapsed,
                trayWanted: expanded,
                hasTool: tool != nil,
                botPanelWanted: botPanelWanted,
                browserWanted: app.browserPresented,
                rightPane: app.currentRightPaneState
            )
            let wide = metrics.wide
            let rail = CGFloat(metrics.railWidth)
            let inspector = CGFloat(metrics.inspectorWidth)
            let botPanelWidth = CGFloat(metrics.botPanelWidth)
            let split = metrics.split
            let browserInline = metrics.browserInline
            let inline = metrics.trayInline
            let botPanelInline = metrics.botPanelInline
            let showRail = metrics.showRail
            let width = CGFloat(metrics.sidebarWidth)
            let shown = metrics.showSidebar
            HStack(spacing:0) {
                if shown {
                    shelf.frame(width:width).transition(.move(edge:.leading))
                    Divider()
                }
                VStack(spacing:0) {
                    if app.tab == 0 {
                        ChatHeader(sidebar:{
                            if wide {
                                if !shown && (expanded || split || browserInline || botPanelInline) { app.shelf = true }
                                else { toggleShelf() }
                            } else { app.shelf = true }
                        },sidebarVisible:shown,tabCount:tabs.count,trayVisible:expanded,toggleTray:{
                            withAnimation(.easeInOut(duration:0.18)) {
                                if !tray { app.browserPresented = false; botPanel = false }
                                tray.toggle()
                                if !tray { tool = nil }
                            }
                        },botPanelVisible:botPanelWanted,toggleBotPanel:{
                            withAnimation(.easeInOut(duration:0.18)) {
                                if !botPanel {
                                    app.browserPresented = false
                                    tray = false
                                    tool = nil
                                }
                                botPanel.toggle()
                                if !botPanel {
                                    botPanelInSettings = false
                                    botPanelSettingsSubpage = nil
                                }
                            }
                        },terminalVisible:app.splitTerminal != nil,openTerminal:{
                            if app.openSplitTerminal() {
                                withAnimation(.easeInOut(duration:0.18)) {
                                    tray = false
                                    tool = nil
                                    botPanel = false
                                    app.browserPresented = false
                                    app.shelf = false
                                }
                            }
                        },simulatorVisible:app.splitSimulator != nil,openSimulator:{
                            if app.openSplitSimulator() {
                                withAnimation(.easeInOut(duration:0.18)) {
                                    tray = false
                                    tool = nil
                                    botPanel = false
                                    app.browserPresented = false
                                    app.shelf = false
                                }
                            }
                        })
                        chatWorkspaceArea(
                            metrics: metrics,
                            inline: inline,
                            inspector: inspector,
                            browserInline: browserInline
                        )
                    } else {
                        if !shown {
                            VStack(spacing:0) {
                                HStack {
                                    Button { if wide { toggleShelf() } else { app.shelf = true } } label: {
                                        Image(systemName:"sidebar.left").frame(width:44,height:40)
                                    }.accessibilityLabel("侧栏")
                                    Spacer()
                                    Button("返回会话") { app.tab = 0 }.padding(.trailing,16)
                                }.font(.subheadline).background(Color.white)
                                Divider().opacity(0.5)
                            }
                        }
                        switch app.tab {
                        case 1: Project()
                        case 2: Changes()
                        default: SettingsPage()
                        }
                    }
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
                if showRail {
                    Divider()
                    sideTray(compact:false).frame(width:rail).transition(.move(edge:.trailing))
                } else if botPanelInline {
                    Divider()
                    botSidePanel(compact:false).frame(width:botPanelWidth).transition(.move(edge:.trailing))
                }
            }
            .background(Color.white)
            .sheet(isPresented:Binding(get:{ expanded && !inline },set:{ if !$0 { tray = false; tool = nil } })) {
                if let tool {
                    WorkspaceInspector(tool:tool) { self.tool = nil }.id(app.activeWorkspaceRoot)
                } else { sideTray(compact:true) }
            }
            .sheet(isPresented:Binding(
                get:{ botPanelWanted && !botPanelInline },
                set:{ if !$0 { botPanel = false; botPanelInSettings = false; botPanelSettingsSubpage = nil } }
            )) {
                botSidePanel(compact:true)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
            .sheet(isPresented:Binding(
                get:{ app.tab == 0 && app.browserPresented && !browserInline && !expanded },
                set:{ if !$0 { app.browserPresented = false } }
            )) {
                if let browser = app.browser {
                    BrowserWorkspace(browser:browser,close:{ app.browserPresented = false })
                        .presentationDetents([.medium,.large])
                        .presentationDragIndicator(.visible)
                        .presentationBackgroundInteraction(.enabled(upThrough:.medium))
                }
            }
            .sheet(isPresented:$app.shelf) {
                shelf.presentationDetents([.large]).presentationDragIndicator(.visible)
            }
            .onChange(of:wide) { _,value in if value { app.shelf = false } }
        }
        .background(Color.white.ignoresSafeArea())
    }

    var body: some View {
        mainGeometryContent
        .sheet(isPresented:$app.showBots,onDismiss:{ app.refreshBots(); app.focusedBotID = nil }) {
            BotHub(session:app)
        }
        .sheet(isPresented:$showingNewBot) {
            NewBotSheet(session:app) { created in
                openBotFromSidebar(created)
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented:$showingNewGroup) {
            NewBotGroupSheet(session:app) { room in
                activeGroupRoom = room
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item:$activeGroupRoom,onDismiss:{ app.refreshBotGroups() }) { room in
            BotGroupRoomSheet(session:app,room:room)
        }
        .sheet(item:$inspectingSubagent,onDismiss:{ app.refreshSubagentBindings() }) { item in
            SubagentDetailSheet(item:item,session:app)
        }
        .onChange(of:app.currentBot?.id) { previous,current in
            if current == nil {
                botPanel = false
                botPanelInSettings = false
                botPanelSettingsSubpage = nil
            } else if previous != current {
                botPanelInSettings = false
                botPanelSettingsSubpage = nil
            }
        }
        .task(id:scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                relativeClock = Date()
                await app.tickBots()
                do { try await Task.sleep(for:.seconds(30)) } catch { break }
            }
        }
        .task(id:app.hasActiveAutoCommitCountdowns) {
            guard app.hasActiveAutoCommitCountdowns else { return }
            while !Task.isCancelled && app.hasActiveAutoCommitCountdowns {
                app.processDueBotAutoCommits()
                do { try await Task.sleep(for:.seconds(5)) } catch { break }
            }
        }
        .onAppear {
            relativeClock = Date()
            app.updateSidebar()
            chatStatus.prune()
            if let activeFolder = app.folder?.lastPathComponent {
                revealWorktree(activeFolder)
            }
        }
        .onChange(of:scenePhase) { _,value in
            if value == .active {
                relativeClock = Date()
                app.updateSidebar()
                chatStatus.prune()
            }
        }
        .onChange(of:app.browserPresented) { _,show in
            if show { tray = false; tool = nil; botPanel = false; app.shelf = false }
        }
        .onChange(of:app.splitSession?.currentID) { _,id in
            if id != nil { tray = false; tool = nil; botPanel = false; app.browserPresented = false }
        }
        .onChange(of:app.splitTerminal?.id) { _,id in
            if id != nil { tray = false; tool = nil; botPanel = false; app.browserPresented = false; app.shelf = false }
        }
        .onChange(of:app.splitSimulator?.id) { _,id in
            if id != nil { tray = false; tool = nil; botPanel = false; app.browserPresented = false; app.shelf = false }
        }
        .onChange(of:app.scope) { _,_ in app.updateSidebar() }
        .onChange(of:app.projects.map(\.id)) { _,_ in app.updateSidebar() }
        .onChange(of:app.busy) { _,busy in if !busy { relativeClock = Date(); app.updateSidebar() } }
        .onChange(of:app.tab) { _,tab in
            if tab != 0 { app.showControls = false; tray = false; tool = nil; botPanel = false }
            app.updateSidebar()
        }
        .onChange(of:app.folder) { _,folder in
            if let folder {
                revealWorktree(folder.lastPathComponent)
            }
        }
        .onChange(of:app.currentID) { _,id in
            if let id { hiddenTabs[app.scope]?.remove(id) }
            if let folder = app.folder {
                revealWorktree(folder.lastPathComponent)
            }
        }
        .onChange(of:app.sidebarRevealWorktree) { _,folderID in
            if let folderID {
                revealWorktree(folderID)
                app.sidebarRevealWorktree = nil
            }
        }
    }

    private func revealWorktree(_ folderID: String) {
        folded.remove("projects")
        let parentID = app.parentProjectID(for: folderID)
        folded.remove("project:" + parentID)
        expandedWorktrees.insert(folderID)
    }

    private func toggleShelf() {
        withAnimation(.easeInOut(duration:0.18)) { collapsed.toggle() }
    }

    private func go(_ tab: Int) {
        app.shelf = false
        app.tab = tab
    }

    private var identity: String {
        if let host = URL(string:app.endpoint)?.host { return host }
        return "Sauger"
    }

    private func openBotFromSidebar(_ bot: BotIdentity, openSettings: Bool = false) {
        do {
            try app.openBot(bot)
            if openSettings {
                botPanelInSettings = true
                botPanelSettingsSubpage = nil
                botPanel = true
            }
        } catch {
            app.error = error.localizedDescription
        }
    }

    private var shelf: some View {
        let groups = displayedGroups
        let matchedBots = app.bots.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.purpose.localizedCaseInsensitiveContains(search) }
        let matchedBotGroups = app.botGroups.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
        let matchedGroups = groups.filter { matches($0) }
        let activeExclusions: [String: Set<String>] = {
            guard app.currentBot == nil, let activeFolder = app.folder?.lastPathComponent,
                  let activeID = app.currentID else { return [:] }
            return [activeFolder: [activeID]]
        }()
        let projectsFolded = folded.contains("projects") && search.isEmpty
        let projectsCollapsedSummary = projectsFolded
            ? chatStatus.groupSummary(projects: groups.flatMap(\.allFolderIDs), excludingChatIDsByProject: activeExclusions)
            : nil

        return VStack(alignment:.leading,spacing:0) {
            HStack(spacing:0) {
                Button { if app.shelf { app.shelf = false } else { toggleShelf() } } label: {
                    Image(systemName:"sidebar.leading").font(.system(size:17,weight:.medium)).frame(width:36,height:44)
                }.accessibilityLabel("收起侧栏")
                Button { go(3) } label: {
                    VStack(alignment:.leading,spacing:2) {
                        Text(identity).font(.system(size:15,weight:.semibold))
                        HStack(spacing:4) {
                            Circle().fill(app.endpoint.isEmpty ? Color.gray : Color(red:0.04,green:0.48,blue:0.25))
                                .frame(width:7,height:7)
                            Text("本机 · " + (UIDevice.current.userInterfaceIdiom == .pad ? "iPadOS" : "iOS"))
                                .font(.system(size:12)).foregroundStyle(muted)
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading).lineLimit(1).padding(.leading,4)
                }
                Button { go(1) } label: {
                    Image(systemName: app.tab == 1 ? "folder.fill" : "folder")
                        .font(.system(size:15.5,weight:.medium))
                        .foregroundStyle(app.tab == 1 ? Color.primary : muted)
                        .frame(width:35,height:44)
                }
                .accessibilityLabel("项目管理")
                .accessibilityIdentifier("sidebar-1")
                .keyboardShortcut("2",modifiers:.command)
                Menu {
                    Button("会话",systemImage:"bubble.left") { go(0) }
                        .accessibilityIdentifier("sidebar-0").keyboardShortcut("1",modifiers:.command)
                    Button("项目管理",systemImage:"folder") { go(1) }
                    Button("变更",systemImage:"arrow.triangle.branch") { go(2) }
                        .accessibilityIdentifier("sidebar-2").keyboardShortcut("3",modifiers:.command)
                    Button("设置",systemImage:"gearshape") { go(3) }
                    Divider()
                    Button("新建项目",systemImage:"plus.square") {
                        sidebarSheet = .newProject
                    }.disabled(app.busy || app.workspaceOperationBusy)
                    Button("刷新项目",systemImage:"arrow.clockwise") { app.refreshProjects(); app.updateSidebar() }
                        .disabled(app.busy || app.workspaceOperationBusy)
                } label: {
                    Image(systemName:"ellipsis").font(.system(size:16,weight:.bold)).frame(width:38,height:44)
                }.accessibilityLabel("工作区菜单").accessibilityIdentifier("workspace-menu")
            }.padding(.horizontal,2).frame(height:48)
            Divider().opacity(0.5)
            ScrollView {
                LazyVStack(alignment:.leading,spacing:0) {
                    if search.isEmpty || !matchedBots.isEmpty || !matchedBotGroups.isEmpty {
                        botsSectionHeader
                        if !folded.contains("bots") || !search.isEmpty {
                            ForEach(matchedBots) { bot in
                                sidebarBotRow(bot)
                                sidebarBotBoundSubagents(bot)
                            }
                            ForEach(matchedBotGroups) { room in
                                sidebarBotGroupRow(room)
                            }
                            if !app.botIssue.isEmpty { Text(app.botIssue).foregroundStyle(.orange).font(.caption).padding(.horizontal) }
                        }
                    }

                    if search.isEmpty || !matchedGroups.isEmpty {
                        sectionHeader(
                            "项目",
                            key:"projects",
                            addLabel:"新建项目",
                            addIdentifier:"sidebar-new-project",
                            addDisabled:app.busy || app.workspaceOperationBusy,
                            summary:projectsCollapsedSummary,
                            onAdd:{ sidebarSheet = .newProject }
                        )
                        if projectsFolded {
                            if let projectsCollapsedSummary {
                                Button { fold("projects") } label: {
                                    GroupStatusActivityRow(summary:projectsCollapsedSummary)
                                }
                                .accessibilityIdentifier("group-status-projects")
                                .accessibilityLabel("项目后台会话")
                                .accessibilityValue(projectsCollapsedSummary.accessibilityDescription)
                                .accessibilityHint("展开项目列表查看会话")
                            }
                        } else {
                            if matchedGroups.isEmpty && search.isEmpty {
                                VStack(alignment:.leading,spacing:8) {
                                    Text("还没有项目")
                                        .font(.subheadline)
                                        .foregroundStyle(muted)
                                    HStack(spacing:8) {
                                        Button {
                                            sidebarSheet = .newProject
                                        } label: {
                                            Label("新建项目",systemImage:"plus")
                                                .font(.caption.weight(.medium))
                                                .padding(.horizontal,10).padding(.vertical,6)
                                                .background(surface,in:Capsule())
                                        }
                                        .disabled(app.busy || app.workspaceOperationBusy)
                                        Button {
                                            go(1)
                                        } label: {
                                            Text("克隆 / 导入")
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(muted)
                                                .padding(.horizontal,10).padding(.vertical,6)
                                                .background(surface,in:Capsule())
                                        }
                                    }
                                }
                                .padding(.horizontal,16)
                                .padding(.vertical,10)
                            }
                            ForEach(matchedGroups) { group in
                                projectGroupView(group, activeExclusions: activeExclusions)
                            }
                        }
                    }

                    if !search.isEmpty && matchedGroups.isEmpty && matchedBots.isEmpty && matchedBotGroups.isEmpty {
                        Text("没有匹配的项目或会话").foregroundStyle(muted).font(.subheadline).padding()
                    }
                }.padding(.bottom,24)
            }.scrollDismissesKeyboard(.interactively)
            HStack(spacing:7) {
                Button { go(3) } label: {
                    Image(systemName:"slider.horizontal.3").font(.system(size:16,weight:.medium))
                        .frame(width:39,height:39).background(surface,in:Circle())
                }.accessibilityIdentifier("sidebar-3").accessibilityLabel("设置").keyboardShortcut("4",modifiers:.command)
                HStack(spacing:7) {
                    Image(systemName:"magnifyingglass").font(.system(size:14,weight:.medium))
                    TextField("搜索",text:$search).foregroundStyle(Color.primary)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("sidebar-search")
                    if !search.isEmpty {
                        Button { search = "" } label: { Image(systemName:"xmark.circle.fill") }
                    }
                }.font(.system(size:14)).foregroundStyle(muted)
                    .padding(.horizontal,11).frame(height:39).background(surface,in:Capsule())
                    .overlay(Capsule().stroke(Color.black.opacity(0.045),lineWidth:0.8))
                Button {
                    if app.currentBot != nil { app.newChat() }
                    else if app.folder == nil { go(1) }
                    else { app.newChat() }
                } label: {
                    Image(systemName:"plus").font(.system(size:16,weight:.medium))
                        .foregroundStyle(.white).frame(width:39,height:39).background(Color(white:0.09),in:Circle())
                }.disabled(app.busy).accessibilityLabel("新建会话").accessibilityIdentifier("new-chat")
                    .keyboardShortcut("n",modifiers:.command)
            }.padding(.horizontal,11).padding(.top,8).padding(.bottom,7)
        }
        .buttonStyle(.plain)
        .background(Color.white)
        .padding(.top,app.shelf ? 10 : 0)
        .sheet(item:$sidebarSheet) { sheet in
            switch sheet {
            case .newProject:
                NewProjectSheet(openChatOnCreate: true) { result in
                    revealWorktree(result.url.lastPathComponent)
                }
                .environmentObject(app)
            case .newWorktree(let group):
                NewWorktreeSheet(group: group) { created in
                    revealWorktree(created.folderName)
                }
                .environmentObject(app)
            }
        }
    }

    private var botsSectionHeader: some View {
        HStack(spacing:0) {
            Button { fold("bots") } label: {
                Text("Bots").font(.system(size:15.5,weight:.semibold)).lineLimit(1)
                    .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
            }
            Menu {
                Button("新建 Bot",systemImage:"sparkles") {
                    app.shelf = false
                    showingNewBot = true
                }
                .accessibilityIdentifier("bots-new-bot")
                Button("新建群组",systemImage:"person.2") {
                    app.shelf = false
                    showingNewGroup = true
                }
                .accessibilityIdentifier("bots-new-group")
                Divider()
                Button("管理 Bots",systemImage:"square.grid.2x2") {
                    app.shelf = false
                    app.focusedBotID = nil
                    app.showBots = true
                }
                .accessibilityIdentifier("bots-manage")
            } label: {
                Image(systemName:"plus").font(.system(size:14,weight:.medium)).frame(width:29,height:36)
            }
            .disabled(app.busy)
            .accessibilityLabel("新建 Bot 或群组")
            .accessibilityIdentifier("bots-add-menu")

            Button { fold("bots") } label: {
                Image(systemName:folded.contains("bots") ? "chevron.right" : "chevron.down")
                    .font(.system(size:10,weight:.semibold)).frame(width:25,height:36)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel((folded.contains("bots") ? "展开" : "收起") + "Bots")
            .accessibilityIdentifier("section-toggle-bots")
        }
        .padding(.leading,14).padding(.trailing,8).frame(height:36).padding(.top,8)
    }

    private func sidebarBotRow(_ bot: BotIdentity) -> some View {
        let isSelected = app.currentBot?.id == bot.id
        let isRunning = isSelected && app.busy
        let summary = app.botSummaries[bot.id]
        let binding = app.botBindings[bot.id]
        let subtitle: String = {
            if isRunning {
                return app.activityPreview?.skillActivity?.label ?? app.activityPreview?.title ?? "正在回复..."
            }
            if !bot.enabled { return "已暂停" }
            if let preview = summary?.preview, !preview.isEmpty { return preview }
            if let binding { return "绑定 · \(binding.shortBadge)" }
            return bot.purpose.isEmpty ? "独立工作空间" : bot.purpose
        }()
        let noticeCount = app.botNotices[bot.id] ?? 0
        return Button {
            openBotFromSidebar(bot)
        } label: {
            HStack(spacing:11) {
                ZStack(alignment:.bottomTrailing) {
                    BotAvatarView(avatar:bot.avatar,colorHex:bot.avatarColor,size:36,circular:true)
                    if isRunning {
                        ProgressView().controlSize(.mini).tint(.orange)
                            .scaleEffect(0.75)
                            .frame(width:14,height:14)
                            .background(Color.white,in:Circle())
                            .offset(x:2,y:2)
                    }
                }
                VStack(alignment:.leading,spacing:3) {
                    Text(verbatim:bot.name)
                        .font(.system(size:14.5,weight:.semibold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                    Text(verbatim:subtitle)
                        .font(.system(size:12.5))
                        .foregroundStyle(isRunning ? Color.orange : muted)
                        .lineLimit(1)
                }
                Spacer(minLength:4)
                VStack(alignment:.trailing,spacing:3) {
                    HStack(spacing:4) {
                        if noticeCount > 0 {
                            Text(String(noticeCount))
                                .font(.system(size:10.5,weight:.bold))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                                .padding(.horizontal,5)
                                .padding(.vertical,1)
                                .background(Color.orange,in:Capsule())
                        }
                        Image(systemName:"chevron.right")
                            .font(.system(size:10,weight:.semibold))
                            .foregroundStyle(muted.opacity(0.65))
                    }
                    if let modified = summary?.latestModified {
                        Text(verbatim:SidebarRelativeTime.format(modified,relativeTo:relativeClock))
                            .font(.system(size:11))
                            .foregroundStyle(muted)
                            .fixedSize()
                    }
                }
            }
            .padding(.horizontal,14)
            .padding(.vertical,9)
            .frame(minHeight:56)
            .contentShape(Rectangle())
            .background(
                isSelected ? Color(white:0.935) : Color.clear,
                in: RoundedRectangle(cornerRadius:11,style:.continuous)
            )
            .padding(.horizontal,6)
        }
        .disabled(app.busy && !isSelected)
        .accessibilityIdentifier("bot-row-" + bot.id)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            Button("打开主聊天",systemImage:"bubble.left") { openBotFromSidebar(bot) }
                .disabled(app.busy && !isSelected)
            Button("Bot 设置",systemImage:"gearshape") { openBotFromSidebar(bot,openSettings:true) }
                .disabled(app.busy && !isSelected)
            Button("在 Bot 中心管理",systemImage:"square.grid.2x2") {
                app.shelf = false
                app.focusedBotID = bot.id
                app.showBots = true
            }
            .disabled(app.busy)
        }
    }

    @ViewBuilder
    private func sidebarBotBoundSubagents(_ bot: BotIdentity) -> some View {
        let grouped = app.subagents(forBotID: bot.id)
        let totalCount = grouped.values.reduce(0) { $0 + $1.count }
        if totalCount > 0 {
            let isExpanded = expandedBotSubagents.contains(bot.id)
            let runningCount = grouped.values.flatMap { $0 }.filter(\.isRunning).count
            let homeID = app.botSummaries[bot.id]?.homeID
            VStack(alignment: .leading, spacing: 2) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        if isExpanded { expandedBotSubagents.remove(bot.id) }
                        else { expandedBotSubagents.insert(bot.id) }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(muted)
                            .frame(width: 12)
                        Image(systemName: "person.2")
                            .font(.system(size: 11))
                            .foregroundStyle(runningCount > 0 ? Color.orange : muted)
                        Text(runningCount > 0 ? "子代理 · \(runningCount) 个工作中（共 \(totalCount)）" : "子代理 · \(totalCount) 条")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(runningCount > 0 ? Color.orange : muted)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 56)
                    .padding(.trailing, 14)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("sidebar-bot-subagents-toggle-" + bot.id)

                if isExpanded {
                    ForEach(grouped.keys.sorted(), id: \.self) { convID in
                        let items = grouped[convID] ?? []
                        let label = (convID == homeID) ? "主聊天" : "任务会话 · \(convID.prefix(6))"
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: label)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(muted)
                                .padding(.leading, 68)
                                .padding(.top, 2)
                            ForEach(items) { item in
                                sidebarSubagentItemRow(item, leadingIndent: 68)
                            }
                        }
                    }
                }
            }
            .padding(.bottom, 4)
        }
    }

    private func sidebarSubagentItemRow(_ item: ConversationSubagent, leadingIndent: CGFloat) -> some View {
        Button {
            inspectingSubagent = item
        } label: {
            HStack(spacing: 6) {
                ModelFamilyIcon(modelID: item.model, accented: item.isRunning)
                    .frame(width: 13, height: 13)
                Text(verbatim: item.taskName)
                    .font(.system(size: 12.5, weight: item.isRunning ? .semibold : .regular))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(verbatim: item.compactStatusLabel)
                    .font(.system(size: 11))
                    .foregroundStyle(item.isRunning || item.isRetainedWithNotice ? Color.orange : (item.isCountdownActive ? mint : muted))
                    .lineLimit(1)
            }
            .padding(.leading, leadingIndent)
            .padding(.trailing, 14)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("sidebar-subagent-" + item.rawID)
    }

    private func sidebarBotGroupRow(_ room: BotGroup) -> some View {
        let members = app.bots.filter { room.members.contains($0.id) }
        return Button {
            app.shelf = false
            activeGroupRoom = room
        } label: {
            HStack(spacing:11) {
                BotGroupAvatarView(avatar:room.avatar,members:members,size:36)
                VStack(alignment:.leading,spacing:3) {
                    Text(verbatim:room.name)
                        .font(.system(size:14.5,weight:.semibold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                    Text(verbatim:room.turns.last?.text ?? "\(room.members.count) 位 Bot 群聊")
                        .font(.system(size:12.5))
                        .foregroundStyle(muted)
                        .lineLimit(1)
                }
                Spacer(minLength:4)
                VStack(alignment:.trailing,spacing:3) {
                    Image(systemName:"chevron.right")
                        .font(.system(size:10,weight:.semibold))
                        .foregroundStyle(muted.opacity(0.65))
                    if let sent = room.turns.last?.sent {
                        Text(verbatim:SidebarRelativeTime.format(sent,relativeTo:relativeClock))
                            .font(.system(size:11))
                            .foregroundStyle(muted)
                            .fixedSize()
                    }
                }
            }
            .padding(.horizontal,14)
            .padding(.vertical,9)
            .frame(minHeight:56)
            .contentShape(Rectangle())
            .padding(.horizontal,6)
        }
        .disabled(app.busy)
        .accessibilityIdentifier("bot-group-row-" + room.id)
    }

    private func sectionHeader(
        _ title: String,
        key: String,
        addLabel: String,
        addIdentifier: String,
        addDisabled: Bool,
        summary: ProjectChatStatus.GroupSummary? = nil,
        onAdd: @escaping () -> Void
    ) -> some View {
        HStack(spacing:0) {
            Button { fold(key) } label: {
                Text(title).font(.system(size:15.5,weight:.semibold)).lineLimit(1)
                    .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
            }
            Button(action: onAdd) {
                Image(systemName:"plus").font(.system(size:14,weight:.medium)).frame(width:29,height:36)
            }
            .accessibilityLabel(addLabel)
            .accessibilityIdentifier(addIdentifier)
            .disabled(addDisabled)
            Button { fold(key) } label: {
                HStack(spacing:4) {
                    if let summary {
                        GroupStatusBadges(summary:summary)
                    }
                    Image(systemName:folded.contains(key) ? "chevron.right" : "chevron.down")
                        .font(.system(size:10,weight:.semibold)).frame(width:25,height:36)
                }
                .padding(.leading,summary == nil ? 0 : 6)
                .frame(height:36)
                .contentShape(Rectangle())
            }
            .accessibilityLabel((folded.contains(key) ? "展开" : "收起") + title)
            .accessibilityValue(summary?.accessibilityDescription ?? "")
            .accessibilityIdentifier("section-toggle-" + key)
        }
        .padding(.leading,14).padding(.trailing,8).frame(height:36).padding(.top,8)
    }

    private func fold(_ key:String) {
        withAnimation(.easeInOut(duration:0.17)) {
            if folded.contains(key) { folded.remove(key) } else { folded.insert(key) }
        }
    }

    private func toggleWorktree(_ folderID: String) {
        withAnimation(.easeInOut(duration:0.17)) {
            if expandedWorktrees.contains(folderID) {
                expandedWorktrees.remove(folderID)
            } else {
                expandedWorktrees.insert(folderID)
            }
        }
    }

    private func chats(for folderID: String, url: URL) -> [Conversation] {
        url == app.folder && app.currentBot == nil
            ? app.conversations
            : app.otherConversations[folderID] ?? []
    }

    private func worktreeMatches(_ node: SidebarWorktreeNode, projectMatches: Bool) -> Bool {
        if search.isEmpty || projectMatches { return true }
        if node.folderID.localizedCaseInsensitiveContains(search) { return true }
        if node.displayName.localizedCaseInsensitiveContains(search) { return true }
        if let branch = node.actualBranch ?? app.branches[node.folderID],
           branch.localizedCaseInsensitiveContains(search) { return true }
        return chats(for: node.folderID, url: node.url).contains {
            $0.title.localizedCaseInsensitiveContains(search)
        }
    }

    private func matches(_ group: SidebarProjectGroup) -> Bool {
        if search.isEmpty { return true }
        if group.id.localizedCaseInsensitiveContains(search) { return true }
        return group.worktrees.contains { worktreeMatches($0, projectMatches: false) }
    }

    @ViewBuilder
    private func projectGroupView(
        _ group: SidebarProjectGroup,
        activeExclusions: [String: Set<String>]
    ) -> some View {
        let projectKey = "project:" + group.id
        let isProjectFolded = folded.contains(projectKey) && search.isEmpty
        let collapsedSummary = isProjectFolded
            ? chatStatus.groupSummary(projects: group.allFolderIDs, excludingChatIDsByProject: activeExclusions)
            : nil
        let projectDirectlyMatches = !search.isEmpty && group.id.localizedCaseInsensitiveContains(search)
        let visibleWorktrees = group.worktrees.filter { worktreeMatches($0, projectMatches: projectDirectlyMatches) }

        HStack(spacing:0) {
            Button { fold(projectKey) } label: {
                HStack(spacing:8) {
                    ProjectMonogramBadge(name: group.id)
                    Text(verbatim: group.id)
                        .font(.system(size:15.5,weight:.semibold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth:.infinity,alignment:.leading)
                .frame(height:34)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("项目 \(group.id)")
            .accessibilityIdentifier("project-row-" + group.id)

            Button {
                sidebarSheet = .newWorktree(group)
            } label: {
                Image(systemName:"plus")
                    .font(.system(size:14,weight:.medium))
                    .frame(width:29,height:34)
            }
            .accessibilityLabel("为 \(group.id) 新建工作树")
            .accessibilityIdentifier("project-add-worktree-" + group.id)
            .disabled(app.busy || app.workspaceOperationBusy)

            Button { fold(projectKey) } label: {
                HStack(spacing:4) {
                    if let collapsedSummary {
                        GroupStatusBadges(summary:collapsedSummary)
                    }
                    Image(systemName: isProjectFolded ? "chevron.right" : "chevron.down")
                        .font(.system(size:10,weight:.semibold))
                        .frame(width:25,height:34)
                }
                .padding(.leading, collapsedSummary == nil ? 0 : 6)
                .frame(height:34)
                .contentShape(Rectangle())
            }
            .accessibilityLabel((isProjectFolded ? "展开" : "收起") + group.id)
            .accessibilityValue(collapsedSummary?.accessibilityDescription ?? "")
            .accessibilityIdentifier("project-toggle-" + group.id)
        }
        .padding(.leading,14).padding(.trailing,8).padding(.top,6).padding(.bottom,2)

        if isProjectFolded {
            if let collapsedSummary {
                Button { fold(projectKey) } label: {
                    GroupStatusActivityRow(summary:collapsedSummary)
                }
                .accessibilityIdentifier("group-status-" + group.id)
                .accessibilityLabel("\(group.id) 后台会话")
                .accessibilityValue(collapsedSummary.accessibilityDescription)
                .accessibilityHint("展开项目查看工作树与会话")
            }
        } else {
            ForEach(visibleWorktrees) { worktree in
                worktreeSection(
                    group: group,
                    worktree: worktree,
                    projectDirectlyMatches: projectDirectlyMatches
                )
            }
        }
    }

    @ViewBuilder
    private func worktreeSection(
        group: SidebarProjectGroup,
        worktree: SidebarWorktreeNode,
        projectDirectlyMatches: Bool
    ) -> some View {
        let allChats = chats(for: worktree.folderID, url: worktree.url)
        let branchName = worktree.actualBranch ?? app.branches[worktree.folderID]
        let worktreeTitleMatches = search.isEmpty
            || projectDirectlyMatches
            || worktree.folderID.localizedCaseInsensitiveContains(search)
            || worktree.displayName.localizedCaseInsensitiveContains(search)
            || branchName?.localizedCaseInsensitiveContains(search) == true
        let rows = worktreeTitleMatches
            ? allChats
            : allChats.filter { $0.title.localizedCaseInsensitiveContains(search) }

        let isActiveWorktree = worktree.url == app.folder && app.currentBot == nil
        let activeChatID: String? = isActiveWorktree ? app.currentID : nil
        let excludedActive: Set<String> = activeChatID.map { [$0] } ?? []
        let foregroundRunning = isActiveWorktree && app.busy
        let backgroundRunning = chatStatus.hasRunning(project: worktree.folderID, excludingChatIDs: excludedActive)
        let worktreeRunning = foregroundRunning || backgroundRunning
        let isExpanded = expandedWorktrees.contains(worktree.folderID) || (!search.isEmpty && !rows.isEmpty)
        let latestDate = latestActivityDate(for: worktree.folderID, chats: allChats)
        let highlightWorktreeCard = isActiveWorktree && (!isExpanded || rows.isEmpty)

        VStack(alignment:.leading,spacing:2) {
            VStack(alignment:.leading,spacing:5) {
                Button {
                    if isActiveWorktree {
                        app.tab = 0
                        app.shelf = false
                    } else if !app.busy {
                        app.openThread(project: worktree.folderID, id: nil)
                    }
                } label: {
                    HStack(spacing:5) {
                        Text(verbatim: worktree.displayName)
                            .font(.system(size:14.5,weight:.semibold))
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if worktree.isMain {
                            Image(systemName: worktree.isRepository ? "house" : "folder")
                                .font(.system(size:12,weight:.medium))
                                .foregroundStyle(muted)
                                .accessibilityHidden(true)
                        }
                        Spacer(minLength:6)
                        if worktreeRunning {
                            WorktreeRunningRing()
                        } else if let latestDate {
                            Text(verbatim: SidebarRelativeTime.format(latestDate, relativeTo: relativeClock))
                                .font(.system(size:11.5))
                                .foregroundStyle(muted)
                                .fixedSize()
                        }
                    }
                    .frame(minHeight:22)
                    .contentShape(Rectangle())
                }
                .disabled(!isActiveWorktree && app.busy)
                .accessibilityIdentifier("worktree-row-" + worktree.folderID)
                .accessibilityLabel(worktree.isMain ? "\(group.id) 主工作树 \(worktree.displayName)" : "\(group.id) 工作树 \(worktree.displayName)")
                .accessibilityValue(branchName ?? (worktree.detached ? "分离 HEAD" : (worktree.isRepository ? "Git 工作树" : "本地目录")))
                .accessibilityAddTraits(isActiveWorktree ? .isSelected : [])

                Button {
                    toggleWorktree(worktree.folderID)
                } label: {
                    HStack(spacing:5) {
                        worktreeModelStrip(group: group, worktree: worktree, chats: allChats, isActiveWorktree: isActiveWorktree)
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size:10.5,weight:.semibold))
                            .foregroundStyle(muted)
                            .frame(width:20,height:20,alignment:.leading)
                        Spacer(minLength:0)
                    }
                    .frame(minHeight:22)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel((isExpanded ? "收起" : "展开") + " \(worktree.displayName) 对话列表")
                .accessibilityIdentifier("worktree-toggle-" + worktree.folderID)
            }
            .padding(.horizontal,10)
            .padding(.vertical,7)
            .background(
                highlightWorktreeCard ? Color(white:0.935) : Color.clear,
                in: RoundedRectangle(cornerRadius:11,style:.continuous)
            )
            .padding(.leading,24)
            .padding(.trailing,10)

            if isExpanded {
                if search.isEmpty {
                    let excludedListed = excludedActive.union(rows.map(\.id))
                    if let unlistedSummary = chatStatus.groupSummary(project:worktree.folderID,excludingChatIDs:excludedListed) {
                        GroupStatusActivityRow(summary:unlistedSummary)
                            .padding(.leading,24)
                            .accessibilityElement(children:.ignore)
                            .accessibilityIdentifier("group-unlisted-" + worktree.folderID)
                            .accessibilityLabel("\(worktree.displayName) 后台会话")
                            .accessibilityValue(unlistedSummary.accessibilityDescription)
                    }
                }
                if rows.isEmpty {
                    let hasRunning = backgroundRunning
                    Button {
                        if !app.busy && !hasRunning { app.openThread(project:worktree.folderID,id:nil) }
                    } label: {
                        HStack(spacing:7) {
                            if hasRunning {
                                ProgressView().controlSize(.mini).tint(.orange).scaleEffect(0.75)
                                    .frame(width:14,height:14)
                            } else {
                                Circle().fill(Color(white:0.78)).frame(width:6,height:6)
                                    .frame(width:14,height:14)
                            }
                            ModelFamilyIcon(modelID: app.workspaceDefaultModel(folderID: worktree.folderID, projectID: group.id))
                                .frame(width:14,height:14)
                            Text(hasRunning ? "后台会话运行中" : "打开会话")
                                .font(.system(size:13.5))
                                .foregroundStyle(muted)
                                .lineLimit(1)
                            Spacer(minLength:0)
                        }
                        .padding(.horizontal,8)
                        .frame(minHeight:32)
                        .contentShape(Rectangle())
                    }
                    .padding(.leading,38).padding(.trailing,10)
                    .disabled(app.busy || hasRunning)
                    .accessibilityHint(hasRunning ? "会话正在运行，完成后可打开" : "打开会话")
                } else {
                    ForEach(rows) { item in
                        let selected = item.id == app.currentID && isActiveWorktree
                        let backgroundStatus = selected ? nil : chatStatus.record(chatID:item.id,project:worktree.folderID)
                        let effectiveModel = app.effectiveModel(
                            forChatID: item.id,
                            folderID: worktree.folderID,
                            projectID: group.id
                        )
                        ConversationRow(
                            project: worktree.folderID,
                            item: item,
                            modelID: effectiveModel,
                            selected: selected,
                            backgroundStatus: backgroundStatus,
                            relativeClock: relativeClock,
                            boundSubagents: app.subagents(forProjectConversationID: item.id),
                            subagentsExpanded: expandedChatSubagents.contains(item.id),
                            toggleSubagents: {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    if expandedChatSubagents.contains(item.id) {
                                        expandedChatSubagents.remove(item.id)
                                    } else {
                                        expandedChatSubagents.insert(item.id)
                                    }
                                }
                            },
                            onInspectSubagent: { subagent in
                                inspectingSubagent = subagent
                            }
                        )
                    }
                }
            }
        }
        .padding(.bottom,4)
    }

    @ViewBuilder
    private func worktreeModelStrip(
        group: SidebarProjectGroup,
        worktree: SidebarWorktreeNode,
        chats: [Conversation],
        isActiveWorktree: Bool
    ) -> some View {
        let previewChats = Array(chats.prefix(4))
        if previewChats.isEmpty {
            let defaultModel = app.workspaceDefaultModel(folderID: worktree.folderID, projectID: group.id)
            let isRunning = isActiveWorktree && app.busy
            ZStack(alignment:.bottomTrailing) {
                ModelFamilyIcon(modelID: defaultModel, accented: false)
                    .frame(width:14,height:14)
                if isRunning {
                    RoundedRectangle(cornerRadius:1.5,style:.continuous)
                        .fill(Color(red:0.95,green:0.68,blue:0.10))
                        .frame(width:6,height:4.5)
                        .offset(x:2.5,y:1.5)
                }
            }
            .frame(width:16,height:16)
        } else {
            HStack(spacing:4) {
                ForEach(previewChats) { chat in
                    let isSelectedChat = isActiveWorktree && chat.id == app.currentID
                    let bgStatus = isSelectedChat ? nil : chatStatus.record(chatID: chat.id, project: worktree.folderID)
                    let running = (isSelectedChat && app.busy) || bgStatus?.isRunning == true
                    let failed = bgStatus?.status == .failed
                    let modelID = app.effectiveModel(
                        forChatID: chat.id,
                        folderID: worktree.folderID,
                        projectID: group.id
                    )
                    ZStack(alignment:.bottomTrailing) {
                        ModelFamilyIcon(modelID: modelID, accented: false)
                            .frame(width:14,height:14)
                        if running {
                            RoundedRectangle(cornerRadius:1.5,style:.continuous)
                                .fill(Color(red:0.95,green:0.68,blue:0.10))
                                .frame(width:6,height:4.5)
                                .offset(x:2,y:1.5)
                        } else if failed {
                            Circle()
                                .fill(chatStatusFailedColor)
                                .frame(width:5,height:5)
                                .offset(x:2,y:1.5)
                        }
                    }
                    .frame(width:16,height:16)
                }
                if chats.count > previewChats.count {
                    Text("+\(chats.count - previewChats.count)")
                        .font(.system(size:10,weight:.medium))
                        .foregroundStyle(muted)
                        .monospacedDigit()
                }
            }
        }
    }

    private func latestActivityDate(for folderID: String, chats: [Conversation]) -> Date? {
        var latest = chats.map(\.modified).max()
        for record in chatStatus.records.values where record.project == folderID {
            if latest == nil || record.updatedAt > latest! {
                latest = record.updatedAt
            }
        }
        return latest
    }
}

private let chatStatusRunningColor = Color(red:0.78,green:0.36,blue:0.0)
private let chatStatusFailedColor = Color(red:0.78,green:0.14,blue:0.14)
private let chatStatusCompletedColor = Color(red:0.04,green:0.48,blue:0.25)

private func chatStatusColor(_ status:ProjectChatStatus.Status) -> Color {
    switch status {
    case .running: return chatStatusRunningColor
    case .failed: return chatStatusFailedColor
    case .completed: return chatStatusCompletedColor
    }
}

private struct GroupStatusBadges: View {
    let summary: ProjectChatStatus.GroupSummary
    var body: some View {
        HStack(spacing:5) {
            if summary.running > 0 {
                HStack(spacing:2) {
                    ProgressView().controlSize(.mini).tint(.orange)
                        .scaleEffect(0.75).frame(width:12,height:12)
                    Text("\(summary.running)").foregroundStyle(chatStatusRunningColor)
                }
            }
            if summary.failed > 0 {
                HStack(spacing:2) {
                    Image(systemName:"exclamationmark.circle.fill")
                        .font(.system(size:10)).foregroundStyle(chatStatusFailedColor)
                    Text("\(summary.failed)").foregroundStyle(chatStatusFailedColor)
                }
            }
            if summary.completed > 0 {
                HStack(spacing:2) {
                    Image(systemName:"checkmark.circle.fill")
                        .font(.system(size:10)).foregroundStyle(chatStatusCompletedColor)
                    Text("\(summary.completed)").foregroundStyle(chatStatusCompletedColor)
                }
            }
        }
        .font(.system(size:11,weight:.semibold))
        .monospacedDigit()
        .fixedSize()
        .accessibilityHidden(true)
    }
}

private struct GroupStatusActivityRow: View {
    let summary: ProjectChatStatus.GroupSummary
    var body: some View {
        let primary = summary.primaryStatus ?? .completed
        let detail = summary.lastActivity ?? primary.label
        HStack(spacing:6) {
            Group {
                if primary == .running {
                    ProgressView().controlSize(.mini).tint(.orange)
                        .scaleEffect(0.75).frame(width:12,height:12)
                } else if primary == .failed {
                    Image(systemName:"exclamationmark.circle.fill")
                        .font(.system(size:10.5)).foregroundStyle(chatStatusFailedColor)
                } else {
                    Image(systemName:"checkmark.circle.fill")
                        .font(.system(size:10.5)).foregroundStyle(chatStatusCompletedColor)
                }
            }.frame(width:14,height:14)
            Text(verbatim:"\(primary.label) · \(detail)")
                .font(.system(size:11.5))
                .foregroundStyle(primary == .failed ? chatStatusFailedColor : muted)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth:.infinity,alignment:.leading)
            Text(summary.updatedAt,style:.relative)
                .font(.system(size:11))
                .foregroundStyle(muted)
                .fixedSize()
        }
        .padding(.leading,16).padding(.trailing,14).padding(.bottom,6)
        .frame(minHeight:22)
        .contentShape(Rectangle())
        .accessibilityHidden(true)
    }
}

private struct ConversationRow: View {
    @EnvironmentObject var app: Session
    let project: String
    let item: Conversation
    let modelID: String
    let selected: Bool
    let backgroundStatus: ProjectChatStatus.Record?
    let relativeClock: Date
    var boundSubagents: [ConversationSubagent] = []
    var subagentsExpanded: Bool = false
    var toggleSubagents: () -> Void = {}
    var onInspectSubagent: (ConversationSubagent) -> Void = { _ in }
    @State private var title = ""
    @State private var renaming = false
    @State private var deleting = false

    var body: some View {
        let isRunning = (selected && app.busy) || backgroundStatus?.isRunning == true
        let targetBusy = backgroundStatus?.isRunning == true
        let displayDate = backgroundStatus?.updatedAt ?? item.modified

        VStack(alignment: .leading, spacing: 2) {
            Button {
                if selected { app.shelf = false; app.tab = 0 }
                else if !app.busy && !targetBusy { app.openThread(project:project,id:item.id) }
            } label: {
                HStack(spacing:6) {
                    statusGlyph(isRunning: isRunning)
                        .frame(width:14,height:14)
                        .accessibilityHidden(true)
                    ModelFamilyIcon(modelID: modelID, accented: selected || item.count > 0)
                        .frame(width:14,height:14)
                    Text(verbatim: item.title)
                        .font(.system(size:13.5,weight: selected ? .medium : .regular))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth:.infinity,alignment:.leading)
                    Text(verbatim: SidebarRelativeTime.format(displayDate, relativeTo: relativeClock))
                        .font(.system(size:11.5))
                        .foregroundStyle(muted)
                        .fixedSize()
                }
                .padding(.horizontal,8)
                .padding(.vertical,6)
                .frame(minHeight:32)
                .contentShape(Rectangle())
                .background(
                    selected ? Color(white:0.935) : Color.clear,
                    in: RoundedRectangle(cornerRadius:9,style:.continuous)
                )
            }
            .padding(.leading,38)
            .padding(.trailing,10)
            .accessibilityIdentifier("thread-\(item.id)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(backgroundStatus?.accessibilityDescription ?? "")
            .accessibilityHint(targetBusy ? "会话正在运行，完成后可打开" : (selected ? "当前会话" : "打开会话"))
            .disabled(!selected && (app.busy || targetBusy))
            .contextMenu {
                Button(item.pinned ? "取消置顶" : "置顶",systemImage:"pin") { manage() }
                    .disabled(app.busy || targetBusy)
                Button("重命名",systemImage:"pencil") { title = item.title; renaming = true }
                    .disabled(app.busy || targetBusy)
                Button("删除会话",systemImage:"trash",role:.destructive) { deleting = true }
                    .disabled(app.busy || targetBusy)
            }

            if !boundSubagents.isEmpty {
                let runningCount = boundSubagents.filter(\.isRunning).count
                Button(action: toggleSubagents) {
                    HStack(spacing: 5) {
                        Image(systemName: subagentsExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(muted)
                            .frame(width: 11)
                        Image(systemName: "person.2")
                            .font(.system(size: 10.5))
                            .foregroundStyle(runningCount > 0 ? Color.orange : muted)
                        Text(runningCount > 0 ? "\(runningCount) 个子代理工作中" : "子代理 · \(boundSubagents.count)")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(runningCount > 0 ? Color.orange : muted)
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 56)
                    .padding(.trailing, 14)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("thread-subagents-toggle-\(item.id)")

                if subagentsExpanded {
                    ForEach(boundSubagents) { subagent in
                        Button {
                            onInspectSubagent(subagent)
                        } label: {
                            HStack(spacing: 6) {
                                ModelFamilyIcon(modelID: subagent.model, accented: subagent.isRunning)
                                    .frame(width: 12, height: 12)
                                Text(verbatim: subagent.taskName)
                                    .font(.system(size: 12, weight: subagent.isRunning ? .semibold : .regular))
                                    .foregroundStyle(Color.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text(verbatim: subagent.compactStatusLabel)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(subagent.isRunning ? Color.orange : muted)
                                    .lineLimit(1)
                            }
                            .padding(.leading, 68)
                            .padding(.trailing, 14)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("thread-subagent-\(subagent.rawID)")
                    }
                }
            }
        }
        .alert("重命名会话",isPresented:$renaming) {
            TextField("名称",text:$title)
            Button("取消",role:.cancel) {}
            Button("保存") { manage(rename:title) }
        }
        .alert("删除“\(item.title)”及其上下文？",isPresented:$deleting) {
            Button("取消",role:.cancel) {}
            Button("删除",role:.destructive) { manage(delete:true) }
        } message: { Text("仅删除本地会话，不会修改项目文件。") }
    }

    @ViewBuilder
    private func statusGlyph(isRunning: Bool) -> some View {
        if isRunning {
            ProgressView().controlSize(.mini).tint(.orange).scaleEffect(0.72)
        } else if backgroundStatus?.status == .failed {
            Image(systemName:"exclamationmark.circle.fill")
                .font(.system(size:11))
                .foregroundStyle(chatStatusFailedColor)
        } else if backgroundStatus?.status == .completed {
            Image(systemName:"checkmark")
                .font(.system(size:10.5,weight:.semibold))
                .foregroundStyle(chatStatusCompletedColor)
        } else if item.pinned {
            Image(systemName:"pin.fill")
                .font(.system(size:9.5))
                .foregroundStyle(muted)
        } else if item.count > 0 {
            Image(systemName:"checkmark")
                .font(.system(size:10.5,weight:.medium))
                .foregroundStyle(Color(white:0.54))
        } else {
            Circle()
                .fill(Color(white:0.78))
                .frame(width:5.5,height:5.5)
        }
    }

    private func manage(rename:String? = nil,delete:Bool = false) {
        guard !app.busy, backgroundStatus?.isRunning != true else { return }
        app.manage(item.id,project:project,rename:rename,delete:delete)
    }
}
