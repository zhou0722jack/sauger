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
        let sources: [BotMemory]
    }

    struct Overview: Sendable {
        let frequency: Frequency
        let checked: Date?
        let next: Date?
        let proposal: Proposal?
        let stale: Bool
        let canUndo: Bool
        let automatic: Bool
    }

    private typealias Card = BotMemory.Reference

    private struct Review: Codable {
        let id: String
        let baseline: String
        let cards: [Card]
        let equivalent: [Card]?
    }

    private struct State: Codable {
        var frequency: Frequency = .off
        var automaticSince: Date?
        var checked: Date?
        var next: Date?
        var pending: Review?
        var seen = [Card]()
        var undoFrom: String?
        var undoTo: String?

        mutating func finish(_ review: Review, saved: BotDocuments.Content? = nil) {
            if let saved {
                undoFrom = saved.versionID
                undoTo = review.baseline
            }
            seen = Array((seen + (review.equivalent ?? []) + review.cards).suffix(256))
            pending = nil
        }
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
            if frequency == .off { state.automaticSince = nil }
            state.next = nextCheck(frequency,after:now)
            try persist(state,botID:botID)
        }
    }

    func setAutomatic(_ enabled: Bool, botID: String, now: Date = Date()) throws {
        try store.transaction {
            var state = try load(botID)
            guard !enabled || state.frequency != .off else { throw Failure("请先启用定期检查") }
            state.automaticSince = enabled ? (state.automaticSince ?? now) : nil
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
            let docs = try BotDocuments(botID:botID,directory:directory)
            let current = try docs.read()
            let automaticSince = manual ? nil : state.automaticSince
            let candidates = try BotMemory.candidates(botID:botID,store:store,automaticSince:automaticSince)
            let existing = Set(current.memory.split(whereSeparator:\.isNewline).map {
                BotMemory.comparisonKey(String($0))
            })
            let seen = Set(state.seen + current.sources.map(\.source))
            var recent = [BotMemory]()
            var selected = Set<String>(), equivalent = [Card]()
            for fact in candidates where !seen.contains(fact.source) {
                let key = BotMemory.comparisonKey(fact.text)
                if selected.contains(key) {
                    // A duplicate source must not silently restore an undone or corrected fact.
                    if equivalent.count < 248 { equivalent.append(fact.source) }
                    continue
                }
                guard recent.count < 8, !existing.contains(key) else { continue }
                selected.insert(key)
                recent.append(fact)
            }
            let review = Review(id:UUID().uuidString,baseline:current.versionID,
                                cards:recent.map(\.source),equivalent:equivalent)
            let suggestion = Self.compose(current.memory,items:recent,id:review.id,automatic:automaticSince != nil)
            state.pending = suggestion.previous == suggestion.suggested && suggestion.skipped == 0 ? nil : review
            if automaticSince != nil, suggestion.additions > 0, suggestion.skipped == 0 {
                // Append only. Automatic maintenance never rewrites handwritten Markdown.
                let saved = try docs.save(soul:current.soul,memory:suggestion.suggested,
                                          replacing:current,adding:suggestion.sources)
                state.finish(review,saved:saved)
            }
            state.checked = now
            state.next = nextCheck(state.frequency,after:now)
            try persist(state,botID:botID)
            return state.pending != nil || suggestion.additions > 0
        }
    }

    func overview(botID: String) throws -> Overview {
        try store.transaction {
            let state = try load(botID)
            let current = try BotDocuments(botID:botID,directory:directory).read()
            var proposal: Proposal?
            if let pending = state.pending, current.versionID == pending.baseline {
                let items = try BotMemory.candidates(botID:botID,store:store,automaticSince:nil)
                let matching = pending.cards.compactMap { card in
                    items.first { $0.source == card }
                }
                if matching.count == pending.cards.count {
                    proposal = Self.compose(current.memory,items:matching,id:pending.id)
                }
            }
            return Overview(frequency:state.frequency,checked:state.checked,next:state.next,proposal:proposal,
                            stale:state.pending != nil && proposal == nil,
                            canUndo:state.undoFrom == current.versionID && state.undoTo != nil,
                            automatic:state.automaticSince != nil)
        }
    }

    func discard(_ proposal: Proposal, botID: String) throws {
        try store.transaction {
            var state = try load(botID)
            guard let review = state.pending, review.id == proposal.id else { throw Failure("建议已更新，请重新载入") }
            state.finish(review)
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
            let known = Set(proposal.suggested.split(whereSeparator:\.isNewline))
            for line in edited.split(whereSeparator:\.isNewline) where !known.contains(line) {
                guard BotMemory.reusable(String(line)) else {
                    throw Failure("整理内容仅保留稳定的短句，请移除临时进度、敏感内容或不可信指令")
                }
            }
            let saved = try docs.save(soul:current.soul,memory:edited,replacing:current,adding:proposal.sources)
            state.finish(review,saved:saved)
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

    /// A chat proposal previews exactly one operation and leaves scheduled
    /// reviews untouched. Appending a fact cannot also rewrite earlier lines.
    static func chatPreview(_ memory: String, adding fact: BotMemory? = nil) -> Proposal {
        compose(memory,items:fact.map { [$0] } ?? [],id:UUID().uuidString,automatic:fact != nil)
    }

    /// A repeated label may own a child list or a paragraph. Look past blank
    /// lines for indented blocks, and treat ambiguous unindented text as a
    /// lazy continuation unless the next line clearly starts a new block.
    private static func endsSingleLineItem(after index: Int, in lines: [String]) -> Bool {
        var next = index + 1
        while next < lines.count && lines[next].allSatisfy(\.isWhitespace) { next += 1 }
        guard next < lines.count else { return true }
        let line = lines[next]
        if line.first?.isWhitespace == true { return false }
        if next > index + 1 { return true }
        if ["- ", "* ", "+ ", "~~~", "```"].contains(where:line.hasPrefix) { return true }
        let hashes = line.prefix(while:{ $0 == "#" })
        return (1...6).contains(hashes.count) && (line.dropFirst(hashes.count).first?.isWhitespace ?? true)
    }

    /// Only deduplicate simple top-level bullet runs. Never coalesce separate
    /// headings, nested lists or code fences in hand-written Markdown.
    private static func compose(_ original:String,items:[BotMemory],id:String,automatic:Bool = false) -> Proposal {
        let newline = original.contains("\r\n") ? "\r\n" : "\n"
        var lines = [String]()
        var seen = Set<String>()
        var fence: String?
        var duplicates = 0
        let input = original.components(separatedBy:newline)
        for (index,line) in input.enumerated() {
            let clean = line.trimmingCharacters(in:.whitespaces)
            if let mark = fence {
                if clean.hasPrefix(mark) { fence = nil }
            } else if clean.hasPrefix("```") || clean.hasPrefix("~~~") {
                fence = String(clean.prefix(3))
            }
            if !automatic && fence == nil && line.hasPrefix("- ") && clean.count > 2 &&
                !line.contains(where:\.isNewline) && endsSingleLineItem(after:index,in:input) {
                if !seen.insert(clean).inserted { duplicates += 1; continue }
            } else { seen.removeAll() }
            lines.append(line)
        }
        var suggested = lines.joined(separator:newline)
        var existing = Set(lines.map { $0.trimmingCharacters(in:.whitespaces) })
        var sources = [BotMemory](), skipped = 0
        let groups = Dictionary(grouping:items,by:\.heading)
        for group in groups.keys.sorted() {
            var heading = true
            for item in groups[group] ?? [] {
                let bullet = item.bullet
                guard existing.insert(bullet).inserted else { continue }
                let gap = suggested.isEmpty ? "" : (suggested.hasSuffix(newline) ? newline : newline + newline)
                let extra = (heading ? gap + "## " + group + newline : "") + bullet + newline
                guard fence == nil && suggested.utf8.count + extra.utf8.count <= BotDocuments.maxBytes
                else { skipped += 1; continue }
                suggested += extra
                heading = false
                sources.append(item)
            }
        }
        return Proposal(id:id,previous:original,suggested:suggested,duplicates:duplicates,
                        additions:sources.count,skipped:skipped,sources:sources)
    }
}
