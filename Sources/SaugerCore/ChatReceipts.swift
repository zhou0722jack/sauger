import Foundation

extension Notification.Name {
    static let chatReceiptsChanged = Notification.Name("Sauger.ChatReceipts.changed")
}

/// Persisted completion report delivered from a detached target chat back to
/// its originating chat. Stores only chat identities, outcome, timestamp,
/// consumption state, and a bounded sanitized answer — never prompts,
/// histories, credentials, tool payloads, or scope strings in user-visible entries.
struct ChatReceipt: Codable, Identifiable, Equatable, Sendable {
    struct ChatRef: Codable, Equatable, Hashable, Sendable {
        let project: String
        let scope: String
        let chatID: String
        let title: String

        init(project: String, scope: String, chatID: String, title: String) {
            self.project = project
            self.scope = scope
            self.chatID = chatID
            self.title = title
        }

        func sameChat(as other: ChatRef) -> Bool {
            project == other.project && scope == other.scope && chatID == other.chatID
        }

        func matches(scope: String, chatID: String, project: String? = nil) -> Bool {
            self.scope == scope && self.chatID == chatID && (project == nil || self.project == project)
        }

        func validated(role: String = "会话") throws -> ChatRef {
            let validProject = try ChatReceipts.validateProject(project, role: role)
            let validScope = try ChatReceipts.validateScope(scope, role: role)
            let validChatID = try ChatReceipts.validateChatID(chatID, role: role)
            let validTitle = try ChatReceipts.validateTitle(title, role: role)
            return ChatRef(project: validProject, scope: validScope, chatID: validChatID, title: validTitle)
        }
    }

    enum Outcome: String, Codable, CaseIterable, Sendable {
        case succeeded
        case failed
        case cancelled
        case interrupted

        var title: String {
            switch self {
            case .succeeded: return "已完成"
            case .failed: return "失败"
            case .cancelled: return "已取消"
            case .interrupted: return "已中断"
            }
        }

        var isFailure: Bool {
            self != .succeeded
        }
    }

    let id: Foundation.UUID
    let requestID: String
    let source: ChatRef
    let target: ChatRef
    let outcome: Outcome
    let answer: String
    let answerTruncated: Bool
    let createdAt: Date
    let consumedAt: Date?

    var isConsumed: Bool {
        consumedAt != nil
    }

    fileprivate func markingConsumed(at date: Date) -> ChatReceipt {
        ChatReceipt(
            id: id,
            requestID: requestID,
            source: source,
            target: target,
            outcome: outcome,
            answer: answer,
            answerTruncated: answerTruncated,
            createdAt: createdAt,
            consumedAt: date
        )
    }

    /// Builds a top-level user-visible `Entry` for the originating conversation.
    /// Includes target project, target chat title, outcome, timestamp, and bounded
    /// answer only; excludes scopes, endpoints, models, IDs, prompts, and credentials.
    func entry() -> Entry {
        var lines = [
            "目标项目：\(target.project) · 会话：\(target.title)",
            "状态：\(outcome.title) · 时间：\(Self.formatTimestamp(createdAt))",
            ""
        ]
        if answer.isEmpty {
            lines.append(answerTruncated ? "未附带答复内容（原内容已截断）。" : "未附带答复内容。")
        } else {
            lines.append(answer)
            if answerTruncated && !answer.hasSuffix("[已截断]") {
                lines.append("[已截断]")
            }
        }
        return Entry(
            "任务回执 · \(outcome.title)",
            lines.joined(separator: "\n"),
            created: createdAt,
            kind: .message,
            failure: outcome.isFailure,
            id: id
        )
    }

    private static func formatTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }
}

/// Single-process durable bounded store for cross-chat completion receipts.
/// Writes atomically to `<Application Support>/ChatReceipts/receipts-v1.json`
/// (or an injected directory). Deduplicates by `requestID`, including a bounded
/// tombstone ledger for evicted receipts. No external push or credentials.
final class ChatReceipts: @unchecked Sendable {
    enum RecordOutcome: Equatable, Sendable {
        case stored(ChatReceipt)
        case duplicate(ChatReceipt)
        case alreadyRetired(requestID: String, id: Foundation.UUID, outcome: ChatReceipt.Outcome)
    }

