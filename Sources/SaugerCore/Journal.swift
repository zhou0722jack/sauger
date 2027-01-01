import Foundation

struct Entry: Identifiable {
    enum Kind: String, Codable { case tool, activity, thinking, message }
    let kind: Kind
    let failure: Bool?
    let reasoningTokens: Int?
    let id: Foundation.UUID
    let title: String
    let text: String
    let created: Date?
    let command: String?
    let files: [PatchSummary]
    let thinkingSeconds: Int?
    init(_ title: String, _ text: String, created: Date? = Date(), command: String? = nil,
         files: [PatchSummary] = [], thinkingSeconds: Int? = nil, reasoningTokens: Int? = nil,
         kind: Kind? = nil, failure: Bool? = nil, id: Foundation.UUID = Foundation.UUID()) {
        self.id = id
        self.kind = kind ?? Self.legacyKind(title)
        self.failure = failure
        self.reasoningTokens = reasoningTokens
        self.title = title
        self.text = text
        self.created = created
        self.command = command
        self.files = files
        self.thinkingSeconds = thinkingSeconds
    }
}

struct Conversation: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let modified: Date
    let pinned: Bool
    let count: Int
    var turnEndedAt: Date? = nil
}

struct ConversationState {
    let id: String
    let entries: [Entry]
    let history: [Object]
    let draft: String
    let interrupted: Bool
    let legacy: Bool
    let recovery: TaskRecovery?
}

