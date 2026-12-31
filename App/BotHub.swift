import SwiftUI

/// All bot pages share one navigation stack. Only creating and editing a bot
/// presents a sheet, so the same paths work in a narrow window and on iPad.
@MainActor
struct BotHub: View {
    @ObservedObject var session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var path = [Route]()
    @State private var loaded = false
    @State private var draft: BotIdentity?
    @State private var draftTemplate: BotTemplates.Template?
    @State private var query = ""
    @State private var counts = [String:BotHubCounts]()
    @State private var refreshID = UUID()
    @State private var folders = BotHubCatalog()
    @State private var issue = ""

    private enum Route: Hashable {
        case bot(String), templates, groups
    }

    var body: some View {
        NavigationStack(path:$path) {
            directory
                .navigationTitle("Bots")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement:.cancellationAction) {
                        Button("完成") { dismiss() }.accessibilityIdentifier("bot-hub-close")
                    }
                    ToolbarItem(placement:.primaryAction) {
                        Button("新建 Bot",systemImage:"plus") { create() }
                            .disabled(session.busy).accessibilityIdentifier("bot-hub-new")
                    }
                }
                .navigationDestination(for:Route.self) { route in
                    switch route {
                    case .templates:
                        BotTemplatesView(session:session, onSelect:{
                            draftTemplate = nil
                            draft = $0
                        }, onSelectTemplate:{ identity, template in
                            draftTemplate = template
                            draft = identity
                        })
                    case .groups:
                        BotGroupsView(session:session)
                    case .bot(let id):
                        if let bot = session.bots.first(where:{ $0.id == id }) {
                            BotHomeDashboard(bot:bot,session:session) {
                                draftTemplate = nil
                                draft = bot
                            }
                        } else {
                            ContentUnavailableView("未找到这个 Bot",systemImage:"person.crop.circle.badge.questionmark")
                        }
                    }
                }
        }
        .tint(.black)
        .preferredColorScheme(.light)
        .sheet(item:$draft, onDismiss:{ draftTemplate = nil }) { bot in
            BotIdentityEditor(bot:bot,session:session,template:draftTemplate,onDelete:{ id in
                session.refreshBots()
                path = []
                updateCatalog { $0.forget(id) }
                refreshID = UUID()
            },onSave:{ value in
                draftTemplate = nil
                session.refreshBots()
                query = ""
                path = [.bot(value.id)]
                refreshID = UUID()
            })
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            refresh()
            if let id = session.focusedBotID {
                session.focusedBotID = nil
                if session.bots.contains(where:{ $0.id == id }) { path = [.bot(id)] }
            }
        }
        .alert("无法更新 Bot 列表",isPresented:Binding(get:{ !issue.isEmpty },set:{ if !$0 { issue = "" } })) {
            Button("知道了",role:.cancel) {}
        } message: { Text(issue) }
    }

    private var directory: some View {
        List {
            if query.isEmpty {
                Section {
                    NavigationLink(value:Route.templates) {
                        Label("浏览模板",systemImage:"square.grid.2x2")
                    }.disabled(session.busy).accessibilityIdentifier("bot-hub-templates")
                    NavigationLink(value:Route.groups) {
                        Label("Bot 群聊",systemImage:"person.2")
                    }.accessibilityIdentifier("bot-hub-groups")
                }
            }
            if session.bots.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("创建你的第一个 Bot",systemImage:"person.crop.circle.badge.plus")
                    } description: {
                        Text("为它取一个名字，设定职责和模型，或使用上方模板开始。")
                    } actions: {
                        Button("新建 Bot") { create() }.buttonStyle(.borderedProminent)
                            .disabled(session.busy).accessibilityIdentifier("bot-hub-create-first")
                    }
                }
            } else if matching.isEmpty {
                ContentUnavailableView.search(text:query)
            } else {
                let groups = folders.sections(matching)
                ForEach(groups) { group in
                    Section {
                        ForEach(group.bots) { bot in
                            NavigationLink(value:Route.bot(bot.id)) {
                                BotHubRow(bot:bot,counts:counts[bot.id])
                            }
                            .accessibilityIdentifier("bot-open-" + bot.id)
                            .contextMenu { actions(for:bot) }
                        }
                    } header: {
                        Text(group.title + " · " + String(group.bots.count))
                    }
                }
            }
            if query.isEmpty {
                Section {
                    NavigationLink {
                        BotFolderSettings(catalog:$folders)
                    } label: {
                        Label("管理文件夹",systemImage:"folder")
                    }.accessibilityIdentifier("bot-hub-folders")
                } footer: {
                    Text("长按 Bot 可置顶、移动到文件夹或编辑身份。")
                }
            }
        }
        .searchable(text:$query,prompt:"搜索名称、职责或模型")
        .scrollContentBackground(.hidden).background(Color.white)
        .refreshable { refresh() }
        .onAppear { refreshID = UUID() }
        .onChange(of:session.busy) { _,busy in if !busy { refreshID = UUID() } }
        .task(id:refreshID) {
            let ids = session.bots.map(\.id)
            let values = await BotHubCounts.load(ids)
            if !Task.isCancelled { counts = values }
        }
    }

    private var matching: [BotIdentity] {
        let filter = query.trimmingCharacters(in:.whitespacesAndNewlines)
        return session.bots.filter { bot in
            filter.isEmpty || [bot.name,bot.purpose,bot.model].contains { $0.localizedCaseInsensitiveContains(filter) }
        }
    }

    @ViewBuilder
    private func actions(for bot: BotIdentity) -> some View {
        let pinned = folders.pinned.contains(bot.id)
        Button(pinned ? "取消置顶" : "置顶",systemImage:pinned ? "pin.slash" : "pin") {
            updateCatalog { $0.togglePin(bot.id) }
        }
        if !folders.names.isEmpty {
            Menu("移动到文件夹",systemImage:"folder") {
                Button("移出文件夹") { updateCatalog { $0.assignment[bot.id] = nil } }
                ForEach(folders.names,id:\.self) { name in
                    Button {
                        updateCatalog { $0.assignment[bot.id] = name }
                    } label: {
                        if folders.assignment[bot.id] == name { Label(name,systemImage:"checkmark") }
                        else { Text(verbatim:name) }
                    }
                }
            }
        }
        Button("编辑 Bot",systemImage:"pencil") {
            draftTemplate = nil
            draft = bot
        }.disabled(session.busy)
    }

    private func refresh() {
        session.refreshBots()
        do { folders = try BotHubCatalog.load() }
        catch { issue = error.localizedDescription }
        refreshID = UUID()
    }

    private func updateCatalog(_ change:(inout BotHubCatalog)->Void) {
        do {
            var next = try BotHubCatalog.load()
            change(&next)
            try next.save()
            folders = next
        } catch { issue = error.localizedDescription }
    }

    private func create() {
        draftTemplate = nil
        draft = BotIdentity(name:"",avatar:BotAvatar.randomMascot(),avatarColor:BotAvatar.defaultColorHex)
    }
}