    static let shared = ChatReceipts()
    static let defaultMaxReceipts = 256
    static let hardMaxReceipts = 512
    static let defaultMaxAnswerBytes = 8_192
    static let hardMaxAnswerBytes = 16_384
    static let defaultMaxRetired = 512
    static let hardMaxRetired = 1_024
    static let maxProjectBytes = 255
    static let maxScopeBytes = 2_048
    static let maxChatIDBytes = 128
    static let maxRequestIDBytes = 128
    static let maxTitleLength = 80
    static let maxTitleBytes = 512
    static let maxStorageBytes = 32 * 1024 * 1024
    static let truncationSuffix = "\n[已截断]"

    private static let folderName = "ChatReceipts"
    private static let fileName = "receipts-v1.json"
    private static let lock = NSRecursiveLock()

    private static let forbiddenDisplay: CharacterSet = {
        var set = CharacterSet.controlCharacters.union(.newlines)
        for value in [0x061C, 0x200E, 0x200F] as [UInt32] {
            if let scalar = Unicode.Scalar(value) { set.insert(scalar) }
        }
        for value in 0x202A...0x202E {
            if let scalar = Unicode.Scalar(value) { set.insert(scalar) }
        }
        for value in 0x2066...0x2069 {
            if let scalar = Unicode.Scalar(value) { set.insert(scalar) }
        }
        return set
    }()

    private static let forbiddenScope: CharacterSet = {
        var set = CharacterSet.controlCharacters.subtracting(CharacterSet(charactersIn: "\n"))
        for value in [0x061C, 0x200E, 0x200F] as [UInt32] {
            if let scalar = Unicode.Scalar(value) { set.insert(scalar) }
        }
        for value in 0x202A...0x202E {
            if let scalar = Unicode.Scalar(value) { set.insert(scalar) }
        }
        for value in 0x2066...0x2069 {
            if let scalar = Unicode.Scalar(value) { set.insert(scalar) }
        }
        return set
    }()

    private static let forbiddenProject = CharacterSet(charactersIn: "/\\:").union(forbiddenDisplay)
    private static let forbiddenRequestID = CharacterSet.whitespacesAndNewlines.union(forbiddenDisplay)
    private static let bidiScalars: Set<UInt32> = {
        var set: Set<UInt32> = [0x061C, 0x200E, 0x200F]
        for value in UInt32(0x202A)...0x202E { set.insert(value) }
        for value in UInt32(0x2066)...0x2069 { set.insert(value) }
        return set
    }()

    private struct ChatKey: Codable, Equatable {
        let project: String
        let scope: String
        let chatID: String

        init(_ ref: ChatReceipt.ChatRef) {
            project = ref.project
            scope = ref.scope
            chatID = ref.chatID
        }

        func matches(scope: String, chatID: String, project: String?) -> Bool {
            self.scope == scope && self.chatID == chatID && (project == nil || self.project == project)
        }
    }

    private struct RetiredRecord: Codable, Equatable {
        let requestID: String
        let id: Foundation.UUID
        let sourceKey: ChatKey
        let targetKey: ChatKey
        let outcome: ChatReceipt.Outcome
        let answerTruncated: Bool
        let answerLength: Int
        let answerHash: UInt64
        let createdAt: Date
        let consumedAt: Date?

        init(_ receipt: ChatReceipt) {
            requestID = receipt.requestID
            id = receipt.id
            sourceKey = ChatKey(receipt.source)
            targetKey = ChatKey(receipt.target)
            outcome = receipt.outcome
            answerTruncated = receipt.answerTruncated
            answerLength = receipt.answer.utf8.count
            answerHash = ChatReceipts.fnv1a64(receipt.answer)
            createdAt = receipt.createdAt
            consumedAt = receipt.consumedAt
        }

        func matches(
            source: ChatReceipt.ChatRef,
            target: ChatReceipt.ChatRef,
            outcome: ChatReceipt.Outcome,
            answer: String,
            answerTruncated: Bool
        ) -> Bool {
            sourceKey == ChatKey(source)
                && targetKey == ChatKey(target)
                && self.outcome == outcome
                && self.answerTruncated == answerTruncated
                && answerLength == answer.utf8.count
                && answerHash == ChatReceipts.fnv1a64(answer)
        }
    }

