import SwiftUI

@MainActor
struct BotItemsView: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    @State private var items = [BotItem]()
    @State private var query = ""
    @State private var filter: BotItem.Status?
    @State private var adding = false
    @State private var issue = ""

    private var results: [BotItem] {
        items.filter { (filter == nil || filter == $0.status) && $0.matches(query) }
    }

    var body: some View {
        List {
            Picker("状态",selection:$filter) {
                Text("全部").tag(nil as BotItem.Status?)
                ForEach(BotItem.Status.allCases,id:\.self) { state in
                    Text(state.title).tag(Optional(state))
                }
            }.accessibilityIdentifier("bot-items-filter")
            if !issue.isEmpty { Text(issue).foregroundStyle(.red) }
            let matches = results
            if matches.isEmpty && issue.isEmpty {
                ContentUnavailableView {
                    Label(items.isEmpty ? "还没有任务" : "没有匹配的任务",systemImage:"checklist")
                } description: {
                    Text(items.isEmpty ? "点右上角的加号记录第一项任务。" : "请修改搜索词或状态筛选。")
                }
            }
            ForEach(BotItem.Status.allCases,id:\.self) { state in
                let group = matches.filter { $0.status == state }
                if !group.isEmpty {
                    Section {
                        ForEach(group) { item in
                            NavigationLink {
                                BotItemDetail(session:session,item:item)
                            } label: {
                                VStack(alignment:.leading,spacing:6) {
                                    Text(verbatim:item.title).font(.body.weight(.medium)).lineLimit(2)
                                    if !item.detail.isEmpty {
                                        Text(verbatim:item.detail).lineLimit(2).font(.subheadline).foregroundStyle(.secondary)
                                    }
                                    HStack {
                                        Text(verbatim:item.assignedToMe ? "我" : bot.name).lineLimit(1)
                                        if item.paused == true { Label("已暂停",systemImage:"pause.circle") }
                                        else if item.handoff != nil { Label("接手事件",systemImage:"bell") }
                                        let count = item.events.filter { $0.kind == .comment }.count
                                        if count > 0 { Label("\(count)",systemImage:"bubble.left") }
                                        Spacer()
                                        Text(item.modified,style:.relative)
                                    }.font(.caption).foregroundStyle(.secondary)
                                }.padding(.vertical,4)
                            }.accessibilityIdentifier("bot-item-" + item.id)
                        }
                    } header: {
                        Text("\(state.title) · \(group.count)")
                            .foregroundStyle(state == .needsYou ? Color.orange : Color.secondary)
                    }
                }
            }
        }
        .navigationTitle("任务中心").navigationBarTitleDisplayMode(.inline)
        .searchable(text:$query,prompt:"搜索任务、评论或编号")
        .toolbar {
            ToolbarItem(placement:.primaryAction) {
                Button("新建任务",systemImage:"plus") { adding = true }
                    .accessibilityIdentifier("bot-item-new")
            }
        }
        .sheet(isPresented:$adding) {
            BotItemEditor(botID:bot.id,original:nil) { _ in
                filter = nil
                query = ""
                load()
            }
        }
        .onAppear { load() }
        .onChange(of:session.busy) { _,busy in if !busy { load() } }
        .refreshable { load() }
    }

    private func load() {
        do {
            items = try BotItems.list(botID:bot.id)
            issue = ""
        } catch { issue = error.localizedDescription }
    }
}

@MainActor
private struct BotItemEditor: View {
    let botID: String
    let original: BotItem?
    let saved: (BotItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var detail: String
    @State private var issue = ""

    init(botID: String, original: BotItem?, saved: @escaping (BotItem) -> Void) {
        self.botID = botID
        self.original = original
        self.saved = saved
        _title = State(initialValue:original?.title ?? "")
        _detail = State(initialValue:original?.detail ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("标题") {
                    TextField("任务名称",text:$title).accessibilityIdentifier("bot-item-title")
                }
                Section {
                    TextField("完成条件、参考资料或注意事项",text:$detail,axis:.vertical)
                        .lineLimit(4...16).accessibilityIdentifier("bot-item-detail")
                } header: { Text("说明") }
                footer: { Text("此处只记录任务。要让 Bot 执行，请打开会话核对并发送。") }
                if !issue.isEmpty { Text(issue).foregroundStyle(.red) }
            }
            .navigationTitle(original == nil ? "新建任务" : "编辑任务").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) {
                    Button("保存") {
                        do {
                            if let original {
                                saved(try BotItems.update(original,title:title,detail:detail))
                            } else {
                                saved(try BotItems.create(BotItem(botID:botID,title:title,detail:detail)))
                            }
                            dismiss()
                        } catch { issue = error.localizedDescription }
                    }.disabled(title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("bot-item-save")
                }
            }
        }
        .interactiveDismissDisabled(title != (original?.title ?? "") || detail != (original?.detail ?? ""))
    }
}

@MainActor
struct BotItemDetail: View {
    @ObservedObject var session: Session
    @State var item: BotItem
    @Environment(\.dismiss) private var dismiss
    @State private var bots = [BotIdentity]()
    @State private var editing = false
    @State private var transfer: BotIdentity?
    @State private var issue = ""
    @State private var commentsOnly = false

    private var owner: BotIdentity? { bots.first { $0.id == item.botID } }