private struct BotHubCounts: Sendable {
    var needsYou: Int
    var unread: Int
    var gates: Int

    static func load(_ ids:[String]) async -> [String:Self] {
        var values = [String:Self]()
        for id in ids {
            if Task.isCancelled { break }
            let needsYou = (try? BotItems.list(botID:id).filter { $0.status == .needsYou }.count) ?? 0
            let unread = (try? BotMailbox.unreadCount(botID:id)) ?? 0
            let gates = (try? BotGates.list(botID:id).filter(\.pending).count) ?? 0
            values[id] = Self(needsYou:needsYou,unread:unread,gates:gates)
        }
        return values
    }
}

private struct BotHubRow: View {
    let bot: BotIdentity
    let counts: BotHubCounts?
    var body: some View {
        HStack(spacing:12) {
            BotAvatarView(avatar:bot.avatar,colorHex:bot.avatarColor,size:44,circular:true)
            VStack(alignment:.leading,spacing:4) {
                HStack {
                    Text(verbatim:bot.name).font(.body.weight(.medium)).lineLimit(1)
                    if !bot.enabled { Text("已暂停").font(.caption).foregroundStyle(.secondary) }
                }
                Text(verbatim:bot.purpose.isEmpty ? (bot.model.isEmpty ? "跟随当前模型" : bot.model) : bot.purpose)
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                if let counts {
                    HStack(spacing:8) {
                        if counts.needsYou > 0 { Text("待处理 \(counts.needsYou)").foregroundStyle(.orange) }
                        if counts.gates > 0 { Text("待决定 \(counts.gates)").foregroundStyle(.orange) }
                        if counts.unread > 0 { Text("未读 \(counts.unread)").foregroundStyle(.secondary) }
                    }.font(.caption.monospacedDigit())
                }
            }
        }.padding(.vertical,4)
    }
}