    private struct StoreData: Codable, Equatable {
        static let currentVersion = 1
        var version: Int = Self.currentVersion
        var receipts: [ChatReceipt] = []
        var retired: [RetiredRecord] = []
    }

    private let directory: URL?
    let maxReceipts: Int
    let maxAnswerBytes: Int
    let maxRetired: Int

    init(
        directory: URL? = nil,
        maxReceipts: Int = ChatReceipts.defaultMaxReceipts,
        maxAnswerBytes: Int = ChatReceipts.defaultMaxAnswerBytes,
        maxRetired: Int = ChatReceipts.defaultMaxRetired
    ) {
        self.directory = directory
        self.maxReceipts = min(Self.hardMaxReceipts, max(1, maxReceipts))
        self.maxAnswerBytes = min(Self.hardMaxAnswerBytes, max(1, maxAnswerBytes))
        self.maxRetired = min(Self.hardMaxRetired, max(0, maxRetired))
    }

    /// Persists a completion report deduplicated by `requestID`.
    /// Returns `.stored` on first write, `.duplicate` on an identical retry of a
    /// live receipt, or `.alreadyRetired` when an identical retry matches an evicted
    /// receipt tombstone. Throws when `requestID` conflicts with different metadata
    /// or answer content.
    @discardableResult
    func record(
        requestID: String,
        source: ChatReceipt.ChatRef,
        target: ChatReceipt.ChatRef,
        outcome: ChatReceipt.Outcome,
        answer: String,
        answerTruncated: Bool = false,
        createdAt: Date = Date()
    ) throws -> RecordOutcome {
        let validRequestID = try Self.validateRequestID(requestID)
        let validSource = try source.validated(role: "来源")
        let validTarget = try target.validated(role: "目标")
        try Self.validateTimestamp(createdAt)
        let bounded = Self.boundAnswer(answer, maxBytes: maxAnswerBytes)
        let finalTruncated = answerTruncated || bounded.truncated

        return try mutate { state in
            if let existing = state.receipts.first(where: { $0.requestID == validRequestID }) {
                guard existing.source.sameChat(as: validSource),
                      existing.target.sameChat(as: validTarget),
                      existing.outcome == outcome,
                      existing.answer == bounded.text,
                      existing.answerTruncated == finalTruncated else {
                    throw Failure("请求标识已被其他完成回执使用，未重复写入")
                }
                return (.duplicate(existing), false)
            }
            if let tombstone = state.retired.first(where: { $0.requestID == validRequestID }) {
                guard tombstone.matches(
                    source: validSource,
                    target: validTarget,
                    outcome: outcome,
                    answer: bounded.text,
                    answerTruncated: finalTruncated
                ) else {
                    throw Failure("请求标识已被其他完成回执使用，未重复写入")
                }
                return (.alreadyRetired(requestID: tombstone.requestID, id: tombstone.id, outcome: tombstone.outcome), false)
            }
            let receipt = ChatReceipt(
                id: Foundation.UUID(),
                requestID: validRequestID,
                source: validSource,
                target: validTarget,
                outcome: outcome,
                answer: bounded.text,
                answerTruncated: finalTruncated,
                createdAt: createdAt,
                consumedAt: nil
            )
            state.receipts.append(receipt)
            evictIfNeeded(&state, protecting: receipt.id)
            return (.stored(receipt), true)
        }
    }

    func receipt(requestID: String) throws -> ChatReceipt? {
        let validRequestID = try Self.validateRequestID(requestID)
        return try withLock {
            try load().receipts.first { $0.requestID == validRequestID }
        }
    }

    func all(includeConsumed: Bool = true) throws -> [ChatReceipt] {
        try withLock {
            let items = try load().receipts.filter { includeConsumed || !$0.isConsumed }
            return Self.chronological(items)
        }
    }

