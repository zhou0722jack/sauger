import Foundation

/// Stable anchor locating an exact saved message and UTF-16 snippet range inside
/// one conversation. Does not rely solely on runtime `Entry.id` UUIDs (which
/// regenerate when `Journal` reloads from SQLite), so anchors survive switching
/// chats, split-pane isolation, and restarts while failing closed if a message
/// was removed or rewritten.
struct ChatMessageAnchor: Codable, Equatable, Hashable, Sendable {
    enum Role: String, Codable, Equatable, Hashable, Sendable {
        case assistant
        case user
        case other

        var displayLabel: String {
            switch self {
            case .assistant: return "Sauger"
            case .user: return "你"
            case .other: return "记录"
            }
        }

        static func from(title: String) -> Role {
            switch title {
            case "Sauger": return .assistant
            case "你": return .user
            default: return .other
            }
        }
    }

    let conversationID: String
    let workerRouteID: String?
    let entryIndex: Int
    let entryTitle: String
    let role: Role
    let messageFingerprint: String
    let utf16Location: Int
    let utf16Length: Int
    let occurrenceIndex: Int
    let prefixContext: String
    let suffixContext: String
    let snippet: String

    var utf16Range: NSRange {
        NSRange(location: utf16Location, length: utf16Length)
    }

    /// Key uniquely identifying the exact positioned slice (distinct even for duplicate snippets).
    var positionKey: String {
        "\(conversationID)|\(workerRouteID ?? "")|\(entryIndex)|\(utf16Location):\(utf16Length)|\(messageFingerprint)"
    }

    /// Deterministic 64-bit FNV-1a fingerprint of an entry's title + body.
    static func fingerprint(title: String, text: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        let prime: UInt64 = 1_099_511_628_211
        for byte in title.utf8 {
            hash ^= UInt64(byte)
            hash &*= prime
        }
        hash ^= 0
        hash &*= prime
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= prime
        }
        return String(format: "%016llx", hash)
    }

    static func fingerprint(for entry: Entry) -> String {
        fingerprint(title: entry.title, text: entry.text)
    }
}

/// Quoted reply snippet staged in the composer or linked to a sent user message.
struct ChatQuoteReference: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    let anchor: ChatMessageAnchor
    let quotedAt: Date

    init(id: UUID = UUID(), anchor: ChatMessageAnchor, quotedAt: Date = Date()) {
        self.id = id
        self.anchor = anchor
        self.quotedAt = quotedAt
    }

    /// Single-line compact excerpt for composer chips and sent-message quote pills.
    var excerpt: String {
        let collapsed = anchor.snippet
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(whereSeparator: { $0.isNewline || $0.isWhitespace })
            .joined(separator: " ")
        if collapsed.count <= 140 { return collapsed }
        return String(collapsed.prefix(139)) + "…"
    }

    /// Human-readable location badge preserving message ordinal and duplicate occurrence index.
    var locationLabel: String {
        let base = "\(anchor.role.displayLabel) · 第 \(anchor.entryIndex + 1) 条"
        if anchor.occurrenceIndex > 0 {
            return "\(base) · 第 \(anchor.occurrenceIndex + 1) 处"
        }
        return base
    }
}

/// Builds and resolves `ChatMessageAnchor` values with strict conversation fencing,
/// Unicode-safe UTF-16 clamping, and duplicate-snippet disambiguation.
enum ChatQuoteAnchorResolver {
    enum Resolution: Equatable, Sendable {
        case exact(entryIndex: Int, entryID: UUID?, utf16Location: Int, utf16Length: Int)
        case wrongConversation
        case missing(reason: String)

        var utf16Range: NSRange? {
            if case .exact(_, _, let loc, let len) = self {
                return NSRange(location: loc, length: len)
            }
            return nil
        }
    }

    /// Creates a validated anchor for a UTF-16 selection range inside a saved entry.
    /// Trims leading/trailing whitespace/newlines from the selection while keeping
    /// the stored UTF-16 coordinates exact within `entry.text`.
    static func makeAnchor(
        from entry: Entry,
        at entryIndex: Int,
        utf16Range: NSRange,
        conversationID: String,
        workerRouteID: String? = nil
    ) -> ChatMessageAnchor? {
        guard !conversationID.isEmpty, entryIndex >= 0 else { return nil }
        let text = entry.text
        let totalUTF16 = (text as NSString).length
        guard totalUTF16 > 0, utf16Range.location >= 0, utf16Range.length > 0 else { return nil }

        let clampedStart = min(utf16Range.location, totalUTF16)
        let clampedEnd = min(utf16Range.location + utf16Range.length, totalUTF16)
        guard clampedEnd > clampedStart else { return nil }

        guard let safeRange = safeStringRange(for: NSRange(location: clampedStart, length: clampedEnd - clampedStart), in: text) else {
            return nil
        }

        // Trim leading/trailing whitespace while keeping exact coordinates.
        var startIndex = safeRange.lowerBound
        var endIndex = safeRange.upperBound
        while startIndex < endIndex && text[startIndex].isWhitespace {
            startIndex = text.index(after: startIndex)
        }
        while endIndex > startIndex {
            let prev = text.index(before: endIndex)
            if text[prev].isWhitespace {
                endIndex = prev
            } else {
                break
            }
        }
        guard startIndex < endIndex else { return nil }

        let snippet = String(text[startIndex..<endIndex])
        let trimmedNSRange = NSRange(startIndex..<endIndex, in: text)
        guard trimmedNSRange.location != NSNotFound, trimmedNSRange.length > 0 else { return nil }

        // Count exact earlier occurrences of `snippet` before `trimmedNSRange.location`
        // so duplicate snippets inside the same message get distinct occurrence indices.
        let occurrenceIndex = countExactOccurrences(of: snippet, in: text, beforeUTF16Location: trimmedNSRange.location)
        let prefixContext = contextSlice(in: text, before: startIndex, maxCharacters: 24)
        let suffixContext = contextSlice(in: text, after: endIndex, maxCharacters: 24)

        return ChatMessageAnchor(
            conversationID: conversationID,
            workerRouteID: workerRouteID,
            entryIndex: entryIndex,
            entryTitle: entry.title,
            role: ChatMessageAnchor.Role.from(title: entry.title),
            messageFingerprint: ChatMessageAnchor.fingerprint(for: entry),
            utf16Location: trimmedNSRange.location,
            utf16Length: trimmedNSRange.length,
            occurrenceIndex: occurrenceIndex,
            prefixContext: prefixContext,
            suffixContext: suffixContext,
            snippet: snippet
        )
    }

    /// Creates an anchor covering the entire saved message text (trimmed).
    static func makeWholeMessageAnchor(
        from entry: Entry,
        at entryIndex: Int,
        conversationID: String,
        workerRouteID: String? = nil
    ) -> ChatMessageAnchor? {
        let total = (entry.text as NSString).length
        guard total > 0 else { return nil }
        return makeAnchor(
            from: entry,
            at: entryIndex,
            utf16Range: NSRange(location: 0, length: total),
            conversationID: conversationID,
            workerRouteID: workerRouteID
        )
    }

    /// Resolves a stored anchor strictly against the active conversation's saved entries.
    /// Fails closed on conversation/worker mismatch, out-of-range index, or rewritten message.
    static func resolve(
        _ anchor: ChatMessageAnchor,
        in entries: [Entry],
        conversationID: String?,
        workerRouteID: String? = nil
    ) -> Resolution {
        guard let conversationID,
              conversationID == anchor.conversationID,
              workerRouteID == anchor.workerRouteID else {
            return .wrongConversation
        }
        guard entries.indices.contains(anchor.entryIndex) else {
            return .missing(reason: "原消息已不在当前聊天历史中（可能已清空或回退）。")
        }
        let target = entries[anchor.entryIndex]
        guard target.title == anchor.entryTitle,
              ChatMessageAnchor.fingerprint(for: target) == anchor.messageFingerprint else {
            return .missing(reason: "原消息位置已变化或内容已回退，无法精确定位。")
        }
        let totalUTF16 = (target.text as NSString).length
        guard anchor.utf16Location >= 0,
              anchor.utf16Length > 0,
              anchor.utf16Location + anchor.utf16Length <= totalUTF16,
              let swiftRange = Range(anchor.utf16Range, in: target.text),
              String(target.text[swiftRange]) == anchor.snippet else {
            return .missing(reason: "原引用选段已变化，无法定位。")
        }
        return .exact(
            entryIndex: anchor.entryIndex,
            entryID: target.id,
            utf16Location: anchor.utf16Location,
            utf16Length: anchor.utf16Length
        )
    }

    /// Expands a UTF-16 range safely to valid `String` character boundaries so
    /// surrogate pairs and extended grapheme clusters are never split mid-character.
    static func safeStringRange(for range: NSRange, in text: String) -> Range<String.Index>? {
        let ns = text as NSString
        guard range.location >= 0, range.length > 0, range.location + range.length <= ns.length else {
            return nil
        }
        if let exact = Range(range, in: text) {
            return exact
        }
        let composedStart = ns.rangeOfComposedCharacterSequence(at: range.location).location
        let lastUnit = max(range.location, range.location + range.length - 1)
        let composedEndRange = ns.rangeOfComposedCharacterSequence(at: lastUnit)
        let composedEnd = min(ns.length, NSMaxRange(composedEndRange))
        guard composedEnd > composedStart else { return nil }
        return Range(NSRange(location: composedStart, length: composedEnd - composedStart), in: text)
    }

    static func countExactOccurrences(of needle: String, in haystack: String, beforeUTF16Location limit: Int) -> Int {
        guard !needle.isEmpty, limit > 0 else { return 0 }
        let ns = haystack as NSString
        let cappedLimit = min(limit, ns.length)
        var count = 0
        var cursor = 0
        while cursor < cappedLimit {
            let found = ns.range(of: needle, options: [], range: NSRange(location: cursor, length: cappedLimit - cursor))
            if found.location == NSNotFound || found.length == 0 { break }
            if found.location < limit {
                count += 1
            } else {
                break
            }
            cursor = found.location + max(1, found.length)
        }
        return count
    }

