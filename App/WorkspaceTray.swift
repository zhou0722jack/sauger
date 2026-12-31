import SwiftUI

enum WorkspaceTool: String, CaseIterable, Identifiable {
    case source = "源代码管理", files = "文件", checks = "检查项"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .source: return "arrow.triangle.branch"
        case .files: return "folder"
        case .checks: return "checklist"
        }
    }
}

struct WorkspaceTray: View {
    @EnvironmentObject private var app: Session
    @ObservedObject private var status = ProjectChatStatus.shared
    let tabs: [Conversation]
    @Binding var selection: WorkspaceTool?
    let compact: Bool
    let closeTab: (String) -> Void
    let dismiss: () -> Void

    private var project: String { app.activeWorkspaceScopeID ?? "" }
    private var headerTitle: String {
        if app.currentBot != nil { return app.activeWorkspaceTitle }
        return app.activeProjectID ?? "工作区"
    }
    private var headerSubtitle: String {
        if let bot = app.currentBot {
            return app.activeBranch ?? (bot.name + " · " + app.botHeaderLocationBadge)
        }
        return app.branch ?? (app.isActiveWorktreeDetached ? "分离 HEAD" : "本地项目")
    }
    private func working(_ tab:Conversation) -> Bool {
        (tab.id == app.currentID && app.busy) || (!project.isEmpty && status.isRunning(chatID:tab.id,project:project))
    }

    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(alignment:.top) {
                VStack(alignment:.leading,spacing:4) {
                    Text(verbatim:headerTitle).font(.system(size:18,weight:.semibold))
                    Text(verbatim:headerSubtitle).font(.system(size:13)).foregroundStyle(muted)
                }.lineLimit(1)
                Spacer()
                if compact {
                    Button(action:dismiss) {
                        Text("完成")
                            .frame(minWidth:44,minHeight:44)
                            .contentShape(Rectangle())
                    }
                }
            }.padding(.horizontal,13).padding(.top,16).padding(.bottom,12)
            ScrollView {
                LazyVStack(alignment:.leading,spacing:0) {
                    ForEach(WorkspaceTool.allCases) { item in
                        let toolEnabled = item == .files
                            ? app.activeWorkspaceRoot != nil
                            : app.activeBoundProjectURL != nil
                        Button {
                            withAnimation(.easeInOut(duration:0.16)) { selection = selection == item ? nil : item }
                        } label: {
                            HStack(spacing:12) {
                                Image(systemName:item.symbol).frame(width:20)
                                Text(item.rawValue)
                                Spacer()
                            }.padding(.horizontal,12).frame(minHeight:44).contentShape(Rectangle())
                        }.background(selection == item ? Color(white:0.886) : .clear,in:RoundedRectangle(cornerRadius:12))
                            .disabled(!toolEnabled).accessibilityIdentifier("workspace-" + item.rawValue)
                    }
                    group("工作中",tabs.filter { working($0) },busy:true)
                    group("其他",tabs.filter { !working($0) },busy:false)
                    otherProjects
                }
            }.scrollIndicators(.hidden)
            HStack {
                Spacer()
                Button {
                    app.newChat()
                    if compact { dismiss() }
                } label: {
                    Label("新标签页",systemImage:"plus").font(.system(size:15,weight:.medium))
                        .padding(.horizontal,18).frame(height:46)
                        .foregroundStyle(.white).background(Color(white:0.09),in:Capsule())
                        .shadow(color:.black.opacity(0.19),radius:6,y:4)
                        .contentShape(Capsule())
                }.disabled(app.busy || (app.currentBot == nil && app.folder == nil)).accessibilityIdentifier("workspace-new-tab")
            }.padding(.trailing,8).padding(.top,10).padding(.bottom,10)
        }.buttonStyle(.plain).font(.system(size:15)).padding(.horizontal,8)
            .background(surface, ignoresSafeAreaEdges: .all).accessibilityIdentifier("workspace-tray-content")
    }

    private func heading(_ text:String) -> some View {
        Text(text).font(.system(size:12.5,weight:.medium)).foregroundStyle(muted)
            .padding(.leading,12).padding(.top,20).padding(.bottom,5)
    }

    @ViewBuilder private func group(_ title:String,_ items:[Conversation],busy:Bool) -> some View {
        if !items.isEmpty {
            heading("\(title)  \(items.count)")
            ForEach(items) { item in
                HStack(spacing:0) {
                    Button {
                        if app.currentID != item.id { app.switchChat(item.id) }
                        if compact { dismiss() }
                    } label: {
                        HStack(spacing:11) {
                            ZStack(alignment:.bottomTrailing) {
                                if let bot = app.currentBot {
                                    BotAvatarView(avatar:bot.avatar,colorHex:bot.avatarColor,size:19,circular:true)
                                }
                                else { ModelEmblem().frame(width:17,height:17) }
                                if busy {
                                    ProgressView().controlSize(.mini).tint(.orange)
                                        .background(surface,in:Circle()).offset(x:5,y:4)
                                } else {
                                    Circle().fill(status.record(chatID:item.id,project:project)?.status == .failed ? Color.red : mint)
                                        .frame(width:7,height:7).overlay(Circle().stroke(surface,lineWidth:1.5)).offset(x:3,y:2)
                                }
                            }.frame(width:20)
                            Text(verbatim:item.title).lineLimit(1)
                            Spacer(minLength:0)
                        }.padding(.leading,12).frame(minHeight:44).contentShape(Rectangle())
                    }.disabled(app.busy && item.id != app.currentID)
                    Button { closeTab(item.id) } label: {
                        Image(systemName:"xmark").font(.system(size:11)).foregroundStyle(muted)
                            .frame(width:44,height:44).contentShape(Rectangle())
                    }.disabled(app.busy || busy).accessibilityLabel("关闭标签页 " + item.title)
                }.background(app.currentID == item.id ? Color(white:0.886) : .clear,in:RoundedRectangle(cornerRadius:12))
            }
        }
    }

    @ViewBuilder private var otherProjects: some View {
        let others = app.projects.filter { $0.id != project }
        if !others.isEmpty {
            heading("其他工作区")
            ForEach(others) { item in
                let date = app.otherConversations[item.id]?.map(\.modified).max()
                Button {
                    app.openThread(project:item.id,id:nil)
                    if compact { dismiss() }
                } label: {
                    HStack(spacing:10) {
                        Image(systemName:"folder").overlay(alignment:.bottomTrailing) {
                            Image(systemName:"arrow.triangle.branch").font(.system(size:9)).background(surface).offset(x:3,y:2)
                        }.frame(width:20).foregroundStyle(muted)
                        VStack(alignment:.leading,spacing:1) {
                            Text(verbatim:app.branches[item.id] ?? item.id).lineLimit(1)
                            if let branch = app.branches[item.id], branch != item.id {
                                Text(verbatim:item.id).font(.caption2).foregroundStyle(muted).lineLimit(1)
                            }
                        }
                        Spacer(minLength:0)
                        if let date { Text(date,style:.relative).font(.caption).foregroundStyle(muted).lineLimit(1) }
                        Image(systemName:"chevron.right").font(.caption).foregroundStyle(muted)
                    }.frame(minHeight:44).padding(.horizontal,12).contentShape(Rectangle())
                }.disabled(app.busy).accessibilityHint(app.branches[item.id] ?? "")
            }
        }
    }
}