#if canImport(SQLite3)
import SQLite3
final class Journal {
    private var db: OpaquePointer?
    private let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(directory: URL? = nil) throws {
        let dir = try directory ?? FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
        let file = dir.appendingPathComponent("activity.sqlite")
        var handle: OpaquePointer?
        guard sqlite3_open(file.path,&handle) == SQLITE_OK else {
            sqlite3_close(handle)
            throw Failure("无法打开本地记录")
        }
        db = handle
        sqlite3_busy_timeout(handle, 2500)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath:file.path)
        var local = file
        var resource = URLResourceValues()
        resource.isExcludedFromBackup = true
        try local.setResourceValues(resource)
        #endif
        try run("PRAGMA secure_delete=ON",[])
        try run("CREATE TABLE IF NOT EXISTS entries (scope TEXT, title TEXT, body TEXT)",[])
        try run("CREATE INDEX IF NOT EXISTS entry_scope ON entries(scope)",[])
        var columns = Set<String>()
        try run("PRAGMA table_info(entries)",[]) { columns.insert(self.text($0,1)) }
        if !columns.contains("presentation") { try run("ALTER TABLE entries ADD COLUMN presentation TEXT",[]) }
        try run("""
            CREATE TABLE IF NOT EXISTS conversations(
                id TEXT PRIMARY KEY, scope TEXT NOT NULL, title TEXT NOT NULL,
                modified REAL NOT NULL, pinned INTEGER NOT NULL DEFAULT 0,
                active INTEGER NOT NULL DEFAULT 0, draft TEXT NOT NULL DEFAULT '',
                history TEXT NOT NULL DEFAULT '[]', pending INTEGER NOT NULL DEFAULT 0,
                legacy INTEGER NOT NULL DEFAULT 0)
            """,[])
        var hasTurnEnd = false
        try run("PRAGMA table_info(conversations)",[]) { if self.text($0,1) == "turn_end" { hasTurnEnd = true } }
        if !hasTurnEnd { try run("ALTER TABLE conversations ADD COLUMN turn_end REAL",[]) }
        try run("CREATE INDEX IF NOT EXISTS conversation_scope ON conversations(scope)",[])
        // Store the request separately from the editable composer. Neither
        // attachments nor tool parameters are copied into this table.
        try run("""
            CREATE TABLE IF NOT EXISTS task_recovery(
                conversation TEXT PRIMARY KEY, prompt TEXT NOT NULL,
                reason TEXT NOT NULL, checkpoints INTEGER NOT NULL DEFAULT 0)
            """,[])
        try run("""
            CREATE TABLE IF NOT EXISTS chat_points(
                conversation TEXT NOT NULL, position INTEGER NOT NULL, shared INTEGER NOT NULL,
                tail TEXT NOT NULL, prompt TEXT, planning INTEGER NOT NULL,
                PRIMARY KEY(conversation,position))
            """,[])
        try run("CREATE TABLE IF NOT EXISTS chat_outbox(conversation TEXT PRIMARY KEY, revision INTEGER NOT NULL, state TEXT NOT NULL)",[])
        try run("""
            CREATE TABLE IF NOT EXISTS chat_files(conversation TEXT NOT NULL, id TEXT NOT NULL,
                name TEXT NOT NULL, kind TEXT NOT NULL, pages INTEGER NOT NULL, payload TEXT NOT NULL,
                PRIMARY KEY(conversation,id))
            """,[])
    }

    deinit { sqlite3_close(db) }

    private func run(_ sql: String, _ args: [String], row: ((OpaquePointer) -> Void)? = nil) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil) == SQLITE_OK, let stmt else {
            throw Failure("本地记录查询失败")
        }
        defer { sqlite3_finalize(stmt) }
        for (i,arg) in args.enumerated() {
            guard sqlite3_bind_text(stmt,Int32(i+1),arg,Int32(arg.utf8.count),copy) == SQLITE_OK else { throw Failure("记录参数无效") }
        }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: row?(stmt)
            case SQLITE_DONE: return
            default: throw Failure("本地记录读写失败")
            }
        }
    }


    private func text(_ row: OpaquePointer,_ i: Int32) -> String {
        guard let ptr = sqlite3_column_text(row,i) else { return "" }
        return String(decoding:UnsafeBufferPointer(start:ptr,count:Int(sqlite3_column_bytes(row,i))),as:UTF8.self)
    }

    private func transaction<T>(_ work: () throws -> T) throws -> T {
        try run("BEGIN IMMEDIATE",[])
        do {
            let result = try work()
            try run("COMMIT",[])
            return result
        } catch {
            try? run("ROLLBACK",[])
            throw error
        }
    }

    private struct Presentation: Codable {
        let kind: Entry.Kind?
        let failure: Bool?
        let reasoningTokens: Int?
        let date: Date?
        let command: String?
        let files: [PatchSummary]
        let thinkingSeconds: Int?
        var tabPreview: String?
    }

    private func messages(_ id: String) throws -> [Entry] {
        var items = [Entry]()
        try run("SELECT title,body,presentation FROM entries WHERE scope=? ORDER BY rowid",[id]) {
            let meta = try? JSONDecoder().decode(Presentation.self,from:Data(self.text($0,2).utf8))
            items.append(Entry(self.text($0,0),self.text($0,1),created:meta?.date,command:meta?.command,
                               files:meta?.files ?? [],thinkingSeconds:meta?.thinkingSeconds,
                               reasoningTokens:meta?.reasoningTokens,kind:meta?.kind,failure:meta?.failure))
        }
        return items
    }

    private static func validateTitle(_ title: String) throws -> String {
        let value = title.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 80, value.utf8.count <= 512,
              value.rangeOfCharacter(from:ProjectChatCommands.forbiddenTitle) == nil,
              value != "新会话"
        else { throw Failure("请为会话起一个 1 至 80 个字符的单行名称，且不要使用“新会话”。") }
        return value
    }

    private func migrateLegacyEntries(scope: String) throws -> String? {
        // v0.5 stored visible rows only, without call IDs or raw Responses items.
        let old = try messages(scope)
        guard !old.isEmpty else { return nil }
        let id = try insert(scope:scope,title:"历史会话")
        let turns: [Object] = old.compactMap { entry in
            guard ["你","Sauger"].contains(entry.title) else { return nil }
            return ["role":entry.title == "你" ? "user" : "assistant","content":entry.text]
        }
        try run("UPDATE entries SET scope=? WHERE scope=?",[id,scope])
        try run("UPDATE conversations SET history=?,legacy=1 WHERE id=?",[try json(turns),id])
        return id
    }

    private func insert(scope: String, title: String, activate: Bool = true) throws -> String {
        let id = Foundation.UUID().uuidString
        if activate {
            try run("UPDATE conversations SET active=0 WHERE scope=?",[scope])
        }
        try run("INSERT INTO conversations(id,scope,title,modified,active) VALUES(?,?,?,?,\(activate ? 1 : 0))",
                [id,scope,title,String(Date().timeIntervalSince1970)])
        return id
    }

    func create(scope: String) throws -> String {
        try transaction { try insert(scope:scope,title:"新会话") }
    }

    /// An untitled tab in an existing split uses the same auto-rename marker
    /// as a new primary chat, without changing the primary's active flag.
    func createDetached(scope: String) throws -> String {
        try transaction { try insert(scope:scope, title:"新会话", activate:false) }
    }

    private func createDetachedRecord(scope: String, title: String, prompt: String?) throws -> String {
        let validatedTitle = try Self.validateTitle(title)
        if let prompt, prompt.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            throw Failure("初始消息不能为空")
        }
        return try transaction {
            var hasConversation = false
            try run("SELECT 1 FROM conversations WHERE scope=? LIMIT 1",[scope]) { _ in hasConversation = true }
            if !hasConversation {
                _ = try migrateLegacyEntries(scope:scope)
            }
            let id = try insert(scope:scope,title:validatedTitle,activate:false)
            if let prompt {
                try startPending(prompt,id:id,renameUntitled:false)
            }
            return id
        }
    }

    func createDetached(scope: String, title: String) throws -> String {
        try createDetachedRecord(scope:scope,title:title,prompt:nil)
    }

    func createDetached(scope: String, title: String, prompt: String) throws -> String {
        try createDetachedRecord(scope:scope,title:title,prompt:prompt)
    }

    func list(scope: String) throws -> [Conversation] {
        var rows = [Conversation]()
        try run("""
            SELECT id,title,modified,pinned,(SELECT COUNT(*) FROM entries WHERE scope=c.id),turn_end
            FROM conversations c WHERE scope=? ORDER BY pinned DESC,modified DESC,rowid DESC
            """,[scope]) { row in
            rows.append(Conversation(id:self.text(row,0),title:self.text(row,1),
                         modified:Date(timeIntervalSince1970:sqlite3_column_double(row,2)),
                         pinned:sqlite3_column_int(row,3) != 0,count:Int(sqlite3_column_int(row,4)),
                         turnEndedAt: sqlite3_column_type(row,5) == SQLITE_NULL ? nil : Date(timeIntervalSince1970:sqlite3_column_double(row,5))))
        }
        return rows
    }

    // Fetch only the first user entry via entry_scope, without loading the
    // history, changing the active chat, or consuming a pending turn.
    func chatTabTitle(scope: String, id: String) throws -> ChatTabTitle? {
        var title: ChatTabTitle?
        try run("""
            SELECT body,presentation FROM entries WHERE scope=? AND title='你'
              AND EXISTS (SELECT 1 FROM conversations WHERE id=? AND scope=?)
            ORDER BY rowid LIMIT 1
            """, [id,id,scope]) { row in
            let meta = try? JSONDecoder().decode(Presentation.self, from: Data(self.text(row,1).utf8))
            title = ChatTabTitle(firstMessage: self.text(row,0), userPreview: meta?.tabPreview)
        }
        return title
    }

    func latestEntryPreview(conversationID: String) throws -> (title: String, text: String)? {
        var result: (String, String)?
        try run("SELECT title,body FROM entries WHERE scope=? ORDER BY rowid DESC LIMIT 1", [conversationID]) { row in
            result = (self.text(row, 0), self.text(row, 1))
        }
        return result
    }

    func restore(scope: String, id requested: String? = nil) throws -> ConversationState {
        try transaction {
            var id = requested ?? ""
            if requested == nil {
                try run("SELECT id FROM conversations WHERE scope=? ORDER BY active DESC,modified DESC LIMIT 1",[scope]) {
                    id = self.text($0,0)
                }
                if id.isEmpty {
                    id = try migrateLegacyEntries(scope:scope) ?? insert(scope:scope,title:"新会话")
                }
            }
            var saved: (String,String,Bool,Bool)?
            try run("SELECT history,draft,pending,legacy FROM conversations WHERE id=? AND scope=?",[id,scope]) {
                saved = (self.text($0,0),self.text($0,1),sqlite3_column_int($0,2) != 0,sqlite3_column_int($0,3) != 0)
            }
            guard let saved,let history = try JSONSerialization.jsonObject(with:Data(saved.0.utf8)) as? [Object] else {
                throw Failure("会话不可用，未覆盖原记录")
            }
            try TaskRecovery.validate(history)
            try run("UPDATE conversations SET active=(id=?) WHERE scope=?",[id,scope])
            if saved.2 {
                // Older versions tracked pending turns only via the draft.
                // The first reopen atomically transfers that state once.
                try run("""
                    INSERT OR IGNORE INTO task_recovery(conversation,prompt,reason)
                    VALUES(?,COALESCE((SELECT body FROM entries WHERE scope=? AND title='你'
                        ORDER BY rowid DESC LIMIT 1),?),?)
                    """,[id,id,saved.1,TaskRecovery.Reason.crash.rawValue])
                try write(Entry("已停止","上次任务中断。已恢复最近一次完整上下文，请先检查项目变更。未自动重放任何操作。"),id:id)
                try run("UPDATE conversations SET pending=0 WHERE id=?",[id])
            }
            return ConversationState(id:id,entries:try messages(id),history:history,draft:saved.1,
                                     interrupted:saved.2,legacy:saved.3,recovery:try recovery(id))
        }
    }

    func write(_ entry: Entry, id: String, tabPreview: String? = nil) throws {
        let data = try JSONEncoder().encode(Presentation(kind:entry.kind,failure:entry.failure,reasoningTokens:entry.reasoningTokens,
                                                        date:entry.created,command:entry.command,files:entry.files,
                                                        thinkingSeconds:entry.thinkingSeconds,tabPreview:tabPreview))
        try run("INSERT INTO entries(scope,title,body,presentation) VALUES (?,?,?,?)",[id,entry.title,entry.text,String(decoding:data,as:UTF8.self)])
    }

    /// Append without opening the conversation, replacing its checkpoint or
    /// interfering with drafts. The receipt commits with the visible message.
    func writeScheduled(_ entry: Entry, botID: String, chat: String, eventID: String) throws -> Bool {
        try transaction {
            guard try BotChats.list(self,botID:botID).contains(where:{ $0.id == chat }) else {
                throw Failure("原定时会话不可用")
            }
            try run("CREATE TABLE IF NOT EXISTS scheduled_receipts (event TEXT PRIMARY KEY)",[])
            try run("INSERT OR IGNORE INTO scheduled_receipts(event) VALUES(?)",[eventID])
            guard sqlite3_changes(db) == 1 else { return false }
            try write(entry,id:chat)
            try run("UPDATE conversations SET modified=? WHERE id=?",[String(Date().timeIntervalSince1970),chat])
            return true
        }
    }

    func saveDraft(_ draft: String,id: String,preservePendingBotPrompt: Bool = false) throws {
        if preservePendingBotPrompt && draft.isEmpty {
            // An empty composer during a Bot request historically restores the
            // undecorated prompt. New text belongs to the *next* draft instead.
            try run("""
                UPDATE conversations SET draft=CASE WHEN pending=1 THEN
                  COALESCE((SELECT prompt FROM task_recovery WHERE conversation=?),'')
                  ELSE '' END WHERE id=?
                """,[id,id])
            return
        }
        try run("UPDATE conversations SET draft=? WHERE id=?",[draft,id])
    }

    private func startPending(_ prompt: String, id: String, renameUntitled: Bool, outbox: ChatOutbox? = nil,
                              botUserText: String? = nil) throws {
        let modified = String(Date().timeIntervalSince1970)
        // Keep references in the visible transcript only. Crash recovery and
        // editable drafts must not turn them into the user's next instruction.
        let original = botUserText ?? prompt
        if renameUntitled {
            let title = String(prompt.split(whereSeparator:\.isWhitespace).joined(separator:" ").prefix(40))
            try run("""
                UPDATE conversations SET title=CASE WHEN title='新会话' AND history='[]' THEN ? ELSE title END,
                modified=?,turn_end=NULL,pending=1,draft=? WHERE id=? AND pending=0
                """,[title,modified,original,id])
        } else {
            try run("UPDATE conversations SET modified=?,turn_end=NULL,pending=1,draft=? WHERE id=? AND pending=0",
                    [modified,prompt,id])
        }
        guard sqlite3_changes(db) == 1 else { throw Failure("会话不存在或已有任务正在运行") }
        try markPrompt(id,prompt:outbox?.active?.prompt ?? prompt,planning:outbox?.plan?.active == true)
        try write(Entry("你",prompt),id:id,tabPreview:outbox?.active?.tabPreview)
        try run("""
            INSERT OR REPLACE INTO task_recovery(conversation,prompt,reason,checkpoints)
            VALUES(?,?,?,0)
            """,[id,original,TaskRecovery.Reason.crash.rawValue])
    }

    func begin(_ prompt: String,id: String,outbox: ChatOutbox? = nil,draft: String = "",botUserText: String? = nil) throws {
        try transaction {
            try startPending(prompt,id:id,renameUntitled:true,outbox:outbox,botUserText:botUserText)
            if let outbox {
                try writeOutbox(outbox,id:id)
                try saveDraft(draft,id:id)
            } else if botUserText != nil && !draft.isEmpty {
                try saveDraft(draft,id:id)
            }
        }
    }

    private func recovery(_ id: String) throws -> TaskRecovery? {
        var result: TaskRecovery?
        try run("SELECT prompt,reason,checkpoints FROM task_recovery WHERE conversation=?",[id]) { row in
            result = TaskRecovery(prompt:self.text(row,0),
                                  reason:TaskRecovery.Reason(rawValue:self.text(row,1)) ?? .crash,
                                  checkpoints:Int(sqlite3_column_int(row,2)))
        }
        return result
    }

    func interrupt(id: String, draft: String, reason: TaskRecovery.Reason) throws -> TaskRecovery? {
        try transaction {
            let end = String(Date().timeIntervalSince1970)
            try run("UPDATE conversations SET modified=?,turn_end=?,draft=?,pending=0 WHERE id=? AND pending=1",
                    [end,end,draft,id])
            if sqlite3_changes(db) == 1 {
                try run("UPDATE task_recovery SET reason=? WHERE conversation=?",[reason.rawValue,id])
            }
            // Deliberately leave the previous fully acknowledged history intact.
            return try recovery(id)
        }
    }

    func isPendingTurn(_ id:String,prompt:String) throws -> Bool {
        var present = false
        try run("""
            SELECT 1 FROM conversations c JOIN task_recovery r ON r.conversation=c.id
            WHERE c.id=? AND c.pending=1 AND r.prompt=?
            """,[id,prompt]) { _ in present = true }
        return present
    }

    func dismissRecovery(id: String, outbox: ChatOutbox? = nil) throws {
        try transaction {
            try run("""
                DELETE FROM task_recovery WHERE conversation=?
                AND NOT EXISTS(SELECT 1 FROM conversations WHERE id=? AND pending=1)
                """,[id,id])
            if let outbox {
                guard sqlite3_changes(db) == 1 else { throw Failure("任务状态已变化") }
                try writeOutbox(outbox,id:id)
            }
        }
    }

    func checkpoint(_ history: [Object],id: String,finished: Bool,draft: String = "",
                    outbox: ChatOutbox? = nil, receipts: [Entry] = []) throws {
        try checkpoint(PreparedCheckpoint(history),id:id,finished:finished,draft:draft,outbox:outbox,receipts:receipts)
    }

    /// Prepare the immutable model history without touching the SQLite handle.
    /// The caller must read the current outbox revision and draft *after* this
    /// suspension, then commit on the same executor as all other journal writes.
    struct PreparedCheckpoint {
        let history: [Object]
        fileprivate let payload: String

        fileprivate init(_ history: [Object]) throws {
            try TaskRecovery.validate(history)
            self.history = history
            payload = try json(history)
        }
    }

    static func prepareCheckpoint(_ history: [Object]) async throws -> PreparedCheckpoint {
        try Task.checkCancellation()
        return try await encodeCheckpoint(history)
    }

    private static func encodeCheckpoint(_ history: [Object]) async throws -> PreparedCheckpoint {
        return try await Task.detached(priority: .userInitiated) {
            try PreparedCheckpoint(history)
        }.value
    }

    /// Stop closes admission to new work. A result for an already issued tool
    /// must still commit with its paired history before the turn is interrupted.
    @MainActor
    func checkpointReturnedTool(_ receipt: ChatOutbox.Tool, history: [Object], startedIn original: ChatOutbox,
                                current: () throws -> ChatOutbox, publish: (ChatOutbox) -> Void) async throws {
        guard let active = original.active, let marker = original.lastTool,
              marker.output == nil, marker.failed == nil, receipt.output != nil,
              marker.id == receipt.id, marker.name == receipt.name, marker.operation == receipt.operation
        else { throw Failure("工具回执与开始记录不匹配") }
        let prepared = try await Self.encodeCheckpoint(history)
        // Queue edits are allowed during encoding. Merge into the latest state
        // and let writeOutbox compare its exact revision inside the transaction.
        var box = try current()
        guard box.scope == original.scope, box.conversation == original.conversation,
              box.active?.id == active.id, box.revision >= original.revision,
              box.lastTool == marker else { throw Failure("工具所属任务已变化，未覆盖当前队列") }
        box.record(receipt)
        let next = box.nextRevision()
        try checkpoint(prepared,id:original.conversation,finished:false,outbox:next)
        publish(next)
        try Task.checkCancellation()
    }

    func checkpoint(_ prepared: PreparedCheckpoint,id: String,finished: Bool,draft: String = "",
                    outbox: ChatOutbox? = nil, receipts: [Entry] = []) throws {
        let payload = prepared.payload
        try transaction {
            if let outbox {
                try writeOutbox(outbox,id:id)
                for entry in receipts { try write(entry,id:id) }
            }
            if finished {
                try markReply(id,history:prepared.history,planning:outbox?.plan?.active == true)
                // Updating idle history (manual compression or undo) must
                // not accidentally dismiss an interrupted task.
                try run("""
                    DELETE FROM task_recovery WHERE conversation=?
                    AND EXISTS(SELECT 1 FROM conversations WHERE id=? AND pending=1)
                    """,[id,id])
                let end = String(Date().timeIntervalSince1970)
                try run("UPDATE conversations SET history=?,modified=?,draft=?,turn_end=CASE WHEN pending=1 THEN ? ELSE turn_end END,pending=0 WHERE id=?",
                        [payload,end,draft,end,id])
            } else {
                try run("UPDATE conversations SET history=? WHERE id=? AND pending=1",[payload,id])
                guard sqlite3_changes(db) == 1 else { throw Failure("任务已结束，未保存过期的检查点") }
                try run("UPDATE task_recovery SET checkpoints=checkpoints+1 WHERE conversation=?",[id])
            }
        }
    }

    func rename(_ id: String, title: String) throws {
        let name = title.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !name.isEmpty else { throw Failure("会话名称不能为空") }
        try run("UPDATE conversations SET title=? WHERE id=?",[String(name.prefix(80)),id])
    }

    func pin(_ id: String) throws {
        try run("UPDATE conversations SET pinned=1-pinned WHERE id=?",[id])
    }

    func remove(_ id: String) throws {
        try transaction {
            try clearOutbox(id)
            try run("DELETE FROM task_recovery WHERE conversation=?",[id])
            try run("DELETE FROM entries WHERE scope=?",[id])
            try run("DELETE FROM conversations WHERE id=?",[id])
        }
    }

    func clear(_ id: String) throws {
        try transaction {
            var sideScope: String?
            try run("SELECT state FROM chat_outbox WHERE conversation=?",[id]) {
                if let box = try? JSONDecoder().decode(ChatOutbox.self,from:Data(self.text($0,0).utf8)),
                   box.sideQuestion == true { sideScope = box.scope }
            }
            try clearOutbox(id)
            if let sideScope {
                var next = ChatOutbox(scope:sideScope,conversation:id)
                next.sideQuestion = true
                try writeOutbox(next.nextRevision(),id:id)
            }
            try run("DELETE FROM task_recovery WHERE conversation=?",[id])
            try run("DELETE FROM entries WHERE scope=?",[id])
            try run("UPDATE conversations SET history='[]',draft='',pending=0,turn_end=NULL,legacy=0 WHERE id=?",[id])
        }
    }
}
#endif

