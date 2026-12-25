import SwiftUI

struct WorkspaceLayout: View {
    @EnvironmentObject var app: Session
    @State private var hideShelf = false
    @State private var search = ""
    private let sections = [("会话","bubble.left.and.bubble.right"),("项目","folder"),
                            ("变更","arrow.triangle.branch"),("设置","gearshape")]

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 740
            let split = wide && (hideShelf ? proxy.size.width >= 860 : proxy.size.width >= 1060)
            HStack(spacing:0) {
                if wide {
                    rail
                    if !hideShelf { shelf.frame(width:proxy.size.width >= 1100 ? 245 : 213) }
                    Divider()
                }
                VStack(spacing:0) {
                    if app.tab == 0 {
                        ChatHeader(wide:wide,split:split,sidebar:{
                            if wide { withAnimation(.easeInOut(duration:0.18)) { hideShelf.toggle() } }
                            else { app.shelf = true }
                        })
                        Divider()
                        Chat(split:split).id(app.currentID)
                    } else if app.tab == 1 { Project() }
                    else if app.tab == 2 { Changes() }
                    else { SettingsPage() }
                    if !wide {
                        Divider()
                        HStack(spacing:0) {
                            ForEach(sections.indices,id:\.self) { i in navigation(i,compact:true) }
                        }.padding(.top,4).background(Color(white:0.11))
                    }
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
                if app.tab == 0 && split && app.inspector {
                    Divider()
                    Inspector().frame(width:min(360,max(284,proxy.size.width*0.265)))
                }
            }
            .background(ink)
            .sheet(isPresented:$app.shelf) {
                shelf.presentationDetents([.large]).presentationDragIndicator(.visible)
            }
        }.background(ink.ignoresSafeArea())
    }

    private var rail: some View {
        VStack(spacing:6) {
            Image(systemName:"square.stack.3d.up.fill").font(.title3).foregroundStyle(mint).frame(height:46)
            ForEach(0..<3,id:\.self) { i in navigation(i,compact:false) }
            Spacer()
            navigation(3,compact:false)
        }.padding(.vertical,6).frame(width:52).background(Color(white:0.12))
    }

    private func navigation(_ index: Int,compact: Bool) -> some View {
        let item = sections[index]
        return Button { app.tab = index } label: {
            VStack(spacing:4) {
                Image(systemName:item.1).font(.system(size:17,weight:.medium))
                if compact { Text(item.0).font(.caption2) }
            }
            .frame(maxWidth:.infinity,minHeight:compact ? 47 : 40)
            .background(!compact && app.tab == index ? Color.white.opacity(0.1) : .clear,in:RoundedRectangle(cornerRadius:10))
            .foregroundStyle(app.tab == index ? (compact ? mint : .white) : muted)
            .contentShape(Rectangle())
        }
        .padding(.horizontal,6)
        .keyboardShortcut(KeyEquivalent(Character(String(index+1))),modifiers:.command)
        .accessibilityIdentifier("sidebar-\(index)").accessibilityLabel(item.0)
        .accessibilityAddTraits(app.tab == index ? .isSelected : [])
        .buttonStyle(.plain)
    }

    private var shelf: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack {
                Text("Sauger").font(.headline)
                Spacer()
                Button { app.newChat() } label: { Image(systemName:"square.and.pencil").frame(width:34,height:34) }
                    .accessibilityLabel("新建会话").accessibilityIdentifier("shelf-new-chat")
                    .disabled(app.folder == nil || app.busy)
                    .keyboardShortcut("n",modifiers:.command)
            }.padding(.top,10).padding(.horizontal,14)
            HStack(spacing:7) {
                Image(systemName:"magnifyingglass")
                TextField("搜索会话或项目",text:$search)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                if !search.isEmpty { Button { search = "" } label: { Image(systemName:"xmark.circle.fill") } }
            }.font(.subheadline).foregroundStyle(muted).padding(9)
                .background(Color.white.opacity(0.065),in:RoundedRectangle(cornerRadius:9)).padding(12)
            ScrollView {
                LazyVStack(alignment:.leading,spacing:3) {
                    HStack {
                        Text("项目")
                        Spacer()
                        Button { app.shelf = false; app.tab = 1 } label: { Image(systemName:"folder.badge.plus") }
                            .accessibilityLabel("管理项目")
                    }.font(.caption.weight(.medium)).foregroundStyle(muted).padding(.horizontal,10).padding(.vertical,8)
                    if app.projects.isEmpty {
                        Button("添加项目",systemImage:"plus") { app.shelf = false; app.tab = 1 }
                            .font(.subheadline).padding(10)
                    }
                    ForEach(app.projects.filter { search.isEmpty || $0.id.localizedCaseInsensitiveContains(search) }) { project in
                        Button {
                            do { try app.select(project.id) }
                            catch { app.error = error.localizedDescription }
                        } label: {
                            HStack(spacing:9) {
                                Text(String(project.id.prefix(2)).uppercased())
                                    .font(.system(size:11,weight:.bold,design:.rounded)).lineLimit(1)
                                    .frame(width:29,height:29)
                                    .background(Color.indigo.opacity(0.38),in:RoundedRectangle(cornerRadius:7))
                                Text(project.id).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                if project.url == app.folder { Image(systemName:"checkmark").font(.caption).foregroundStyle(mint) }
                            }.padding(.horizontal,8).frame(height:41).contentShape(Rectangle())
                        }.disabled(app.busy)
                    }
                    Divider().padding(.vertical,12)
                    HStack {
                        Text("会话")
                        Spacer()
                        Text(app.folder?.lastPathComponent ?? "未选择项目").lineLimit(1)
                    }.font(.caption).foregroundStyle(muted).padding(.horizontal,10).padding(.bottom,7)
                    let visible = app.conversations.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }
                    if visible.isEmpty {
                        Text(search.isEmpty ? "打开项目后开始会话" : "没有匹配的会话").font(.caption).foregroundStyle(muted).padding(10)
                    }
                    ForEach(visible) { item in ConversationRow(item:item) }
                }.padding(.horizontal,8)
            }
            Divider()
            Button { app.tab = 3; app.shelf = false } label: {
                HStack {
                    Image(systemName:"cpu")
                    Text(app.model.isEmpty ? "连接模型" : app.model).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Image(systemName:"chevron.up.chevron.down").font(.caption2)
                }.padding(15).font(.caption).foregroundStyle(muted)
            }
        }.buttonStyle(.plain).background(Color(white:0.145))
    }
}