    private static func contextSlice(in text: String, before index: String.Index, maxCharacters: Int) -> String {
        guard index > text.startIndex, maxCharacters > 0 else { return "" }
        var start = index
        var count = 0
        while start > text.startIndex && count < maxCharacters {
            start = text.index(before: start)
            count += 1
        }
        return String(text[start..<index])
    }

    private static func contextSlice(in text: String, after index: String.Index, maxCharacters: Int) -> String {
        guard index < text.endIndex, maxCharacters > 0 else { return "" }
        var end = index
        var count = 0
        while end < text.endIndex && count < maxCharacters {
            end = text.index(after: end)
            count += 1
        }
        return String(text[index..<end])
    }
}

/// Selectable reply segment with exact UTF-16 range and duplicate occurrence index
/// for quick one-tap quoting alongside freeform native text selection.
struct ChatQuoteSegment: Identifiable, Equatable, Hashable, Sendable {
    enum Kind: String, Equatable, Hashable, Sendable {
        case heading
        case paragraph
        case listItem
        case codeBlock
        case table
    }

    let id: String
    let kind: Kind
    let text: String
    let utf16Location: Int
    let utf16Length: Int
    let occurrenceIndex: Int

    var utf16Range: NSRange {
        NSRange(location: utf16Location, length: utf16Length)
    }

    var kindLabel: String {
        switch kind {
        case .heading: return "标题"
        case .paragraph: return "段落"
        case .listItem: return "列表项"
        case .codeBlock: return "代码块"
        case .table: return "表格"
        }
    }

    static func selectableSegments(in source: String) -> [ChatQuoteSegment] {
        let mapped = ChatMarkdownSourceMap.map(source)
        var seenCounts = [String: Int]()
        var result = [ChatQuoteSegment]()
        let ns = source as NSString

        for span in mapped {
            guard span.rawRange.length > 0,
                  let swiftRange = Range(span.rawRange, in: source) else { continue }
            var start = swiftRange.lowerBound
            var end = swiftRange.upperBound
            while start < end && source[start].isWhitespace { start = source.index(after: start) }
            while end > start && source[source.index(before: end)].isWhitespace { end = source.index(before: end) }
            guard start < end else { continue }
            let trimmedNS = NSRange(start..<end, in: source)
            guard trimmedNS.location != NSNotFound, trimmedNS.length > 0,
                  trimmedNS.location + trimmedNS.length <= ns.length else { continue }
            let snippet = String(source[start..<end])
            let occ = seenCounts[snippet, default: 0]
            seenCounts[snippet] = occ + 1

            let kind: Kind
            switch span.block {
            case .heading: kind = .heading
            case .paragraph: kind = .paragraph
            case .list: kind = .listItem
            case .code: kind = .codeBlock
            case .table: kind = .table
            }
            result.append(ChatQuoteSegment(
                id: "\(span.blockIndex):\(trimmedNS.location):\(trimmedNS.length)",
                kind: kind,
                text: snippet,
                utf16Location: trimmedNS.location,
                utf16Length: trimmedNS.length,
                occurrenceIndex: occ
            ))
        }
        return result
    }
}

/// Composes staged reply quotes into the submitted user prompt and strips the
/// generated quote prefix cleanly when rendering interactive quote pills in sent bubbles.
enum ChatQuoteComposer {
    static let maxQuotesPerMessage = 6
    static let defaultQuoteOnlyInstruction = "请针对以上引用片段继续说明。"

    static func appendQuote(
        _ quote: ChatQuoteReference,
        to existing: [ChatQuoteReference]
    ) -> (quotes: [ChatQuoteReference], added: Bool, notice: String?) {
        if existing.contains(where: { $0.anchor.positionKey == quote.anchor.positionKey }) {
            return (existing, false, "该选段已在输入框引用列表中。")
        }
        if existing.count >= maxQuotesPerMessage {
            return (existing, false, "单条消息最多同时引用 \(maxQuotesPerMessage) 个片段。")
        }
        var next = existing
        next.append(quote)
        return (next, true, nil)
    }

    static func formattedBlock(for quote: ChatQuoteReference) -> String {
        let normalized = quote.anchor.snippet.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        return lines.map { line in
            line.isEmpty ? ">" : "> " + line
        }.joined(separator: "\n")
    }

    static func quotePrefix(for quotes: [ChatQuoteReference]) -> String {
        quotes.map(formattedBlock(for:)).joined(separator: "\n\n")
    }

    static func composePrompt(quotes: [ChatQuoteReference], draft: String) -> String {
        let trimmedDraft = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !quotes.isEmpty else { return trimmedDraft }
        let prefix = quotePrefix(for: quotes)
        let body = trimmedDraft.isEmpty ? defaultQuoteOnlyInstruction : trimmedDraft
        return prefix + "\n\n" + body
    }

    /// Only complete formatted blocks can retain an anchor after a queue edit.
    /// Match each block at most once, including identical snippets from distinct replies.
    /// A merge can leave follow-up text between blocks.
    static func extractBlocks(in text: String, quotes: [ChatQuoteReference], following: [UUID:String] = [:])
        -> (quotes: [ChatQuoteReference], body: String, following: [UUID:String]) {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var unused = quotes.map { (quote:$0, lines:formattedBlock(for:$0).components(separatedBy:"\n")) }
        var retained = [ChatQuoteReference]()
        var contexts = [UUID:String]()
        var body = [String]()
        func nextLine(after end: Int) -> String {
            let index = end < lines.count && lines[end].isEmpty ? end + 1 : end
            return index < lines.count ? lines[index] : ""
        }
        var i = 0
        while i < lines.count {
            var longest = 0
            var match: Int?
            if lines[i].hasPrefix(">") {
                for index in unused.indices {
                    let blockLines = unused[index].lines
                    guard blockLines.count >= longest, lines[i...].starts(with:blockLines) else { continue }
                    // When the first of two equal blocks is deleted after a
                    // merge, prefer the one whose own follow-up still follows it.
                    let context = nextLine(after:i + blockLines.count)
                    if blockLines.count > longest || (following[unused[index].quote.id] == context &&
                        match.flatMap({ following[unused[$0].quote.id] }) != context) {
                        longest = blockLines.count
                        match = index
                    }
                }
            }
            guard let match else {
                body.append(lines[i])
                i += 1
                continue
            }
            let block = unused.remove(at:match)
            retained.append(block.quote)
            i += block.lines.count
            contexts[block.quote.id] = nextLine(after:i)
            if i < lines.count && lines[i].isEmpty { i += 1 }
        }
        return (retained, body.joined(separator:"\n").trimmingCharacters(in:.whitespacesAndNewlines), contexts)
    }

    /// Extracts the user's own follow-up text from a sent message created by `composePrompt`
    /// so the UI can display interactive clickable quote cards without duplicating the quoted text.
    /// Preserves steer receipts (`插话已送达 · `), `$skill` tags, built-in skill headers,
    /// attachment footers (`📎 ...`), and raw-only user text (when separated from model input).
    static func splitRenderedUserMessage(_ text: String, quotes: [ChatQuoteReference]) -> (quotes: [ChatQuoteReference], body: String)? {
        guard !quotes.isEmpty else { return nil }
        var normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let steerPrefix = "插话已送达 · "
        let isSteer = normalized.hasPrefix(steerPrefix)
        if isSteer {
            normalized = String(normalized.dropFirst(steerPrefix.count))
        }

        let body = extractBlocks(in:normalized, quotes:quotes).body

        if isSteer {
            let rendered = body.isEmpty ? "插话已送达" : steerPrefix + body
            return (quotes, rendered)
        }
        return (quotes, body)
    }
}

/// Fast, bounded saved-history search engine for a single conversation.
enum ChatHistorySearchEngine {
    enum Scope: String, CaseIterable, Identifiable, Codable, Equatable, Sendable {
        case allMessages
        case assistantOnly
        case userOnly

        var id: String { rawValue }

        var title: String {
            switch self {
            case .allMessages: return "全部"
            case .assistantOnly: return "回复"
            case .userOnly: return "我的"
            }
        }
    }

    enum Direction: Sendable {
        case next
        case previous
    }

    struct Preview: Equatable, Hashable, Sendable {
        let prefix: String
        let match: String
        let suffix: String
        let truncatedLeading: Bool
        let truncatedTrailing: Bool

        var combinedText: String {
            (truncatedLeading ? "…" : "") + prefix + match + suffix + (truncatedTrailing ? "…" : "")
        }
    }

    struct Match: Identifiable, Equatable, Hashable, Sendable {
        let id: String
        let entryIndex: Int
        let entryID: UUID?
        let entryTitle: String
        let role: ChatMessageAnchor.Role
        let utf16Location: Int
        let utf16Length: Int
        let occurrenceInEntry: Int
        let matchedText: String
        let preview: Preview

        var utf16Range: NSRange {
            NSRange(location: utf16Location, length: utf16Length)
        }
    }

    struct Result: Equatable, Sendable {
        let query: String
        let scope: Scope
        let matches: [Match]
        let matchedMessageCount: Int
        let truncated: Bool
        let scannedEntryCount: Int

        static func empty(query: String = "", scope: Scope = .allMessages, scannedEntryCount: Int = 0) -> Result {
            Result(
                query: query,
                scope: scope,
                matches: [],
                matchedMessageCount: 0,
                truncated: false,
                scannedEntryCount: scannedEntryCount
            )
        }

        var isEmpty: Bool { matches.isEmpty }
        var totalMatches: Int { matches.count }

        func matchesByEntryIndex() -> [Int: [Match]] {
            Dictionary(grouping: matches, by: \.entryIndex)
        }
    }

    static let defaultMaxMatches = 2_000
    static let defaultMaxMatchesPerEntry = 200

    /// Only saved visible chat messages are searchable. Tool/activity rows and
    /// `PatchSummary.turnTitle` (whose `text` is an internal snapshot UUID) are excluded.
    static func isSearchable(_ entry: Entry, scope: Scope = .allMessages) -> Bool {
        guard entry.kind == .message, entry.title != PatchSummary.turnTitle else { return false }
        switch scope {
        case .allMessages:
            return true
        case .assistantOnly:
            return entry.title == "Sauger"
        case .userOnly:
            return entry.title == "你"
        }
    }

