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

struct Conversation: Identifiable, Equatable {
    let id: String
    let title: String
    let modified: Date
    let pinned: Bool
    let count: Int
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
        try run("CREATE INDEX IF NOT EXISTS conversation_scope ON conversations(scope)",[])
        // Store the request separately from the editable composer. Neither
        // attachments nor tool parameters are copied into this table.
        try run("""
            CREATE TABLE IF NOT EXISTS task_recovery(
                conversation TEXT PRIMARY KEY, prompt TEXT NOT NULL,
                reason TEXT NOT NULL, checkpoints INTEGER NOT NULL DEFAULT 0)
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

    private func insert(scope: String, title: String) throws -> String {
        let id = Foundation.UUID().uuidString
        try run("UPDATE conversations SET active=0 WHERE scope=?",[scope])
        try run("INSERT INTO conversations(id,scope,title,modified,active) VALUES(?,?,?,?,1)",
                [id,scope,title,String(Date().timeIntervalSince1970)])
        return id
    }

    func create(scope: String) throws -> String {
        try transaction { try insert(scope:scope,title:"新会话") }
    }

    func list(scope: String) throws -> [Conversation] {
        var rows = [Conversation]()
        try run("""
            SELECT id,title,modified,pinned,(SELECT COUNT(*) FROM entries WHERE scope=c.id)
            FROM conversations c WHERE scope=? ORDER BY pinned DESC,modified DESC,rowid DESC
            """,[scope]) { row in
            rows.append(Conversation(id:self.text(row,0),title:self.text(row,1),
                         modified:Date(timeIntervalSince1970:sqlite3_column_double(row,2)),
                         pinned:sqlite3_column_int(row,3) != 0,count:Int(sqlite3_column_int(row,4))))
        }
        return rows
    }

    func restore(scope: String, id requested: String? = nil) throws -> ConversationState {
        try transaction {
            var id = requested ?? ""
            if requested == nil {
                try run("SELECT id FROM conversations WHERE scope=? ORDER BY active DESC,modified DESC LIMIT 1",[scope]) {
                    id = self.text($0,0)
                }
                if id.isEmpty {
                    // v0.5 stored visible rows only, without call IDs or raw Responses items.
                    let old = try messages(scope)
                    id = try insert(scope:scope,title:old.isEmpty ? "新会话" : "历史会话")
                    if !old.isEmpty {
                        let turns: [Object] = old.compactMap { entry in
                            guard ["你","Sauger"].contains(entry.title) else { return nil }
                            return ["role":entry.title == "你" ? "user" : "assistant","content":entry.text]
                        }
                        try run("UPDATE entries SET scope=? WHERE scope=?",[id,scope])
                        try run("UPDATE conversations SET history=?,legacy=1 WHERE id=?",[try json(turns),id])
                    }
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

    func write(_ entry: Entry, id: String) throws {
        let data = try JSONEncoder().encode(Presentation(kind:entry.kind,failure:entry.failure,reasoningTokens:entry.reasoningTokens,
                                                        date:entry.created,command:entry.command,files:entry.files,thinkingSeconds:entry.thinkingSeconds))
        try run("INSERT INTO entries(scope,title,body,presentation) VALUES (?,?,?,?)",[id,entry.title,entry.text,String(decoding:data,as:UTF8.self)])
    }

    func saveDraft(_ draft: String,id: String) throws {
        try run("UPDATE conversations SET draft=? WHERE id=?",[draft,id])
    }

    func begin(_ prompt: String,id: String) throws {
        try transaction {
            let title = String(prompt.split(whereSeparator:\.isWhitespace).joined(separator:" ").prefix(40))
            try run("""
                UPDATE conversations SET title=CASE WHEN title='新会话' AND history='[]' THEN ? ELSE title END,
                modified=?,pending=1,draft=? WHERE id=? AND pending=0
                """,[title,String(Date().timeIntervalSince1970),prompt,id])
            guard sqlite3_changes(db) == 1 else { throw Failure("会话不存在或已有任务正在运行") }
            try write(Entry("你",prompt),id:id)
            try run("""
                INSERT OR REPLACE INTO task_recovery(conversation,prompt,reason,checkpoints)
                VALUES(?,?,?,0)
                """,[id,prompt,TaskRecovery.Reason.crash.rawValue])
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
            try run("UPDATE conversations SET modified=?,draft=?,pending=0 WHERE id=? AND pending=1",
                    [String(Date().timeIntervalSince1970),draft,id])
            if sqlite3_changes(db) == 1 {
                try run("UPDATE task_recovery SET reason=? WHERE conversation=?",[reason.rawValue,id])
            }
            // Deliberately leave the previous fully acknowledged history intact.
            return try recovery(id)
        }
    }

    func dismissRecovery(id: String) throws {
        try run("""
            DELETE FROM task_recovery WHERE conversation=?
            AND NOT EXISTS(SELECT 1 FROM conversations WHERE id=? AND pending=1)
            """,[id,id])
    }

    func checkpoint(_ history: [Object],id: String,finished: Bool,draft: String = "") throws {
        try TaskRecovery.validate(history)
        let payload = try json(history)
        try transaction {
            if finished {
                // Updating idle history (manual compression or undo) must
                // not accidentally dismiss an interrupted task.
                try run("""
                    DELETE FROM task_recovery WHERE conversation=?
                    AND EXISTS(SELECT 1 FROM conversations WHERE id=? AND pending=1)
                    """,[id,id])
                try run("UPDATE conversations SET history=?,modified=?,draft=?,pending=0 WHERE id=?",
                        [payload,String(Date().timeIntervalSince1970),draft,id])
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
            try run("DELETE FROM task_recovery WHERE conversation=?",[id])
            try run("DELETE FROM entries WHERE scope=?",[id])
            try run("DELETE FROM conversations WHERE id=?",[id])
        }
    }

    func clear(_ id: String) throws {
        try transaction {
            try run("DELETE FROM task_recovery WHERE conversation=?",[id])
            try run("DELETE FROM entries WHERE scope=?",[id])
            try run("UPDATE conversations SET history='[]',draft='',pending=0,legacy=0 WHERE id=?",[id])
        }
    }
}
#endif
