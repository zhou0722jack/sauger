import SwiftUI

struct WorkspaceLayout: View {
    @EnvironmentObject private var app: Session
    @State private var collapsed = false
    @State private var search = ""
    @Environment(\.scenePhase) private var scenePhase
    @State private var folded = Set<String>()

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 740
            let shown = wide && !collapsed
            let width = max(220,min(318,proxy.size.width * 0.208))
            HStack(spacing:0) {
                if shown {
                    shelf.frame(width:width).transition(.move(edge:.leading))
                    Divider()
                }
                VStack(spacing:0) {
                    if app.tab == 0 {
                        ChatHeader(sidebar:{ if wide { toggleShelf() } else { app.shelf = true } },sidebarVisible:shown)
                        Chat().id(app.currentID)
                    } else {
                        if !shown {
                            HStack {
                                Button { if wide { toggleShelf() } else { app.shelf = true } } label: {
                                    Image(systemName:"sidebar.left").frame(width:44,height:40)
                                }.accessibilityLabel("侧栏")
                                Spacer()
                                Button("返回会话") { app.tab = 0 }.padding(.trailing,16)
                            }.font(.subheadline)
                        }
                        switch app.tab {
                        case 1: Project()
                        case 2: Changes()
                        default: SettingsPage()
                        }
                    }
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
            .background(Color.white)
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
        .onAppear { app.updateSidebar() }
        .onChange(of:scenePhase) { _,value in if value == .active { app.updateSidebar() } }
        .onChange(of:app.scope) { _,_ in app.updateSidebar() }
        .onChange(of:app.projects.map(\.id)) { _,_ in app.updateSidebar() }
        .onChange(of:app.busy) { _,busy in if !busy { app.updateSidebar() } }
        .onChange(of:app.tab) { _,tab in
            if tab != 0 { app.showControls = false }
            app.updateSidebar()
        }
        .onChange(of:app.currentID) { _,_ in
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
                    Button("项目",systemImage:"folder") { go(1) }
                    Button("变更",systemImage:"arrow.triangle.branch") { go(2) }
                        .accessibilityIdentifier("sidebar-2").keyboardShortcut("3",modifiers:.command)
                    Button("设置",systemImage:"gearshape") { go(3) }
                    Button("刷新项目",systemImage:"arrow.clockwise") { app.refreshProjects(); app.updateSidebar() }
                        .disabled(app.busy)
                } label: {
                    Image(systemName:"ellipsis").font(.system(size:16,weight:.bold)).frame(width:42,height:44)
                }.accessibilityLabel("工作区菜单")
            }.padding(.horizontal,2).frame(height:48)
            Divider().opacity(0.5)
            ScrollView {
                LazyVStack(alignment:.leading,spacing:0) {
                    if search.isEmpty || app.bots.contains(where:{ $0.name.localizedCaseInsensitiveContains(search) }) {
                        groupHeader("Bots",key:"bots",add:true)
                        if !folded.contains("bots") || !search.isEmpty {
                            if search.isEmpty { assistant }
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

    private func groupHeader(_ title:String,key:String,add:Bool = false) -> some View {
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
                Image(systemName:folded.contains(key) ? "chevron.right" : "chevron.down")
                    .font(.system(size:10,weight:.semibold)).frame(width:25,height:36)
            }.accessibilityLabel((folded.contains(key) ? "展开" : "收起") + title)
        }.padding(.leading,14).padding(.trailing,8).frame(height:36).padding(.top,8)
    }

    private func fold(_ key:String) {
        withAnimation(.easeInOut(duration:0.17)) {
            if folded.contains(key) { folded.remove(key) } else { folded.insert(key) }
        }
    }

    private var assistant: some View {
        Button { if app.currentBot != nil { app.reset() }; go(0) } label: {
            HStack(spacing:13) {
                AssistantPortrait().frame(width:30,height:30)
                VStack(alignment:.leading,spacing:6) {
                    HStack {
                        Text("助理").font(.system(size:14.5,weight:.medium))
                        Spacer()
                        Image(systemName:"chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(muted)
                    }
                    HStack(spacing:8) {
                        Text(verbatim:app.entries.last(where:{$0.title == "Sauger"}).map { String($0.text.prefix(72)) } ?? "你好！今天想做什么？")
                            .frame(maxWidth:.infinity,alignment:.leading)
                        if let item = app.conversations.first(where:{$0.id == app.currentID}) {
                            Text(item.modified,style:.relative).font(.caption2)
                        }
                    }.font(.system(size:12.5)).foregroundStyle(muted)
                }.lineLimit(1)
            }.padding(.horizontal,15).frame(minHeight:60).contentShape(Rectangle())
        }.disabled(app.busy && app.currentBot != nil).accessibilityIdentifier("sidebar-0").keyboardShortcut("1",modifiers:.command)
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
            groupHeader(project.id,key:key)
            if !folded.contains(key) || !search.isEmpty {
                if rows.isEmpty {
                    Button { app.openThread(project:project.id,id:nil) } label: {
                        SidebarLabel(title:branch ?? "本地项目",subtitle:"打开会话",date:nil,active:false,pinned:false)
                    }.disabled(app.busy)
                }
                ForEach(rows) { item in
                    ConversationRow(project:project.id,branch:branch,item:item)
                }
            }
        }
    }
}

private struct SidebarLabel: View {
    let title: String
    let subtitle: String
    let date: Date?
    let active: Bool
    let pinned: Bool
    var body: some View {
        HStack(alignment:.top,spacing:13) {
            Group {
                if active { ProgressView().controlSize(.mini).tint(.orange) }
                else if pinned { Image(systemName:"pin.fill").font(.caption2) }
                else { Circle().fill(Color(white:0.79)).frame(width:7,height:7) }
            }.frame(width:16,height:18)
            VStack(alignment:.leading,spacing:4) {
                HStack(spacing:6) {
                    Text(title).font(.system(size:14.5))
                    Spacer(minLength:0)
                    ModelEmblem().frame(width:13,height:13).foregroundStyle(muted)
                }
                HStack(spacing:6) {
                    Text(subtitle).font(.system(size:12.5)).frame(maxWidth:.infinity,alignment:.leading)
                    if let date { Text(date,style:.relative).font(.system(size:11.5)).fixedSize() }
                }.foregroundStyle(muted)
            }.lineLimit(1)
        }.padding(.horizontal,16).frame(minHeight:56).contentShape(Rectangle())
    }
}

private struct ConversationRow: View {
    @EnvironmentObject var app: Session
    let project: String
    let branch: String?
    let item: Conversation
    @State private var title = ""
    @State private var renaming = false
    @State private var deleting = false

    var body: some View {
        let selected = item.id == app.currentID
        Button { if selected { app.shelf = false; app.tab = 0 } else { app.openThread(project:project,id:item.id) } } label: {
            SidebarLabel(title:branch ?? project,subtitle:item.title,date:item.modified,
                         active:selected && app.busy,pinned:item.pinned)
                .background(selected ? Color(white:0.978) : Color.clear)
        }
        .accessibilityIdentifier("thread-\(item.id)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(app.busy && !selected)
        .contextMenu {
            Button(item.pinned ? "取消置顶" : "置顶",systemImage:"pin") { manage() }
            Button("重命名",systemImage:"pencil") { title = item.title; renaming = true }
            Button("删除会话",systemImage:"trash",role:.destructive) { deleting = true }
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
        app.manage(item.id,project:project,rename:rename,delete:delete)
    }
}
