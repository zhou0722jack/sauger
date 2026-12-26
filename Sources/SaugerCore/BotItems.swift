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
    let runID: String?
    private var linkedChats: [String:String]?
    var linkedChatID: String? { linkedChats?[botID] ?? (botID == creatorID ? chatID : nil) }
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
            || events.contains { $0.text.localizedCaseInsensitiveContains(term) }
    }

    fileprivate func validate() throws {
        guard Foundation.UUID(uuidString:id) != nil, !botID.isEmpty, !botID.contains("\0"), botID.utf8.count <= 256,
              !title.isEmpty, title.count <= 160, title.rangeOfCharacter(from:.controlCharacters.union(.newlines)) == nil,
              detail.utf8.count <= 16384, !detail.contains("\0") else {
            throw Failure("请填写 1 至 160 字的单行标题，任务说明不能超过 16 KiB。")
        }
    }

    private mutating func record(_ kind: Event.Kind, _ text: String) throws {
        guard !text.contains("\0"), text.utf8.count <= 8192 else {
            throw Failure("记录不能超过 8 KiB 或含有空字符。")
        }
        modified = Date()
        revision += 1
        events.append(Event(kind,text,at:modified))
    }

    fileprivate mutating func update(title: String, detail: String) throws {
        let newTitle = title.trimmingCharacters(in:.whitespacesAndNewlines)
        let newDetail = detail.trimmingCharacters(in:.whitespacesAndNewlines)
        guard newTitle != self.title || newDetail != self.detail else { return }
        let change = newTitle == self.title ? "更新任务说明" : "重命名「\(self.title)」为「\(newTitle)」"
        self.title = newTitle
        self.detail = newDetail
        try validate()
        try record(.edit, change)
    }

    fileprivate mutating func setStatus(_ next: Status, note: String) throws {
        let reason = note.trimmingCharacters(in:.whitespacesAndNewlines)
        guard status != next || !reason.isEmpty else { return }
        let text = status == next ? status.title : "\(status.title) → \(next.title)"
        try record(.status, reason.isEmpty ? text : text + "\n" + reason)
        status = next
    }

    fileprivate mutating func comment(_ text: String) throws {
        let body = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !body.isEmpty else { throw Failure("请先输入评论。") }
        try record(.comment,body)
    }

    fileprivate mutating func assign(_ target: String?, name: String) throws {
        guard target != (assignedToMe ? nil : botID) else { return }
        if let target { botID = target }
        assignedToMe = target == nil
        try validate()
        try record(.assignment, "转交给" + (assignedToMe ? "我" : " " + name))
    }

    fileprivate mutating func link(_ chat: String) throws {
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

    private static func all(_ store: BotStore) throws -> [BotItem] {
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

    private static func mutate(_ id: String, revision: Int?, store: BotStore,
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
                          revision: Int? = nil, store: BotStore = .shared) throws -> BotItem {
        try mutate(id,revision:revision,store:store) { item in
            // A late worker completion must not undo a manual cancellation.
            if revision == nil && item.status.closed { return }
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
        try mutate(item.id,revision:item.revision,store:store) { card in
            if let recipient {
                guard let bot = try store.bots().first(where:{ $0.id == recipient && $0.enabled }) else {
                    throw Failure("所选 Bot 不存在或已停用。")
                }
                try card.assign(recipient,name:bot.name)
            } else {
                try card.assign(nil,name:"我")
            }
        }
    }
}