    func receipts(
        for sourceScope: String,
        chatID: String,
        project: String? = nil,
        includeConsumed: Bool = true
    ) throws -> [ChatReceipt] {
        let validScope = try Self.validateScope(sourceScope, role: "来源")
        let validChatID = try Self.validateChatID(chatID, role: "来源")
        let validProject = try project.map { try Self.validateProject($0, role: "来源") }
        return try withLock {
            let items = try load().receipts.filter {
                $0.source.matches(scope: validScope, chatID: validChatID, project: validProject)
                    && (includeConsumed || !$0.isConsumed)
            }
            return Self.chronological(items)
        }
    }

    func pending(
        for sourceScope: String,
        chatID: String,
        project: String? = nil
    ) throws -> [ChatReceipt] {
        try receipts(for: sourceScope, chatID: chatID, project: project, includeConsumed: false)
    }

    func pendingCount(
        for sourceScope: String,
        chatID: String,
        project: String? = nil
    ) throws -> Int {
        try pending(for: sourceScope, chatID: chatID, project: project).count
    }

    /// Idempotently marks a single receipt belonging to the specified originating
    /// chat as consumed. Preserves the original `consumedAt` on repeat calls.
    @discardableResult
    func markConsumed(
        requestID: String,
        sourceScope: String,
        chatID: String,
        project: String? = nil,
        at date: Date = Date()
    ) throws -> ChatReceipt {
        let validRequestID = try Self.validateRequestID(requestID)
        let validScope = try Self.validateScope(sourceScope, role: "来源")
        let validChatID = try Self.validateChatID(chatID, role: "来源")
        let validProject = try project.map { try Self.validateProject($0, role: "来源") }
        try Self.validateTimestamp(date)

        return try mutate { state in
            guard let index = state.receipts.firstIndex(where: {
                $0.requestID == validRequestID
                    && $0.source.matches(scope: validScope, chatID: validChatID, project: validProject)
            }) else {
                throw Failure("未找到对应的完成回执")
            }
            if state.receipts[index].isConsumed {
                return (state.receipts[index], false)
            }
            let updated = state.receipts[index].markingConsumed(at: date)
            state.receipts[index] = updated
            return (updated, true)
        }
    }

    /// Atomically marks all unconsumed receipts for the specified originating chat
    /// as consumed and returns only the receipts newly marked in this call, sorted
    /// chronologically by `createdAt`.
    @discardableResult
    func markAllConsumed(
        for sourceScope: String,
        chatID: String,
        project: String? = nil,
        at date: Date = Date()
    ) throws -> [ChatReceipt] {
        let validScope = try Self.validateScope(sourceScope, role: "来源")
        let validChatID = try Self.validateChatID(chatID, role: "来源")
        let validProject = try project.map { try Self.validateProject($0, role: "来源") }
        try Self.validateTimestamp(date)

        return try mutate { state in
            var newlyConsumed = [ChatReceipt]()
            for index in state.receipts.indices {
                let item = state.receipts[index]
                guard !item.isConsumed,
                      item.source.matches(scope: validScope, chatID: validChatID, project: validProject) else {
                    continue
                }
                let updated = item.markingConsumed(at: date)
                state.receipts[index] = updated
                newlyConsumed.append(updated)
            }
            if newlyConsumed.isEmpty {
                return ([], false)
            }
            return (Self.chronological(newlyConsumed), true)
        }
    }

    /// Removes live receipts and retired tombstones owned by the specified
    /// originating chat (e.g. when deleting a conversation). Returns the count
    /// of removed live receipts.
    @discardableResult
    func remove(
        for sourceScope: String,
        chatID: String,
        project: String? = nil
    ) throws -> Int {
        let validScope = try Self.validateScope(sourceScope, role: "来源")
        let validChatID = try Self.validateChatID(chatID, role: "来源")
        let validProject = try project.map { try Self.validateProject($0, role: "来源") }

        return try mutate { state in
            let beforeLive = state.receipts.count
            let beforeRetired = state.retired.count
            state.receipts.removeAll {
                $0.source.matches(scope: validScope, chatID: validChatID, project: validProject)
            }
            state.retired.removeAll {
                $0.sourceKey.matches(scope: validScope, chatID: validChatID, project: validProject)
            }
            let removedLive = beforeLive - state.receipts.count
            let changed = removedLive > 0 || beforeRetired != state.retired.count
            return (removedLive, changed)
        }
    }

