import Foundation
import Security
import SQLite3

enum Vault {
    static func query(_ endpoint: URL) -> [String:Any] {
        [kSecClass as String:kSecClassGenericPassword,
         kSecAttrService as String:"Sauger.Relay",
         kSecAttrAccount as String:endpoint.absoluteString]
    }

    static func read(_ endpoint: URL) throws -> String {
        var attrs = query(endpoint)
        attrs[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attrs as CFDictionary,&result)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = result as? Data else {
            throw Failure("钥匙串读取失败 \(status)")
        }
        return String(decoding:data,as:UTF8.self)
    }

    static func save(_ key: String, for endpoint: URL) throws {
        let match = query(endpoint)
        let attrs: [String:Any] = [
            kSecValueData as String:Data(key.utf8),
            kSecAttrAccessible as String:kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(match as CFDictionary,attrs as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(match.merging(attrs) { _,new in new } as CFDictionary,nil)
        }
        guard status == errSecSuccess else { throw Failure("钥匙串保存失败 \(status)") }
    }

    static func remove(_ endpoint: URL) throws {
        let code = SecItemDelete(query(endpoint) as CFDictionary)
        guard code == errSecSuccess || code == errSecItemNotFound else { throw Failure("密钥删除失败") }
    }
}

struct Entry: Identifiable {
    let id = UUID()
    let title: String
    let text: String
    init(_ title: String, _ text: String) { self.title = title; self.text = text }
}

// Persist only the visible conversation, never the API key or raw response payloads.
final class Journal {
    private var db: OpaquePointer?
    private let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init() throws {
        let dir = try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
        var handle: OpaquePointer?
        guard sqlite3_open(dir.appendingPathComponent("activity.sqlite").path,&handle) == SQLITE_OK else {
            sqlite3_close(handle)
            throw Failure("无法打开本地记录")
        }
        db = handle
        try run("CREATE TABLE IF NOT EXISTS entries (scope TEXT, title TEXT, body TEXT)",[])
    }

    deinit { sqlite3_close(db) }

    private func run(_ sql: String, _ args: [String], row: ((OpaquePointer) -> Void)? = nil) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil) == SQLITE_OK, let stmt else {
            throw Failure("本地记录查询失败")
        }
        defer { sqlite3_finalize(stmt) }
        for (i,arg) in args.enumerated() {
            guard sqlite3_bind_text(stmt,Int32(i+1),arg,-1,copy) == SQLITE_OK else { throw Failure("记录参数无效") }
        }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: row?(stmt)
            case SQLITE_DONE: return
            default: throw Failure("本地记录读写失败")
            }
        }
    }

    func write(_ entry: Entry, scope: String) throws {
        try run("INSERT INTO entries VALUES (?,?,?)",[scope,entry.title,entry.text])
    }

    func load(_ scope: String) throws -> [Entry] {
        var rows: [Entry] = []
        try run("SELECT title,body FROM entries WHERE scope=? ORDER BY rowid DESC LIMIT 80",[scope]) { stmt in
            rows.append(Entry(String(cString:sqlite3_column_text(stmt,0)),String(cString:sqlite3_column_text(stmt,1))))
        }
        return rows.reversed()
    }

    func clear(_ scope: String) throws { try run("DELETE FROM entries WHERE scope=?",[scope]) }
}
