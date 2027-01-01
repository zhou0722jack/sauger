import Foundation

/// An item is the user's task card. A chat or run can outlive its assignment.
struct BotItem: Codable, Identifiable, Equatable, Sendable {
    enum Status: String, CaseIterable, Codable, Sendable {
        case needsYou = "needs_you"
        case working, waiting, planned, done, canceled

        var title: String {
            switch self {
            case .needsYou: return "待你处理"
            case .working: return "进行中"
            case .waiting: return "等待中"
            case .planned: return "已计划"
            case .done: return "已完成"
            case .canceled: return "已取消"
            }
        }

        var closed: Bool { self == .done || self == .canceled }
    }

    struct Event: Codable, Identifiable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case created, comment, edit, status, assignment }
        let id: String
        let date: Date
        let kind: Kind
        let text: String
        var attachments: [BotItemAttachment]?
        var statusAfter: Status?
        var wakeID: String?

        init(_ kind: Kind, _ text: String, at date: Date) {
            id = Foundation.UUID().uuidString
            self.kind = kind
            self.date = date
            self.text = text
        }
    }

    let id: String
    let creatorID: String
    let chatID: String?
    var runID: String?
    // Optional for cards saved before task delivery tracking was introduced.
    var delivery: BotDelivery?
    var verifiedCommits: [BotDeliveryCommit]?
    var handoff: BotItemHandoff?
    var recipientGrant: BotRecipientGrant?
    private(set) var originalProject: String?
    var paused: Bool?
    private var statusBeforeMe: Status?
    private var linkedChats: [String:String]?
    var linkedChatID: String? {
        linkedChats?[botID] ?? (delivery?.origin?.botID == botID ? delivery?.origin?.chat : nil)
            ?? (botID == creatorID ? chatID : nil)
    }
    let created: Date
    private(set) var botID: String
    private(set) var assignedToMe = false
    private(set) var title: String
    private(set) var detail: String
    private(set) var status: Status
    private(set) var revision = 1
    private(set) var modified: Date
    private(set) var events: [Event]

    init(botID: String, title: String, detail: String = "", status: Status = .planned,
         chatID: String? = nil, runID: String? = nil, id: String = Foundation.UUID().uuidString) {
        self.id = id
        self.botID = botID
        creatorID = botID
        self.title = title.trimmingCharacters(in:.whitespacesAndNewlines)
        self.detail = detail.trimmingCharacters(in:.whitespacesAndNewlines)
        self.status = status
        self.chatID = chatID
        self.runID = runID
        let now = Date()
        created = now
        modified = now
        events = [Event(.created, "创建任务 · " + status.title, at:now)]
    }

    func matches(_ query: String) -> Bool {
        let term = query.trimmingCharacters(in:.whitespacesAndNewlines)
        return term.isEmpty || [title,detail,status.title,id,chatID ?? "",runID ?? ""]
            .contains { $0.localizedCaseInsensitiveContains(term) }
            || events.contains { event in
                event.text.localizedCaseInsensitiveContains(term) ||
                    event.attachments?.contains { $0.name.localizedCaseInsensitiveContains(term) } == true
            }
    }

    fileprivate func validate() throws {
        guard Foundation.UUID(uuidString:id) != nil, !botID.isEmpty, !botID.contains("\0"), botID.utf8.count <= 256,
              !title.isEmpty, title.count <= 160, title.rangeOfCharacter(from:.controlCharacters.union(.newlines)) == nil,
              detail.utf8.count <= 16384, !detail.contains("\0") else {
            throw Failure("请填写 1 至 160 字的单行标题，任务说明不能超过 16 KiB。")
        }
    }

    mutating func record(_ kind: Event.Kind, _ text: String, attachments: [BotItemAttachment]? = nil) throws {
        guard !text.contains("\0"), text.utf8.count <= 8192 else {
            throw Failure("记录不能超过 8 KiB 或含有空字符。")
        }
        modified = Date()
        revision += 1
        var event = Event(kind,text,at:modified)
        event.attachments = attachments
        events.append(event)
    }

    mutating func update(title: String, detail: String) throws {
        let newTitle = title.trimmingCharacters(in:.whitespacesAndNewlines)
        let newDetail = detail.trimmingCharacters(in:.whitespacesAndNewlines)
        guard newTitle != self.title || newDetail != self.detail else { return }
        let change = newTitle == self.title ? "更新任务说明" : "重命名「\(self.title)」为「\(newTitle)」"
        self.title = newTitle
        self.detail = newDetail
        try validate()
        try record(.edit, change)
    }

    mutating func setStatus(_ next: Status, note: String) throws {
        let reason = note.trimmingCharacters(in:.whitespacesAndNewlines)
        guard status != next || !reason.isEmpty else { return }
        let text = status == next ? status.title : "\(status.title) → \(next.title)"
        try record(.status, reason.isEmpty ? text : text + "\n" + reason)
        status = next
        if next == .waiting { delivery?.generation = nil }
        events[events.count - 1].statusAfter = next
        if next != .working { recipientGrant = nil }
        if next.closed || next == .planned {
            delivery?.suspend()
            handoff = nil
            paused = nil
        }
    }

    mutating func markWake(_ id: String) {
        events[events.count - 1].wakeID = id
    }

    fileprivate mutating func comment(_ text: String) throws {
        let body = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !body.isEmpty else { throw Failure("请先输入评论。") }
        try record(.comment,body)
    }

    fileprivate mutating func assign(_ target: String?, name: String, store: BotStore) throws {
        guard target != (assignedToMe ? nil : botID) else { return }
        guard !status.closed else { throw Failure("已结束的待办不能转交") }
        if originalProject == nil { originalProject = delivery?.origin?.project }
        recipientGrant = nil
        if let target {
            botID = target
            status = statusBeforeMe ?? status
            statusBeforeMe = nil
            handoff = try BotItemHandoff(itemID:id,recipient:target,store:store)
            if status == .working { status = .needsYou }
        } else {
            statusBeforeMe = status
            status = .needsYou
            handoff = nil
        }
        assignedToMe = target == nil
        delivery?.suspend(preserveWait:true)
        try validate()
        try record(.assignment, "转交给" + (assignedToMe ? "我" : " " + name) + " · " + status.title)
    }

    mutating func link(_ chat: String) throws {
        guard !chat.isEmpty, chat.utf8.count <= 256 else { throw Failure("会话编号无效。") }
        if linkedChats == nil { linkedChats = [:] }
        linkedChats?[botID] = chat
        try record(.edit,"关联任务会话")
    }
}