#if canImport(SQLite3)
extension Journal {
    private func clearOutbox(_ id: String) throws {
        try run("DELETE FROM chat_points WHERE conversation=?",[id])
        try run("DELETE FROM chat_outbox WHERE conversation=?",[id])
        try run("DELETE FROM chat_files WHERE conversation=?",[id])
    }

    func loadOutbox(scope: String, id: String) throws -> ChatOutbox {
        try readSnapshot {
            var state: String?
            try run("""
                SELECT COALESCE(o.state,'') FROM conversations c
                LEFT JOIN chat_outbox o ON o.conversation=c.id WHERE c.id=? AND c.scope=?
                """, [id,scope]) { state = self.text($0,0) }
            guard let state else { throw Failure("会话已变化，无法读取队列") }
            if state.isEmpty { return ChatOutbox(scope:scope,conversation:id) }
            var box = try JSONDecoder().decode(ChatOutbox.self,from:Data(state.utf8))
            guard box.conversation == id, box.scope == scope else { throw Failure("消息队列与会话不一致") }
            try run("SELECT id,name,kind,pages,payload FROM chat_files WHERE conversation=?",[id]) { row in
                guard let key = UUID(uuidString:self.text(row,0)),
                      let kind = ChatAttachment.Kind(rawValue:self.text(row,2)),
                      let bytes = Data(base64Encoded:self.text(row,4)) else { return }
                box.files[key] = try? ChatAttachment(name:self.text(row,1),data:bytes,kind:kind,
                    pages:Int(sqlite3_column_int(row,3)),id:key)
            }
            _ = try box.resolve(Array(box.fileIDs))
            return box
        }
    }

