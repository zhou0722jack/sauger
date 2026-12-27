import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Durable, single-process replay protection ledger for dispatched requests.
/// Callers must persist a reservation before creating a chat, sending a message,
/// or executing external work, and must never re-execute duplicates, failures,
/// or interrupted attempts under the same `(origin, requestKey)`.
///
/// Only non-secret metadata and a canonical SHA-256 digest of request arguments
/// are persisted. Raw prompts, titles, endpoints, parameters, and credentials
/// are never written to disk.
struct DispatchRequests: Sendable {
    static let defaultStorageKey = "dispatch-requests-v1"
    static let defaultMaxEntriesPerOrigin = 256
    static let defaultMaxOrigins = 64
    static let defaultMaxTotalEntries = 2048

    static let hardMaxEntriesPerOrigin = 2048
    static let hardMaxOrigins = 512
    static let hardMaxTotalEntries = 8192

    static let maxOriginBytes = 512
    static let maxRequestKeyBytes = 128
    static let maxActionBytes = 64
    static let maxProjectBytes = 255
    static let maxChatIDBytes = 128
    static let maxHashedTitleBytes = 1024
    static let maxHashedPromptBytes = 128 * 1024
    static let maxHashedModelBytes = 255
    static let maxEndpointBytes = 2048
    static let maxParameterCount = 64
    static let maxParameterKeyBytes = 128
    static let maxParameterValueBytes = 16 * 1024
    static let maxTotalHashedBytes = 256 * 1024
    static let maxSummaryBytes = 4096
    static let maxErrorBytes = 1024
    static let maxLedgerBytes = 8 * 1024 * 1024

    private static let ledgerVersion = 1
    private static let digestPrefix = "sha256:"
    private static let domainTag = "sauger.dispatch-request.v1"
    private static let launch = Foundation.UUID().uuidString
    private static let defaultFailureMessage = "请求执行失败，未自动重试"
    private static let defaultInterruptedMessage = "执行已中断，结果未确认。请先核对目标会话与项目变更，切勿自动重试。"
    private static let crashInterruptedMessage = "应用重启或进程中断，结果未确认。请先核对目标会话与项目变更，切勿自动重试。"

    private static let forbiddenBidi: CharacterSet = {
        var set = CharacterSet()
        for value in [0x061C, 0x200E, 0x200F] as [UInt32] {
            if let scalar = Unicode.Scalar(value) { set.insert(scalar) }
        }
        for value: UInt32 in 0x202A...0x202E {
            if let scalar = Unicode.Scalar(value) { set.insert(scalar) }
        }
        for value: UInt32 in 0x2066...0x2069 {
            if let scalar = Unicode.Scalar(value) { set.insert(scalar) }
        }
        return set
    }()

    private static let forbiddenDisplay = CharacterSet.controlCharacters
        .union(.newlines)
        .union(forbiddenBidi)

    private static let forbiddenOrigin = CharacterSet.whitespacesAndNewlines
        .union(forbiddenDisplay)

    private static let forbiddenProjectID = CharacterSet(charactersIn: "/\\:")
        .union(forbiddenDisplay)

    private static let forbiddenChatID = CharacterSet(charactersIn: "/\\:")
        .union(.whitespacesAndNewlines)
        .union(forbiddenDisplay)

    private static let allowedSummaryControl: Set<Unicode.Scalar> = ["\n", "\r", "\t"]

    enum Status: String, Codable, CaseIterable, Sendable {
        case reserved
        case started
        case succeeded
        case failed
        case interrupted

        var title: String {
            switch self {
            case .reserved: return "已预留"
            case .started: return "执行中"
            case .succeeded: return "已完成"
            case .failed: return "失败"
            case .interrupted: return "已中断"
            }
        }

        var isActive: Bool {
            self == .reserved || self == .started
        }

        var isTerminal: Bool {
            !isActive
        }
    }

    /// In-memory request descriptor used to validate and hash canonical arguments.
    /// Intentionally not `Codable` so prompts, titles, endpoints, and parameters
    /// cannot be serialized into the ledger by accident.
    struct Request: Sendable {
        let origin: String
        let requestKey: String
        let action: String
        let project: String?
        let targetChatID: String?
        let title: String?
        let prompt: String?
        let model: String?
        let endpoint: String?
        let parameters: [String: String]

        init(
            origin: String,
            requestKey: String,
            action: String,
            project: String? = nil,
            targetChatID: String? = nil,
            title: String? = nil,
            prompt: String? = nil,
            model: String? = nil,
            endpoint: String? = nil,
            parameters: [String: String] = [:]
        ) {
            self.origin = origin
            self.requestKey = requestKey
            self.action = action
            self.project = project
            self.targetChatID = targetChatID
            self.title = title
            self.prompt = prompt
            self.model = model
            self.endpoint = endpoint
            self.parameters = parameters
        }

