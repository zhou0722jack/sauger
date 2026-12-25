#if canImport(SQLite3)
import Foundation
import SQLite3
#if canImport(Darwin)
import Darwin
#endif

/// Project databases never share a connection with Sauger's private journal.
struct DatabaseStore: Sendable {
    let root: URL
    private static let extensions = ["sqlite","sqlite3","db","db3"]

    struct Result: Sendable {
        var columns: [String] = []
        var rows: [[String]] = []
        var truncated = false
        var writes: Int?
    }

    struct Write: Identifiable, Sendable {
        let id = Foundation.UUID()
        let path: String
        let sql: String
        fileprivate let version: String
    }

    enum Execution: Sendable {
        case rows(Result)
        case confirm(Write)
    }

    private func workspace() throws -> Workspace {
        guard root.isFileURL,
              try FileManager.default.attributesOfItem(atPath:root.path)[.type] as? FileAttributeType == .typeDirectory
        else { throw Failure("项目目录已改变，请重新打开") }
        return try Workspace(root)
    }

    func databases() throws -> [String] {
        let ws = try workspace()
        var folders = ["."], files = [String]()
        while let folder = folders.popLast() {
            try Task.checkCancellation()
            for key in try ws.list(folder) {
                if key.hasSuffix("/") {
                    folders.append(String(key.dropLast()))
                } else if Self.supported(key) {
                    files.append(key)
                }
            }
        }
        return files.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private static func supported(_ path: String) -> Bool {
        extensions.contains((path as NSString).pathExtension.lowercased()) &&
        path.rangeOfCharacter(from:.controlCharacters) == nil
    }

    // SQLite derives these paths internally. Check them before opening a handle,
    // including the case of a dangling symlink or an imported hard-linked file.
    private func validate(_ path: String, creating: Bool = false) throws -> (URL,String) {
        guard Self.supported(path) else { throw Failure("请选择项目内的 .sqlite、.sqlite3、.db 或 .db3 文件") }
        let ws = try workspace()
        let fm = FileManager.default
        let url = try ws.url(path)
        var version = [url.path]
        for suffix in ["","-wal","-shm","-journal"] {
            let file = try ws.url(path + suffix)
            guard fm.fileExists(atPath:file.path) else {
                if suffix.isEmpty && !creating { throw Failure("数据库文件不存在") }
                continue
            }
            guard !creating else { throw Failure("同名数据库或日志文件已存在") }
            let attr = try fm.attributesOfItem(atPath:file.path)
            guard attr[.type] as? FileAttributeType == .typeRegular,
                  (attr[.referenceCount] as? NSNumber)?.intValue ?? 1 == 1
            else { throw Failure("数据库及其日志必须是未链接的普通文件") }
            // Shared memory is volatile even on a read-only query.
            if suffix != "-shm" {
                version.append(suffix + String(describing:attr[.systemFileNumber]) +
                    String(describing:attr[.size]) + String(describing:(attr[.modificationDate] as? Date)?.timeIntervalSince1970))
            }
        }
        return (url,version.joined(separator:"|"))
    }

    @discardableResult
    func create(_ raw: String) throws -> String {
        var name = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/"), !name.hasPrefix("."), !name.hasSuffix(".")
        else { throw Failure("请填写项目根目录中的数据库名称") }
        if (name as NSString).pathExtension.isEmpty { name += ".sqlite" }
        let (url,_) = try validate(name,creating:true)
        // Build a real empty database privately, then move without overwriting.
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:temp,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:temp) }
        let dbFile = temp.appendingPathComponent("new.sqlite")
        try connect(dbFile,write:true,create:true) { db in
            try trusted(db,"PRAGMA user_version=0")
        }
        _ = try validate(name,creating:true)
        try fm.moveItem(at:dbFile,to:url)
        return name
    }

    func objects(_ path: String) throws -> Result {
        try read(path,sql:"SELECT name, type, sql FROM sqlite_master WHERE type IN ('table','view') AND name NOT LIKE 'sqlite_%' ORDER BY type, name")
    }

    func schema(_ path: String, name: String) throws -> Result {
        try read(path,sql:"PRAGMA table_info(\(quoted(name)))")
    }

    func browse(_ path: String, name: String, page: Int) throws -> Result {
        guard (0...1_000_000).contains(page) else { throw Failure("页码无效") }
        return try read(path,sql:"SELECT * FROM \(quoted(name)) LIMIT 100 OFFSET \(page * 100)")
    }

    private func quoted(_ name: String) -> String {
        "\"" + name.replacingOccurrences(of:"\"",with:"\"\"") + "\""
    }

    private func read(_ path: String, sql: String) throws -> Result {
        guard case .rows(let rows) = try execute(path,sql:sql) else { throw Failure("当前操作仅允许读取") }
        return rows
    }

    func execute(_ path: String, sql: String) throws -> Execution {
        let (url,_) = try validate(path)
        let result = try connect(url,write:false) { db in
            try statement(db,sql:sql,authorized:false)
        }
        if let result { return .rows(result) }
        return .confirm(Write(path:path,sql:sql,version:try validate(path).1))
    }

    // Execute only the exact SQL displayed to the user, against the same file.
    func confirm(_ write: Write) throws -> Result {
        let (url,version) = try validate(write.path)
        guard write.version == version else { throw Failure("数据库已改变，请重新检查 SQL") }
        return try connect(url,write:true) { db in
            try trusted(db,"BEGIN IMMEDIATE")
            do {
                guard let result = try statement(db,sql:write.sql,authorized:true) else {
                    throw Failure("操作未执行")
                }
                try Task.checkCancellation()
                try trusted(db,"COMMIT")
                return result
            } catch {
                try? trusted(db,"ROLLBACK")
                throw error
            }
        }
    }

    private func connect<T>(_ file: URL, write: Bool, create: Bool = false,
                            body: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        var flags = write ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY
        flags |= SQLITE_OPEN_NOFOLLOW
        if create { flags |= SQLITE_OPEN_CREATE }
        // Foundation may normalize /private/var back to /var. Give SQLite
        // the actual POSIX path while keeping NOFOLLOW on the database.
        #if canImport(Darwin)
        guard let parent = realpath(file.deletingLastPathComponent().path,nil) else {
            throw Failure("无法定位数据库目录")
        }
        defer { free(parent) }
        let location = String(cString:parent) + "/" + file.lastPathComponent
        #else
        let location = file.path
        #endif
        let status = sqlite3_open_v2(location,&handle,flags,nil)
        defer { sqlite3_close_v2(handle) }
        guard status == SQLITE_OK, let db = handle else {
            throw Failure("无法打开项目数据库（SQLite \(status)，系统 \(sqlite3_system_errno(handle))），请检查格式和权限")
        }
        sqlite3_busy_timeout(db,1200)
        sqlite3_limit(db,SQLITE_LIMIT_ATTACHED,0)
        sqlite3_limit(db,SQLITE_LIMIT_LENGTH,8 << 20)
        sqlite3_limit(db,SQLITE_LIMIT_SQL_LENGTH,64 << 10)
        sqlite3_limit(db,SQLITE_LIMIT_COLUMN,512)
        sqlite3_limit(db,SQLITE_LIMIT_VARIABLE_NUMBER,128)
        try trusted(db,"PRAGMA trusted_schema=OFF; PRAGMA foreign_keys=ON; PRAGMA temp_store=MEMORY")
        return try body(db)
    }

    private func trusted(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db,sql,nil,nil,nil) == SQLITE_OK else { throw failure(db) }
    }

    private func failure(_ db: OpaquePointer) -> Failure {
        switch sqlite3_errcode(db) {
        case SQLITE_AUTH: return Failure("已禁止附加数据库、扩展、外部文件及配置操作")
        case SQLITE_INTERRUPT: return Failure("查询超时或已取消，请缩小查询范围")
        case SQLITE_BUSY, SQLITE_LOCKED: return Failure("数据库正在被其他任务使用")
        case SQLITE_NOTADB: return Failure("文件不是可读的 SQLite 数据库")
        default: return Failure("SQLite · " + String(cString:sqlite3_errmsg(db)))
        }
    }

    private func statement(_ db: OpaquePointer, sql: String, authorized: Bool) throws -> Result? {
        guard !sql.contains("\0"), sql.utf8.count <= 65536 else { throw Failure("SQL 无效或超过 64 KiB") }
        guard sqlite3_set_authorizer(db,{ _,action,arg,detail,_,_ in
            switch action {
            case SQLITE_READ, SQLITE_SELECT, SQLITE_RECURSIVE, SQLITE_INSERT, SQLITE_DELETE,
                 SQLITE_UPDATE, SQLITE_CREATE_TABLE, SQLITE_DROP_TABLE, SQLITE_ALTER_TABLE,
                 SQLITE_CREATE_INDEX, SQLITE_DROP_INDEX, SQLITE_CREATE_VIEW, SQLITE_DROP_VIEW,
                 SQLITE_REINDEX:
                return SQLITE_OK
            case SQLITE_PRAGMA:
                let key = arg.map { String(cString:$0).lowercased() } ?? ""
                return ["table_info","table_xinfo","index_list","index_info","foreign_key_list"].contains(key) ? SQLITE_OK : SQLITE_DENY
            case SQLITE_FUNCTION:
                let key = detail.map { String(cString:$0).lowercased() } ?? ""
                return ["load_extension","readfile","writefile","fts3_tokenizer","edit","eval","shell"].contains(key) ? SQLITE_DENY : SQLITE_OK
            default: return SQLITE_DENY
            }
        },nil) == SQLITE_OK else { throw Failure("无法设置数据库权限") }
        defer { sqlite3_set_authorizer(db,nil,nil) }
        var deadline = ProcessInfo.processInfo.systemUptime + 4
        return try withUnsafeMutablePointer(to:&deadline) { clock in
            sqlite3_progress_handler(db,1000,{ pointer in
                guard let pointer else { return 1 }
                return Task.isCancelled || ProcessInfo.processInfo.systemUptime > pointer.load(as:Double.self) ? 1 : 0
            },clock)
            defer { sqlite3_progress_handler(db,0,nil,nil) }
            var prepared: OpaquePointer?
            defer { sqlite3_finalize(prepared) }
            try sql.withCString { buffer in
                var tail: UnsafePointer<CChar>?
                guard sqlite3_prepare_v2(db,buffer,-1,&prepared,&tail) == SQLITE_OK else { throw failure(db) }
                guard let tail, String(cString:tail).trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
                    throw Failure("每次只允许执行一条 SQL 语句")
                }
            }
            guard let stmt = prepared else { throw Failure("请输入 SQL 语句") }
            guard sqlite3_bind_parameter_count(stmt) == 0 else { throw Failure("请用明确的值替代绑定参数") }
            let writes = sqlite3_stmt_readonly(stmt) == 0
            if writes && !authorized { return nil }
            guard writes == authorized else { throw Failure("语句类型已改变，请重新确认") }
            var result = Result()
            let columns = 0..<sqlite3_column_count(stmt)
            result.columns = columns.map { String(cString:sqlite3_column_name(stmt,$0)) }
            var remaining = 256 * 1024
            while true {
                try Task.checkCancellation()
                switch sqlite3_step(stmt) {
                case SQLITE_DONE:
                    if writes { result.writes = Int(sqlite3_changes(db)) }
                    return result
                case SQLITE_ROW:
                    if result.rows.count >= 200 || remaining <= 0 {
                        result.truncated = true
                        if !writes { return result }
                        continue
                    }
                    var values = [String]()
                    for index in columns {
                        let value: String
                        switch sqlite3_column_type(stmt,index) {
                        case SQLITE_NULL: value = "NULL"
                        case SQLITE_BLOB: value = "BLOB · \(sqlite3_column_bytes(stmt,index)) B"
                        default:
                            guard let bytes = sqlite3_column_text(stmt,index) else { throw failure(db) }
                            let n = Int(sqlite3_column_bytes(stmt,index))
                            let shown = min(n,2048)
                            value = String(decoding:UnsafeBufferPointer(start:bytes,count:shown),as:UTF8.self) + (shown < n ? "…" : "")
                            if shown < n { result.truncated = true }
                        }
                        remaining -= value.utf8.count + 1
                        if remaining < 0 { result.truncated = true; break }
                        values.append(value)
                    }
                    if values.count == result.columns.count { result.rows.append(values) }
                default: throw failure(db)
                }
            }
        }
    }
}
#endif