    /// Sanitizes control/bidi characters, normalizes line endings, trims outer
    /// whitespace, and truncates safely at a UTF-8 scalar boundary.
    static func boundAnswer(
        _ text: String,
        maxBytes: Int = ChatReceipts.defaultMaxAnswerBytes
    ) -> (text: String, truncated: Bool) {
        let limit = max(1, maxBytes)
        let cleaned = sanitizeAnswer(text)
        let bytes = Array(cleaned.utf8)
        guard bytes.count > limit else { return (cleaned, false) }
        guard limit > truncationSuffix.utf8.count else {
            return (truncateUTF8(bytes, maxBytes: limit), true)
        }
        let clipped = truncateUTF8(bytes, maxBytes: limit - truncationSuffix.utf8.count)
        return (clipped + truncationSuffix, true)
    }

    static func sanitizeAnswer(_ text: String) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(normalized.unicodeScalars.count)
        for scalar in normalized.unicodeScalars {
            if bidiScalars.contains(scalar.value) { continue }
            if !CharacterSet.controlCharacters.contains(scalar) || scalar == "\n" || scalar == "\t" {
                scalars.append(scalar)
            }
        }
        return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    fileprivate static func validateProject(_ value: String, role: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == value,
              value.utf8.count <= maxProjectBytes,
              value != ".",
              value != "..",
              value.rangeOfCharacter(from: forbiddenProject) == nil else {
            throw Failure("\(role)项目标识无效")
        }
        return value
    }

    fileprivate static func validateScope(_ value: String, role: String) throws -> String {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.utf8.count <= maxScopeBytes,
              value.rangeOfCharacter(from: forbiddenScope) == nil else {
            throw Failure("\(role)会话作用域无效")
        }
        return value
    }

    fileprivate static func validateChatID(_ value: String, role: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == value,
              value.utf8.count <= maxChatIDBytes,
              value.rangeOfCharacter(from: forbiddenDisplay) == nil else {
            throw Failure("\(role)会话标识无效")
        }
        return value
    }

    fileprivate static func validateTitle(_ value: String, role: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= maxTitleLength,
              trimmed.utf8.count <= maxTitleBytes,
              trimmed.rangeOfCharacter(from: forbiddenDisplay) == nil else {
            throw Failure("\(role)会话标题须为 1 至 \(maxTitleLength) 个字符的单行名称")
        }
        return trimmed
    }

    private static func validateRequestID(_ value: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == value,
              value.utf8.count <= maxRequestIDBytes,
              value.rangeOfCharacter(from: forbiddenRequestID) == nil else {
            throw Failure("请求标识无效，须为不含空白或控制字符的 1 至 \(maxRequestIDBytes) 字节文本")
        }
        return value
    }

    private static func validateTimestamp(_ date: Date) throws {
        guard date.timeIntervalSinceReferenceDate.isFinite else {
            throw Failure("完成回执时间戳无效")
        }
    }

    private static func truncateUTF8(_ bytes: [UInt8], maxBytes: Int) -> String {
        var end = min(max(0, maxBytes), bytes.count)
        while end > 0 && end < bytes.count && (bytes[end] & 0xC0) == 0x80 {
            end -= 1
        }
        return String(decoding: bytes[..<end], as: UTF8.self)
    }

    private static func fnv1a64(_ text: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }

    private static func chronological(_ items: [ChatReceipt]) -> [ChatReceipt] {
        items.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.createdAt != rhs.element.createdAt {
                    return lhs.element.createdAt < rhs.element.createdAt
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    private static func nextEvictionIndex(in receipts: [ChatReceipt], protecting protectedID: Foundation.UUID?) -> Int? {
        let candidates = receipts.indices.filter { receipts[$0].id != protectedID }
        guard let firstCandidate = candidates.first else { return nil }
        var consumedIndex: Int?
        for index in candidates {
            guard let consumedAt = receipts[index].consumedAt else { continue }
            guard let best = consumedIndex, let bestConsumedAt = receipts[best].consumedAt else {
                consumedIndex = index
                continue
            }
            if consumedAt < bestConsumedAt ||
                (consumedAt == bestConsumedAt && receipts[index].createdAt < receipts[best].createdAt) {
                consumedIndex = index
            }
        }
        if let consumedIndex { return consumedIndex }
        var oldestIndex = firstCandidate
        for index in candidates.dropFirst() {
            if receipts[index].createdAt < receipts[oldestIndex].createdAt {
                oldestIndex = index
            }
        }
        return oldestIndex
    }

    private func evictIfNeeded(_ state: inout StoreData, protecting protectedID: Foundation.UUID?) {
        while state.receipts.count > maxReceipts {
            guard let victimIndex = Self.nextEvictionIndex(in: state.receipts, protecting: protectedID) else { break }
            let victim = state.receipts.remove(at: victimIndex)
            if maxRetired > 0 {
                state.retired.append(RetiredRecord(victim))
            }
        }
        while state.retired.count > maxRetired {
            state.retired.removeFirst()
        }
    }

    private func withLock<T>(_ work: () throws -> T) rethrows -> T {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return try work()
    }

    private func mutate<T>(_ work: (inout StoreData) throws -> (result: T, changed: Bool)) throws -> T {
        var didChange = false
        let result: T = try withLock {
            var state = try load()
            let outcome = try work(&state)
            if outcome.changed {
                try save(state)
                didChange = true
            }
            return outcome.result
        }
        if didChange {
            // Never attach receipt contents, answers, titles, or scopes.
            NotificationCenter.default.post(name: .chatReceiptsChanged, object: nil)
        }
        return result
    }

    private func storageFile() throws -> URL {
        let fm = FileManager.default
        let base = try directory ?? fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        guard base.isFileURL else {
            throw Failure("完成回执目录无效")
        }
        var dir = base.appendingPathComponent(Self.folderName, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        guard try fm.attributesOfItem(atPath: dir.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw Failure("完成回执目录无效")
        }
        #if os(iOS)
        var dirValues = URLResourceValues()
        dirValues.isExcludedFromBackup = true
        try dir.setResourceValues(dirValues)
        #endif
        return dir.appendingPathComponent(Self.fileName)
    }

    private func load() throws -> StoreData {
        let file = try storageFile()
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else { return StoreData() }
        let attrs = try fm.attributesOfItem(atPath: file.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? NSNumber,
              size.intValue <= Self.maxStorageBytes else {
            throw Failure("完成回执数据文件不可用")
        }
        let data = try Data(contentsOf: file)
        guard let decoded = try? JSONDecoder().decode(StoreData.self, from: data) else {
            throw Failure("无法读取完成回执记录，已保留原文件")
        }
        guard decoded.version == StoreData.currentVersion else {
            throw Failure("完成回执记录版本不受支持，已保留原文件")
        }
        guard decoded.receipts.count <= Self.hardMaxReceipts,
              decoded.retired.count <= Self.hardMaxRetired else {
            throw Failure("完成回执记录超出数量上限，已保留原文件")
        }
        var seenLive = Set<String>()
        for item in decoded.receipts {
            guard item.answer.utf8.count <= Self.hardMaxAnswerBytes,
                  seenLive.insert(item.requestID).inserted else {
                throw Failure("完成回执记录内容异常，已保留原文件")
            }
        }
        var seenRetired = Set<String>()
        for item in decoded.retired {
            guard seenRetired.insert(item.requestID).inserted,
                  !seenLive.contains(item.requestID) else {
                throw Failure("完成回执记录内容异常，已保留原文件")
            }
        }
        return decoded
    }

    private func save(_ state: StoreData) throws {
        let data = try JSONEncoder().encode(state)
        guard data.count <= Self.maxStorageBytes else {
            throw Failure("完成回执数据超过大小上限，未写入")
        }
        var file = try storageFile()
        #if os(iOS)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var fileValues = URLResourceValues()
        fileValues.isExcludedFromBackup = true
        try file.setResourceValues(fileValues)
        #else
        try data.write(to: file, options: .atomic)
        #endif
    }
}