        func digest() throws -> String {
            try DispatchRequests.canonicalDigest(for: self)
        }
    }

    /// In-memory single-process fencing lease returned only when a new
    /// reservation is durably committed. Intentionally not `Codable`.
    struct Lease: Equatable, Sendable {
        let origin: String
        let requestKey: String
        let argsDigest: String
        fileprivate let attemptToken: String
        fileprivate let process: String
    }

    /// Persisted ledger record containing only non-secret status metadata and
    /// the canonical argument digest. Never stores prompts or credentials.
    struct Record: Codable, Equatable, Sendable {
        let origin: String
        let requestKey: String
        let action: String
        let project: String?
        let targetChatID: String?
        let argsDigest: String
        let createdAt: Date
        fileprivate(set) var status: Status
        fileprivate(set) var chatID: String?
        fileprivate(set) var updatedAt: Date
        fileprivate(set) var startedAt: Date?
        fileprivate(set) var finishedAt: Date?
        fileprivate(set) var resultSummary: String?
        fileprivate(set) var errorSummary: String?
        fileprivate var attemptToken: String?
        fileprivate var process: String

        /// Safe dictionary payload suitable for `request_show`. Omits fencing
        /// tokens, process identifiers, prompts, titles, endpoints, and secrets.
        func fields() -> Object {
            var info: Object = [
                "origin": origin,
                "request_key": requestKey,
                "action": action,
                "status": status.rawValue,
                "status_title": status.title,
                "args_digest": argsDigest,
                "can_execute": false,
                "created_at": createdAt.timeIntervalSince1970,
                "updated_at": updatedAt.timeIntervalSince1970
            ]
            if let project { info["project"] = project }
            if let targetChatID { info["target_chat_id"] = targetChatID }
            if let chatID { info["chat_id"] = chatID }
            if let startedAt { info["started_at"] = startedAt.timeIntervalSince1970 }
            if let finishedAt { info["finished_at"] = finishedAt.timeIntervalSince1970 }
            if let resultSummary { info["result_summary"] = resultSummary }
            if let errorSummary { info["error_summary"] = errorSummary }
            return info
        }
    }

    enum Reservation: Equatable, Sendable {
        /// Newly committed reservation. Only this branch may proceed to create a
        /// chat, send a message, or start execution.
        case reserved(Lease, Record)
        /// Identical `(origin, requestKey)` and exact same arguments already exist.
        /// Never re-execute; inspect `record.status` (including failed/interrupted).
        case duplicate(Record)
        /// Same `(origin, requestKey)` already exists with different arguments.
        /// Reject without mutating the record or executing work.
        case conflict(Record)
    }

    private struct ExactKey: Hashable {
        let origin: Data
        let requestKey: Data

        init(_ origin: String, _ requestKey: String) {
            self.origin = Data(origin.utf8)
            self.requestKey = Data(requestKey.utf8)
        }
    }

    private struct Ledger: Codable, Equatable {
        var version: Int = DispatchRequests.ledgerVersion
        var entries: [Record] = []
    }

    let storageKey: String
    let maxEntriesPerOrigin: Int
    let maxOrigins: Int
    let maxTotalEntries: Int
    private let store: BotStore
    private let process: String

    init(
        store: BotStore = .shared,
        storageKey: String = DispatchRequests.defaultStorageKey,
        process: String? = nil,
        maxEntriesPerOrigin: Int = DispatchRequests.defaultMaxEntriesPerOrigin,
        maxOrigins: Int = DispatchRequests.defaultMaxOrigins,
        maxTotalEntries: Int = DispatchRequests.defaultMaxTotalEntries
    ) {
        self.store = store
        self.storageKey = storageKey
        self.process = process ?? Self.launch
        let clampedPerOrigin = min(Self.hardMaxEntriesPerOrigin, max(1, maxEntriesPerOrigin))
        let clampedOrigins = min(Self.hardMaxOrigins, max(1, maxOrigins))
        let clampedTotal = min(Self.hardMaxTotalEntries, max(1, maxTotalEntries))
        self.maxEntriesPerOrigin = min(clampedPerOrigin, clampedTotal)
        self.maxOrigins = clampedOrigins
        self.maxTotalEntries = clampedTotal
    }