    /// Callers publish the new revision only after this transaction commits.
    private func writeOutbox(_ box: ChatOutbox, id: String) throws {
        guard box.conversation == id else { throw Failure("消息队列与会话不一致") }
        let payload = String(decoding:try JSONEncoder().encode(box),as:UTF8.self)
        try run("""
            INSERT INTO chat_outbox(conversation,revision,state)
            SELECT id,?,? FROM conversations WHERE id=? AND scope=?
              AND COALESCE((SELECT revision FROM chat_outbox WHERE conversation=?),0)=CAST(? AS INTEGER)
            ON CONFLICT(conversation) DO UPDATE SET revision=excluded.revision,state=excluded.state
            """, [String(box.revision),payload,id,box.scope,id,String(box.revision - 1)])
        guard sqlite3_changes(db) == 1 else { throw Failure("会话队列已更新，请重新打开会话") }
        var existing = Set<UUID>()
        try run("SELECT id FROM chat_files WHERE conversation=?",[id]) {
            if let key = UUID(uuidString:self.text($0,0)) { existing.insert(key) }
        }
        let needed = box.fileIDs
        for key in existing.subtracting(needed) {
            try run("DELETE FROM chat_files WHERE conversation=? AND id=?",[id,key.uuidString])
        }
        for file in try box.resolve(Array(needed.subtracting(existing))) {
            try run("INSERT INTO chat_files VALUES(?,?,?,?,?,?)",
                    [id,file.id.uuidString,file.name,file.kind.rawValue,String(file.estimate / 4096),file.data.base64EncodedString()])
        }
    }