private struct ConversationRow: View {
    @EnvironmentObject var app: Session
    let item: Conversation
    @State private var title = ""
    @State private var renaming = false
    @State private var deleting = false

    var body: some View {
        HStack(spacing:0) {
            Button { app.switchChat(item.id) } label: {
                VStack(alignment:.leading,spacing:6) {
                    HStack(spacing:6) {
                        if item.pinned { Image(systemName:"pin.fill").font(.caption2).foregroundStyle(mint) }
                        Text(item.title).lineLimit(1).font(.subheadline.weight(.medium))
                    }
                    HStack(spacing:6) {
                        Text(item.count == 0 ? "空白会话" : "\(item.count) 条")
                        Text("·")
                        Text(item.modified,style:.relative)
                    }.font(.caption2).foregroundStyle(muted).lineLimit(1)
                }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
            }
            .accessibilityElement(children:.combine)
            .accessibilityIdentifier("thread-\(item.id)")
            Menu {
                Button(item.pinned ? "取消置顶" : "置顶",systemImage:"pin") { app.manage(item.id) }
                Button("重命名",systemImage:"pencil") { title = item.title; renaming = true }
                Button("删除会话",systemImage:"trash",role:.destructive) { deleting = true }
            } label: { Image(systemName:"ellipsis").frame(width:30,height:37).foregroundStyle(muted) }
        }
        .disabled(app.busy).padding(.leading,10).padding(.trailing,3).padding(.vertical,9)
        .background(item.id == app.currentID ? Color.white.opacity(0.11) : .clear,in:RoundedRectangle(cornerRadius:9))
        .alert("重命名会话",isPresented:$renaming) {
            TextField("名称",text:$title)
            Button("取消",role:.cancel) {}
            Button("保存") { app.manage(item.id,rename:title) }
        }
        .alert("删除“\(item.title)”及其上下文？",isPresented:$deleting) {
            Button("取消",role:.cancel) {}
            Button("删除",role:.destructive) { app.manage(item.id,delete:true) }
        } message: { Text("仅删除本地会话，不会修改项目文件。") }
    }
}