    /// Reserves a request slot before creating a chat, sending a prompt, or
    /// starting any side effect. Concurrent duplicates are serialized inside
    /// `BotStore.transaction`; at most one caller receives `.reserved`.
    func reserve(_ request: Request, now: Date = Date()) throws -> Reservation {
        try Task.checkCancellation()
        try Self.validateTimestamp(now)
        try Self.validateLaunchID(process)
        let argsDigest = try Self.canonicalDigest(for: request)

        return try store.transaction {
            var ledger = try readAndValidate()
            if let index = ledger.entries.firstIndex(where: {
                Self.exactEqual($0.origin, request.origin) &&
                Self.exactEqual($0.requestKey, request.requestKey)
            }) {
                var existing = ledger.entries[index]
                let matchesArgs = Self.exactEqual(existing.argsDigest, argsDigest) &&
                    Self.exactEqual(existing.action, request.action) &&
                    Self.exactEqual(existing.project, request.project) &&
                    Self.exactEqual(existing.targetChatID, request.targetChatID)
                guard matchesArgs else {
                    return .conflict(existing)
                }
                if existing.status.isActive && !Self.exactEqual(existing.process, process) {
                    existing.status = .interrupted
                    existing.finishedAt = now
                    existing.updatedAt = Self.monotonicUpdate(existing.updatedAt, candidate: now)
                    existing.attemptToken = nil
                    existing.errorSummary = Self.crashInterruptedMessage
                    ledger.entries[index] = existing
                    try saveValidated(ledger)
                }
                return .duplicate(existing)
            }

            try ensureCapacity(for: request.origin, in: ledger)
            try Task.checkCancellation()

            let token = Foundation.UUID().uuidString
            let record = Record(
                origin: request.origin,
                requestKey: request.requestKey,
                action: request.action,
                project: request.project,
                targetChatID: request.targetChatID,
                argsDigest: argsDigest,
                createdAt: now,
                status: .reserved,
                chatID: nil,
                updatedAt: now,
                startedAt: nil,
                finishedAt: nil,
                resultSummary: nil,
                errorSummary: nil,
                attemptToken: token,
                process: process
            )
            ledger.entries.append(record)
            try saveValidated(ledger)
            let lease = Lease(
                origin: request.origin,
                requestKey: request.requestKey,
                argsDigest: argsDigest,
                attemptToken: token,
                process: process
            )
            return .reserved(lease, record)
        }
    }

    /// Durably binds the target or newly created `chatID` and transitions the
    /// reservation from `.reserved` to `.started`.
    @discardableResult
    func markStarted(_ lease: Lease, chatID: String, now: Date = Date()) throws -> Record {
        try Self.validateTimestamp(now)
        try Self.validateChatID(chatID)
        return try mutate(lease) { record in
            guard record.status == .reserved else {
                throw Failure("请求已开始或已结束，不能重复标记启动")
            }
            if let target = record.targetChatID, !Self.exactEqual(target, chatID) {
                throw Failure("目标会话编号与预留请求不一致，已拒绝标记启动")
            }
            record.status = .started
            record.chatID = chatID
            record.startedAt = now
            record.updatedAt = Self.monotonicUpdate(record.updatedAt, candidate: now)
        }
    }

    /// Marks an active reservation as `.succeeded`. Callers must pass only a
    /// non-secret summary; never pass prompts, API keys, or credentials.
    @discardableResult
    func finish(
        _ lease: Lease,
        chatID: String? = nil,
        resultSummary: String? = nil,
        now: Date = Date()
    ) throws -> Record {
        try Self.validateTimestamp(now)
        if let chatID { try Self.validateChatID(chatID) }
        let summary = Self.sanitizedSummary(resultSummary, maxBytes: Self.maxSummaryBytes)
        return try mutate(lease) { record in
            try Self.bindChatID(chatID, into: &record)
            record.status = .succeeded
            record.resultSummary = summary
            record.errorSummary = nil
            record.finishedAt = now
            record.updatedAt = Self.monotonicUpdate(record.updatedAt, candidate: now)
            record.attemptToken = nil
        }
    }

    /// Marks an active reservation as `.failed`. Failed requests are never
    /// re-executed automatically on retry under the same `(origin, requestKey)`.
    @discardableResult
    func fail(
        _ lease: Lease,
        chatID: String? = nil,
        error: String? = nil,
        now: Date = Date()
    ) throws -> Record {
        try Self.validateTimestamp(now)
        if let chatID { try Self.validateChatID(chatID) }
        let summary = Self.sanitizedSummary(error, maxBytes: Self.maxErrorBytes) ?? Self.defaultFailureMessage
        return try mutate(lease) { record in
            try Self.bindChatID(chatID, into: &record)
            record.status = .failed
            record.resultSummary = nil
            record.errorSummary = summary
            record.finishedAt = now
            record.updatedAt = Self.monotonicUpdate(record.updatedAt, candidate: now)
            record.attemptToken = nil
        }
    }

