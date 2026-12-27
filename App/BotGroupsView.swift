import SwiftUI

@MainActor
struct BotGroupsView: View {
    @ObservedObject var session: Session
    @State private var groups: [BotGroup] = []
    @State private var bots: [BotIdentity] = []
    @State private var creating = false
    @State private var deleting: BotGroup?
    @State private var problem = ""

    private var store: BotGroups? {
        guard let folder = session.folder, !session.endpoint.isEmpty else { return nil }
        return BotGroups(project:folder.lastPathComponent,endpoint:session.endpoint)
    }

    var body: some View {
        List {
            if let store {
                Section {
                    Button("新建群聊",systemImage:"person.3.fill") { creating = true }
                        .disabled(session.busy || bots.count < 2)
                        .accessibilityIdentifier("bot-group-create")
                    if bots.count < 2 { Text("请先创建至少两个 Bot。").foregroundStyle(.secondary) }
                } header: { Text(session.folder?.lastPathComponent ?? "") }
                footer: { Text("群聊按项目和中转站保存。使用 @ 指定回复者，不指定则由所有已启用成员回答。") }
                ForEach(groups) { room in
                    let roomMembers = bots.filter { room.members.contains($0.id) }
                    NavigationLink {
                        BotGroupRoomView(session:session,room:room,bots:bots,store:store)
                    } label: {
                        HStack(spacing:12) {
                            BotGroupAvatarView(avatar:room.avatar,members:roomMembers,size:40)
                            VStack(alignment:.leading,spacing:4) {
                                Text(room.name).font(.headline)
                                Text(room.turns.last?.text ?? "尚无消息").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                Text("\(room.members.count) 位成员 · \(room.turns.count) 轮对话").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .swipeActions { Button("删除",role:.destructive) { deleting = room } }
                    .disabled(session.busy)
                }
            } else {
                Text("请先选择项目并配置中转站和模型。")
            }
            if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
        }
        .navigationTitle("Bot 群聊")
        .onAppear { reload() }
        .onChange(of:session.scope) { _,_ in reload() }
        .sheet(isPresented:$creating) {
            NewBotGroupSheet(session:session) { _ in reload() }
        }
        .alert("删除这组对话？",isPresented:Binding(get:{deleting != nil},set:{if !$0 { deleting = nil }}),
               presenting:deleting) { room in
            Button("取消",role:.cancel) {}
            Button("删除",role:.destructive) {
                do { try store?.remove(room); session.refreshBotGroups(); reload() }
                catch { problem = error.localizedDescription }
            }
        } message: { room in Text("删除“\(room.name)”和群聊记录，保留所有 Bot。") }
    }

    private func reload() {
        groups = []
        problem = ""
        guard let store else { return }
        do {
            bots = try BotStore.shared.bots()
            groups = try store.list().map { room in
                if !session.busy, room.pending, let turn = room.turns.last {
                    return try store.interrupt(room.id,turnID:turn.id)
                }
                return room
            }
        } catch { problem = error.localizedDescription }
    }
}

private struct GroupEditor: View {
    let store: BotGroups
    let bots: [BotIdentity]
    let previous: BotGroup?
    let saved: (BotGroup) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var members = Set<String>()
    @State private var problem = ""

    var body: some View {
        NavigationStack {
            Form {
                TextField("群聊名称",text:$name).accessibilityIdentifier("bot-group-name")
                Section("成员 · \(members.count)/8") {
                    ForEach(bots) { bot in
                        Button {
                            if members.contains(bot.id) { members.remove(bot.id) }
                            else { members.insert(bot.id) }
                        } label: {
                            HStack(spacing:10) {
                                BotAvatarView(avatar:bot.avatar,colorHex:bot.avatarColor,size:30,circular:true)
                                Text(verbatim:bot.name)
                                if !bot.enabled { Text("已暂停").foregroundStyle(.secondary) }
                                Spacer()
                                Image(systemName:members.contains(bot.id) ? "checkmark.circle.fill" : "circle")
                            }
                        }.disabled(members.count >= 8 && !members.contains(bot.id))
                            .accessibilityIdentifier("bot-group-member-" + bot.id)
                    }
                }
                if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
            }
            .navigationTitle(previous == nil ? "新建群聊" : "管理成员")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) {
                    Button("保存") {
                        do {
                            let ids = bots.map(\.id).filter { members.contains($0) }
                            let result = try store.save(previous,name:name,members:ids)
                            saved(result)
                            dismiss()
                        } catch { problem = error.localizedDescription }
                    }.disabled(members.count < 2 || name.isEmpty)
                        .accessibilityIdentifier("bot-group-save")
                }
            }.onAppear {
                name = previous?.name ?? ""
                members = Set(previous?.members ?? []).intersection(bots.map(\.id))
            }
        }
    }
}

@MainActor
struct BotGroupRoomSheet: View {
    @ObservedObject var session: Session
    let room: BotGroup
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            if !room.project.isEmpty, !session.endpoint.isEmpty {
                BotGroupRoomView(
                    session: session,
                    room: room,
                    bots: session.bots,
                    store: BotGroups(project: room.project, endpoint: session.endpoint)
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                            .disabled(session.busy)
                            .accessibilityIdentifier("bot-group-room-close")
                    }
                }
            } else {
                ContentUnavailableView("请先配置 HTTPS 模型接口", systemImage: "person.2")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { dismiss() }
                        }
                    }
            }
        }
        .tint(Color(white: 0.09))
        .preferredColorScheme(.light)
    }
}

