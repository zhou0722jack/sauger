import Foundation

struct UsageKey: Codable, Hashable {
    let endpoint: String
    let model: String
}

struct TokenPrices: Codable, Equatable {
    enum Currency: String, Codable, CaseIterable { case USD, CNY }
    let currency: Currency
    let input: Decimal
    let cached: Decimal
    let output: Decimal

    init(currency: Currency, input: Decimal, cached: Decimal, output: Decimal) throws {
        guard [input,cached,output].allSatisfy({ !$0.isNaN && $0 >= 0 && $0 <= 1_000_000_000 }) else {
            throw Failure("请填写有效的非负单价")
        }
        self.currency = currency
        self.input = input
        self.cached = cached
        self.output = output
    }

    func estimate(_ counts: UsageTotals) -> Decimal? {
        guard counts.requests > counts.missing else { return nil }
        // Missing cache details may not be interpreted as a cache miss.
        guard counts.unknownCache == 0 || input == cached else { return nil }
        let regular = Decimal(counts.input - counts.cached) * input
        let hit = Decimal(counts.cached) * cached
        return (regular + hit + Decimal(counts.output) * output) / 1_000_000
    }
}

struct UsageTotals: Codable, Equatable {
    var requests = 0
    var missing = 0
    var input = 0
    var output = 0
    var cached = 0
    var reasoning = 0
    var unknownCache = 0
    var unknownReasoning = 0

    mutating func add(_ usage: TokenUsage?, cached hits: Int?) {
        requests += 1
        // Bound untrusted counters before accumulating them.
        guard let usage, usage.input <= 1_000_000_000, usage.output <= 1_000_000_000 else {
            missing += 1
            return
        }
        input += usage.input
        output += usage.output
        if let hits, (0...usage.input).contains(hits) { cached += hits }
        else if usage.input > 0 { unknownCache += 1 }
        if let count = usage.reasoning, (0...usage.output).contains(count) { reasoning += count }
        else if usage.output > 0 { unknownReasoning += 1 }
    }

    mutating func combine(_ other: Self) {
        requests += other.requests
        missing += other.missing
        input += other.input
        output += other.output
        cached += other.cached
        reasoning += other.reasoning
        unknownCache += other.unknownCache
        unknownReasoning += other.unknownReasoning
    }
}

struct UsageStatement: Codable {
    enum Period: String, CaseIterable { case today = "今日", month = "本月", all = "累计" }
    var prices = [UsageKey:TokenPrices]()
    var days = [String:[UsageKey:UsageTotals]]()

    static func day(_ date: Date) -> String {
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = .current
        let fields = calendar.dateComponents([.year,.month,.day], from:date)
        return String(format:"%04d-%02d-%02d",fields.year!,fields.month!,fields.day!)
    }

    func totals(_ period: Period, now: Date = Date()) -> [UsageKey:UsageTotals] {
        let today = Self.day(now)
        var result = [UsageKey:UsageTotals]()
        for (day,items) in days {
            if period == .today && day != today { continue }
            if period == .month && day.prefix(7) != today.prefix(7) { continue }
            for (key,value) in items { result[key,default:UsageTotals()].combine(value) }
        }
        return result
    }
}

// Never store an API key, request body, conversation or response text.
// Agent workers share this instance, so each read-modify-write is serialized.
final class UsageLedger: @unchecked Sendable {
    static let shared = UsageLedger(file:FileManager.default.urls(for:.applicationSupportDirectory,
        in:.userDomainMask)[0].appendingPathComponent("usage-v1.json"))
    private let file: URL
    private let lock = NSLock()
    private var state: UsageStatement?
    private var unsaved = false

    init(file: URL) { self.file = file }

    private func load() throws -> UsageStatement {
        if let state { return state }
        if !FileManager.default.fileExists(atPath:file.path) { return UsageStatement() }
        guard let decoded = try? JSONDecoder().decode(UsageStatement.self,from:Data(contentsOf:file)) else {
            throw Failure("无法读取用量记录，原文件已保留")
        }
        state = decoded
        return decoded
    }

    private func save(_ next: UsageStatement) throws {
        try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
        try JSONEncoder().encode(next).write(to:file,options:.atomic)
        state = next
        unsaved = false
    }

    func statement() throws -> UsageStatement {
        lock.lock()
        defer { lock.unlock() }
        let value = try load()
        if unsaved { try save(value) }
        return value
    }

    func setPrices(_ prices: TokenPrices?, for key: UsageKey) throws {
        lock.lock()
        defer { lock.unlock() }
        var value = try load()
        value.prices[key] = prices
        try save(value)
    }

    func clearCounts() throws {
        lock.lock()
        defer { lock.unlock() }
        var value = try load()
        value.days.removeAll()
        try save(value)
    }

    func record(_ usage: TokenUsage?, cached: Int?, for key: UsageKey, at date: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        // An accounting error must never retry a billable inference.
        guard var next = try? load() else { return }
        next.days[UsageStatement.day(date),default:[:]][key,default:UsageTotals()].add(usage,cached:cached)
        do { try save(next) }
        catch { state = next; unsaved = true }
    }
}