    /// Marks an active reservation as `.interrupted` when an in-process
    /// cancellation or uncertain failure occurs after side effects may have run.
    @discardableResult
    func markInterrupted(
        _ lease: Lease,
        chatID: String? = nil,
        reason: String? = nil,
        now: Date = Date()
    ) throws -> Record {
        try Self.validateTimestamp(now)
        if let chatID { try Self.validateChatID(chatID) }
        let summary = Self.sanitizedSummary(reason, maxBytes: Self.maxErrorBytes) ?? Self.defaultInterruptedMessage
        return try mutate(lease) { record in
            try Self.bindChatID(chatID, into: &record)
            record.status = .interrupted
            record.resultSummary = nil
            record.errorSummary = summary
            record.finishedAt = now
            record.updatedAt = Self.monotonicUpdate(record.updatedAt, candidate: now)
            record.attemptToken = nil
        }
    }

    /// Transitions any `.reserved` or `.started` records owned by a previous
    /// process instance to `.interrupted`, preserving their bound `chatID`.
    /// Safe to call repeatedly; never modifies live records of this process.
    @discardableResult
    func recoverInterrupted(now: Date = Date()) throws -> Int {
        try Self.validateTimestamp(now)
        try Self.validateLaunchID(process)
        return try store.transaction {
            var ledger = try readAndValidate()
            var count = 0
            for index in ledger.entries.indices {
                guard ledger.entries[index].status.isActive,
                      !Self.exactEqual(ledger.entries[index].process, process) else { continue }
                ledger.entries[index].status = .interrupted
                ledger.entries[index].finishedAt = now
                ledger.entries[index].updatedAt = Self.monotonicUpdate(ledger.entries[index].updatedAt, candidate: now)
                ledger.entries[index].attemptToken = nil
                ledger.entries[index].errorSummary = Self.crashInterruptedMessage
                count += 1
            }
            if count > 0 {
                try saveValidated(ledger)
            }
            return count
        }
    }

    /// Read-only status lookup scoped to the exact `(origin, requestKey)` pair,
    /// suitable for `request_show`. Never mutates persisted state.
    func lookup(origin: String, requestKey: String) throws -> Record? {
        try Self.validateOrigin(origin)
        try Self.validateRequestKey(requestKey)
        return try store.transaction {
            let ledger = try readAndValidate()
            return ledger.entries.first {
                Self.exactEqual($0.origin, origin) &&
                Self.exactEqual($0.requestKey, requestKey)
            }
        }
    }

    /// Read-only per-origin listing sorted newest first.
    func list(origin: String, offset: Int = 0, limit: Int = 20) throws -> [Record] {
        try Self.validateOrigin(origin)
        guard offset >= 0, (1...100).contains(limit) else {
            throw Failure("请求列表分页参数无效")
        }
        return try store.transaction {
            let ledger = try readAndValidate()
            let sorted = ledger.entries
                .filter { Self.exactEqual($0.origin, origin) }
                .sorted { lhs, rhs in
                    if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                    if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
                    return lhs.requestKey.utf8.lexicographicallyPrecedes(rhs.requestKey.utf8)
                }
            return Array(sorted.dropFirst(offset).prefix(limit))
        }
    }

    /// Explicitly removes only `.succeeded` records for one origin beyond the
    /// newest `keepLatest` succeeded entries (and strictly older than `olderThan`
    /// when supplied). Active, failed, and interrupted records are never pruned.
    @discardableResult
    func pruneSucceeded(origin: String, keepLatest: Int = 0, olderThan: Date? = nil) throws -> Int {
        try Self.validateOrigin(origin)
        guard keepLatest >= 0 else {
            throw Failure("保留数量不能为负数")
        }
        if let olderThan { try Self.validateTimestamp(olderThan) }
        return try store.transaction {
            var ledger = try readAndValidate()
            let succeeded = ledger.entries.indices
                .filter { index in
                    let record = ledger.entries[index]
                    return Self.exactEqual(record.origin, origin) && record.status == .succeeded
                }
                .sorted { lhs, rhs in
                    let left = ledger.entries[lhs]
                    let right = ledger.entries[rhs]
                    let leftDate = left.finishedAt ?? left.updatedAt
                    let rightDate = right.finishedAt ?? right.updatedAt
                    if leftDate != rightDate { return leftDate > rightDate }
                    if left.createdAt != right.createdAt { return left.createdAt > right.createdAt }
                    return left.requestKey.utf8.lexicographicallyPrecedes(right.requestKey.utf8)
                }
            var removeIndices = Set<Int>()
            for index in succeeded.dropFirst(keepLatest) {
                if let cutoff = olderThan {
                    let finished = ledger.entries[index].finishedAt ?? ledger.entries[index].updatedAt
                    guard finished < cutoff else { continue }
                }
                removeIndices.insert(index)
            }
            guard !removeIndices.isEmpty else { return 0 }
            ledger.entries = ledger.entries.enumerated().compactMap { offset, element in
                removeIndices.contains(offset) ? nil : element
            }
            try saveValidated(ledger)
            return removeIndices.count
        }
    }