    static func normalizedQuery(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func search(
        query rawQuery: String,
        in entries: [Entry],
        scope: Scope = .allMessages,
        maxMatches: Int = defaultMaxMatches,
        maxMatchesPerEntry: Int = defaultMaxMatchesPerEntry
    ) -> Result {
        let query = normalizedQuery(rawQuery)
        let boundedMax = max(1, maxMatches)
        let boundedPerEntry = max(1, maxMatchesPerEntry)
        guard !query.isEmpty else {
            return .empty(query: "", scope: scope, scannedEntryCount: entries.count)
        }

        var matches = [Match]()
        var matchedMessageCount = 0
        var truncated = false

        for (entryIndex, entry) in entries.enumerated() {
            guard isSearchable(entry, scope: scope), !entry.text.isEmpty else { continue }
            let text = entry.text
            let ns = text as NSString
            let length = ns.length
            var cursor = 0
            var entryOccurrence = 0
            var matchedThisEntry = false

            while cursor < length {
                let searchRange = NSRange(location: cursor, length: length - cursor)
                let found = ns.range(of: query, options: [.caseInsensitive], range: searchRange)
                if found.location == NSNotFound || found.length == 0 {
                    break
                }
                guard let swiftRange = Range(found, in: text) else {
                    cursor = found.location + max(1, found.length)
                    continue
                }
                if matches.count >= boundedMax {
                    truncated = true
                    break
                }
                if entryOccurrence >= boundedPerEntry {
                    truncated = true
                    break
                }
                if !matchedThisEntry {
                    matchedThisEntry = true
                    matchedMessageCount += 1
                }
                let matchedText = String(text[swiftRange])
                let preview = makePreview(in: text, matchRange: swiftRange)
                matches.append(Match(
                    id: "\(entryIndex):\(found.location):\(found.length)",
                    entryIndex: entryIndex,
                    entryID: entry.id,
                    entryTitle: entry.title,
                    role: ChatMessageAnchor.Role.from(title: entry.title),
                    utf16Location: found.location,
                    utf16Length: found.length,
                    occurrenceInEntry: entryOccurrence,
                    matchedText: matchedText,
                    preview: preview
                ))
                entryOccurrence += 1
                cursor = found.location + max(1, found.length)
            }

            if truncated && matches.count >= boundedMax {
                break
            }
        }

        return Result(
            query: query,
            scope: scope,
            matches: matches,
            matchedMessageCount: matchedMessageCount,
            truncated: truncated,
            scannedEntryCount: entries.count
        )
    }

    static func nextMatchIndex(current: Int?, total: Int, direction: Direction) -> Int? {
        guard total > 0 else { return nil }
        guard let current, (0..<total).contains(current) else {
            return direction == .next ? 0 : total - 1
        }
        switch direction {
        case .next:
            return (current + 1) % total
        case .previous:
            return (current - 1 + total) % total
        }
    }

    private static func makePreview(in text: String, matchRange: Range<String.Index>, contextChars: Int = 34) -> Preview {
        var prefixStart = matchRange.lowerBound
        var prefixCount = 0
        while prefixStart > text.startIndex && prefixCount < contextChars {
            prefixStart = text.index(before: prefixStart)
            prefixCount += 1
        }
        var suffixEnd = matchRange.upperBound
        var suffixCount = 0
        while suffixEnd < text.endIndex && suffixCount < contextChars {
            suffixEnd = text.index(after: suffixEnd)
            suffixCount += 1
        }
        func flatten(_ slice: Substring) -> String {
            slice
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
        }
        return Preview(
            prefix: flatten(text[prefixStart..<matchRange.lowerBound]),
            match: flatten(text[matchRange]),
            suffix: flatten(text[matchRange.upperBound..<suffixEnd]),
            truncatedLeading: prefixStart > text.startIndex,
            truncatedTrailing: suffixEnd < text.endIndex
        )
    }
}

/// Pure, testable jump target descriptor consumed by `ConversationFeed`.
struct ChatFeedJumpTarget: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case searchMatch
        case quoteAnchor
    }

    let nonce: Int
    let kind: Kind
    let conversationID: String
    let workerRouteID: String?
    let entryIndex: Int
    let entryID: UUID?
    let utf16Location: Int
    let utf16Length: Int
    let label: String

    var utf16Range: NSRange {
        NSRange(location: utf16Location, length: utf16Length)
    }
}

/// Pure state machine governing in-chat search, navigation, quote jump highlights,
/// and strict conversation/worker switch fencing.
struct ChatHistorySearchState: Equatable, Sendable {
    var conversationID: String?
    var workerRouteID: String?
    var isPresented: Bool = false
    var query: String = ""
    var scope: ChatHistorySearchEngine.Scope = .allMessages
    var result: ChatHistorySearchEngine.Result = .empty()
    var activeMatchIndex: Int? = nil
    var activeQuoteHighlight: ChatFeedJumpTarget? = nil
    var jumpTarget: ChatFeedJumpTarget? = nil
    var jumpNonce: Int = 0
    var notice: String? = nil

    var activeMatch: ChatHistorySearchEngine.Match? {
        guard let activeMatchIndex, result.matches.indices.contains(activeMatchIndex) else { return nil }
        return result.matches[activeMatchIndex]
    }

    var activeMatchPositionText: String {
        let trimmed = ChatHistorySearchEngine.normalizedQuery(query)
        guard !trimmed.isEmpty else { return "" }
        guard !result.matches.isEmpty else { return "0 项" }
        let current = (activeMatchIndex ?? 0) + 1
        let total = result.truncated ? "\(result.matches.count)+" : "\(result.matches.count)"
        return "\(current) / \(total)"
    }

    mutating func syncContext(conversationID: String?, workerRouteID: String?, entries: [Entry]) -> Bool {
        let changed = self.conversationID != conversationID || self.workerRouteID != workerRouteID
        if changed {
            self.conversationID = conversationID
            self.workerRouteID = workerRouteID
            isPresented = false
            query = ""
            scope = .allMessages
            result = .empty(scannedEntryCount: entries.count)
            activeMatchIndex = nil
            activeQuoteHighlight = nil
            jumpTarget = nil
            notice = nil
            return true
        }
        // The controller refreshes results off the main thread for long chats.
        if let target = activeQuoteHighlight,
           !entries.indices.contains(target.entryIndex) || entries[target.entryIndex].id != target.entryID {
            clearQuoteHighlight()
        }
        return false
    }

    mutating func open() {
        isPresented = true
        notice = nil
    }

    mutating func close() {
        isPresented = false
        query = ""
        result = .empty()
        activeMatchIndex = nil
        notice = nil
        if jumpTarget?.kind == .searchMatch {
            jumpTarget = nil
        }
    }

    mutating func applySearchResult(
        _ newResult: ChatHistorySearchEngine.Result,
        preferredMatchID: String? = nil,
        emitJump: Bool = true
    ) {
        result = newResult
        if emitJump {
            clearQuoteHighlight()
            notice = nil
        }
        guard !newResult.matches.isEmpty else {
            activeMatchIndex = nil
            if jumpTarget?.kind == .searchMatch { jumpTarget = nil }
            return
        }
        let chosen: Int
        if let preferredMatchID,
           let preserved = newResult.matches.firstIndex(where: { $0.id == preferredMatchID }) {
            chosen = preserved
        } else {
            chosen = 0
        }
        activeMatchIndex = chosen
        if emitJump {
            emitSearchJump(for: newResult.matches[chosen], index: chosen)
        }
    }

    @discardableResult
    mutating func step(_ direction: ChatHistorySearchEngine.Direction) -> ChatHistorySearchEngine.Match? {
        guard let next = ChatHistorySearchEngine.nextMatchIndex(
            current: activeMatchIndex,
            total: result.matches.count,
            direction: direction
        ) else {
            return nil
        }
        activeMatchIndex = next
        activeQuoteHighlight = nil
        let match = result.matches[next]
        emitSearchJump(for: match, index: next)
        return match
    }

    @discardableResult
    mutating func selectMatch(at index: Int) -> ChatHistorySearchEngine.Match? {
        guard result.matches.indices.contains(index) else { return nil }
        activeMatchIndex = index
        activeQuoteHighlight = nil
        let match = result.matches[index]
        emitSearchJump(for: match, index: index)
        return match
    }

    @discardableResult
    mutating func jumpToQuote(_ quote: ChatQuoteReference, in entries: [Entry]) -> ChatQuoteAnchorResolver.Resolution {
        let resolution = ChatQuoteAnchorResolver.resolve(
            quote.anchor,
            in: entries,
            conversationID: conversationID,
            workerRouteID: workerRouteID
        )
        switch resolution {
        case .exact(let entryIndex, let entryID, let location, let length):
            jumpNonce += 1
            let target = ChatFeedJumpTarget(
                nonce: jumpNonce,
                kind: .quoteAnchor,
                conversationID: quote.anchor.conversationID,
                workerRouteID: quote.anchor.workerRouteID,
                entryIndex: entryIndex,
                entryID: entryID,
                utf16Location: location,
                utf16Length: length,
                label: "已定位 · \(quote.locationLabel)"
            )
            activeQuoteHighlight = target
            jumpTarget = target
            notice = nil
        case .wrongConversation:
            notice = "该引用属于其他聊天，无法在当前会话中定位。"
        case .missing(let reason):
            notice = reason
        }
        return resolution
    }

    /// Returning to the bottom consumes the navigation request without
    /// discarding the highlighted quote or the user's position in search.
    mutating func resumeFollowing() {
        jumpTarget = nil
    }

    mutating func clearQuoteHighlight() {
        activeQuoteHighlight = nil
        if jumpTarget?.kind == .quoteAnchor {
            jumpTarget = nil
        }
    }

