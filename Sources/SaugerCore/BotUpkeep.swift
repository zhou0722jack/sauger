import Foundation

/// Local-only maintenance. Store revision identifiers and card references,
/// never an extra copy of the bot's memory or a transcript in the scheduler.
struct BotUpkeep: Sendable {
    enum Frequency: String, Codable, CaseIterable, Sendable {
        case off, daily, weekly
        var title: String {
            switch self {
            case .off: return "关闭"
            case .daily: return "每天"
            case .weekly: return "每周一"
            }
        }
    }

    struct Proposal: Equatable, Sendable {
        let id: String
        let previous: String
        let suggested: String
        let duplicates: Int
        let additions: Int
        let skipped: Int
    }

    struct Overview: Sendable {
        let frequency: Frequency
        let checked: Date?
        let next: Date?
        let proposal: Proposal?
        let stale: Bool
        let canUndo: Bool
    }

    private struct Card: Codable, Equatable {
        let id: String
        let revision: Int
    }

    private struct Review: Codable {
        let id: String
        let baseline: String
        let cards: [Card]
    }

    private struct State: Codable {
        var frequency: Frequency = .off
        var checked: Date?
        var next: Date?
        var pending: Review?
        var seen = [Card]()
        var undoFrom: String?
        var undoTo: String?
    }

    private let store: BotStore
    private let directory: URL?
    private let calendar: Calendar

    init(store: BotStore = .shared, directory: URL? = nil, calendar: Calendar = .autoupdatingCurrent) {
        self.store = store
        self.directory = directory
        self.calendar = calendar
    }

    private func load(_ botID: String) throws -> State {
        guard UUID(uuidString:botID) != nil else { throw Failure("Bot 标识无效") }
        return try store.load("upkeep." + botID, as:State.self) ?? State()
    }

    private func persist(_ state: State, botID: String) throws {
        try store.save(state,for:"upkeep." + botID)
    }

    private func nextCheck(_ frequency: Frequency, after now: Date) -> Date? {
        guard frequency != .off else { return nil }
        var match = DateComponents(hour:3,minute:0,second:0)
        if frequency == .weekly { match.weekday = 2 }
        return calendar.nextDate(after:now,matching:match,matchingPolicy:.nextTime)
    }

    func setFrequency(_ frequency: Frequency, botID: String, now: Date = Date()) throws {
        try store.transaction {
            var state = try load(botID)
            state.frequency = frequency
            state.next = nextCheck(frequency,after:now)
            try persist(state,botID:botID)
        }
    }

    /// One catch-up at most when the app next becomes active. A pending
    /// proposal belongs to the user until explicitly refreshed or dismissed.
    @discardableResult
    func tick(botID: String, now: Date = Date()) throws -> Bool {
        try check(botID:botID,now:now,manual:false)
    }

    @discardableResult
    func generate(botID: String, now: Date = Date()) throws -> Bool {
        try check(botID:botID,now:now,manual:true)
    }

    private func check(botID: String, now: Date, manual: Bool) throws -> Bool {
        try store.transaction {
            var state = try load(botID)
            if !manual {
                guard state.frequency != .off, let due = state.next, due <= now,
                      state.pending == nil,
                      try store.bots().contains(where:{ $0.id == botID && $0.enabled })
                else { return false }
            }
            try Task.checkCancellation()
            let current = try BotDocuments(botID:botID,directory:directory).read()
            let items = try BotItems.list(botID:botID,store:store)
            let recent = items.filter { item in
                item.status == .done && !item.assignedToMe &&
                !state.seen.contains(Card(id:item.id,revision:item.revision)) && Self.safe(item.title)
            }.prefix(8)
            let review = Review(id:UUID().uuidString,baseline:current.versionID,
                                cards:recent.map { Card(id:$0.id,revision:$0.revision) })
            let suggestion = Self.compose(current.memory,items:Array(recent),id:review.id)
            state.pending = suggestion.previous == suggestion.suggested && suggestion.skipped == 0 ? nil : review
            state.checked = now
            state.next = nextCheck(state.frequency,after:now)
            try persist(state,botID:botID)
            return state.pending != nil
        }
    }

    func overview(botID: String) throws -> Overview {
        try store.transaction {
            let state = try load(botID)
            let current = try BotDocuments(botID:botID,directory:directory).read()
            var proposal: Proposal?
            if let pending = state.pending, current.versionID == pending.baseline {
                let items = try BotItems.list(botID:botID,store:store)
                let matching = pending.cards.compactMap { card in
                    items.first { $0.id == card.id && $0.revision == card.revision &&
                                  $0.status == .done && !$0.assignedToMe && Self.safe($0.title) }
                }
                if matching.count == pending.cards.count {
                    proposal = Self.compose(current.memory,items:matching,id:pending.id)
                }
            }
            return Overview(frequency:state.frequency,checked:state.checked,next:state.next,proposal:proposal,
                            stale:state.pending != nil && proposal == nil,
                            canUndo:state.undoFrom == current.versionID && state.undoTo != nil)
        }
    }

