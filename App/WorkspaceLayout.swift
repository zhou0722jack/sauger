import SwiftUI

struct WorkspaceLayout: View {
    @EnvironmentObject private var app: Session
    @ObservedObject private var chatStatus = ProjectChatStatus.shared
    @State private var collapsed = false
    @State private var tray = false
    @State private var tool: WorkspaceTool?
    @State private var hiddenTabs = [String:Set<String>]()
    private var tabs: [Conversation] {
        let hidden = hiddenTabs[app.scope] ?? []
        return app.conversations.filter { !hidden.contains($0.id) || $0.id == app.currentID }
    }

    private func closeTab(_ id:String) {
        guard !app.busy, let project = app.folder?.lastPathComponent,
              !chatStatus.isRunning(chatID:id,project:project) else { return }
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

    @State private var search = ""
    @Environment(\.scenePhase) private var scenePhase
    @State private var folded = Set<String>()

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 740
            let expanded = tray && app.tab == 0
            let rail = max(238,min(344,proxy.size.width * 0.227))
            let inspector = max(284,min(415,proxy.size.width * 0.241))
            let split = app.splitSession != nil
            let browserInline = app.browserPresented && !split && wide && !expanded
            let inline = expanded && wide && (!split || proxy.size.width >= 1024)
            let minimumChat: CGFloat = split || browserInline ? 640 : 330
            let showRail = inline && (tool == nil || proxy.size.width >= rail + inspector + minimumChat)
            let reserved = (showRail ? rail : 0) + (inline && tool != nil ? inspector : 0)
            let width = max(220,min(318,proxy.size.width * 0.208))
            let shown = wide && !collapsed && proxy.size.width - reserved - width >= minimumChat
            HStack(spacing:0) {
                if shown {
                    shelf.frame(width:width).transition(.move(edge:.leading))
                    Divider()
                }
                VStack(spacing:0) {
                    if app.tab == 0 {
                        ChatHeader(sidebar:{
                            if wide {
                                if !shown && (expanded || split || browserInline) { app.shelf = true }
                                else { toggleShelf() }
                            } else { app.shelf = true }
                        },sidebarVisible:shown,tabCount:tabs.count,trayVisible:expanded) {
                            withAnimation(.easeInOut(duration:0.18)) {
                                if !tray { app.browserPresented = false }
                                tray.toggle()
                                if !tray { tool = nil }
                            }
                        }
                        HStack(spacing:0) {
                            Chat().id(app.currentID)
                                .frame(minWidth:0,maxWidth:.infinity).clipped()
                            if let secondary = app.splitSession {
                                Divider()
                                SplitChatPane(session:secondary) { app.closeSplitChat() }
                                    .frame(minWidth:0,maxWidth:.infinity).clipped()
                            } else if browserInline, let browser = app.browser {
                                Divider()
                                BrowserWorkspace(browser:browser,close:{ app.browserPresented = false })
                                    .frame(minWidth:0,maxWidth:.infinity).clipped()
                            }
                            if inline, let tool {
                                Divider()
                                WorkspaceInspector(tool:tool) { self.tool = nil }
                                    .id(app.folder).frame(width:inspector)
                            }
                        }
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
                }
            }
            .background(Color.white)
            .sheet(isPresented:Binding(get:{ expanded && !inline },set:{ if !$0 { tray = false; tool = nil } })) {
                if let tool {
                    WorkspaceInspector(tool:tool) { self.tool = nil }.id(app.folder)
                } else { sideTray(compact:true) }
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
        .sheet(isPresented:$app.showBots,onDismiss:{ app.refreshBots(); app.focusedBotID = nil }) {
            BotHub(session:app)
        }
        .task(id:scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                await app.tickBots()
                do { try await Task.sleep(for:.seconds(30)) } catch { break }
            }
        }
        .onAppear { app.updateSidebar(); chatStatus.prune() }
        .onChange(of:scenePhase) { _,value in if value == .active { app.updateSidebar(); chatStatus.prune() } }
        .onChange(of:app.browserPresented) { _,show in
            if show { tray = false; tool = nil; app.shelf = false }
        }
        .onChange(of:app.splitSession?.currentID) { _,id in
            if id != nil { tray = false; tool = nil; app.browserPresented = false }
        }
        .onChange(of:app.scope) { _,_ in app.updateSidebar() }
        .onChange(of:app.projects.map(\.id)) { _,_ in app.updateSidebar() }
        .onChange(of:app.busy) { _,busy in if !busy { app.updateSidebar() } }
        .onChange(of:app.tab) { _,tab in
            if tab != 0 { app.showControls = false; tray = false; tool = nil }
            app.updateSidebar()
        }
        .onChange(of:app.currentID) { _,id in
            if let id { hiddenTabs[app.scope]?.remove(id) }
            if let project = app.folder { folded.remove("folder:" + project.lastPathComponent) }
        }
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

    private var shelf: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(spacing:0) {
                Button { go(app.tab == 0 ? 1 : 0) } label: {
                    Image(systemName:"chevron.left").font(.system(size:16,weight:.semibold)).frame(width:36,height:44)
                }.accessibilityLabel(app.tab == 0 ? "项目" : "会话")
                Button { if app.shelf { app.shelf = false } else { toggleShelf() } } label: {
                    Image(systemName:"sidebar.leading").font(.system(size:17,weight:.medium)).frame(width:37,height:44)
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
                    }.frame(maxWidth:.infinity,alignment:.leading).lineLimit(1).padding(.leading,5)
                }
                Menu {
                    Button("会话",systemImage:"bubble.left") { go(0) }
                        .accessibilityIdentifier("sidebar-0").keyboardShortcut("1",modifiers:.command)
                    Button("项目",systemImage:"folder") { go(1) }
                    Button("变更",systemImage:"arrow.triangle.branch") { go(2) }
                        .accessibilityIdentifier("sidebar-2").keyboardShortcut("3",modifiers:.command)
                    Button("设置",systemImage:"gearshape") { go(3) }
                    Button("刷新项目",systemImage:"arrow.clockwise") { app.refreshProjects(); app.updateSidebar() }
                        .disabled(app.busy)
                } label: {
                    Image(systemName:"ellipsis").font(.system(size:16,weight:.bold)).frame(width:42,height:44)
                }.accessibilityLabel("工作区菜单").accessibilityIdentifier("workspace-menu")
            }.padding(.horizontal,2).frame(height:48)
            Divider().opacity(0.5)
            ScrollView {
                LazyVStack(alignment:.leading,spacing:0) {
                    if search.isEmpty || app.bots.contains(where:{ $0.name.localizedCaseInsensitiveContains(search) }) {
                        groupHeader("Bots",key:"bots",add:true)
                        if !folded.contains("bots") || !search.isEmpty {
                            ForEach(app.bots.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }) { bot in
                                Button { app.focusedBotID = bot.id; app.shelf = false; app.showBots = true } label: {
                                    HStack(spacing:12) {
                                        Text(bot.avatar).font(.title2).frame(width:30)
                                        VStack(alignment:.leading,spacing:4) {
                                            Text(bot.name).font(.subheadline.weight(.medium))
                                            Text(bot.enabled ? (bot.purpose.isEmpty ? "主会话与任务" : bot.purpose) : "已暂停")
                                                .font(.caption).foregroundStyle(muted)
                                        }.lineLimit(1)
                                        Spacer()
                                        if let n = app.botNotices[bot.id], n > 0 {
                                            Text(String(n)).font(.caption.bold()).foregroundStyle(.orange)
                                        }
                                        Image(systemName:"chevron.right").font(.caption2).foregroundStyle(muted)
                                    }.padding(.horizontal,15).frame(minHeight:54).contentShape(Rectangle())
                                        .background(app.currentBot?.id == bot.id ? surface : .clear)
                                }.accessibilityIdentifier("bot-row-" + bot.id)
                            }
                            if !app.botIssue.isEmpty { Text(app.botIssue).foregroundStyle(.orange).font(.caption).padding(.horizontal) }
                        }
                    }
                    if search.isEmpty {
                        groupHeader("Home",key:"home")
                        if !folded.contains("home") { home }
                    }
                    ForEach(app.projects) { project in
                        projectGroup(project)
                    }
                    if !search.isEmpty && !app.projects.contains(where:matches) && !app.bots.contains(where:{ $0.name.localizedCaseInsensitiveContains(search) }) {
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
                    if app.folder == nil { go(1) } else { app.newChat() }
                } label: {
                    Image(systemName:"plus").font(.system(size:16,weight:.medium))
                        .foregroundStyle(.white).frame(width:39,height:39).background(Color(white:0.09),in:Circle())
                }.disabled(app.busy).accessibilityLabel("新建会话").accessibilityIdentifier("new-chat")
                    .keyboardShortcut("n",modifiers:.command)
            }.padding(.horizontal,11).padding(.top,8).padding(.bottom,7)
        }.buttonStyle(.plain).background(Color.white)
            .padding(.top,app.shelf ? 10 : 0)
    }

    private func groupHeader(_ title:String,key:String,add:Bool = false,summary:ProjectChatStatus.GroupSummary? = nil) -> some View {
        HStack(spacing:0) {
            Button { fold(key) } label: {
                Text(title).font(.system(size:15.5,weight:.semibold)).lineLimit(1)
                    .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
            }
            if add {
                Button { app.shelf = false; app.focusedBotID = nil; app.showBots = true } label: {
                    Image(systemName:"plus").font(.system(size:14,weight:.medium)).frame(width:29,height:36)
                }.accessibilityLabel("管理 Bots").accessibilityIdentifier("bots-manage").disabled(app.busy)
            }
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
            }.accessibilityLabel((folded.contains(key) ? "展开" : "收起") + title)
                .accessibilityValue(summary?.accessibilityDescription ?? "")
        }.padding(.leading,14).padding(.trailing,8).frame(height:36).padding(.top,8)
    }

    private func fold(_ key:String) {
        withAnimation(.easeInOut(duration:0.17)) {
            if folded.contains(key) { folded.remove(key) } else { folded.insert(key) }
        }
    }

    private var home: some View {
        Button { go(1) } label: {
            SidebarLabel(title:"My Workspace",subtitle:app.folder?.lastPathComponent ?? "打开项目",
                         date:nil,active:false,pinned:false)
        }.accessibilityIdentifier("sidebar-1").keyboardShortcut("2",modifiers:.command)
    }

    private func chats(_ project:ProjectStore.Project) -> [Conversation] {
        project.url == app.folder && app.currentBot == nil ? app.conversations : app.otherConversations[project.id] ?? []
    }

    private func matches(_ project:ProjectStore.Project) -> Bool {
        search.isEmpty || project.id.localizedCaseInsensitiveContains(search)
            || app.branches[project.id]?.localizedCaseInsensitiveContains(search) == true
            || chats(project).contains { $0.title.localizedCaseInsensitiveContains(search) }
    }

    @ViewBuilder private func projectGroup(_ project:ProjectStore.Project) -> some View {
        if matches(project) {
            let key = "folder:" + project.id
            let branch = app.branches[project.id]
            let all = chats(project)
            let rows = search.isEmpty || project.id.localizedCaseInsensitiveContains(search)
                || branch?.localizedCaseInsensitiveContains(search) == true
                ? all : all.filter { $0.title.localizedCaseInsensitiveContains(search) }
            let isFolded = folded.contains(key) && search.isEmpty
            let activeOrdinaryID: String? = (project.url == app.folder && app.currentBot == nil) ? app.currentID : nil
            let excludedActive: Set<String> = activeOrdinaryID.map { [$0] } ?? []
            let collapsedSummary = isFolded
                ? chatStatus.groupSummary(project:project.id,excludingChatIDs:excludedActive)
                : nil
            groupHeader(project.id,key:key,summary:collapsedSummary)
            if isFolded {
                if let collapsedSummary {
                    Button { fold(key) } label: {
                        GroupStatusActivityRow(summary:collapsedSummary)
                    }
                    .accessibilityIdentifier("group-status-" + project.id)
                    .accessibilityLabel("\(project.id) 后台会话")
                    .accessibilityValue(collapsedSummary.accessibilityDescription)
                    .accessibilityHint("展开分组查看会话")
                }
            } else {
                if search.isEmpty {
                    let excludedListed = excludedActive.union(rows.map(\.id))
                    if let unlistedSummary = chatStatus.groupSummary(project:project.id,excludingChatIDs:excludedListed) {
                        GroupStatusActivityRow(summary:unlistedSummary)
                            .accessibilityElement(children:.ignore)
                            .accessibilityIdentifier("group-unlisted-" + project.id)
                            .accessibilityLabel("\(project.id) 后台会话")
                            .accessibilityValue(unlistedSummary.accessibilityDescription)
                    }
                }
                if rows.isEmpty {
                    let hasRunning = chatStatus.hasRunning(project:project.id,excludingChatIDs:excludedActive)
                    Button {
                        if !app.busy && !hasRunning { app.openThread(project:project.id,id:nil) }
                    } label: {
                        SidebarLabel(title:branch ?? "本地项目",subtitle:hasRunning ? "后台会话运行中" : "打开会话",
                                     date:nil,active:hasRunning,pinned:false)
                    }.disabled(app.busy || hasRunning)
                        .accessibilityHint(hasRunning ? "会话正在运行，完成后可打开" : "打开会话")
                }
                ForEach(rows) { item in
                    let selected = item.id == app.currentID && app.currentBot == nil
                    let backgroundStatus = selected ? nil : chatStatus.record(chatID:item.id,project:project.id)
                    ConversationRow(project:project.id,branch:branch,item:item,backgroundStatus:backgroundStatus)
                }
            }
        }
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

private struct SidebarLabel: View {
    let title: String
    let subtitle: String
    let date: Date?
    let active: Bool
    let pinned: Bool
    var backgroundStatus: ProjectChatStatus.Record? = nil
    var body: some View {
        let isRunning = active || backgroundStatus?.isRunning == true
        HStack(alignment:.top,spacing:13) {
            Group {
                if isRunning { ProgressView().controlSize(.mini).tint(.orange) }
                else if backgroundStatus?.status == .failed {
                    Image(systemName:"exclamationmark.circle.fill").font(.system(size:12))
                        .foregroundStyle(chatStatusFailedColor)
                }
                else if backgroundStatus?.status == .completed {
                    Image(systemName:"checkmark.circle.fill").font(.system(size:12))
                        .foregroundStyle(chatStatusCompletedColor)
                }
                else if pinned { Image(systemName:"pin.fill").font(.caption2) }
                else { Circle().fill(Color(white:0.79)).frame(width:7,height:7) }
            }.frame(width:16,height:18).accessibilityHidden(true)
            VStack(alignment:.leading,spacing:backgroundStatus == nil ? 4 : 3) {
                HStack(spacing:6) {
                    Text(title).font(.system(size:14.5))
                    Spacer(minLength:0)
                    if let backgroundStatus {
                        if pinned {
                            Image(systemName:"pin.fill").font(.system(size:9)).foregroundStyle(muted)
                                .accessibilityHidden(true)
                        }
                        Text(backgroundStatus.status.label)
                            .font(.system(size:10.5,weight:.medium))
                            .foregroundStyle(chatStatusColor(backgroundStatus.status))
                            .fixedSize()
                            .accessibilityHidden(true)
                    } else {
                        ModelEmblem().frame(width:13,height:13).foregroundStyle(muted)
                    }
                }
                HStack(spacing:6) {
                    Text(subtitle).font(.system(size:12.5)).frame(maxWidth:.infinity,alignment:.leading)
                    if let date { Text(date,style:.relative).font(.system(size:11.5)).fixedSize() }
                }.foregroundStyle(muted)
                if let backgroundStatus, !backgroundStatus.summaryText.isEmpty {
                    Text(verbatim:backgroundStatus.summaryText)
                        .font(.system(size:11.5))
                        .foregroundStyle(backgroundStatus.status == .failed ? chatStatusFailedColor : muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .accessibilityHidden(true)
                }
            }.lineLimit(1)
        }
        .padding(.horizontal,16)
        .padding(.vertical,backgroundStatus == nil ? 0 : 6)
        .frame(minHeight:backgroundStatus == nil ? 56 : 66)
        .contentShape(Rectangle())
    }
}

private struct ConversationRow: View {
    @EnvironmentObject var app: Session
    let project: String
    let branch: String?
    let item: Conversation
    let backgroundStatus: ProjectChatStatus.Record?
    @State private var title = ""
    @State private var renaming = false
    @State private var deleting = false

    var body: some View {
        let selected = item.id == app.currentID && app.currentBot == nil
        let targetBusy = backgroundStatus?.isRunning == true
        Button {
            if selected { app.shelf = false; app.tab = 0 }
            else if !app.busy && !targetBusy { app.openThread(project:project,id:item.id) }
        } label: {
            SidebarLabel(title:branch ?? project,subtitle:item.title,
                         date:backgroundStatus?.updatedAt ?? item.modified,
                         active:selected && app.busy,pinned:item.pinned,
                         backgroundStatus:backgroundStatus)
                .background(selected ? Color(white:0.978) : Color.clear)
        }
        .accessibilityIdentifier("thread-\(item.id)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(backgroundStatus?.accessibilityDescription ?? "")
        .accessibilityHint(targetBusy ? "会话正在运行，完成后可切换" : (selected ? "当前会话" : "打开会话"))
        .disabled(!selected && (app.busy || targetBusy))
        .contextMenu {
            Button(item.pinned ? "取消置顶" : "置顶",systemImage:"pin") { manage() }
                .disabled(app.busy || targetBusy)
            Button("重命名",systemImage:"pencil") { title = item.title; renaming = true }
                .disabled(app.busy || targetBusy)
            Button("删除会话",systemImage:"trash",role:.destructive) { deleting = true }
                .disabled(app.busy || targetBusy)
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

    private func manage(rename:String? = nil,delete:Bool = false) {
        guard !app.busy, backgroundStatus?.isRunning != true else { return }
        app.manage(item.id,project:project,rename:rename,delete:delete)
    }
}
