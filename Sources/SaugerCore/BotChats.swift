import Foundation

/// Bot conversations share the standard journal.
/// - v2 scopes (`sauger.bot.v2/<base64(botID)>/home` & `/tasks`) belong strictly to the
///   Bot's independent persistent workspace regardless of selected project, endpoint, or model.
/// - v1 scopes (`sauger.bot.v1/<base64(botID)>:<base64(base)>/...`) are preserved intact as
///   read-only historical archives with explicit, user-confirmed lossless migration.
enum BotChats {
    struct LegacyScopeInfo: Equatable, Sendable {
        let botID: String
        let legacyBase: String
        let project: String
        let endpoint: String
        let model: String
        let isHome: Bool
    }

    private static func namespace(base: String, botID: String) -> String {
        "sauger.bot.v1/" + Data(botID.utf8).base64EncodedString() + ":" + Data(base.utf8).base64EncodedString()
    }

    static func scope(base: String, botID: String) -> String {
        namespace(base: base, botID: botID) + "/tasks"
    }

    static func homeScope(base: String, botID: String) -> String {
        namespace(base: base, botID: botID) + "/home"
    }

    // MARK: - v2 Bot-Owned Persistent Scopes

    static func workspaceNamespace(botID: String) -> String {
        "sauger.bot.v2/" + Data(botID.utf8).base64EncodedString()
    }

    static func workspaceHomeScope(botID: String) -> String {
        workspaceNamespace(botID: botID) + "/home"
    }

    static func workspaceTaskScope(botID: String) -> String {
        workspaceNamespace(botID: botID) + "/tasks"
    }

    static func legacyScopePrefix(botID: String) -> String {
        "sauger.bot.v1/" + Data(botID.utf8).base64EncodedString() + ":"
    }

    /// Parses a legacy v1 project-scoped Bot journal key into its exact metadata.
    static func parseLegacyScope(_ rawScope: String) -> LegacyScopeInfo? {
        let prefix = "sauger.bot.v1/"
        guard rawScope.hasPrefix(prefix) else { return nil }
        let isHome: Bool
        let body: Substring
        if rawScope.hasSuffix("/home") {
            isHome = true
            body = rawScope.dropFirst(prefix.count).dropLast(5)
        } else if rawScope.hasSuffix("/tasks") {
            isHome = false
            body = rawScope.dropFirst(prefix.count).dropLast(6)
        } else {
            return nil
        }
        guard let colon = body.firstIndex(of: ":") else { return nil }
        let botEncoded = String(body[..<colon])
        let baseEncoded = String(body[body.index(after: colon)...])
        guard let botData = Data(base64Encoded: botEncoded),
              let baseData = Data(base64Encoded: baseEncoded),
              let botID = String(data: botData, encoding: .utf8),
              let legacyBase = String(data: baseData, encoding: .utf8),
              !botID.isEmpty, !legacyBase.isEmpty else {
            return nil
        }
        let parts = legacyBase.components(separatedBy: "\n")
        let project = parts.first ?? ""
        let endpoint = parts.count > 1 ? parts[1] : ""
        let model = parts.count > 2 ? parts[2] : ""
        return LegacyScopeInfo(
            botID: botID,
            legacyBase: legacyBase,
            project: project,
            endpoint: endpoint,
            model: model,
            isHome: isHome
        )
    }

    /// Generates a safe, bounded, single-line title for a migrated legacy conversation.
    static func legacyMigrationTitle(originalTitle: String, project: String, isHome: Bool) -> String {
        let cleanProject = project
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let projectTag = cleanProject.isEmpty ? "旧项目" : String(cleanProject.prefix(24))
        let baseTitle = isHome ? "原主会话" : originalTitle
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let safeBase = (baseTitle.isEmpty || baseTitle == "主会话" || baseTitle == "新会话")
            ? (isHome ? "原主会话" : "原任务会话")
            : baseTitle
        let candidate = "历史(\(projectTag)) · \(safeBase)"
        let trimmed = String(candidate.prefix(80)).trimmingCharacters(in: .whitespacesAndNewlines)
        if let valid = try? checkedTitle(trimmed) {
            return valid
        }
        return "历史恢复会话"
    }