    private func mutate(_ lease: Lease, _ body: (inout Record) throws -> Void) throws -> Record {
        try Self.validateLaunchID(process)
        guard Self.exactEqual(lease.process, process) else {
            throw Failure("请求租约属于已变更的进程，拒绝更新")
        }
        try Self.validateOrigin(lease.origin)
        try Self.validateRequestKey(lease.requestKey)
        try Self.validateDigest(lease.argsDigest)
        guard Foundation.UUID(uuidString: lease.attemptToken) != nil else {
            throw Failure("请求租约令牌无效")
        }
        return try store.transaction {
            var ledger = try readAndValidate()
            guard let index = ledger.entries.firstIndex(where: {
                Self.exactEqual($0.origin, lease.origin) &&
                Self.exactEqual($0.requestKey, lease.requestKey)
            }) else {
                throw Failure("找不到对应的请求预留记录")
            }
            var record = ledger.entries[index]
            guard record.status.isActive,
                  Self.exactEqual(record.process, process),
                  Self.exactEqual(record.argsDigest, lease.argsDigest),
                  let token = record.attemptToken,
                  Self.exactEqual(token, lease.attemptToken) else {
                throw Failure("请求已结束或执行租约已失效，拒绝覆盖结果")
            }
            try body(&record)
            try Self.validateRecord(record)
            ledger.entries[index] = record
            try saveValidated(ledger)
            return record
        }
    }

    private func readAndValidate() throws -> Ledger {
        let ledger = try store.load(storageKey, as: Ledger.self) ?? Ledger()
        try Self.validateLedger(ledger)
        return ledger
    }

    private func saveValidated(_ ledger: Ledger) throws {
        try Self.validateLedger(ledger)
        let encoded = try JSONEncoder().encode(ledger)
        guard encoded.count <= Self.maxLedgerBytes else {
            throw Failure("请求去重台账超过 8 MiB 上限，请先清理旧的已完成记录")
        }
        try store.save(ledger, for: storageKey)
    }

    private func ensureCapacity(for origin: String, in ledger: Ledger) throws {
        let originEntries = ledger.entries.filter { Self.exactEqual($0.origin, origin) }
        if originEntries.count >= maxEntriesPerOrigin {
            if originEntries.contains(where: { $0.status == .succeeded }) {
                throw Failure("当前来源的请求台账已达上限（\(maxEntriesPerOrigin) 条），请先清理旧的已完成记录后再发起新请求")
            }
            throw Failure("当前来源的未完成、中断或失败请求已达上限（\(maxEntriesPerOrigin) 条），请先核对并处理现有请求")
        }
        if ledger.entries.count >= maxTotalEntries {
            throw Failure("全局请求台账已达上限（\(maxTotalEntries) 条），请先清理旧的已完成记录后再发起新请求")
        }
        if originEntries.isEmpty {
            let distinctOrigins = Set(ledger.entries.map { Data($0.origin.utf8) })
            guard distinctOrigins.count < maxOrigins else {
                throw Failure("请求来源数量已达上限（\(maxOrigins) 个），请先清理旧的已完成来源记录")
            }
        }
    }

    private static func bindChatID(_ chatID: String?, into record: inout Record) throws {
        guard let chatID else { return }
        if let existing = record.chatID, !Self.exactEqual(existing, chatID) {
            throw Failure("会话编号与已记录的会话不一致，拒绝覆盖")
        }
        if let target = record.targetChatID, !Self.exactEqual(target, chatID) {
            throw Failure("目标会话编号与预留请求不一致，拒绝覆盖")
        }
        record.chatID = chatID
    }

    private static func monotonicUpdate(_ current: Date, candidate: Date) -> Date {
        candidate >= current ? candidate : current
    }

    private static func exactEqual(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }

    private static func exactEqual(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (left?, right?): return exactEqual(left, right)
        default: return false
        }
    }

    private static func canonicalDigest(for request: Request) throws -> String {
        try validateOrigin(request.origin)
        try validateRequestKey(request.requestKey)
        try validateAction(request.action)
        if let project = request.project { try validateProjectID(project) }
        if let targetChatID = request.targetChatID { try validateChatID(targetChatID) }
        if let title = request.title {
            guard title.utf8.count <= maxHashedTitleBytes, !title.contains("\0") else {
                throw Failure("请求标题超过长度上限或包含空字符")
            }
        }
        if let prompt = request.prompt {
            guard prompt.utf8.count <= maxHashedPromptBytes, !prompt.contains("\0") else {
                throw Failure("请求提示词超过长度上限或包含空字符")
            }
        }
        if let model = request.model {
            guard !model.isEmpty, model.utf8.count <= maxHashedModelBytes,
                  model == model.trimmingCharacters(in: .whitespacesAndNewlines),
                  model.rangeOfCharacter(from: forbiddenOrigin) == nil else {
                throw Failure("请求模型名称无效")
            }
        }
        if let endpoint = request.endpoint {
            try validateEndpoint(endpoint)
        }
        guard request.parameters.count <= maxParameterCount else {
            throw Failure("请求附加参数数量超过上限（\(maxParameterCount) 个）")
        }

        var totalBytes = 0
        func addCount(_ count: Int) throws {
            totalBytes += count
            guard totalBytes <= maxTotalHashedBytes else {
                throw Failure("请求参数总大小超过 256 KiB 上限")
            }
        }

        var canonical = Data()
        canonical.append(contentsOf: domainTag.utf8)
        canonical.append(0)

        func appendUInt64(_ value: UInt64) {
            var be = value.bigEndian
            withUnsafeBytes(of: &be) { canonical.append(contentsOf: $0) }
        }

        func appendString(_ value: String) throws {
            let utf8 = value.utf8
            try addCount(utf8.count)
            appendUInt64(UInt64(utf8.count))
            canonical.append(contentsOf: utf8)
        }

        func appendOptional(_ tag: String, _ value: String?) throws {
            canonical.append(contentsOf: tag.utf8)
            canonical.append(0)
            if let value {
                canonical.append(1)
                try appendString(value)
            } else {
                canonical.append(0)
            }
        }

        try appendOptional("origin", request.origin)
        try appendOptional("request_key", request.requestKey)
        try appendOptional("action", request.action)
        try appendOptional("project", request.project)
        try appendOptional("target_chat_id", request.targetChatID)
        try appendOptional("title", request.title)
        try appendOptional("prompt", request.prompt)
        try appendOptional("model", request.model)
        try appendOptional("endpoint", request.endpoint)

        canonical.append(contentsOf: "parameters".utf8)
        canonical.append(0)
        appendUInt64(UInt64(request.parameters.count))
        let sortedParameters = request.parameters.sorted {
            $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
        }
        for (key, value) in sortedParameters {
            guard !key.isEmpty, key.utf8.count <= maxParameterKeyBytes,
                  key.rangeOfCharacter(from: forbiddenOrigin) == nil,
                  value.utf8.count <= maxParameterValueBytes,
                  !value.contains("\0") else {
                throw Failure("请求附加参数无效或超过大小上限")
            }
            try appendString(key)
            try appendString(value)
        }

        return digestPrefix + sha256Hex(canonical)
    }

    private static func validateLedger(_ ledger: Ledger) throws {
        guard ledger.version == ledgerVersion else {
            throw Failure("不支持的请求去重台账版本")
        }
        guard ledger.entries.count <= hardMaxTotalEntries else {
            throw Failure("请求去重台账条数超出安全上限")
        }
        var seen = Set<ExactKey>()
        var perOriginCounts = [Data: Int]()
        for record in ledger.entries {
            try validateRecord(record)
            let pair = ExactKey(record.origin, record.requestKey)
            guard seen.insert(pair).inserted else {
                throw Failure("请求去重台账存在重复键，已拒绝继续操作")
            }
            let originBytes = pair.origin
            let count = (perOriginCounts[originBytes] ?? 0) + 1
            guard count <= hardMaxEntriesPerOrigin else {
                throw Failure("请求去重台账中单个来源的记录超出安全上限")
            }
            perOriginCounts[originBytes] = count
        }
        guard perOriginCounts.count <= hardMaxOrigins else {
            throw Failure("请求去重台账的来源数量超出安全上限")
        }
    }

    private static func validateRecord(_ record: Record) throws {
        try validateOrigin(record.origin)
        try validateRequestKey(record.requestKey)
        try validateAction(record.action)
        if let project = record.project { try validateProjectID(project) }
        if let targetChatID = record.targetChatID { try validateChatID(targetChatID) }
        if let chatID = record.chatID { try validateChatID(chatID) }
        if let target = record.targetChatID, let chatID = record.chatID, !exactEqual(target, chatID) {
            throw Failure("请求去重台账中的目标会话与实际会话不一致")
        }
        try validateDigest(record.argsDigest)
        try validateLaunchID(record.process)
        try validateTimestamp(record.createdAt)
        try validateTimestamp(record.updatedAt)
        if let startedAt = record.startedAt { try validateTimestamp(startedAt) }
        if let finishedAt = record.finishedAt { try validateTimestamp(finishedAt) }

        if let summary = record.resultSummary {
            guard summary.utf8.count <= maxSummaryBytes, isSafeSummary(summary) else {
                throw Failure("请求去重台账的结果摘要无效")
            }
        }
        if let error = record.errorSummary {
            guard error.utf8.count <= maxErrorBytes, isSafeSummary(error) else {
                throw Failure("请求去重台账的错误摘要无效")
            }
        }

        switch record.status {
        case .reserved:
            guard let token = record.attemptToken, Foundation.UUID(uuidString: token) != nil,
                  record.startedAt == nil, record.finishedAt == nil,
                  record.resultSummary == nil, record.errorSummary == nil,
                  record.chatID == nil else {
                throw Failure("请求去重台账的预留记录状态不一致")
            }
        case .started:
            guard let token = record.attemptToken, Foundation.UUID(uuidString: token) != nil,
                  record.startedAt != nil, record.finishedAt == nil,
                  record.resultSummary == nil, record.errorSummary == nil,
                  record.chatID != nil else {
                throw Failure("请求去重台账的执行中记录状态不一致")
            }
        case .succeeded:
            guard record.attemptToken == nil, record.finishedAt != nil,
                  record.errorSummary == nil else {
                throw Failure("请求去重台账的完成记录状态不一致")
            }
        case .failed, .interrupted:
            guard record.attemptToken == nil, record.finishedAt != nil,
                  record.resultSummary == nil else {
                throw Failure("请求去重台账的失败或中断记录状态不一致")
            }
        }
    }

    private static func validateTimestamp(_ date: Date) throws {
        guard date.timeIntervalSinceReferenceDate.isFinite else {
            throw Failure("请求时间戳无效")
        }
    }

    private static func validateOrigin(_ raw: String) throws {
        guard !raw.isEmpty,
              raw.utf8.count <= maxOriginBytes,
              raw.rangeOfCharacter(from: forbiddenOrigin) == nil else {
            throw Failure("请求来源标识无效：不能为空、超过 \(maxOriginBytes) 字节或包含空白与控制字符")
        }
    }

    private static func validateLaunchID(_ raw: String) throws {
        guard !raw.isEmpty,
              raw.utf8.count <= maxRequestKeyBytes,
              raw.rangeOfCharacter(from: forbiddenOrigin) == nil else {
            throw Failure("进程标识无效")
        }
    }

    private static func validateASCIIIdentifier(_ raw: String, maxBytes: Int, message: String) throws {
        guard !raw.isEmpty,
              raw.utf8.count <= maxBytes,
              raw != ".",
              raw != "..",
              !raw.hasPrefix("."),
              !raw.hasSuffix("."),
              raw.utf8.allSatisfy({ byte in
                  (48...57).contains(byte) ||
                  (65...90).contains(byte) ||
                  (97...122).contains(byte) ||
                  byte == 45 || byte == 46 || byte == 95
              }) else {
            throw Failure(message)
        }
    }

    private static func validateRequestKey(_ raw: String) throws {
        try validateASCIIIdentifier(
            raw,
            maxBytes: maxRequestKeyBytes,
            message: "无效的请求编号：仅支持 1 至 \(maxRequestKeyBytes) 位 ASCII 字母、数字、点、下划线或连字符，且不能以点开头或结尾"
        )
    }

    private static func validateAction(_ raw: String) throws {
        try validateASCIIIdentifier(
            raw,
            maxBytes: maxActionBytes,
            message: "无效的请求动作标识：仅支持 1 至 \(maxActionBytes) 位 ASCII 字母、数字、点、下划线或连字符，且不能以点开头或结尾"
        )
    }

    private static func validateProjectID(_ raw: String) throws {
        guard !raw.isEmpty,
              raw.utf8.count <= maxProjectBytes,
              raw == raw.trimmingCharacters(in: .whitespacesAndNewlines),
              raw != ".",
              raw != "..",
              !raw.hasPrefix("."),
              !raw.hasSuffix("."),
              raw.rangeOfCharacter(from: forbiddenProjectID) == nil else {
            throw Failure("无效的项目名称：请传入精确的项目文件夹名，禁止路径、分隔符、冒号或控制字符")
        }
    }

    private static func validateChatID(_ raw: String) throws {
        guard !raw.isEmpty,
              raw.utf8.count <= maxChatIDBytes,
              raw == raw.trimmingCharacters(in: .whitespacesAndNewlines),
              raw != ".",
              raw != "..",
              raw.rangeOfCharacter(from: forbiddenChatID) == nil else {
            throw Failure("无效的会话 ID：不能包含空白、路径分隔符、冒号或控制字符")
        }
    }

    private static func validateEndpoint(_ raw: String) throws {
        guard !raw.isEmpty,
              raw.utf8.count <= maxEndpointBytes,
              raw.rangeOfCharacter(from: forbiddenOrigin) == nil,
              let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https",
              components.host?.isEmpty == false,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            throw Failure("请求接口地址必须是无凭据、无查询参数和无片段的 HTTPS 地址")
        }
    }

    private static func validateDigest(_ raw: String) throws {
        let expectedCount = digestPrefix.utf8.count + 64
        guard raw.utf8.count == expectedCount, raw.hasPrefix(digestPrefix) else {
            throw Failure("请求参数摘要格式无效")
        }
        let hex = raw.utf8.dropFirst(digestPrefix.utf8.count)
        guard hex.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw Failure("请求参数摘要格式无效")
        }
    }

    private static func isSafeSummary(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { scalar in
            if forbiddenBidi.contains(scalar) { return false }
            if allowedSummaryControl.contains(scalar) { return true }
            return !CharacterSet.controlCharacters.contains(scalar)
        }
    }

    private static func sanitizedSummary(_ raw: String?, maxBytes: Int) -> String? {
        guard let raw else { return nil }
        let scalars = raw.unicodeScalars.filter { scalar in
            if forbiddenBidi.contains(scalar) { return false }
            if allowedSummaryControl.contains(scalar) { return true }
            return !CharacterSet.controlCharacters.contains(scalar)
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return truncatedUTF8(cleaned, maxBytes: maxBytes)
    }

    private static func truncatedUTF8(_ text: String, maxBytes: Int, suffix: String = "\n[已截断]") -> String {
        guard text.utf8.count > maxBytes else { return text }
        let suffixBytes = suffix.utf8.count
        guard maxBytes > suffixBytes else {
            return prefixUTF8(text, maxBytes: maxBytes)
        }
        return prefixUTF8(text, maxBytes: maxBytes - suffixBytes) + suffix
    }

    private static func prefixUTF8(_ text: String, maxBytes: Int) -> String {
        let scalars = text.unicodeScalars
        var bytes = 0
        var end = scalars.startIndex
        for scalar in scalars {
            let count = scalar.utf8.count
            if bytes + count > maxBytes { break }
            bytes += count
            end = scalars.index(after: end)
        }
        return String(scalars[..<end])
    }

    static func callKey(_ callID:String) -> String {
        "call-" + sha256Hex(Data(callID.utf8))
    }

    private static func sha256Hex(_ data: Data) -> String {
        #if canImport(CryptoKit)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #else
        return PureSHA256.hex(data)
        #endif
    }
}