    private mutating func emitSearchJump(for match: ChatHistorySearchEngine.Match, index: Int) {
        guard let conversationID else { return }
        jumpNonce += 1
        jumpTarget = ChatFeedJumpTarget(
            nonce: jumpNonce,
            kind: .searchMatch,
            conversationID: conversationID,
            workerRouteID: workerRouteID,
            entryIndex: match.entryIndex,
            entryID: match.entryID,
            utf16Location: match.utf16Location,
            utf16Length: match.utf16Length,
            label: "搜索匹配 \(index + 1)/\(result.matches.count) · \(match.role.displayLabel) 第 \(match.entryIndex + 1) 条"
        )
    }
}

/// Maps each `ChatMarkdown.Block` produced by `ChatMarkdown.blocks(_:)` back to
/// its exact raw UTF-16 span in the original source string without modifying `ChatMarkdown`.
enum ChatMarkdownSourceMap {
    struct BlockSpan: Equatable, Sendable {
        let blockIndex: Int
        let block: ChatMarkdown.Block
        /// UTF-16 range in the original (or LF-normalized) source covering the block's raw text.
        let rawRange: NSRange
        /// UTF-16 range of the inner content text (e.g. without fence/heading/list markers) when applicable.
        let contentRange: NSRange
    }

    private struct LineSpan {
        let text: String
        let location: Int
        let length: Int
        var end: Int { location + length }
    }

    static func map(_ source: String) -> [BlockSpan] {
        let lines = splitLineSpans(source)
        var spans = [BlockSpan]()
        var paragraphLines = [LineSpan]()

        func flushParagraph() {
            guard let first = paragraphLines.first, let last = paragraphLines.last else { return }
            let joined = paragraphLines.map(\.text).joined(separator: "\n")
            let rawRange = NSRange(location: first.location, length: max(0, last.end - first.location))
            spans.append(BlockSpan(
                blockIndex: spans.count,
                block: .paragraph(joined),
                rawRange: rawRange,
                contentRange: rawRange
            ))
            paragraphLines = []
        }

        var i = 0
        while i < lines.count {
            let lineSpan = lines[i]
            let raw = lineSpan.text
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            i += 1

            if trimmed.isEmpty {
                flushParagraph()
                continue
            }

            if let char = trimmed.first, char == "`" || char == "~" {
                let fence = trimmed.prefix { $0 == char }
                if fence.count >= 3 {
                    flushParagraph()
                    let language = trimmed.dropFirst(fence.count).split(whereSeparator: \.isWhitespace).first
                    let bodyStartIndex = i
                    while i < lines.count {
                        let candidate = lines[i].text.trimmingCharacters(in: .whitespaces)
                        if candidate.hasPrefix(fence) && candidate.allSatisfy({ $0 == char }) {
                            break
                        }
                        i += 1
                    }
                    let bodyLines = lines[bodyStartIndex..<i]
                    let bodyText = bodyLines.map(\.text).joined(separator: "\n")
                    let closeEnd = i < lines.count ? lines[i].end : (bodyLines.last?.end ?? lineSpan.end)
                    let rawRange = NSRange(location: lineSpan.location, length: max(0, closeEnd - lineSpan.location))
                    let contentRange: NSRange
                    if let firstBody = bodyLines.first, let lastBody = bodyLines.last {
                        contentRange = NSRange(location: firstBody.location, length: max(0, lastBody.end - firstBody.location))
                    } else {
                        contentRange = NSRange(location: lineSpan.end, length: 0)
                    }
                    spans.append(BlockSpan(
                        blockIndex: spans.count,
                        block: .code(language.map(String.init) ?? "", bodyText),
                        rawRange: rawRange,
                        contentRange: contentRange
                    ))
                    if i < lines.count { i += 1 }
                    continue
                }
            }

            if i < lines.count, trimmed.contains("|"), lines[i].text.contains("|") {
                let header = tableCells(trimmed)
                let rule = tableCells(lines[i].text)
                if !header.isEmpty, header.count == rule.count, rule.allSatisfy(isTableRule) {
                    flushParagraph()
                    var rows = [header]
                    var lastEnd = lines[i].end
                    i += 1
                    while i < lines.count && lines[i].text.contains("|") {
                        let row = tableCells(lines[i].text)
                        guard row.count == header.count else { break }
                        rows.append(row)
                        lastEnd = lines[i].end
                        i += 1
                    }
                    let rawRange = NSRange(location: lineSpan.location, length: max(0, lastEnd - lineSpan.location))
                    spans.append(BlockSpan(
                        blockIndex: spans.count,
                        block: .table(rows),
                        rawRange: rawRange,
                        contentRange: rawRange
                    ))
                    continue
                }
            }

            let words = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            if words.count == 2 {
                let marker = words[0]
                let text = String(words[1])
                if marker.count <= 6 && marker.allSatisfy({ $0 == "#" }) {
                    flushParagraph()
                    let rawRange = NSRange(location: lineSpan.location, length: lineSpan.length)
                    let contentOffset = contentStartOffset(in: raw, content: text)
                    let contentRange = NSRange(
                        location: lineSpan.location + contentOffset,
                        length: max(0, lineSpan.length - contentOffset)
                    )
                    spans.append(BlockSpan(
                        blockIndex: spans.count,
                        block: .heading(marker.count, text),
                        rawRange: rawRange,
                        contentRange: contentRange
                    ))
                    continue
                }
                let bullet = ["-", "+", "*"].contains(String(marker))
                let ordered = (2...10).contains(marker.count)
                    && (marker.last == "." || marker.last == ")")
                    && marker.dropLast().allSatisfy(\.isNumber)
                if bullet || ordered {
                    flushParagraph()
                    let indent = min(12, raw.prefix(while: \.isWhitespace).count)
                    let rawRange = NSRange(location: lineSpan.location, length: lineSpan.length)
                    let contentOffset = contentStartOffset(in: raw, content: text)
                    let contentRange = NSRange(
                        location: lineSpan.location + contentOffset,
                        length: max(0, lineSpan.length - contentOffset)
                    )
                    spans.append(BlockSpan(
                        blockIndex: spans.count,
                        block: .list(bullet ? "•" : String(marker), text, indent),
                        rawRange: rawRange,
                        contentRange: contentRange
                    ))
                    continue
                }
            }

            paragraphLines.append(lineSpan)
        }

        flushParagraph()
        return spans
    }

    private static func splitLineSpans(_ source: String) -> [LineSpan] {
        let ns = source as NSString
        let total = ns.length
        var lines = [LineSpan]()
        var lineStart = 0
        var i = 0
        while i < total {
            let unit = ns.character(at: i)
            if unit == 0x0D { // \r
                let lineLen = i - lineStart
                lines.append(LineSpan(
                    text: ns.substring(with: NSRange(location: lineStart, length: lineLen)),
                    location: lineStart,
                    length: lineLen
                ))
                if i + 1 < total && ns.character(at: i + 1) == 0x0A {
                    i += 2
                } else {
                    i += 1
                }
                lineStart = i
            } else if unit == 0x0A { // \n
                let lineLen = i - lineStart
                lines.append(LineSpan(
                    text: ns.substring(with: NSRange(location: lineStart, length: lineLen)),
                    location: lineStart,
                    length: lineLen
                ))
                i += 1
                lineStart = i
            } else {
                i += 1
            }
        }
        lines.append(LineSpan(
            text: ns.substring(with: NSRange(location: lineStart, length: total - lineStart)),
            location: lineStart,
            length: total - lineStart
        ))
        return lines
    }

    private static func contentStartOffset(in rawLine: String, content: String) -> Int {
        guard !content.isEmpty else { return 0 }
        let ns = rawLine as NSString
        let found = ns.range(of: content, options: [.backwards])
        return found.location == NSNotFound ? 0 : found.location
    }

    private static func isTableRule(_ cell: String) -> Bool {
        var rule = cell[...]
        if rule.first == ":" { rule = rule.dropFirst() }
        if rule.last == ":" { rule = rule.dropLast() }
        return !rule.isEmpty && rule.allSatisfy { $0 == "-" }
    }

    private static func tableCells(_ raw: String) -> [String] {
        var line = raw.trimmingCharacters(in: .whitespaces)[...]
        if line.first == "|" { line = line.dropFirst() }
        if line.last == "|" && !line.hasSuffix("\\|") { line = line.dropLast() }
        var columns = [String](), cell = "", code = false, escaped = false
        for c in line {
            if escaped {
                if c != "|" { cell.append("\\") }
                cell.append(c)
                escaped = false
            } else if c == "\\" {
                escaped = true
            } else if c == "|" && !code {
                columns.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
            } else {
                if c == "`" { code.toggle() }
                cell.append(c)
            }
        }
        if escaped { cell.append("\\") }
        columns.append(cell.trimmingCharacters(in: .whitespaces))
        return columns
    }
}

/// Pure highlighting engine shared by plain-text messages (`"你"`) and Markdown
/// replies (`ChatMarkdownView`). Distinguishes passive search matches, the exact
/// active search occurrence, and jumped-to quote ranges — including duplicate
/// occurrences inside the same message and multi-block quoted snippets.
enum ChatHighlightPlan {
    enum Emphasis: Equatable, Hashable, Sendable {
        case searchMatch
        case activeSearchMatch
        case quoteAnchor
    }

    struct RangeSpan: Equatable, Hashable, Sendable {
        let utf16Location: Int
        let utf16Length: Int
        let emphasis: Emphasis

        var utf16Range: NSRange {
            NSRange(location: utf16Location, length: utf16Length)
        }
    }

    struct TextPiece: Equatable, Hashable, Sendable {
        let text: String
        let emphasis: Emphasis?
    }

    struct MessageContext: Equatable, Sendable {
        let searchQuery: String?
        let activeSearchRange: NSRange?
        let activeQuoteRange: NSRange?

        var isEmpty: Bool {
            let hasQuery = !(searchQuery?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            return !hasQuery && activeSearchRange == nil && activeQuoteRange == nil
        }

        var isActivelyTargeted: Bool {
            activeSearchRange != nil || activeQuoteRange != nil
        }
    }

    struct BlockHighlight: Equatable, Sendable {
        let searchQuery: String?
        let activeSearchOccurrenceInBlock: Int?
        let activeQuoteNeedle: String?
        let activeQuoteOccurrenceInBlock: Int?
        let highlightWholeBlockAsQuote: Bool