    func saveOutbox(_ box: ChatOutbox, draft: String) throws {
        try transaction {
            try writeOutbox(box,id:box.conversation)
            try saveDraft(draft,id:box.conversation)
        }
    }

    /// Context commands replace only the model input. Check the source history
    /// again after a slow summary request, and never finish someone else's turn.
    func replaceIdleContext(scope: String, id: String, expected: [Object], with items: [Object],
                            draft: String, receipt: Entry, outbox: ChatOutbox? = nil) throws {
        try TaskRecovery.validate(items)
        try transaction {
            var saved: String?
            try run("""
                SELECT history FROM conversations WHERE id=? AND scope=? AND pending=0
                AND NOT EXISTS(SELECT 1 FROM task_recovery WHERE conversation=?)
                """,[id,scope,id]) { saved = self.text($0,0) }
            guard let saved, let current = try JSONSerialization.jsonObject(with:Data(saved.utf8)) as? NSArray,
                  current.isEqual(to:expected) else { throw Failure("会话已更新或有待恢复任务，请重新打开会话后再试。") }
            if let outbox {
                guard outbox.active == nil else { throw Failure("请先处理待恢复任务。") }
                try writeOutbox(outbox,id:id)
            }
            try run("UPDATE conversations SET history=?,draft=?,modified=? WHERE id=?",
                    [try json(items),draft,String(Date().timeIntervalSince1970),id])
            try write(receipt,id:id)
        }
    }

    private func readSnapshot<T>(_ work: () throws -> T) throws -> T {
        try run("BEGIN",[])
        do {
            let result = try work()
            try run("COMMIT",[])
            return result
        } catch {
            try? run("ROLLBACK",[])
            throw error
        }
    }

    private static func validateDetachedIdentity(scope: String, id: String) throws {
        guard !scope.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              !id.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              !scope.contains("\0"), !id.contains("\0") else {
            throw Failure("会话标识或作用域无效，未修改原记录")
        }
    }