#if !canImport(CryptoKit)
struct PureSHA256 {
    private static let initial: [UInt32] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
    ]

    private static let constants: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ]

    private static func rotr(_ value: UInt32, _ shift: UInt32) -> UInt32 {
        (value >> shift) | (value << (32 - shift))
    }

    static func hex(_ data: Data) -> String {
        var digest = Self()
        digest.update(data: data)
        return digest.finalizeHex()
    }

    private var state = initial
    private var tail = [UInt8]()
    private var count: UInt64 = 0

    mutating func update(data: Data) {
        count &+= UInt64(data.count)
        var bytes = tail
        bytes.append(contentsOf: data)
        let end = bytes.count - bytes.count % 64
        tail = Array(bytes[end...])
        Self.compress(bytes, end: end, hash: &state)
    }

    func finalizeHex() -> String {
        var bytes = tail
        let bitLength = count &* 8
        bytes.append(0x80)
        while (bytes.count % 64) != 56 {
            bytes.append(0)
        }
        var lengthBE = bitLength.bigEndian
        withUnsafeBytes(of: &lengthBE) { bytes.append(contentsOf: $0) }

        var hash = state
        Self.compress(bytes, end: bytes.count, hash: &hash)
        return hash.map { String(format: "%08x", $0) }.joined()
    }

    private static func compress(_ bytes: [UInt8], end: Int, hash: inout [UInt32]) {
        var w = [UInt32](repeating: 0, count: 64)
        var offset = 0
        while offset < end {
            for t in 0..<16 {
                let i = offset + t * 4
                w[t] = (UInt32(bytes[i]) << 24) |
                    (UInt32(bytes[i + 1]) << 16) |
                    (UInt32(bytes[i + 2]) << 8) |
                    UInt32(bytes[i + 3])
            }
            for t in 16..<64 {
                let s0 = rotr(w[t - 15], 7) ^ rotr(w[t - 15], 18) ^ (w[t - 15] >> 3)
                let s1 = rotr(w[t - 2], 17) ^ rotr(w[t - 2], 19) ^ (w[t - 2] >> 10)
                w[t] = w[t - 16] &+ s0 &+ w[t - 7] &+ s1
            }

            var a = hash[0], b = hash[1], c = hash[2], d = hash[3]
            var e = hash[4], f = hash[5], g = hash[6], h = hash[7]
            for t in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = h &+ s1 &+ ch &+ constants[t] &+ w[t]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj
                h = g
                g = f
                f = e
                e = d &+ temp1
                d = c
                c = b
                b = a
                a = temp1 &+ temp2
            }

            hash[0] &+= a
            hash[1] &+= b
            hash[2] &+= c
            hash[3] &+= d
            hash[4] &+= e
            hash[5] &+= f
            hash[6] &+= g
            hash[7] &+= h
            offset += 64
        }

    }
}
#endif