        var hasAnyHighlight: Bool {
            let hasQuery = !(searchQuery?.isEmpty ?? true)
            return hasQuery || activeQuoteNeedle != nil || highlightWholeBlockAsQuote
        }

        var isActivelyTargeted: Bool {
            activeSearchOccurrenceInBlock != nil || activeQuoteNeedle != nil || highlightWholeBlockAsQuote
        }
    }

    /// Computes non-overlapping, sorted UTF-16 highlight spans for plain text (e.g. user bubbles).
    static func plainTextSpans(in text: String, context: MessageContext) -> [RangeSpan] {
        let ns = text as NSString
        let total = ns.length
        guard total > 0, !context.isEmpty else { return [] }

        var rawSpans = [RangeSpan]()
        if let query = context.searchQuery.map(ChatHistorySearchEngine.normalizedQuery), !query.isEmpty {
            var cursor = 0
            while cursor < total {
                let found = ns.range(of: query, options: [.caseInsensitive], range: NSRange(location: cursor, length: total - cursor))
                if found.location == NSNotFound || found.length == 0 { break }
                let isActive = context.activeSearchRange.map { NSEqualRanges($0, found) } ?? false
                rawSpans.append(RangeSpan(
                    utf16Location: found.location,
                    utf16Length: found.length,
                    emphasis: isActive ? .activeSearchMatch : .searchMatch
                ))
                cursor = found.location + max(1, found.length)
            }
        }
        if let active = context.activeSearchRange,
           active.location >= 0, active.length > 0, active.location + active.length <= total,
           !rawSpans.contains(where: { NSEqualRanges($0.utf16Range, active) && $0.emphasis == .activeSearchMatch }) {
            rawSpans.append(RangeSpan(utf16Location: active.location, utf16Length: active.length, emphasis: .activeSearchMatch))
        }
        if let quote = context.activeQuoteRange,
           quote.location >= 0, quote.length > 0, quote.location + quote.length <= total {
            rawSpans.append(RangeSpan(utf16Location: quote.location, utf16Length: quote.length, emphasis: .quoteAnchor))
        }
        return resolveOverlaps(rawSpans, totalLength: total)
    }

    /// Splits a string (or single Markdown run starting at `baseUTF16Offset`) into
    /// styled pieces corresponding to the given non-overlapping UTF-16 highlight spans.
    static func splitPieces(
        text: String,
        baseUTF16Offset: Int = 0,
        spans: [RangeSpan]
    ) -> [TextPiece] {
        guard !text.isEmpty else { return [] }
        guard !spans.isEmpty else { return [TextPiece(text: text, emphasis: nil)] }

        let ns = text as NSString
        let runStart = baseUTF16Offset
        let runEnd = baseUTF16Offset + ns.length
        var pieces = [TextPiece]()
        var cursor = 0

        for span in spans {
            let spanStart = span.utf16Location
            let spanEnd = span.utf16Location + span.utf16Length
            if spanEnd <= runStart { continue }
            if spanStart >= runEnd { break }

            let localStart = max(cursor, spanStart - runStart)
            let localEnd = min(ns.length, spanEnd - runStart)
            guard localEnd > localStart else { continue }

            if localStart > cursor,
               let beforeRange = ChatQuoteAnchorResolver.safeStringRange(
                for: NSRange(location: cursor, length: localStart - cursor),
                in: text
               ) {
                pieces.append(TextPiece(text: String(text[beforeRange]), emphasis: nil))
            }
            if let hitRange = ChatQuoteAnchorResolver.safeStringRange(
                for: NSRange(location: localStart, length: localEnd - localStart),
                in: text
            ) {
                pieces.append(TextPiece(text: String(text[hitRange]), emphasis: span.emphasis))
            }
            cursor = localEnd
        }

        if cursor < ns.length,
           let tailRange = ChatQuoteAnchorResolver.safeStringRange(
            for: NSRange(location: cursor, length: ns.length - cursor),
            in: text
           ) {
            pieces.append(TextPiece(text: String(text[tailRange]), emphasis: nil))
        }
        return pieces.isEmpty ? [TextPiece(text: text, emphasis: nil)] : pieces
    }

    /// Computes per-block highlight plans aligned to `ChatMarkdown.blocks(source)` indices.
    static func markdownBlockHighlights(for source: String, context: MessageContext) -> [Int: BlockHighlight] {
        guard !context.isEmpty else { return [:] }
        let spans = ChatMarkdownSourceMap.map(source)
        let query = context.searchQuery.map(ChatHistorySearchEngine.normalizedQuery)
        let activeQuery = (query?.isEmpty == false) ? query : nil
        let ns = source as NSString
        var result = [Int: BlockHighlight]()

        for span in spans {
            let blockStart = span.rawRange.location
            let blockEnd = NSMaxRange(span.rawRange)
            var activeSearchOcc: Int?
            var quoteNeedle: String?
            var quoteOcc: Int?
            var wholeBlockQuote = false

            if let activeRange = context.activeSearchRange,
               let activeQuery,
               activeRange.location >= blockStart && activeRange.location < blockEnd {
                // Count how many case-insensitive occurrences of `activeQuery` appear
                // in this block BEFORE `activeRange.location` (using contentRange when inside it).
                let countStart = (activeRange.location >= span.contentRange.location) ? span.contentRange.location : blockStart
                let prefixLen = max(0, activeRange.location - countStart)
                if prefixLen > 0, countStart + prefixLen <= ns.length {
                    let prefixRaw = ns.substring(with: NSRange(location: countStart, length: prefixLen))
                    let prefixPlain = plainVisibleText(fromMarkdownFragment: prefixRaw, block: span.block)
                    activeSearchOcc = countCaseInsensitiveOccurrences(of: activeQuery, in: prefixPlain)
                } else {
                    activeSearchOcc = 0
                }
            }

            if let quoteRange = context.activeQuoteRange {
                let overlapStart = max(blockStart, quoteRange.location)
                let overlapEnd = min(blockEnd, NSMaxRange(quoteRange))
                if overlapEnd > overlapStart, overlapEnd <= ns.length {
                    let contentStart = max(span.contentRange.location, overlapStart)
                    let contentEnd = min(max(span.contentRange.location, NSMaxRange(span.contentRange)), overlapEnd)
                    let effectiveStart = contentEnd > contentStart ? contentStart : overlapStart
                    let effectiveEnd = contentEnd > contentStart ? contentEnd : overlapEnd
                    let sliceRaw = ns.substring(with: NSRange(location: effectiveStart, length: effectiveEnd - effectiveStart))
                    let plainSlice = plainVisibleText(fromMarkdownFragment: sliceRaw, block: span.block)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !plainSlice.isEmpty {
                        quoteNeedle = plainSlice
                        let countBase = effectiveStart >= span.contentRange.location ? span.contentRange.location : blockStart
                        let beforeLen = max(0, effectiveStart - countBase)
                        if beforeLen > 0, countBase + beforeLen <= ns.length {
                            let beforeRaw = ns.substring(with: NSRange(location: countBase, length: beforeLen))
                            let beforePlain = plainVisibleText(fromMarkdownFragment: beforeRaw, block: span.block)
                            quoteOcc = countExactOccurrences(of: plainSlice, in: beforePlain)
                        } else {
                            quoteOcc = 0
                        }
                    } else {
                        wholeBlockQuote = true
                    }
                }
            }

            let blockPlan = BlockHighlight(
                searchQuery: activeQuery,
                activeSearchOccurrenceInBlock: activeSearchOcc,
                activeQuoteNeedle: quoteNeedle,
                activeQuoteOccurrenceInBlock: quoteOcc,
                highlightWholeBlockAsQuote: wholeBlockQuote
            )
            if blockPlan.hasAnyHighlight {
                result[span.blockIndex] = blockPlan
            }
        }
        return result
    }

    /// Computes highlight spans inside a single rendered Markdown block's visible plain text
    /// (e.g. `runs.map(\.text).joined()` for paragraphs/headings/lists/tables, or raw code text).
    static func blockTextSpans(in visibleText: String, plan: BlockHighlight) -> [RangeSpan] {
        let ns = visibleText as NSString
        let total = ns.length
        guard total > 0, plan.hasAnyHighlight else { return [] }

        var rawSpans = [RangeSpan]()
        if plan.highlightWholeBlockAsQuote {
            rawSpans.append(RangeSpan(utf16Location: 0, utf16Length: total, emphasis: .quoteAnchor))
        }
        if let query = plan.searchQuery, !query.isEmpty {
            var cursor = 0
            var occ = 0
            while cursor < total {
                let found = ns.range(of: query, options: [.caseInsensitive], range: NSRange(location: cursor, length: total - cursor))
                if found.location == NSNotFound || found.length == 0 { break }
                let isActive = plan.activeSearchOccurrenceInBlock == occ
                rawSpans.append(RangeSpan(
                    utf16Location: found.location,
                    utf16Length: found.length,
                    emphasis: isActive ? .activeSearchMatch : .searchMatch
                ))
                occ += 1
                cursor = found.location + max(1, found.length)
            }
        }
        if let needle = plan.activeQuoteNeedle, !needle.isEmpty {
            let targetOcc = plan.activeQuoteOccurrenceInBlock ?? 0
            if let found = findOccurrence(of: needle, in: visibleText, occurrence: targetOcc, caseInsensitive: false)
                ?? findOccurrence(of: needle, in: visibleText, occurrence: 0, caseInsensitive: true) {
                rawSpans.append(RangeSpan(utf16Location: found.location, utf16Length: found.length, emphasis: .quoteAnchor))
            } else {
                // Multi-line or partially stripped syntax fallback: highlight matching lines.
                var matchedLine = false
                for rawLine in needle.components(separatedBy: "\n") {
                    let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    if let found = findOccurrence(of: trimmed, in: visibleText, occurrence: 0, caseInsensitive: false) {
                        rawSpans.append(RangeSpan(utf16Location: found.location, utf16Length: found.length, emphasis: .quoteAnchor))
                        matchedLine = true
                    }
                }
                if !matchedLine {
                    rawSpans.append(RangeSpan(utf16Location: 0, utf16Length: total, emphasis: .quoteAnchor))
                }
            }
        }
        return resolveOverlaps(rawSpans, totalLength: total)
    }