@MainActor
private struct BotHomeDashboard: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    let edit: () -> Void
    @State private var issue = ""
    @State private var counts: BotHubCounts?
    @State private var refreshID = UUID()

    var body: some View {
        List {
            Section {
                HStack(alignment:.top,spacing:14) {
                    Button(action:edit) {
                        BotAvatarView(avatar:bot.avatar,colorHex:bot.avatarColor,size:60,circular:false)
                    }.buttonStyle(.plain).disabled(session.busy).accessibilityLabel("编辑头像和职责")
                    VStack(alignment:.leading,spacing:6) {
                        Text(verbatim:bot.name).font(.title3.weight(.semibold))
                        Text(verbatim:bot.model.isEmpty ? "跟随当前模型" : bot.model)
                            .font(.caption).foregroundStyle(.secondary)
                        if !bot.enabled { Text("已暂停").font(.caption).foregroundStyle(.orange) }
                    }
                }.padding(.vertical,4)
                if !bot.purpose.isEmpty {
                    Text(verbatim:bot.purpose).font(.subheadline).lineLimit(4).foregroundStyle(.secondary)
                }
                Button("打开主会话",systemImage:"bubble.left") {
                    do { try session.openBot(bot) }
                    catch { issue = error.localizedDescription }
                }.disabled(session.busy || !bot.enabled)
                    .accessibilityIdentifier("bot-home-chat")
            } footer: {
                let resolution = session.resolveBotWorkspace(for: bot.id)
                if !bot.enabled { Text("编辑并启用 Bot 后即可继续。") }
                else { Text("工作空间 · " + resolution.displayLocation) }
            }
            conversations
            orchestration
            automation
            preferences
        }
        .navigationTitle("Bot 主页").navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden).background(Color.white)
        .toolbar {
            ToolbarItem(placement:.primaryAction) {
                Button("编辑",action:edit).disabled(session.busy).accessibilityIdentifier("bot-hub-edit")
            }
        }
        .onAppear { refreshID = UUID() }
        .onChange(of:session.busy) { _,busy in if !busy { refreshID = UUID() } }
        .task(id:refreshID) {
            let result = await BotHubCounts.load([bot.id])
            if !Task.isCancelled { counts = result[bot.id] }
        }
        .alert("无法打开会话",isPresented:Binding(get:{ !issue.isEmpty },set:{ if !$0 { issue = "" } })) {
            Button("知道了",role:.cancel) {}
        } message: { Text(issue) }
    }

    private var conversations: some View {
        Section("工作") {
            link("任务中心","checklist","items",count:counts?.needsYou) {
                BotItemsView(bot:bot,session:session)
            }
            link("会话","bubble.left.and.bubble.right","chats") {
                BotChatsView(bot:bot,session:session)
            }
            link("收件箱","tray","mail",count:counts?.unread) {
                BotMailboxView(bot:bot,session:session)
            }
            link("任务决策","hand.raised","gates",count:counts?.gates) {
                BotGatesView(bot:bot,session:session)
            }
        }
    }

    private var orchestration: some View {
        Section("任务编排") {
            link("任务组与依赖","point.3.connected.trianglepath.dotted","runs") {
                BotRunsView(bot:bot,session:session)
            }
            link("Worker 会话","person.2","workers") {
                BotWorkersView(bot:bot,session:session)
            }
            link("失败重试与清理","arrow.counterclockwise","retries") {
                BotRetriesView(bot:bot,session:session)
            }
        }
    }

    private var automation: some View {
        Section("自动化") {
            link("定时任务","calendar.badge.clock","schedules") {
                BotSchedulesView(bot:bot,session:session)
            }
            link("事件队列与恢复","bolt.horizontal","wake") {
                BotWakeView(bot:bot,session:session)
            }
            link("GitHub 监控","waveform.path.ecg","monitor") {
                BotMonitorView(bot:bot,session:session)
            }
        }
    }

    private var preferences: some View {
        Section("配置") {
            link("人格与长期记忆","book.closed","documents") {
                BotDocumentsView(bot:bot)
            }
            link("记忆整理","text.badge.checkmark","upkeep") {
                BotUpkeepView(bot:bot,session:session)
            }
            link("连接器","link","connectors") {
                BotConnectorsView(bot:bot,session:session)
            }
        }
    }

    private func link<Destination: View>(_ title:String, _ icon:String, _ id:String,
                                         count:Int? = nil, @ViewBuilder destination: @escaping () -> Destination) -> some View {
        NavigationLink {
            destination()
        } label: {
            Label(title,systemImage:icon)
        }.badge(count ?? 0).accessibilityIdentifier("bot-hub-" + id)
    }
}