/// Cards, comments, and their audit trail are a single atomic record. Keeping
/// one collection avoids duplicating an item during a cross-bot assignment.
enum BotItems {
    private static let key = "items-v1"

    static func all(_ store: BotStore) throws -> [BotItem] {
        try store.load(key,as:[BotItem].self) ?? []
    }

    static func list(botID: String, store: BotStore = .shared) throws -> [BotItem] {
        try all(store).filter { $0.botID == botID }.sorted {
            if $0.modified != $1.modified { return $0.modified > $1.modified }
            return $0.id < $1.id
        }
    }

    static func find(_ id: String, store: BotStore = .shared) throws -> BotItem? {
        try all(store).first { $0.id == id }
    }

    @discardableResult
    static func create(_ item: BotItem, store: BotStore = .shared) throws -> BotItem {
        try item.validate()
        return try store.transaction {
            var items = try all(store)
            guard !items.contains(where:{ $0.id == item.id }) else {
                throw Failure("此任务已存在，请刷新任务列表。")
            }
            items.append(item)
            try store.save(items,for:key)
            return item
        }
    }

    @discardableResult
    static func mutate(_ id: String, revision: Int?, store: BotStore,
                               _ edit: (inout BotItem) throws -> Void) throws -> BotItem {
        try store.transaction {
            var items = try all(store)
            guard let i = items.firstIndex(where:{ $0.id == id }) else {
                throw Failure("找不到此任务，请刷新任务列表。")
            }
            guard revision == nil || items[i].revision == revision else {
                throw Failure("任务已在其他地方更新，请刷新后再试。")
            }
            let before = items[i].revision
            try edit(&items[i])
            if before != items[i].revision { try store.save(items,for:key) }
            return items[i]
        }
    }

    @discardableResult
    static func setStatus(_ id: String, status: BotItem.Status, note: String = "",
                          revision: Int? = nil, workspace: Workspace? = nil, store: BotStore = .shared) throws -> BotItem {
        try mutate(id,revision:revision,store:store) { item in
            // A late worker completion must not undo a manual cancellation.
            if revision == nil && (item.status.closed || item.paused == true || item.assignedToMe ||
                                    item.handoff != nil || item.botID != item.creatorID) { return }
            if status == .done, item.delivery != nil || item.runID != nil {
                guard item.status != .planned else { throw Failure("计划尚未执行，不能结单") }
                try BotDelivery.requireComplete(item, workspace:workspace, store:store)
            }
            if status == .waiting, item.delivery?.wait == nil, item.delivery != nil || note.isEmpty {
                throw Failure("请先填写等待原因和唤醒条件。")
            }
            if [.working,.planned,.waiting].contains(status), item.delivery?.gates.isEmpty == false {
                throw Failure("请先答复待决问题，其他就绪步骤可独立运行。")
            }
            if item.delivery != nil, revision != nil, status != item.status, status != .waiting {
                item.delivery?.suspend()
            }
            try item.setStatus(status,note:note)
        }
    }

    @discardableResult
    static func update(_ item: BotItem, title: String, detail: String,
                       store: BotStore = .shared) throws -> BotItem {
        try mutate(item.id,revision:item.revision,store:store) {
            try $0.update(title:title,detail:detail)
        }
    }

    @discardableResult
    static func comment(_ item: BotItem, text: String, store: BotStore = .shared) throws -> BotItem {
        try mutate(item.id,revision:item.revision,store:store) {
            try $0.comment(text)
        }
    }

    static func link(_ item: BotItem, chatID: String, store: BotStore = .shared) throws -> BotItem {
        try mutate(item.id,revision:item.revision,store:store) { try $0.link(chatID) }
    }

    @discardableResult
    static func assign(_ item: BotItem, to recipient: String?, store: BotStore = .shared) throws -> BotItem {
        try store.transaction {
            let saved = try mutate(item.id,revision:item.revision,store:store) { card in
                if let recipient {
                    guard let bot = try store.bots().first(where:{ $0.id == recipient && $0.enabled }) else {
                        throw Failure("所选 Bot 不存在或已停用。")
                    }
                    try card.assign(recipient,name:bot.name,store:store)
                } else {
                    try card.assign(nil,name:"我",store:store)
                }
            }
            // Save the outbox first. Startup repairs a missing enqueue using
            // the original key, even if comments changed the card revision.
            if saved.handoff != item.handoff {
                try item.handoff?.retire(botID:item.botID,store:store)
                try saved.handoff?.enqueue(saved,store:store)
            }
            return saved
        }
    }
}