    /// Builds an explicit confirmation warning explaining source vs target workspace
    /// so cross-project sensitive context is never mixed unknowingly.
    static func legacyCrossProjectWarning(sourceProject: String, currentBindingProject: String?) -> String {
        let sourceLabel = sourceProject.isEmpty ? "未命名旧项目" : "项目「\(sourceProject)」"
        if let currentBindingProject, !currentBindingProject.isEmpty {
            if currentBindingProject == sourceProject {
                return "该历史记录来自\(sourceLabel)，与当前绑定项目一致。迁移将以独立任务会话保存并保留原始历史副本，不会改动当前主聊天上下文。"
            }
            return "跨项目提醒：该历史记录来自\(sourceLabel)，而此 Bot 当前绑定的是项目「\(currentBindingProject)」。迁移将作为独立任务会话保存，不会自动混入主聊天，也不会删除原始历史；请确认此历史不含不宜带入新项目的敏感上下文。"
        }
        return "上下文隔离提醒：该历史记录来自\(sourceLabel)，而此 Bot 当前使用独立工作空间（未绑定项目）。迁移将作为独立任务会话保存，不会自动混入主聊天，也不会删除原始历史；请确认此历史不含敏感项目上下文。"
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

    // MARK: - v2 Independent Bot Workspace Journal Operations

    private static func validateBot(_ botID: String) throws {
        guard !botID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure("无效的 Bot 标识")
        }
    }

    static func home(_ db: Journal, botID: String) throws -> Conversation? {
        try validateBot(botID)
        return try db.list(scope: workspaceHomeScope(botID: botID)).first
    }

    static func list(_ db: Journal, botID: String) throws -> [Conversation] {
        let main = try home(db, botID: botID)
        let tasks = try db.list(scope: workspaceTaskScope(botID: botID))
        return (main.map { [$0] } ?? []) + tasks
    }

