import Foundation

/// Bot conversations share the standard journal. Separate keys let a task be
/// active without replacing the bot's permanent Home conversation.
enum BotChats {
    private static func namespace(base: String, botID: String) -> String {
        "sauger.bot.v1/" + Data(botID.utf8).base64EncodedString() + ":" + Data(base.utf8).base64EncodedString()
    }

    static func scope(base: String, botID: String) -> String {
        namespace(base: base, botID: botID) + "/tasks"
    }

    static func homeScope(base: String, botID: String) -> String {
        namespace(base: base, botID: botID) + "/home"
    }

    static func checkedTitle(_ title: String) throws -> String {
        let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 80, value.utf8.count <= 512,
              value.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil,
              value != "主会话", value != "新会话"
        else { throw Failure("请为任务起一个 1 至 80 个字符的单行名称，避开“主会话”和“新会话”。") }
        return value
    }

    #if canImport(SQLite3)
    private static func validate(base: String, botID: String) throws {
        guard !base.isEmpty, !botID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure("请先选择项目和 Bot")
        }
    }

    static func home(_ db: Journal, base: String, botID: String) throws -> Conversation? {
        try validate(base: base, botID: botID)
        return try db.list(scope: homeScope(base: base, botID: botID)).first
    }

    /// Listing must not restore a pending task, switch the active chat, or
    /// create empty conversations for bots the user has never opened.
    static func list(_ db: Journal, base: String, botID: String) throws -> [Conversation] {
        let main = try home(db, base: base, botID: botID)
        let tasks = try db.list(scope: scope(base: base, botID: botID))
        return (main.map { [$0] } ?? []) + tasks
    }

    struct Summary: Equatable, Sendable {
        let homeID: String?
        let latestModified: Date?
        let preview: String?
        let chatCount: Int
    }

    /// Read-only summary across a bot's home and task chats for sidebar display.
    static func summary(_ db: Journal, base: String, botID: String) throws -> Summary {
        let all = try list(db, base: base, botID: botID)
        let homeID = try home(db, base: base, botID: botID)?.id
        guard let latest = all.max(by: { $0.modified < $1.modified }) else {
            return Summary(homeID: homeID, latestModified: nil, preview: nil, chatCount: 0)
        }
        var snippet: String?
        if let entry = try db.latestEntryPreview(conversationID: latest.id) {
            let cleaned = entry.text
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                snippet = String(cleaned.prefix(80))
            } else if !entry.title.isEmpty {
                snippet = entry.title
            }
        }
        return Summary(homeID: homeID, latestModified: latest.modified, preview: snippet, chatCount: all.count)
    }

    static func open(_ db: Journal, base: String, botID: String, chatID: String? = nil) throws -> ConversationState {
        try validate(base: base, botID: botID)
        if let chatID, try home(db, base: base, botID: botID)?.id != chatID {
            // Journal.restore verifies both ID and scope in its transaction.
            return try db.restore(scope: scope(base: base, botID: botID), id: chatID)
        }
        let key = homeScope(base: base, botID: botID)
        let state = try db.restore(scope: key, id: chatID)
        if state.entries.isEmpty, try db.list(scope: key).first?.title == "新会话" {
            try db.rename(state.id, title: "主会话")
        }
        return state
    }

    static func create(_ db: Journal, base: String, botID: String, title: String) throws -> String {
        try validate(base: base, botID: botID)
        let title = try checkedTitle(title)
        let id = try db.create(scope: scope(base: base, botID: botID))
        do {
            try db.rename(id, title: title)
            return id
        } catch {
            try? db.remove(id)
            throw error
        }
    }

    enum Change {
        case rename(String), togglePin, remove
    }

    /// Restrict destructive operations to tasks from this exact bot and
    /// connection. Home cannot be renamed or accidentally deleted here.
    static func update(_ db: Journal, base: String, botID: String, chatID: String, change: Change) throws {
        try validate(base: base, botID: botID)
        guard try db.list(scope: scope(base: base, botID: botID)).contains(where: { $0.id == chatID }) else {
            throw Failure("未找到当前 Bot 的任务会话，请刷新列表")
        }
        switch change {
        case .rename(let title): try db.rename(chatID, title: checkedTitle(title))
        case .togglePin: try db.pin(chatID)
        case .remove: try db.remove(chatID)
        }
    }
    #endif
}