    private func readDetachedState(scope: String, id: String) throws -> (state: ConversationState, pending: Bool) {
        var saved: (history: String, draft: String, pending: Bool, legacy: Bool)?
        try run("SELECT history,draft,pending,legacy FROM conversations WHERE id=? AND scope=?",[id,scope]) {
            saved = (
                self.text($0,0),
                self.text($0,1),
                sqlite3_column_int($0,2) != 0,
                sqlite3_column_int($0,3) != 0
            )
        }
        guard let saved else {
            throw Failure("未找到当前作用域下的会话，未修改原记录")
        }
        let history: [Object]
        do {
            guard let parsed = try JSONSerialization.jsonObject(with:Data(saved.history.utf8)) as? [Object] else {
                throw Failure("会话历史格式无效，未修改原记录")
            }
            history = parsed
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure("会话历史格式无效，未修改原记录")
        }
        try TaskRecovery.validate(history)
        let state = ConversationState(
            id:id,
            entries:try messages(id),
            history:history,
            draft:saved.draft,
            interrupted:saved.pending,
            legacy:saved.legacy,
            recovery:try recovery(id)
        )
        return (state,saved.pending)
    }

    /// Nonmutating snapshot read for a scoped conversation. Does not change
    /// `active`, `pending`, `draft`, `entries`, `task_recovery`, or migrate legacy rows.
    func listScopes(prefix: String) throws -> [String] {
        var scopes = [String]()
        try run("SELECT DISTINCT scope FROM conversations ORDER BY scope", []) { row in
            let value = self.text(row, 0)
            if prefix.isEmpty || value.hasPrefix(prefix) {
                scopes.append(value)
            }
        }
        return scopes
    }

    /// Losslessly clones a conversation (entries, presentation metadata, history,
    /// draft, pinned, modified, and any recovery state) from `fromScope` into a
    /// fresh conversation ID under `toScope` without modifying or deleting the source.
    func cloneConversation(fromScope: String, id: String, toScope: String, newTitle: String) throws -> String {
        try Self.validateDetachedIdentity(scope: fromScope, id: id)
        guard !toScope.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !toScope.contains("\0") else {
            throw Failure("目标会话作用域无效，未执行迁移")
        }
        let title = try Self.validateTitle(newTitle)
        return try transaction {
            var meta: (history: String, draft: String, pending: Bool, legacy: Bool, modified: Double, pinned: Bool)?
            try run("SELECT history,draft,pending,legacy,modified,pinned FROM conversations WHERE id=? AND scope=?", [id, fromScope]) {
                meta = (
                    self.text($0, 0),
                    self.text($0, 1),
                    sqlite3_column_int($0, 2) != 0,
                    sqlite3_column_int($0, 3) != 0,
                    sqlite3_column_double($0, 4),
                    sqlite3_column_int($0, 5) != 0
                )
            }
            guard let meta else {
                throw Failure("找不到原始历史会话，未执行迁移")
            }
            guard let parsed = try JSONSerialization.jsonObject(with: Data(meta.history.utf8)) as? [Object] else {
                throw Failure("历史会话上下文格式无效，未执行迁移")
            }
            try TaskRecovery.validate(parsed)

            var rawEntries = [(title: String, body: String, presentation: String)]()
            try run("SELECT title,body,COALESCE(presentation,'') FROM entries WHERE scope=? ORDER BY rowid", [id]) {
                rawEntries.append((self.text($0, 0), self.text($0, 1), self.text($0, 2)))
            }
            let existingRecovery = try recovery(id)

            let clonedID = Foundation.UUID().uuidString
            try run("""
                INSERT INTO conversations(id,scope,title,modified,pinned,active,draft,history,pending,legacy)
                VALUES(?,?,?,?,?,0,?,?,0,?)
                """, [
                    clonedID,
                    toScope,
                    title,
                    String(meta.modified),
                    meta.pinned ? "1" : "0",
                    meta.draft,
                    meta.history,
                    meta.legacy ? "1" : "0"
                ])
            for row in rawEntries {
                try run("INSERT INTO entries(scope,title,body,presentation) VALUES (?,?,?,?)",
                        [clonedID, row.title, row.body, row.presentation])
            }
            if let existingRecovery {
                try run("""
                    INSERT OR REPLACE INTO task_recovery(conversation,prompt,reason,checkpoints)
                    VALUES(?,?,?,?)
                    """, [clonedID, existingRecovery.prompt, existingRecovery.reason.rawValue, String(existingRecovery.checkpoints)])
            } else if meta.pending {
                let fallbackPrompt = rawEntries.last(where: { $0.title == "你" })?.body ?? meta.draft
                if !fallbackPrompt.isEmpty {
                    try run("""
                        INSERT OR REPLACE INTO task_recovery(conversation,prompt,reason,checkpoints)
                        VALUES(?,?,?,0)
                        """, [clonedID, fallbackPrompt, TaskRecovery.Reason.crash.rawValue])
                }
            }
            return clonedID
        }
    }

    func inspectDetached(scope: String, id: String) throws -> ConversationState {
        try Self.validateDetachedIdentity(scope:scope,id:id)
        return try readSnapshot {
            try readDetachedState(scope:scope,id:id).state
        }
    }

    /// Atomically checks out an idle, recovery-free conversation for a detached
    /// follow-up turn without changing `active`, `title`, `history`, or `draft`.
    /// Returns the existing validated `history` and preserved `draft`, all `entries`
    /// including the newly appended user prompt, `interrupted: false`, and the
    /// newly armed `task_recovery` row.
    func beginDetached(scope: String, id: String, prompt: String) throws -> ConversationState {
        try Self.validateDetachedIdentity(scope:scope,id:id)
        guard !prompt.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              !prompt.contains("\0") else {
            throw Failure("跟进消息不能为空或包含空字符，未修改原记录")
        }
        return try transaction {
            let current = try readDetachedState(scope:scope,id:id)
            guard !current.pending else {
                throw Failure("会话已有正在运行或中断待恢复的任务，未修改原记录")
            }
            guard current.state.recovery == nil else {
                throw Failure("会话存在待处理的恢复记录，请先打开原会话确认，未修改原记录")
            }
            // Detached executors have no foreground planning control. They must
            // not take over a read-only conversation with writable tools.
            var outbox: String?
            try run("SELECT state FROM chat_outbox WHERE conversation=?",[id]) { outbox = self.text($0,0) }
            if let outbox {
                let box = try JSONDecoder().decode(ChatOutbox.self,from:Data(outbox.utf8))
                if box.sideQuestion == true { throw Failure("旁支为只读会话，请在原会话中追问。") }
                if box.plan?.active == true { throw Failure("会话处于只读规划模式，请先在原会话中退出规划。") }
            }
            let modified = String(Date().timeIntervalSince1970)
            try run("""
                UPDATE conversations SET modified=?,turn_end=NULL,pending=1
                WHERE id=? AND scope=? AND pending=0
                AND NOT EXISTS(SELECT 1 FROM task_recovery WHERE conversation=?)
                """,[modified,id,scope,id])
            guard sqlite3_changes(db) == 1 else {
                throw Failure("会话状态已变化或存在冲突，未修改原记录")
            }
            try markPrompt(id,prompt:prompt,planning:false)
            try write(Entry("你",prompt),id:id)
            try run("""
                INSERT INTO task_recovery(conversation,prompt,reason,checkpoints)
                VALUES(?,?,?,0)
                """,[id,prompt,TaskRecovery.Reason.crash.rawValue])
            let updatedEntries = try messages(id)
            let armedRecovery = try recovery(id)
            return ConversationState(
                id:id,
                entries:updatedEntries,
                history:current.state.history,
                draft:current.state.draft,
                interrupted:false,
                legacy:current.state.legacy,
                recovery:armedRecovery
            )
        }
    }
}
#endif