    static func summary(_ db: Journal, botID: String) throws -> Summary {
        let all = try list(db, botID: botID)
        let homeID = try home(db, botID: botID)?.id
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

    static func open(_ db: Journal, botID: String, chatID: String? = nil) throws -> ConversationState {
        try validateBot(botID)
        if let chatID, try home(db, botID: botID)?.id != chatID {
            return try db.restore(scope: workspaceTaskScope(botID: botID), id: chatID)
        }
        let key = workspaceHomeScope(botID: botID)
        let state = try db.restore(scope: key, id: chatID)
        if state.entries.isEmpty, try db.list(scope: key).first?.title == "新会话" {
            try db.rename(state.id, title: "主会话")
        }
        return state
    }

    static func create(_ db: Journal, botID: String, title: String) throws -> String {
        try validateBot(botID)
        let title = try checkedTitle(title)
        let id = try db.create(scope: workspaceTaskScope(botID: botID))
        do {
            try db.rename(id, title: title)
            return id
        } catch {
            try? db.remove(id)
            throw error
        }
    }

    static func update(_ db: Journal, botID: String, chatID: String, change: Change) throws {
        try validateBot(botID)
        guard try db.list(scope: workspaceTaskScope(botID: botID)).contains(where: { $0.id == chatID }) else {
            throw Failure("未找到当前 Bot 的任务会话，请刷新列表")
        }
        switch change {
        case .rename(let title): try db.rename(chatID, title: checkedTitle(title))
        case .togglePin: try db.pin(chatID)
        case .remove: try db.remove(chatID)
        }
    }

    // MARK: - Protected Legacy v1 Project-Scoped History Discovery & Lossless Migration

    struct LegacyBucket: Identifiable, Equatable, Sendable {
        let botID: String
        let legacyBase: String
        let project: String
        let endpoint: String
        let model: String
        let home: Conversation?
        let tasks: [Conversation]

        var id: String { legacyBase }
        var allChats: [Conversation] { (home.map { [$0] } ?? []) + tasks }
        var totalChats: Int { allChats.count }
        var latestModified: Date { allChats.map(\.modified).max() ?? .distantPast }
        var endpointHost: String { URL(string: endpoint)?.host ?? (endpoint.isEmpty ? "未记录接口" : endpoint) }
    }

    /// Discovers all historical v1 project-scoped conversations for `botID` without
    /// mutating any SQLite rows, consuming recovery state, or mixing contexts across projects.
    static func legacyBuckets(_ db: Journal, botID: String) throws -> [LegacyBucket] {
        try validateBot(botID)
        let prefix = legacyScopePrefix(botID: botID)
        let rawScopes = try db.listScopes(prefix: prefix)
        var grouped = [String: (info: LegacyScopeInfo, home: Conversation?, tasks: [Conversation])]()
        for rawScope in rawScopes {
            guard let info = parseLegacyScope(rawScope), info.botID == botID else { continue }
            let rows = try db.list(scope: rawScope)
            guard !rows.isEmpty else { continue }
            var bucket = grouped[info.legacyBase] ?? (info: info, home: nil, tasks: [])
            if info.isHome {
                if let first = rows.first {
                    let hasDraft = ((try? db.inspectDetached(scope: rawScope, id: first.id).draft) ?? "").isEmpty == false
                    if first.count > 0 || hasDraft {
                        bucket.home = first
                    }
                }
            } else {
                bucket.tasks.append(contentsOf: rows)
            }
            grouped[info.legacyBase] = bucket
        }
        return grouped.values.compactMap { entry -> LegacyBucket? in
            guard entry.home != nil || !entry.tasks.isEmpty else { return nil }
            return LegacyBucket(
                botID: botID,
                legacyBase: entry.info.legacyBase,
                project: entry.info.project,
                endpoint: entry.info.endpoint,
                model: entry.info.model,
                home: entry.home,
                tasks: entry.tasks.sorted { $0.modified > $1.modified }
            )
        }.sorted { lhs, rhs in
            if lhs.latestModified != rhs.latestModified { return lhs.latestModified > rhs.latestModified }
            return lhs.project.localizedStandardCompare(rhs.project) == .orderedAscending
        }
    }

    static func findLegacyChat(_ db: Journal, botID: String, chatID: String) throws -> (bucket: LegacyBucket, conversation: Conversation, isHome: Bool)? {
        for bucket in try legacyBuckets(db, botID: botID) {
            if let home = bucket.home, home.id == chatID {
                return (bucket, home, true)
            }
            if let task = bucket.tasks.first(where: { $0.id == chatID }) {
                return (bucket, task, false)
            }
        }
        return nil
    }

    /// Strictly read-only inspection of a historical v1 Bot conversation.
    static func inspectLegacy(_ db: Journal, botID: String, bucket: LegacyBucket, chatID: String) throws -> ConversationState {
        try validateBot(botID)
        guard bucket.botID == botID else { throw Failure("历史记录不属于当前 Bot") }
        let sourceScope: String
        if bucket.home?.id == chatID {
            sourceScope = homeScope(base: bucket.legacyBase, botID: botID)
        } else if bucket.tasks.contains(where: { $0.id == chatID }) {
            sourceScope = scope(base: bucket.legacyBase, botID: botID)
        } else {
            throw Failure("未找到指定的历史会话")
        }
        return try db.inspectDetached(scope: sourceScope, id: chatID)
    }

    /// Explicitly and losslessly clones one legacy v1 conversation into an isolated
    /// v2 task chat for `botID`. Never alters the original v1 record and never mixes
    /// context into the Bot's Home chat.
    @discardableResult
    static func migrateLegacyChat(
        _ db: Journal,
        botID: String,
        bucket: LegacyBucket,
        chatID: String,
        store: BotStore = .shared
    ) throws -> String {
        try validateBot(botID)
        guard bucket.botID == botID else { throw Failure("历史记录不属于当前 Bot") }
        let sourceScope: String
        let isHome: Bool
        let originalTitle: String
        if let home = bucket.home, home.id == chatID {
            sourceScope = homeScope(base: bucket.legacyBase, botID: botID)
            isHome = true
            originalTitle = home.title
        } else if let task = bucket.tasks.first(where: { $0.id == chatID }) {
            sourceScope = scope(base: bucket.legacyBase, botID: botID)
            isHome = false
            originalTitle = task.title
        } else {
            throw Failure("未找到指定的历史会话，无法迁移")
        }
        let targetTitle = legacyMigrationTitle(originalTitle: originalTitle, project: bucket.project, isHome: isHome)
        let clonedID = try db.cloneConversation(
            fromScope: sourceScope,
            id: chatID,
            toScope: workspaceTaskScope(botID: botID),
            newTitle: targetTitle
        )
        try? BotWorkspace.markLegacyChatMigrated(botID: botID, legacyChatID: chatID, store: store)
        return clonedID
    }
    #endif
}
