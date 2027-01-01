import Foundation

/// Each file is committed atomically. Transactions serialize compound edits.
final class BotStore: @unchecked Sendable {
    static let shared = BotStore()
    private static let lock = NSRecursiveLock()
    private let directory: URL?
    init(directory: URL? = nil) { self.directory = directory }

    func transaction<T>(_ body: () throws -> T) rethrows -> T {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return try body()
    }

    private func file(_ key:String) throws -> URL {
        guard !key.isEmpty, key.utf8.count <= 180, !key.hasPrefix("."),
              key.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || [45,46,95].contains($0) }) else { throw Failure("Bot 存储键无效") }
        let fm = FileManager.default
        let base = try directory ?? fm.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
        var dir = base.appendingPathComponent("SaugerBots",isDirectory:true)
        try fm.createDirectory(at:dir,withIntermediateDirectories:true)
        guard try fm.attributesOfItem(atPath:dir.path)[.type] as? FileAttributeType == .typeDirectory else { throw Failure("Bot 目录无效") }
        #if os(iOS)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
        #endif
        return dir.appendingPathComponent(key + ".json")
    }

    func load<T:Decodable>(_ key:String,as:T.Type) throws -> T? {
        try transaction {
            let path = try file(key)
            guard FileManager.default.fileExists(atPath:path.path) else { return nil }
            let attrs = try FileManager.default.attributesOfItem(atPath:path.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  let bytes = attrs[.size] as? NSNumber, bytes.intValue <= 64<<20 else { throw Failure("Bot 数据文件不可用") }
            return try JSONDecoder().decode(T.self,from:Data(contentsOf:path))
        }
    }

    func save<T:Encodable>(_ value:T,for key:String) throws {
        try transaction {
            let data = try JSONEncoder().encode(value)
            guard data.count <= 64<<20 else { throw Failure("Bot 数据超过 64 MiB，请先清理历史") }
            try data.write(to:file(key),options:.atomic)
        }
    }

    func remove(_ key:String) throws {
        try transaction {
            let path = try file(key)
            if FileManager.default.fileExists(atPath:path.path) { try FileManager.default.removeItem(at:path) }
        }
    }

    func bots() throws -> [BotIdentity] { try load("bots",as:[BotIdentity].self) ?? [] }
    func upsert(_ bot:BotIdentity) throws {
        try transaction {
            var all = try bots()
            let checked = try bot.validated(among:all)
            if let i = all.firstIndex(where:{$0.id == bot.id}) { all[i] = checked }
            else { all.append(checked) }
            try save(all,for:"bots")
        }
    }
    func deleteBot(_ id:String) throws {
        try transaction {
            let all = try bots()
            guard all.contains(where:{$0.id == id}) else { return }
            try save(all.filter { $0.id != id },for:"bots")
            try BotWake(store:self).remove(botID:id)
            try BotMailbox.erase(botID:id,store:self)
            try BotConnectors.clear(botID:id,store:self)
            try remove("local-builds-" + id)
            try remove("patrol-" + id)
            for prefix in ["upkeep.","github-monitor.","workers-","schedules-","policy-","policy-v2-","prefs-","binding-","legacy-migrated-"] {
                try remove(prefix + id)
            }
            try BotDocuments(botID:id,directory:directory).erase()
            try? BotFiles(botID:id,directory:directory).erase()
        }
    }
}
