import SwiftUI

/// Pushed from a bot's panel. Only explicit actions restore a chat.
@MainActor
struct BotChatsView: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    @State private var home: Conversation?
    @State private var tasks = [Conversation]()
    @State private var search = ""
    @State private var title = ""
    @State private var editing: Conversation?
    @State private var naming = false
    @State private var removing: Conversation?
    @State private var issue = ""

    private var ready: Bool { session.folder != nil && !session.busy }
    private var matches: [Conversation] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? tasks : tasks.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        List {
            if session.folder == nil {
                ContentUnavailableView("请先打开一个项目",systemImage:"folder")
            } else {
                Section {
                    Button { open(nil) } label: {
                        chatRow(home, title:"主会话", symbol:"house")
                    }
                    .accessibilityIdentifier("bot-chat-home")
                } header: {
                    Text(session.folder?.lastPathComponent ?? "")
                } footer: {
                    Text("主会话用于日常沟通。每个任务有自己的对话记录、上下文和草稿。")
                }
                Section {
                    Button("新建任务会话",systemImage:"plus.bubble") {
                        editing = nil
                        title = ""
                        naming = true
                    }.accessibilityIdentifier("bot-chat-new")
                    if matches.isEmpty {
                        Text(tasks.isEmpty ? "把一个独立任务放进新会话，方便以后接着做。" : "没有匹配的会话")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(matches) { item in
                        HStack(spacing:8) {
                            Button { open(item.id) } label: {
                                chatRow(item,title:item.title,symbol:item.pinned ? "pin.fill" : "bubble.left")
                            }
                            .accessibilityIdentifier("bot-chat-" + item.id)
                            Menu {
                                Button(item.pinned ? "取消置顶" : "置顶",systemImage:"pin") {
                                    update(item,.togglePin)
                                }
                                Button("重命名",systemImage:"pencil") {
                                    editing = item
                                    title = item.title
                                    naming = true
                                }
                                Button("删除",systemImage:"trash",role:.destructive) { removing = item }
                                    .disabled(session.currentID == item.id)
                            } label: {
                                Image(systemName:"ellipsis").frame(width:36,height:40)
                            }.accessibilityLabel("管理 " + item.title)
                        }.buttonStyle(.borderless)
                    }
                } header: {
                    Text("任务会话 · \(tasks.count)")
                } footer: {
                    Text("记录按项目、中转站和连接模型分别保存。删除当前任务前，请先切换到主会话。")
                }
            }
            if !issue.isEmpty {
                Text(issue).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .navigationTitle(bot.name + " · 会话")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text:$search,prompt:"搜索任务会话")
        .disabled(session.busy)
        .onAppear { reload() }
        .onChange(of:session.baseScope) { _,_ in
            naming = false
            removing = nil
            editing = nil
            search = ""
            reload()
        }
        .onChange(of:session.busy) { _,busy in if !busy { reload() } }
        .refreshable { reload() }
        .alert(editing == nil ? "新建任务会话" : "重命名任务会话",isPresented:$naming) {
            TextField("任务名称",text:$title).accessibilityIdentifier("bot-chat-title")
            Button("取消",role:.cancel) {}
            Button(editing == nil ? "创建并打开" : "保存") {
                if let editing { update(editing,.rename(title)) }
                else { create() }
            }.disabled((try? BotChats.checkedTitle(title)) == nil)
        } message: { Text("名称限 1 至 80 个字符。") }
        .alert("删除任务会话？",isPresented:Binding(get:{ removing != nil },
                                                set:{ if !$0 { removing = nil } }),presenting:removing) { item in
            Button("取消",role:.cancel) {}
            Button("删除",role:.destructive) { update(item,.remove) }
        } message: { item in
            Text("将删除“\(item.title)”的对话、上下文和快照。项目文件会保留。")
        }
    }

    private func chatRow(_ item: Conversation?, title: String, symbol: String) -> some View {
        HStack(spacing:12) {
            Image(systemName:symbol).frame(width:20).foregroundStyle(.secondary)
            VStack(alignment:.leading,spacing:4) {
                Text(verbatim:title).lineLimit(2).foregroundStyle(.primary)
                if let item {
                    HStack {
                        Text("\(item.count) 条记录")
                        Text("·")
                        Text(item.modified,style:.relative)
                    }.font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength:4)
            if let item, session.currentID == item.id {
                Image(systemName:"checkmark").accessibilityLabel("当前会话")
            }
        }.contentShape(Rectangle())
    }

    private func journal() throws -> Journal {
        guard let journal = session.botJournal else { throw Failure("本地会话数据库不可用") }
        return journal
    }

    private func reload() {
        home = nil
        tasks.removeAll()
        issue = ""
        guard session.folder != nil else { return }
        do {
            let db = try journal()
            home = try BotChats.home(db,base:session.baseScope,botID:bot.id)
            tasks = try db.list(scope:BotChats.scope(base:session.baseScope,botID:bot.id))
        } catch { issue = error.localizedDescription }
    }

    private func open(_ id: String?) {
        guard ready else { return }
        do {
            try session.openBot(bot,chatID:id)
        } catch { issue = error.localizedDescription }
    }

    private func create() {
        guard ready else { return }
        do {
            let id = try BotChats.create(journal(),base:session.baseScope,botID:bot.id,title:title)
            session.refreshBotChats()
            reload()
            open(id)
        } catch { issue = error.localizedDescription }
    }

    private func update(_ item: Conversation,_ change: BotChats.Change) {
        guard ready else { return }
        do {
            if case .remove = change, session.currentID == item.id { throw Failure("请先切换到其他会话") }
            try BotChats.update(journal(),base:session.baseScope,botID:bot.id,chatID:item.id,change:change)
            session.refreshBotChats()
            reload()
            if case .remove = change {
                UserDefaults.standard.removeObject(forKey:"chatModel." + item.id)
                ConversationEffort.remove(chat:item.id)
                try TurnSnapshot.clear(conversation:item.id)
            }
        } catch { issue = error.localizedDescription }
    }
}