    var body: some View {
        List {
            Section {
                Text(verbatim:item.title).font(.title3.bold()).textSelection(.enabled)
                if !item.detail.isEmpty { Text(verbatim:item.detail).textSelection(.enabled) }
                Picker("状态",selection:Binding(get:{ item.status },set:changeStatus)) {
                    ForEach(BotItem.Status.allCases,id:\.self) { state in
                        Text(state.title).tag(state)
                    }
                }.accessibilityIdentifier("bot-item-status")
                assignment
                if !item.status.closed {
                    Button(item.paused == true ? "解除暂停" : "暂停自动续办",
                           systemImage:item.paused == true ? "play.circle" : "pause.circle") {
                        do { item = try BotDelivery.pause(item,item.paused != true) }
                        catch { issue = error.localizedDescription }
                    }.accessibilityIdentifier("bot-item-pause")
                }
                if item.handoff != nil, let owner {
                    NavigationLink("查看接手事件与自动处理权限") { BotWakeView(bot:owner,session:session) }
                }
                if let owner, item.creatorID != item.botID, !item.assignedToMe, !item.status.closed {
                    BotRecipientAuthorization(session:session,bot:owner,item:$item,issue:$issue)
                }
                if let runID = item.runID {
                    LabeledContent("运行编号",value:runID).textSelection(.enabled)
                }
                if let owner, owner.enabled {
                    Button(item.linkedChatID != nil ? "打开关联会话" : "准备交给 Bot") {
                        do { try open(owner) }
                        catch { issue = error.localizedDescription }
                    }.disabled(session.busy || (item.assignedToMe && item.linkedChatID == nil))
                        .accessibilityIdentifier("bot-item-chat")
                }
            } footer: {
                Text("取消、转交或改回计划会停止原 Bot 续办。正在执行的程序需在原聊天中停止。")
            }
            BotDeliverySections(session:session,item:$item)
            BotItemComment(item:$item,issue:$issue)
            history
        }
        .navigationTitle("任务详情").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement:.primaryAction) {
                Button("编辑") { editing = true }.accessibilityIdentifier("bot-item-edit")
            }
        }
        .onAppear { load() }
        .onChange(of:session.busy) { _,busy in if !busy { load() } }
        .refreshable { load() }
        .sheet(isPresented:$editing) {
            BotItemEditor(botID:item.botID,original:item) { item = $0 }
        }
        .alert("任务提示",isPresented:Binding(get:{ !issue.isEmpty },set:{ if !$0 { issue = "" } })) {
            Button("知道了") {}
            Button("刷新任务") { load() }
        } message: { Text(issue) }
        .alert("转交给 \(transfer?.name ?? "")？",isPresented:Binding(get:{ transfer != nil },set:{ if !$0 { transfer = nil } }),
               presenting:transfer) { bot in
            Button("取消",role:.cancel) {}
            Button("转交") { assign(bot) }
        } message: { _ in
            Text("待办、验收记录、评论和本机附件将移到对方任务中心。开启事件自动处理后，接收方会在前台只读跟进一次，向模型发送待办、评论和允许转交的附件。原聊天与执行权限不会转移。")
        }
    }

    private var assignment: some View {
        Menu {
            Button("我") { assign(nil) }
            ForEach(bots.filter(\.enabled)) { bot in
                Button(BotAvatar.plainPrefix(bot.avatar) + bot.name) {
                    if bot.id == item.botID && !item.assignedToMe { assign(bot) }
                    else { transfer = bot }
                }
            }
        } label: {
            LabeledContent("负责人",value:item.assignedToMe ? "我" : owner?.name ?? "已移除的 Bot")
        }.accessibilityIdentifier("bot-item-assignee")
    }

    private var history: some View {
        Section {
            Toggle("只看评论",isOn:$commentsOnly)
            ForEach(item.events.reversed().filter { !commentsOnly || $0.kind == .comment }) { event in
                VStack(alignment:.leading,spacing:6) {
                    Label(event.date.formatted(date:.abbreviated,time:.shortened),
                          systemImage:event.kind == .comment ? "bubble.left" : "clock")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(verbatim:event.text).textSelection(.enabled)
                    if let attachments = event.attachments { BotItemFiles(itemID:item.id,attachments:attachments) }
                }
            }
        } header: { Text("变更记录") }
    }

    private func load() {
        do {
            guard let current = try BotItems.find(item.id), current.botID == item.botID else { dismiss(); return }
            item = current
            bots = try BotStore.shared.bots()
        } catch { issue = error.localizedDescription }
    }

    private func changeStatus(_ status: BotItem.Status) {
        do { item = try BotItems.setStatus(item.id,status:status,revision:item.revision,workspace:session.deliveryWorkspace(item)) }
        catch { issue = error.localizedDescription }
    }

    private func assign(_ bot: BotIdentity?) {
        let previous = item.botID
        do {
            item = try BotItems.assign(item,to:bot?.id)
            if item.botID != previous {
                do {
                    _ = try BotMailbox.send(from:previous,to:item.botID,kind:.status,subject:"收到转交任务",
                                            body:item.title + "\n" + item.id,key:"item-\(item.id)-\(item.revision)")
                    dismiss()
                } catch { issue = "任务已转交，但通知发送失败。" + error.localizedDescription }
            }
        } catch { issue = error.localizedDescription }
    }

    private func open(_ bot: BotIdentity) throws {
        guard let journal = session.botJournal, !session.busy,
              try BotItems.find(item.id)?.revision == item.revision
        else { throw Failure("无法打开任务，请刷新任务后重试。") }
        if let chat = item.linkedChatID {
            try session.openBot(bot,chatID:chat)
            return
        }
        let chat = try BotChats.create(journal,botID:bot.id,
                                       title:"任务 · " + String(item.title.prefix(70)))
        do {
            try journal.saveDraft([item.title,item.detail].filter { !$0.isEmpty }.joined(separator:"\n\n"),id:chat)
            item = try BotItems.link(item,chatID:chat)
        } catch {
            try? journal.remove(chat)
            throw error
        }
        session.refreshBotChats()
        try session.openBot(bot,chatID:chat)
    }
}