    func discard(_ proposal: Proposal, botID: String) throws {
        try store.transaction {
            var state = try load(botID)
            guard let review = state.pending, review.id == proposal.id else { throw Failure("建议已更新，请重新载入") }
            state.seen = Array((state.seen + review.cards).suffix(256))
            state.pending = nil
            try persist(state,botID:botID)
        }
    }

    func approve(_ proposal: Proposal, botID: String, edited: String) throws {
        try store.transaction {
            var state = try load(botID)
            guard let review = state.pending, review.id == proposal.id,
                  try overview(botID:botID).proposal == proposal else { throw Failure("建议或任务已变化，请重新生成") }
            let docs = try BotDocuments(botID:botID,directory:directory)
            let current = try docs.read()
            guard current.versionID == review.baseline else { throw Failure("记忆已变化，请重新生成") }
            guard edited != current.memory else { throw Failure("没有改动，请忽略这份建议") }
            let saved = try docs.save(soul:current.soul,memory:edited,replacing:current)
            state.undoFrom = saved.versionID
            state.undoTo = current.versionID
            state.seen = Array((state.seen + review.cards).suffix(256))
            state.pending = nil
            try persist(state,botID:botID)
        }
    }

    func undo(botID: String) throws {
        try store.transaction {
            var state = try load(botID)
            let docs = try BotDocuments(botID:botID,directory:directory)
            let current = try docs.read()
            guard state.undoFrom == current.versionID, let previous = state.undoTo,
                  let version = try docs.history().first(where:{ $0.id == previous }) else {
                throw Failure("文档已变化，请在「人格与记忆」查看历史版本")
            }
            _ = try docs.restore(version,replacing:current)
            state.undoFrom = nil
            state.undoTo = nil
            try persist(state,botID:botID)
        }
    }

    private static func safe(_ title:String) -> Bool {
        let lower = title.lowercased()
        return title.utf8.count <= 320 &&
            !["密钥","密码","令牌","secret","token","password","bearer","api key","api_key","sk-","ghp_","github_pat_","https://","http://","@"].contains(where:lower.contains)
    }

    private static func category(_ title: String) -> String {
        let lower = title.lowercased()
        if ["部署","构建","发布","打包","release","deploy","build"].contains(where:lower.contains) { return "构建与发布" }
        if ["测试","验证","test","qa"].contains(where:lower.contains) { return "测试与验证" }
        if ["修复","错误","bug","fix"].contains(where:lower.contains) { return "修复" }
        if ["文档","说明","readme","docs"].contains(where:lower.contains) { return "文档" }
        return "其他"
    }

    /// Only deduplicate simple top-level bullet runs. Never coalesce separate
    /// headings, nested lists or code fences in hand-written Markdown.
    private static func compose(_ original:String,items:[BotItem],id:String) -> Proposal {
        let newline = original.contains("\r\n") ? "\r\n" : "\n"
        var lines = [String]()
        var seen = Set<String>()
        var fence: String?
        var duplicates = 0
        for line in original.components(separatedBy:newline) {
            let clean = line.trimmingCharacters(in:.whitespaces)
            if let mark = fence {
                if clean.hasPrefix(mark) { fence = nil }
            } else if clean.hasPrefix("```") || clean.hasPrefix("~~~") {
                fence = String(clean.prefix(3))
            }
            if fence == nil && line.hasPrefix("- ") && clean.count > 2 {
                if !seen.insert(clean).inserted { duplicates += 1; continue }
            } else { seen.removeAll() }
            lines.append(line)
        }
        var suggested = lines.joined(separator:newline)
        var existing = Set(lines.map { $0.trimmingCharacters(in:.whitespaces) })
        var additions = 0, skipped = 0
        let groups = Dictionary(grouping:items,by:{ category($0.title) })
        for group in groups.keys.sorted() {
            var heading = true
            for item in groups[group] ?? [] {
                let bullet = "- " + item.title
                guard existing.insert(bullet).inserted else { continue }
                let gap = suggested.isEmpty ? "" : (suggested.hasSuffix(newline) ? newline : newline + newline)
                let extra = (heading ? gap + "## 已完成 · " + group + newline : "") + bullet + newline
                guard fence == nil && suggested.utf8.count + extra.utf8.count <= BotDocuments.maxBytes
                else { skipped += 1; continue }
                suggested += extra
                heading = false
                additions += 1
            }
        }
        return Proposal(id:id,previous:original,suggested:suggested,duplicates:duplicates,additions:additions,skipped:skipped)
    }
}