@MainActor
struct BotGroupRoomView: View {
    @ObservedObject var session: Session
    @State var room: BotGroup
    let bots: [BotIdentity]
    let store: BotGroups
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var problem = ""
    @State private var editing = false
    @State private var sending = false

    private var current: Bool {
        session.folder?.lastPathComponent == room.project && session.endpoint == room.endpoint
    }

    var body: some View {
        List {
            if room.turns.isEmpty {
                Text("请向多个 Bot 提问，或点按 @ 选择成员。每位成员只会收到自己参与过的对话。")
                    .foregroundStyle(.secondary)
            }
            ForEach(room.turns) { turn in
                Section {
                    Text(verbatim:turn.text).font(.body.weight(.medium)).textSelection(.enabled)
                    ForEach(turn.replies) { reply in
                        VStack(alignment:.leading,spacing:6) {
                            HStack(spacing:8) {
                                let memberColor = bots.first(where: { $0.id == reply.id })?.avatarColor
                                BotAvatarView(avatar:reply.avatar,colorHex:memberColor,size:22,circular:true)
                                Text(verbatim:reply.name).font(.subheadline.bold())
                            }
                            switch reply.status {
                            case .answered: Text(verbatim:reply.text).textSelection(.enabled)
                            case .pending: ProgressView("等待回复")
                            case .failed: Text("回答失败，请检查连接和模型配置。").foregroundStyle(.orange)
                            case .interrupted: Text("已中断").foregroundStyle(.secondary)
                            }
                        }.padding(.vertical,4)
                    }
                } header: { Text(turn.sent.formatted(date:.abbreviated,time:.shortened)) }
            }
        }
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(room.name).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("成员",systemImage:"person.2") { editing = true }
                .disabled(session.busy)
        }
        .sheet(isPresented:$editing) {
            GroupEditor(store:store,bots:bots,previous:room) { updated in
                room = updated
                session.refreshBotGroups()
            }
        }
        .safeAreaInset(edge:.bottom) { composer }
        .navigationBarBackButtonHidden(sending)
        .interactiveDismissDisabled(sending)
        .onChange(of:session.scope) { _,_ in
            if !current { if sending { session.stop() }; dismiss() }
        }
    }

    private var composer: some View {
        VStack(alignment:.leading) {
            if !problem.isEmpty { Text(problem).font(.caption).foregroundStyle(.orange) }
            HStack(alignment:.bottom) {
                Menu {
                    ForEach(bots.filter { room.members.contains($0.id) }) { bot in
                        Button(BotAvatar.plainPrefix(bot.avatar) + bot.name) {
                            if !draft.isEmpty && draft.last?.isWhitespace != true { draft += " " }
                            draft += "@" + bot.name + " "
                        }.disabled(!bot.enabled)
                    }
                } label: { Image(systemName:"at").frame(width:36,height:38) }
                .disabled(session.busy)
                TextField("向群聊提问",text:$draft,axis:.vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(1...5).disabled(session.busy)
                    .accessibilityIdentifier("bot-group-input")
                if sending {
                    Button("停止",role:.destructive) { session.stop() }
                        .accessibilityIdentifier("bot-group-cancel")
                } else {
                    Button("发送") {
                        do { problem = ""; send(try store.prepare(room,text:draft)) }
                        catch { problem = error.localizedDescription }
                    }.disabled(session.busy || draft.isEmpty || !current)
                        .accessibilityIdentifier("bot-group-send")
                }
            }
        }.padding(12).background(.regularMaterial)
    }

    private func send(_ request: BotGroups.Plan) {
        guard !session.busy, current, room.id == request.room.id else { return }
        do { room = try store.begin(request) }
        catch { problem = error.localizedDescription; return }
        sending = true
        draft = ""
        let roomProject = request.room.project
        let activeSession = session
        session.task = Task {
            defer { sending = false; session.task = nil }
            await withTaskGroup(of:(String,String?).self) { group in
                var pending = request.targets.makeIterator()
                func enqueue(_ bot: BotIdentity) {
                    group.addTask {
                        guard !Task.isCancelled else { return (bot.id,nil) }
                        let result = try? await activeSession.groupReply(bot:bot,prompt:request.prompt(for:bot),project:roomProject)
                        return (bot.id,result)
                    }
                }
                for _ in 0..<3 { if let bot = pending.next() { enqueue(bot) } }
                for await (id,text) in group {
                    do { room = try store.complete(request,memberID:id,text:text,cancelled:Task.isCancelled) }
                    catch { problem = error.localizedDescription; group.cancelAll(); break }
                    if !Task.isCancelled, let bot = pending.next() { enqueue(bot) }
                }
            }
            if room.pending {
                do { room = try store.interrupt(room.id,turnID:request.id) }
                catch { problem = error.localizedDescription }
            }
        }
    }
}