struct WorkspaceInspector: View {
    @EnvironmentObject private var app: Session
    let tool: WorkspaceTool
    let close: () -> Void

    var body: some View {
        switch tool {
        case .files:
            if let root = app.activeWorkspaceRoot {
                WorkspaceFiles(root:root,close:close)
            } else {
                Button("关闭",action:close)
            }
        case .source,.checks:
            if let root = app.activeBoundProjectURL {
                WorkspaceSource(root:root,tool:tool,close:close)
            } else {
                VStack(spacing:12) {
                    WorkspacePanelHeader(title:"源代码控制",subtitle:app.activeWorkspaceTitle,close:close) { EmptyView() }
                    Spacer()
                    Text("当前工作空间未绑定 Git 项目").foregroundStyle(muted)
                    Spacer()
                }
            }
        }
    }
}

struct WorkspacePanelHeader<Actions:View>: View {
    let title: String
    let subtitle: String
    let close: () -> Void
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        ZStack {
            HStack {
                Button(action:close) {
                    Image(systemName:"xmark").frame(width:44,height:44).contentShape(Rectangle())
                }.accessibilityLabel("关闭面板")
                Spacer()
                actions().frame(width:44,height:44).contentShape(Rectangle())
            }.buttonStyle(.plain).font(.system(size:16,weight:.semibold))
            VStack(spacing:1) {
                Text(title).font(.system(size:15,weight:.semibold))
                Text(verbatim:subtitle).font(.system(size:12)).foregroundStyle(muted)
            }.lineLimit(1).padding(.horizontal,46).allowsHitTesting(false)
        }.frame(height:50)
    }
}