#if canImport(SQLite3)
extension Journal {
    // Store only the changed suffix at each boundary. A compaction/clear may
    // replace every item, in which case this starts a new independent chain.
    private struct Point {
        let position: Int
        let history: [Object]
        let prompt: String?
        let planning: Bool
    }

    private func point(_ id: String, through position: Int) throws -> Point? {
        var rows = [(Int,Int,String,String?,Bool)]()
        try run("""
            SELECT position,shared,tail,prompt,planning FROM chat_points
            WHERE conversation=? AND position<=? ORDER BY position DESC
            """,[id,String(position)]) { row in
            guard rows.last?.1 != 0 else { return }
            rows.append((Int(sqlite3_column_int(row,0)),Int(sqlite3_column_int(row,1)),self.text(row,2),
                         sqlite3_column_type(row,3) == SQLITE_NULL ? nil : self.text(row,3),
                         sqlite3_column_int(row,4) != 0))
        }
        guard let latest = rows.first else { return nil }
        var items = [Object]()
        for (_,shared,tail,_,_) in rows.reversed() {
            guard shared >= 0, shared <= items.count,
                  let rest = try JSONSerialization.jsonObject(with:Data(tail.utf8)) as? [Object] else {
                throw Failure("历史轮次边界损坏，未修改会话。")
            }
            items.removeLast(items.count - shared)
            items += rest
        }
        try TaskRecovery.validate(items)
        return Point(position:latest.0,history:items,prompt:latest.3,planning:latest.4)
    }

    private func mark(_ id: String, position: Int, history: [Object], prompt: String?, planning: Bool) throws {
        let previous = try point(id,through:position - 1)?.history ?? []
        let shared = zip(previous,history).prefix { ($0 as NSDictionary).isEqual(to:$1) }.count
        try run("""
            INSERT INTO chat_points(conversation,position,shared,tail,prompt,planning)
            VALUES(?,?,?,?,NULLIF(?,''),?)
            """,[id,String(position),String(shared),try json(Array(history.dropFirst(shared))),prompt ?? "",planning ? "1" : "0"])
    }

    private func markPrompt(_ id: String, prompt: String, planning: Bool) throws {
        var payload = "", position = 0
        try run("SELECT history,(SELECT COUNT(*) FROM entries WHERE scope=?) FROM conversations WHERE id=?",[id,id]) {
            payload = self.text($0,0)
            position = Int(sqlite3_column_int($0,1))
        }
        guard let items = try JSONSerialization.jsonObject(with:Data(payload.utf8)) as? [Object] else {
            throw Failure("无法记录本轮上下文。")
        }
        try mark(id,position:position,history:items,prompt:prompt,planning:planning)
    }

    private func markReply(_ id: String, history: [Object], planning: Bool) throws {
        var position: Int?
        try run("""
            SELECT COUNT(*)-1 FROM entries WHERE scope=?
            AND rowid <= (SELECT MAX(rowid) FROM entries WHERE scope=? AND title='Sauger')
            AND EXISTS(SELECT 1 FROM conversations WHERE id=? AND pending=1)
            """,[id,id,id]) { position = Int(sqlite3_column_int($0,0)) }
        guard let position, position >= 0 else { return }
        var current = false
        try run("SELECT position,prompt FROM chat_points WHERE conversation=? ORDER BY position DESC LIMIT 1",[id]) {
            current = sqlite3_column_int($0,0) < position && sqlite3_column_type($0,1) != SQLITE_NULL
        }
        if current { try mark(id,position:position,history:history,prompt:nil,planning:planning) }
    }

    private func branchBox(scope: String, id: String) throws -> ChatOutbox {
        var payload: String?
        try run("SELECT state FROM chat_outbox WHERE conversation=?",[id]) { payload = self.text($0,0) }
        guard let payload else { return ChatOutbox(scope:scope,conversation:id) }
        let box = try JSONDecoder().decode(ChatOutbox.self,from:Data(payload.utf8))
        guard box.scope == scope, box.conversation == id else { throw Failure("队列和会话不匹配。") }
        return box
    }

    /// During streaming the visible assistant text may still precede tool
    /// calls. Offer only committed positions, including the previous reply
    /// while a new turn is still preparing its first workspace snapshot.
    func completedReplies(id: String, entries: [Entry], unfinished: Bool) throws -> Set<Int> {
        var first = entries.count, replies = Set<Int>()
        try run("SELECT position,prompt IS NULL FROM chat_points WHERE conversation=?",[id]) { row in
            let position = Int(sqlite3_column_int(row,0))
            first = min(first,position)
            if sqlite3_column_int(row,1) == 1, entries.indices.contains(position), entries[position].title == "Sauger" {
                replies.insert(position)
            }
        }
        if first > 0 {
            replies.formUnion(ChatBranch.replyIndices(Array(entries.prefix(first)),unfinished:unfinished && first == entries.count))
        }
        return replies
    }