    /// Distributes a table block's `BlockHighlight` across `(row, col)` cells so that
    /// duplicate matches inside Markdown tables highlight the exact active cell occurrence.
    static func tableCellHighlights(rows: [[String]], plan: BlockHighlight) -> [[BlockHighlight]] {
        var remainingSearch = plan.activeSearchOccurrenceInBlock
        var remainingQuote = plan.activeQuoteOccurrenceInBlock
        var result = [[BlockHighlight]]()
        for row in rows {
            var rowPlans = [BlockHighlight]()
            for cell in row {
                let plain = ChatMarkdown.inline(cell).map(\.text).joined()
                var cellActiveSearch: Int?
                if let rem = remainingSearch, let query = plan.searchQuery, !query.isEmpty {
                    let count = countCaseInsensitiveOccurrences(of: query, in: plain)
                    if rem < count {
                        cellActiveSearch = rem
                        remainingSearch = nil
                    } else {
                        remainingSearch = rem - count
                    }
                }
                var cellQuoteNeedle: String?
                var cellQuoteOcc: Int?
                if let needle = plan.activeQuoteNeedle, !needle.isEmpty {
                    let count = countExactOccurrences(of: needle, in: plain)
                    if let rem = remainingQuote {
                        if rem < count {
                            cellQuoteNeedle = needle
                            cellQuoteOcc = rem
                            remainingQuote = nil
                        } else if count > 0 {
                            remainingQuote = rem - count
                        }
                    } else if count > 0 {
                        cellQuoteNeedle = needle
                        cellQuoteOcc = 0
                    }
                }
                rowPlans.append(BlockHighlight(
                    searchQuery: plan.searchQuery,
                    activeSearchOccurrenceInBlock: cellActiveSearch,
                    activeQuoteNeedle: cellQuoteNeedle,
                    activeQuoteOccurrenceInBlock: cellQuoteOcc,
                    highlightWholeBlockAsQuote: plan.highlightWholeBlockAsQuote
                ))
            }
            result.append(rowPlans)
        }
        return result
    }

    private static func plainVisibleText(fromMarkdownFragment fragment: String, block: ChatMarkdown.Block) -> String {
        switch block {
        case .code:
            return fragment
        case .paragraph, .heading, .list, .table:
            return ChatMarkdown.inline(fragment).map(\.text).joined()
        }
    }

    private static func countCaseInsensitiveOccurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty, !haystack.isEmpty else { return 0 }
        let ns = haystack as NSString
        var count = 0
        var cursor = 0
        while cursor < ns.length {
            let found = ns.range(of: needle, options: [.caseInsensitive], range: NSRange(location: cursor, length: ns.length - cursor))
            if found.location == NSNotFound || found.length == 0 { break }
            count += 1
            cursor = found.location + max(1, found.length)
        }
        return count
    }

    private static func countExactOccurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty, !haystack.isEmpty else { return 0 }
        let ns = haystack as NSString
        var count = 0
        var cursor = 0
        while cursor < ns.length {
            let found = ns.range(of: needle, options: [], range: NSRange(location: cursor, length: ns.length - cursor))
            if found.location == NSNotFound || found.length == 0 { break }
            count += 1
            cursor = found.location + max(1, found.length)
        }
        return count
    }

    private static func findOccurrence(of needle: String, in haystack: String, occurrence: Int, caseInsensitive: Bool) -> NSRange? {
        guard !needle.isEmpty, !haystack.isEmpty else { return nil }
        let ns = haystack as NSString
        let options: NSString.CompareOptions = caseInsensitive ? [.caseInsensitive] : []
        var cursor = 0
        var seen = 0
        var lastFound: NSRange?
        while cursor < ns.length {
            let found = ns.range(of: needle, options: options, range: NSRange(location: cursor, length: ns.length - cursor))
            if found.location == NSNotFound || found.length == 0 { break }
            lastFound = found
            if seen == occurrence { return found }
            seen += 1
            cursor = found.location + max(1, found.length)
        }
        return lastFound
    }

    private static func priority(_ emphasis: Emphasis) -> Int {
        switch emphasis {
        case .searchMatch: return 1
        case .activeSearchMatch: return 2
        case .quoteAnchor: return 3
        }
    }

    /// Resolves overlapping highlight spans deterministically by priority:
    /// `.quoteAnchor > .activeSearchMatch > .searchMatch`.
    private static func resolveOverlaps(_ spans: [RangeSpan], totalLength: Int) -> [RangeSpan] {
        let clamped = spans.compactMap { span -> RangeSpan? in
            let start = max(0, min(totalLength, span.utf16Location))
            let end = max(0, min(totalLength, span.utf16Location + span.utf16Length))
            guard end > start else { return nil }
            return RangeSpan(utf16Location: start, utf16Length: end - start, emphasis: span.emphasis)
        }
        guard !clamped.isEmpty else { return [] }

        let ordered = clamped.sorted { $0.utf16Location < $1.utf16Location }
        var boundaries = Set<Int>()
        for span in ordered {
            boundaries.insert(span.utf16Location)
            boundaries.insert(span.utf16Location + span.utf16Length)
        }
        let sortedPoints = boundaries.sorted()
        var merged = [RangeSpan]()
        // Only three emphasis levels exist. Track their furthest active ends
        // instead of scanning every hit at each boundary in long replies.
        var ends = [Emphasis:Int]()
        var next = 0

        for i in 0..<(sortedPoints.count - 1) {
            let segStart = sortedPoints[i]
            let segEnd = sortedPoints[i + 1]
            guard segEnd > segStart else { continue }
            while next < ordered.count && ordered[next].utf16Location <= segStart {
                let span = ordered[next]
                ends[span.emphasis] = max(ends[span.emphasis] ?? 0, NSMaxRange(span.utf16Range))
                next += 1
            }
            guard let emphasis = ends.lazy.filter({ $0.value >= segEnd })
                .max(by:{ priority($0.key) < priority($1.key) })?.key else { continue }
            if let last = merged.last,
               last.emphasis == emphasis,
               last.utf16Location + last.utf16Length == segStart {
                merged[merged.count - 1] = RangeSpan(
                    utf16Location: last.utf16Location,
                    utf16Length: last.utf16Length + (segEnd - segStart),
                    emphasis: emphasis
                )
            } else {
                merged.append(RangeSpan(utf16Location: segStart, utf16Length: segEnd - segStart, emphasis: emphasis))
            }
        }
        return merged
    }
}

/// Sidecar persistence for staged composer quotes, outbox queue bindings (keyed by
/// stable `ChatOutbox.Item.id`), and sent-message quote anchors (bound directly to
/// actual persisted entry positions). Stored atomically in Application Support so it
/// survives switching chats, split panes, and restarts without mutating `Journal`'s
/// SQLite schema or `ChatOutbox` encoding.
final class ChatQuotePersistence: @unchecked Sendable {
    struct SentBinding: Codable, Equatable, Sendable {
        let entryIndex: Int
        let entryFingerprint: String
        let quotes: [ChatQuoteReference]
    }

    struct QueuedBinding: Codable, Equatable, Sendable {
        let itemID: UUID
        var composedPrompt: String?
        var quotes: [ChatQuoteReference]
        let createdAt: Date
    }

    struct PendingBinding: Codable, Equatable, Sendable {
        let id: UUID
        let promptFingerprint: String
        let composedPrompt: String?
        let minEntryIndex: Int?
        let quotes: [ChatQuoteReference]
        let createdAt: Date

        init(
            id: UUID = UUID(),
            promptFingerprint: String,
            composedPrompt: String? = nil,
            minEntryIndex: Int? = nil,
            quotes: [ChatQuoteReference],
            createdAt: Date = Date()
        ) {
            self.id = id
            self.promptFingerprint = promptFingerprint
            self.composedPrompt = composedPrompt
            self.minEntryIndex = minEntryIndex
            self.quotes = quotes
            self.createdAt = createdAt
        }
    }

    private struct StorePayload: Codable {
        var staged: [String: [ChatQuoteReference]] = [:]
        var queued: [String: [QueuedBinding]]? = [:]
        var sent: [String: [SentBinding]] = [:]
        var pending: [String: [PendingBinding]] = [:]
        var touchedAt: [String: Date] = [:]
    }

    static let shared = ChatQuotePersistence()
    private static let maxRetainedBuckets = 240
    private static let steerReceiptPrefix = "插话已送达 · "
    private static let builtInSkillHeaderPrefix = "[已选内置技能："
    private static let attachmentDisplaySeparator = "\n📎 "

    private let lock = NSLock()
    private let fileURL: URL?
    private var payload: StorePayload