    /// No restore(), activation change, recovery, grants, automation, draft or
    /// queued inputs are inherited. A running source remains checked out.
    func branch(scope: String, id: String, replyAt index: Int?, expected: [Entry], title: String) throws -> String {
        try Self.validateDetachedIdentity(scope:scope,id:id)
        return try transaction {
            let source = try readDetachedState(scope:scope,id:id)
            let state = source.state
            let box = try branchBox(scope:scope,id:id)
            var planning = false, legacy = false
            let items: [Object]
            if let index {
                guard expected.indices.contains(index), state.entries.indices.contains(index),
                      ChatBranch.matches(Array(expected[...index]),Array(state.entries[...index])) else {
                    throw Failure("历史回复已变化，请刷新后重试。")
                }
                let point = try point(id,through:index)
                if let point, point.position == index, point.prompt == nil, state.entries[index].title == "Sauger" {
                    items = point.history
                    planning = point.planning
                } else {
                    guard point == nil, ChatBranch.replyIndices(state.entries,unfinished:source.pending).contains(index)
                    else { throw Failure("只能从已完成的回复创建分支。") }
                    items = ChatBranch.visibleHistory(state.entries[...index])
                    legacy = true
                }
                planning = planning || box.plan?.active == true
            } else {
                items = ChatBranch.sideHistory(state,pending:source.pending)
            }
            try TaskRecovery.validate(items)
            let newID = try insert(scope:scope,title:Self.validateTitle(title),activate:false)
            try run("UPDATE conversations SET history=?,legacy=? WHERE id=?",[try json(items),legacy ? "1" : "0",newID])
            if let index {
                try run("""
                    INSERT INTO entries(scope,title,body,presentation)
                    SELECT ?,title,body,presentation FROM entries WHERE scope=? ORDER BY rowid LIMIT ?
                    """,[newID,id,String(index + 1)])
                try run("""
                    INSERT INTO chat_points(conversation,position,shared,tail,prompt,planning)
                    SELECT ?,position,shared,tail,prompt,planning FROM chat_points WHERE conversation=? AND position<=?
                    """,[newID,id,String(index)])
            }
            var next = ChatOutbox(scope:scope,conversation:newID)
            if planning { next.plan = ChatPlan() }
            if index == nil || box.sideQuestion == true { next.sideQuestion = true }
            try writeOutbox(next.nextRevision(),id:newID)
            return newID
        }
    }

    func prepareRewind(scope: String, id: String, position: Int, expected: [Entry], revision: Int) throws -> ChatRewind {
        try readSnapshot {
            let source = try readDetachedState(scope:scope,id:id)
            let entries = source.state.entries
            let box = try branchBox(scope:scope,id:id)
            guard !source.pending, source.state.recovery == nil, box.revision == revision,
                  box.occupied.isEmpty, box.waiting.isEmpty, box.draftFiles.isEmpty, box.draftSkills.isEmpty,
                  source.state.draft.isEmpty, ChatBranch.matches(expected,entries),
                  entries.indices.contains(position), ChatBranch.isPrompt(entries[position]) else {
                throw Failure("会话已变化或有未处理的任务、队列或草稿，请先处理后再回退。")
            }
            let saved = try point(id,through:position)
            let exact = saved?.position == position ? saved : nil
            let snapshotIDs = entries[position...].filter { $0.title == PatchSummary.turnTitle && !$0.files.isEmpty }.map(\.text)
            return ChatRewind(scope:scope,conversation:id,position:position,entries:entries,
                draft:exact?.prompt ?? entries[position].text,revision:revision,
                expectedHistory:source.state.history,
                history:exact?.history ?? ChatBranch.visibleHistory(entries[..<position]),
                legacy:exact == nil,planning:exact?.planning == true || box.plan?.active == true,snapshotIDs:snapshotIDs)
        }
    }

    /// Install files under the same exclusive journal transaction. TurnUndo
    /// retains the originals until SQLite commits and rolls back on failure.
    func rewind(_ request: ChatRewind, files: TurnUndo? = nil) throws {
        let id = request.conversation
        try run("BEGIN IMMEDIATE",[])
        do {
            let source = try readDetachedState(scope:request.scope,id:id)
            let box = try branchBox(scope:request.scope,id:id)
            guard !source.pending, source.state.recovery == nil, source.state.draft.isEmpty,
                  (source.state.history as NSArray).isEqual(to:request.expectedHistory),
                  box.revision == request.revision, ChatBranch.matches(request.entries,source.state.entries),
                  request.entries.indices.contains(request.position), ChatBranch.isPrompt(request.entries[request.position])
            else { throw Failure("会话已变化，未回退。") }
            try TaskRecovery.validate(request.history)
            if let files {
                guard !request.snapshotIDs.isEmpty, files.conversation == id, files.rangeIDs == request.snapshotIDs,
                      box.sideQuestion != true, box.plan?.active != true else { throw Failure("恢复范围与会话不匹配。") }
                var busy = false
                try run("SELECT 1 FROM conversations WHERE scope=? AND pending=1 LIMIT 1",[request.scope]) { _ in busy = true }
                guard !busy else { throw Failure("项目中有会话正在执行，请稍后重试。") }
            }
            try run("DELETE FROM entries WHERE rowid IN (SELECT rowid FROM entries WHERE scope=? ORDER BY rowid LIMIT -1 OFFSET ?)",
                    [id,String(request.position)])
            try run("DELETE FROM chat_points WHERE conversation=? AND position>=?",[id,String(request.position)])
            try run("UPDATE conversations SET history=?,draft=?,turn_end=NULL,modified=?,legacy=? WHERE id=?",
                    [try json(request.history),request.draft,String(Date().timeIntervalSince1970),request.legacy ? "1" : "0",id])
            var next = ChatOutbox(scope:request.scope,conversation:id)
            next.revision = box.revision
            next.sideQuestion = box.sideQuestion
            if request.planning { next.plan = ChatPlan() }
            try writeOutbox(next.nextRevision(),id:id)
            if let files {
                try files.apply { try self.run("COMMIT",[]) }
            } else {
                try run("COMMIT",[])
            }
        } catch {
            try? run("ROLLBACK",[])
            throw error
        }
    }
}
#endif