    init(directory: URL? = nil) {
        let resolvedDir: URL?
        if let directory {
            resolvedDir = directory
        } else {
            resolvedDir = try? FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            ).appendingPathComponent("Sauger", isDirectory: true)
        }
        if let resolvedDir {
            try? FileManager.default.createDirectory(at: resolvedDir, withIntermediateDirectories: true)
            self.fileURL = resolvedDir.appendingPathComponent("chat-quotes-v1.json")
        } else {
            self.fileURL = nil
        }
        self.payload = Self.loadPayload(from: self.fileURL)
    }

    static func bucketKey(conversationID: String, workerRouteID: String? = nil) -> String {
        if let workerRouteID, !workerRouteID.isEmpty {
            return conversationID + "::worker::" + workerRouteID
        }
        return conversationID
    }

    func stagedQuotes(conversationID: String, workerRouteID: String? = nil) -> [ChatQuoteReference] {
        lock.lock()
        defer { lock.unlock() }
        return payload.staged[Self.bucketKey(conversationID: conversationID, workerRouteID: workerRouteID)] ?? []
    }

    func saveStagedQuotes(_ quotes: [ChatQuoteReference], conversationID: String, workerRouteID: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.bucketKey(conversationID: conversationID, workerRouteID: workerRouteID)
        if quotes.isEmpty {
            payload.staged.removeValue(forKey: key)
        } else {
            payload.staged[key] = quotes
            payload.touchedAt[key] = Date()
        }
        persistLocked()
    }

    // MARK: - Stable Outbox Queue Item Bindings

    /// Move only the submitted selection in the same sidecar write as its new
    /// binding. A user may have staged another reply while a Bot was preparing.
    private func consumeStagedLocked(_ quotes: [ChatQuoteReference], key: String) {
        guard let staged = payload.staged[key] else { return }
        let sent = Set(quotes.map(\.id))
        let remaining = staged.filter { !sent.contains($0.id) }
        payload.staged[key] = remaining.isEmpty ? nil : remaining
    }

    func recordQueuedQuotes(
        _ quotes: [ChatQuoteReference],
        itemID: UUID,
        composedPrompt: String? = nil,
        conversationID: String,
        workerRouteID: String? = nil
    ) {
        guard !quotes.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let key = Self.bucketKey(conversationID: conversationID, workerRouteID: workerRouteID)
        var map = payload.queued ?? [:]
        var list = map[key] ?? []
        list.removeAll { $0.itemID == itemID }
        list.append(QueuedBinding(
            itemID: itemID,
            composedPrompt: composedPrompt,
            quotes: quotes,
            createdAt: Date()
        ))
        map[key] = list
        payload.queued = map
        consumeStagedLocked(quotes, key:key)
        payload.touchedAt[key] = Date()
        persistLocked()
    }

    func queuedQuotes(itemID: UUID, conversationID: String, workerRouteID: String? = nil) -> [ChatQuoteReference] {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.bucketKey(conversationID: conversationID, workerRouteID: workerRouteID)
        return payload.queued?[key]?.first(where: { $0.itemID == itemID })?.quotes ?? []
    }

    func removeQueuedQuotes(itemID: UUID, conversationID: String, workerRouteID: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.bucketKey(conversationID: conversationID, workerRouteID: workerRouteID)
        guard var map = payload.queued, var list = map[key] else { return }
        let before = list.count
        list.removeAll { $0.itemID == itemID }
        guard list.count != before else { return }
        if list.isEmpty { map.removeValue(forKey: key) } else { map[key] = list }
        payload.queued = map
        persistLocked()
    }

    /// Merges quotes from multiple merged outbox items onto the new merged `ChatOutbox.Item.id`,
    /// preserving queue order and each separately submitted quote.
    func mergeQueuedQuotes(
        sourceIDs: [UUID],
        mergedID: UUID,
        mergedText: String? = nil,
        conversationID: String,
        workerRouteID: String? = nil
    ) {
        guard !sourceIDs.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let key = Self.bucketKey(conversationID: conversationID, workerRouteID: workerRouteID)
        guard var map = payload.queued, var list = map[key], !list.isEmpty else { return }

        var combined = [ChatQuoteReference]()
        var seenIDs = Set<UUID>()
        let sourceSet = Set(sourceIDs)
        for sourceID in sourceIDs {
            guard let binding = list.first(where: { $0.itemID == sourceID }) else { continue }
            for quote in binding.quotes {
                if seenIDs.insert(quote.id).inserted {
                    combined.append(quote)
                }
            }
        }

        if let mergedText { combined = ChatQuoteComposer.extractBlocks(in:mergedText, quotes:combined).quotes }
        let beforeCount = list.count
        list.removeAll { sourceSet.contains($0.itemID) || $0.itemID == mergedID }
        if !combined.isEmpty {
            list.append(QueuedBinding(
                itemID: mergedID,
                composedPrompt: mergedText,
                quotes: combined,
                createdAt: Date()
            ))
        }
        guard list.count != beforeCount || !combined.isEmpty else { return }
        if list.isEmpty { map.removeValue(forKey: key) } else { map[key] = list }
        payload.queued = map
        payload.touchedAt[key] = Date()
        persistLocked()
    }

    /// Synchronizes queued quote bindings with the live `ChatOutbox`:
    /// - Drops bindings for removed or abandoned queue items
    /// - Updates bindings for edited waiting items (dropping quotes deleted during editing)
    func reconcileQueuedQuotes(with outbox: ChatOutbox) {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.bucketKey(conversationID: outbox.conversation, workerRouteID: nil)
        guard var map = payload.queued, let list = map[key], !list.isEmpty else { return }

        let waitingByID = Dictionary(uniqueKeysWithValues: outbox.waiting.map { ($0.id, $0) })
        let liveIDs = Set((outbox.waiting + outbox.occupied).map(\.id))
        var mutated = false
        var kept = [QueuedBinding]()

        for var binding in list {
            guard liveIDs.contains(binding.itemID) else {
                mutated = true
                continue
            }
            if let waitingItem = waitingByID[binding.itemID], waitingItem.prompt != binding.composedPrompt {
                mutated = true
                let previous = ChatQuoteComposer.extractBlocks(in:binding.composedPrompt ?? "", quotes:binding.quotes)
                let retained = ChatQuoteComposer.extractBlocks(in:waitingItem.text, quotes:binding.quotes,
                                                                following:previous.following).quotes
                if retained.isEmpty {
                    continue
                }
                binding.composedPrompt = waitingItem.prompt
                binding.quotes = retained
            }
            kept.append(binding)
        }

        guard mutated else { return }
        if kept.isEmpty {
            map.removeValue(forKey: key)
        } else {
            map[key] = kept
            payload.touchedAt[key] = Date()
        }
        payload.queued = map
        persistLocked()
    }

    /// Directly binds quotes attached to a stable `ChatOutbox.Item.id` to the exact
    /// persisted `"你"` entry index written to `entries` / `Journal`, and consumes
    /// the queued item binding so it can never misbind any other message.
    @discardableResult
    func bindQueuedQuotes(
        itemID: UUID,
        entry: Entry,
        at entryIndex: Int,
        conversationID: String,
        workerRouteID: String? = nil
    ) -> [ChatQuoteReference] {
        guard entry.title == "你", entryIndex >= 0 else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let key = Self.bucketKey(conversationID: conversationID, workerRouteID: workerRouteID)
        guard var map = payload.queued, var list = map[key],
              let idx = list.firstIndex(where: { $0.itemID == itemID }) else {
            return []
        }
        let binding = list.remove(at: idx)
        if list.isEmpty { map.removeValue(forKey: key) } else { map[key] = list }
        payload.queued = map
        bindSentQuotesLocked(binding.quotes, entry: entry, at: entryIndex, key: key)
        persistLocked()
        return binding.quotes
    }

    /// Directly binds explicit quotes to the exact persisted `"你"` entry index
    /// (used by Bot turns, Worker turns, or any direct send without a `ChatOutbox.Item`).
    func bindSentQuotes(
        _ quotes: [ChatQuoteReference],
        entry: Entry,
        at entryIndex: Int,
        conversationID: String,
        workerRouteID: String? = nil
    ) {
        guard !quotes.isEmpty, entry.title == "你", entryIndex >= 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        let key = Self.bucketKey(conversationID: conversationID, workerRouteID: workerRouteID)
        bindSentQuotesLocked(quotes, entry: entry, at: entryIndex, key: key)
        consumeStagedLocked(quotes, key:key)
        persistLocked()
    }

    // MARK: - Fallback Pending Sent Bindings (Direct & Crash-Recovery Safe)

    func recordPendingSentQuotes(
        _ quotes: [ChatQuoteReference],
        composedPrompt: String,
        conversationID: String,
        workerRouteID: String? = nil,
        minEntryIndex: Int? = nil
    ) {
        guard !quotes.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let key = Self.bucketKey(conversationID: conversationID, workerRouteID: workerRouteID)
        let normalizedPrompt = Self.normalizeText(composedPrompt)
        let fp = ChatMessageAnchor.fingerprint(title: "你", text: normalizedPrompt)
        var list = payload.pending[key] ?? []
        list.append(PendingBinding(
            promptFingerprint: fp,
            composedPrompt: normalizedPrompt,
            minEntryIndex: minEntryIndex,
            quotes: quotes
        ))
        if list.count > 24 { list = Array(list.suffix(24)) }
        payload.pending[key] = list
        payload.touchedAt[key] = Date()
        persistLocked()
    }

    func discardLastPendingSentQuotes(
        composedPrompt: String,
        conversationID: String,
        workerRouteID: String? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.bucketKey(conversationID: conversationID, workerRouteID: workerRouteID)
        guard var list = payload.pending[key], !list.isEmpty else { return }
        let normalizedPrompt = Self.normalizeText(composedPrompt)
        let fp = ChatMessageAnchor.fingerprint(title: "你", text: normalizedPrompt)
        if let idx = list.lastIndex(where: { $0.promptFingerprint == fp }) {
            list.remove(at: idx)
            if list.isEmpty { payload.pending.removeValue(forKey: key) }
            else { payload.pending[key] = list }
            persistLocked()
        }
    }

    /// Reconciles persisted sent bindings and any fallback pending bindings against
    /// `entries`. Matches wrapped runtime forms (`插话已送达 · `, `$skill\n`,
    /// `[已选内置技能：...]\n`, and `\n📎 ...` attachments) by exact normalized body
    /// (never bare quote-prefix heuristics) and scans newest-first so earlier messages
    /// with the same quote prefix never steal a newer binding.
    @discardableResult
    func reconcileSentBindings(
        for entries: [Entry],
        conversationID: String,
        workerRouteID: String? = nil
    ) -> [Int: [ChatQuoteReference]] {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.bucketKey(conversationID: conversationID, workerRouteID: workerRouteID)
        var bindings = payload.sent[key] ?? []
        var mutated = false

        // Keep only bindings that still match the exact entry at `entryIndex`.
        let validBefore = bindings.count
        bindings = bindings.filter { binding in
            entries.indices.contains(binding.entryIndex)
                && entries[binding.entryIndex].title == "你"
                && ChatMessageAnchor.fingerprint(for: entries[binding.entryIndex]) == binding.entryFingerprint
        }
        if bindings.count != validBefore {
            mutated = true
        }

        if let pending = payload.pending[key], !pending.isEmpty {
            var boundIndices = Set(bindings.map(\.entryIndex))
            var remainingReversed = [PendingBinding]()
            for candidate in pending.reversed() {
                let minIndex = max(0, candidate.minEntryIndex ?? 0)
                var matchedEntryIndex: Int?
                for index in entries.indices.reversed() where index >= minIndex {
                    guard !boundIndices.contains(index) else { continue }
                    let entry = entries[index]
                    guard entry.title == "你" else { continue }
                    if Self.entryMatchesPending(entry, pending: candidate) {
                        matchedEntryIndex = index
                        break
                    }
                }
                if let index = matchedEntryIndex {
                    let entryFP = ChatMessageAnchor.fingerprint(for: entries[index])
                    bindings.append(SentBinding(entryIndex: index, entryFingerprint: entryFP, quotes: candidate.quotes))
                    boundIndices.insert(index)
                    mutated = true
                } else {
                    remainingReversed.append(candidate)
                }
            }
            let remaining = Array(remainingReversed.reversed())
            if remaining.count != pending.count {
                mutated = true
            }
            if remaining.isEmpty {
                payload.pending.removeValue(forKey: key)
            } else {
                payload.pending[key] = remaining
            }
        }

        if mutated {
            if bindings.isEmpty {
                payload.sent.removeValue(forKey: key)
            } else {
                payload.sent[key] = bindings
                payload.touchedAt[key] = Date()
            }
            persistLocked()
        }

        var map = [Int: [ChatQuoteReference]]()
        for item in bindings {
            map[item.entryIndex] = item.quotes
        }
        return map
    }

    func sentQuotes(for entry: Entry, at entryIndex: Int, conversationID: String, workerRouteID: String? = nil) -> [ChatQuoteReference] {
        guard entry.title == "你" else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let key = Self.bucketKey(conversationID: conversationID, workerRouteID: workerRouteID)
        let fp = ChatMessageAnchor.fingerprint(for: entry)
        return payload.sent[key]?.first(where: { $0.entryIndex == entryIndex && $0.entryFingerprint == fp })?.quotes ?? []
    }

    func clearConversation(_ conversationID: String) {
        lock.lock()
        defer { lock.unlock() }
        let prefix = conversationID + "::worker::"
        let queuedKeys = Set((payload.queued ?? [:]).keys)
        let keysToRemove = Set(payload.staged.keys)
            .union(queuedKeys)
            .union(payload.sent.keys)
            .union(payload.pending.keys)
            .union(payload.touchedAt.keys)
            .filter { $0 == conversationID || $0.hasPrefix(prefix) }
        guard !keysToRemove.isEmpty else { return }
        for key in keysToRemove {
            payload.staged.removeValue(forKey: key)
            payload.queued?.removeValue(forKey: key)
            payload.sent.removeValue(forKey: key)
            payload.pending.removeValue(forKey: key)
            payload.touchedAt.removeValue(forKey: key)
        }
        persistLocked()
    }

    func pruneAfterRewind(conversationID: String, keptCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.bucketKey(conversationID: conversationID, workerRouteID: nil)
        payload.staged.removeValue(forKey: key)
        payload.queued?.removeValue(forKey: key)
        payload.pending.removeValue(forKey: key)
        if let sent = payload.sent[key] {
            let kept = sent.compactMap { binding -> SentBinding? in
                guard binding.entryIndex < keptCount else { return nil }
                let validQuotes = binding.quotes.filter { $0.anchor.entryIndex < keptCount }
                guard !validQuotes.isEmpty else { return nil }
                return SentBinding(entryIndex: binding.entryIndex, entryFingerprint: binding.entryFingerprint, quotes: validQuotes)
            }
            if kept.isEmpty { payload.sent.removeValue(forKey: key) }
            else { payload.sent[key] = kept }
        }
        persistLocked()
    }

    func copyForFork(from sourceConversationID: String, to targetConversationID: String, throughEntryIndex maxIndex: Int) {
        lock.lock()
        defer { lock.unlock() }
        let srcKey = Self.bucketKey(conversationID: sourceConversationID, workerRouteID: nil)
        let dstKey = Self.bucketKey(conversationID: targetConversationID, workerRouteID: nil)
        guard let sent = payload.sent[srcKey], !sent.isEmpty else { return }
        let copied = sent.compactMap { binding -> SentBinding? in
            guard binding.entryIndex <= maxIndex else { return nil }
            let reanchored = binding.quotes.compactMap { quote -> ChatQuoteReference? in
                guard quote.anchor.entryIndex <= maxIndex else { return nil }
                let anchor = ChatMessageAnchor(
                    conversationID: targetConversationID,
                    workerRouteID: nil,
                    entryIndex: quote.anchor.entryIndex,
                    entryTitle: quote.anchor.entryTitle,
                    role: quote.anchor.role,
                    messageFingerprint: quote.anchor.messageFingerprint,
                    utf16Location: quote.anchor.utf16Location,
                    utf16Length: quote.anchor.utf16Length,
                    occurrenceIndex: quote.anchor.occurrenceIndex,
                    prefixContext: quote.anchor.prefixContext,
                    suffixContext: quote.anchor.suffixContext,
                    snippet: quote.anchor.snippet
                )
                return ChatQuoteReference(id: UUID(), anchor: anchor, quotedAt: quote.quotedAt)
            }
            guard !reanchored.isEmpty else { return nil }
            return SentBinding(entryIndex: binding.entryIndex, entryFingerprint: binding.entryFingerprint, quotes: reanchored)
        }
        guard !copied.isEmpty else { return }
        payload.sent[dstKey] = copied
        payload.touchedAt[dstKey] = Date()
        persistLocked()
    }

    private func bindSentQuotesLocked(_ quotes: [ChatQuoteReference], entry: Entry, at entryIndex: Int, key: String) {
        let entryFP = ChatMessageAnchor.fingerprint(for: entry)
        var bindings = payload.sent[key] ?? []
        bindings.removeAll { $0.entryIndex == entryIndex }
        bindings.append(SentBinding(entryIndex: entryIndex, entryFingerprint: entryFP, quotes: quotes))
        payload.sent[key] = bindings
        payload.touchedAt[key] = Date()
    }

    private static func normalizeText(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Generates exact normalized candidate bodies after unwrapping known runtime
    /// wrappers (`插话已送达 · `, leading `$skill` tag line, leading built-in skill
    /// header line, and trailing `\n📎 ...` attachment display line).
    private static func unwrappedCandidates(for rawEntryText: String) -> Set<String> {
        let base = normalizeText(rawEntryText)
        var variants = Set<String>()
        var queue = [String]()

        func enqueue(_ value: String) {
            let clean = normalizeText(value)
            if !clean.isEmpty && variants.insert(clean).inserted {
                queue.append(clean)
            }
        }
        enqueue(base)

        while !queue.isEmpty {
            let current = queue.removeFirst()

            // 1. Steer receipt prefix: "插话已送达 · <prompt>"
            if current.hasPrefix(steerReceiptPrefix) {
                enqueue(String(current.dropFirst(steerReceiptPrefix.count)))
            }

            // 2. Trailing attachment display suffix: "<prompt>\n📎 file1、file2"
            if let range = current.range(of: attachmentDisplaySeparator, options: .backwards) {
                let tail = current[range.upperBound...]
                if !tail.isEmpty && !tail.contains("\n") {
                    enqueue(String(current[..<range.lowerBound]))
                }
            }

            // 3. Leading project skill tag line: "$skill1 $skill2\n<body...>"
            if let nl = current.firstIndex(of: "\n") {
                let firstLine = String(current[..<nl]).trimmingCharacters(in: .whitespaces)
                let tokens = firstLine.split(whereSeparator: \.isWhitespace)
                if !tokens.isEmpty && tokens.allSatisfy({ $0.hasPrefix("$") && $0.count > 1 }) {
                    enqueue(String(current[current.index(after: nl)...]))
                }
                // 4. Leading built-in skill header line: "[已选内置技能：...]\n<body...>"
                if firstLine.hasPrefix(builtInSkillHeaderPrefix) && firstLine.hasSuffix("]") {
                    enqueue(String(current[current.index(after: nl)...]))
                }
            }
        }
        return variants
    }

    private static func entryMatchesPending(_ entry: Entry, pending: PendingBinding) -> Bool {
        let entryFP = ChatMessageAnchor.fingerprint(for: entry)
        if entryFP == pending.promptFingerprint {
            return true
        }
        let candidates = unwrappedCandidates(for: entry.text)
        if let expected = pending.composedPrompt {
            let normalizedExpected = normalizeText(expected)
            if candidates.contains(normalizedExpected) {
                return true
            }
            // Also check when pending prompt itself carried a built-in skill header or $skill prefix.
            let expectedVariants = unwrappedCandidates(for: normalizedExpected)
            if !candidates.isDisjoint(with: expectedVariants) {
                return true
            }
            return false
        }
        // Legacy PendingBinding without `composedPrompt` persisted: check fingerprints of unwrapped candidates only.
        for candidate in candidates {
            if ChatMessageAnchor.fingerprint(title: "你", text: candidate) == pending.promptFingerprint {
                return true
            }
        }
        return false
    }

    private func pruneOverflowLocked() {
        let queuedKeys = Set((payload.queued ?? [:]).keys)
        let allKeys = Set(payload.staged.keys)
            .union(queuedKeys)
            .union(payload.sent.keys)
            .union(payload.pending.keys)
        guard allKeys.count > Self.maxRetainedBuckets else { return }
        let sorted = allKeys.sorted { (payload.touchedAt[$0] ?? .distantPast) < (payload.touchedAt[$1] ?? .distantPast) }
        for key in sorted.prefix(allKeys.count - Self.maxRetainedBuckets) {
            payload.staged.removeValue(forKey: key)
            payload.queued?.removeValue(forKey: key)
            payload.sent.removeValue(forKey: key)
            payload.pending.removeValue(forKey: key)
            payload.touchedAt.removeValue(forKey: key)
        }
    }

    private func persistLocked() {
        pruneOverflowLocked()
        guard let fileURL else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .deferredToDate
        guard let data = try? encoder.encode(payload) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    private static func loadPayload(from url: URL?) -> StorePayload {
        guard let url, let data = try? Data(contentsOf: url) else { return StorePayload() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        return (try? decoder.decode(StorePayload.self, from: data)) ?? StorePayload()
    }
}
