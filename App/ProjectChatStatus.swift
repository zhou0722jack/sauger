import Combine
import Foundation

/// Tracks real-time foreground/background progress of independent ordinary project
/// chats for the sidebar. Memory is strictly bounded and all display text is
/// sanitized to single-line UTF-8-bounded summaries.
@MainActor
final class ProjectChatStatus: ObservableObject {
    static let shared = ProjectChatStatus()

    enum Status: String, Equatable, Sendable {
        case running
        case completed
        case failed

        var label: String {
            switch self {
            case .running: return "运行中"
            case .completed: return "已完成"
            case .failed: return "失败"
            }
        }
    }

    enum Outcome: String, Equatable, Sendable {
        case completed
        case failed

        var status: Status {
            switch self {
            case .completed: return .completed
            case .failed: return .failed
            }
        }
    }

    struct Key: Hashable, Sendable {
        let project: String
        let chatID: String
    }

    struct Record: Identifiable, Equatable, Sendable {
        let runID: UUID
        let chatID: String
        let project: String
        var id: Key { Key(project: project, chatID: chatID) }
        var status: Status
        var lastActivity: String
        var error: String?
        let startedAt: Date
        var updatedAt: Date
        var finishedAt: Date?

        var isRunning: Bool { status == .running }

        var summaryText: String {
            switch status {
            case .running, .completed:
                return lastActivity
            case .failed:
                return error ?? lastActivity
            }
        }

        var accessibilityDescription: String {
            switch status {
            case .running:
                return lastActivity.isEmpty ? "运行中" : "运行中，\(lastActivity)"
            case .completed:
                return lastActivity.isEmpty ? "已完成" : "已完成，\(lastActivity)"
            case .failed:
                if let error, !error.isEmpty {
                    if lastActivity.isEmpty || lastActivity == error {
                        return "失败，\(error)"
                    }
                    return "失败，\(lastActivity)，\(error)"
                }
                return lastActivity.isEmpty ? "失败" : "失败，\(lastActivity)"
            }
        }
    }

    struct GroupSummary: Equatable, Sendable {
        let running: Int
        let failed: Int
        let completed: Int
        let lastActivity: String?
        let updatedAt: Date

        var primaryStatus: Status? {
            if running > 0 { return .running }
            if failed > 0 { return .failed }
            if completed > 0 { return .completed }
            return nil
        }

        var accessibilityDescription: String {
            var parts = [String]()
            if running > 0 { parts.append("\(running) 个运行中") }
            if failed > 0 { parts.append("\(failed) 个失败") }
            if completed > 0 { parts.append("\(completed) 个已完成") }
            if let lastActivity, !lastActivity.isEmpty {
                parts.append(lastActivity)
            }
            return parts.joined(separator: "，")
        }
    }

    static let maxFinishedRecords = 64
    static let maxTotalRecords = 128
    static let finishedRetention: TimeInterval = 3600
    static let maxKeyBytes = 512
    static let maxActivityBytes = 240
    static let maxErrorBytes = 480
    static let minRepeatUpdateInterval: TimeInterval = 1.0

    @Published private(set) var records = [Key: Record]()

    private static let forbiddenBidi: CharacterSet = {
        var set = CharacterSet()
        for value in [0x061C, 0x200E, 0x200F] as [UInt32] {
            if let scalar = Unicode.Scalar(value) { set.insert(scalar) }
        }
        for value in (0x202A...0x202E) {
            if let scalar = Unicode.Scalar(value) { set.insert(scalar) }
        }
        for value in (0x2066...0x2069) {
            if let scalar = Unicode.Scalar(value) { set.insert(scalar) }
        }
        return set
    }()

    private static let controlAndNewlines = CharacterSet.controlCharacters
        .union(.newlines)
        .union(forbiddenBidi)

    init() {}

    /// Starts or replaces tracking for `(project, chatID)` and returns a generation token
    /// callers can pass to `update`/`finish`/`clear` to ignore stale callbacks.
    @discardableResult
    func begin(
        chatID: String,
        project: String,
        status: Status = .running,
        activity: String? = nil,
        error: String? = nil,
        at now: Date = Date()
    ) -> UUID? {
        guard let key = Self.validatedKey(chatID: chatID, project: project) else { return nil }
        let token = UUID()
        let record = Self.makeRecord(
            runID: token,
            key: key,
            status: status,
            activity: activity,
            error: error,
            startedAt: now,
            updatedAt: now
        )
        var next = records
        next[key] = record
        Self.applyPrune(to: &next, now: now, protecting: key)
        records = next
        return token
    }

    /// Updates progress for an active run, or creates a record when `runID` is nil and none exists.
    /// Terminal records are never mutated by `update`, and mismatched `runID` tokens are ignored.
    @discardableResult
    func update(
        chatID: String,
        project: String,
        status: Status? = nil,
        activity: String? = nil,
        error: String? = nil,
        runID: UUID? = nil,
        at now: Date = Date()
    ) -> Bool {
        guard let key = Self.validatedKey(chatID: chatID, project: project) else { return false }
        guard let existing = records[key] else {
            guard runID == nil else { return false }
            let initialStatus = status ?? .running
            let record = Self.makeRecord(
                runID: UUID(),
                key: key,
                status: initialStatus,
                activity: activity,
                error: error,
                startedAt: now,
                updatedAt: now
            )
            var next = records
            next[key] = record
            Self.applyPrune(to: &next, now: now, protecting: key)
            records = next
            return true
        }

        if let runID, existing.runID != runID { return false }
        guard existing.status == .running else { return false }

        let nextStatus = status ?? .running
        let cleanActivity = Self.sanitizeNonEmpty(activity, maxBytes: Self.maxActivityBytes)
        let cleanError = Self.sanitizeNonEmpty(error, maxBytes: Self.maxErrorBytes)

        var updated = existing
        updated.status = nextStatus
        updated.updatedAt = now

        switch nextStatus {
        case .running:
            let resolvedActivity = cleanActivity ?? existing.lastActivity
            let resolvedError = cleanError ?? existing.error
            if resolvedActivity == existing.lastActivity,
               resolvedError == existing.error,
               now.timeIntervalSince(existing.updatedAt) < Self.minRepeatUpdateInterval {
                return true
            }
            updated.lastActivity = resolvedActivity
            updated.error = resolvedError
            updated.finishedAt = nil
        case .completed:
            updated.lastActivity = cleanActivity ?? "已完成"
            updated.error = nil
            updated.finishedAt = now
        case .failed:
            let resolvedError = cleanError ?? existing.error
            updated.error = resolvedError
            updated.lastActivity = cleanActivity
                ?? Self.sanitizeNonEmpty(resolvedError, maxBytes: Self.maxActivityBytes)
                ?? "执行失败"
            updated.finishedAt = now
        }

        var next = records
        next[key] = updated
        if nextStatus != .running || next.count > Self.maxTotalRecords {
            Self.applyPrune(to: &next, now: now, protecting: key)
        }
        records = next
        return true
    }

    /// Transitions `(project, chatID)` to `.completed` or `.failed`.
    /// When `runID` is nil and no record exists, records the terminal outcome immediately.
    @discardableResult
    func finish(
        chatID: String,
        project: String,
        status: Outcome,
        activity: String? = nil,
        error: String? = nil,
        runID: UUID? = nil,
        at now: Date = Date()
    ) -> Bool {
        guard let key = Self.validatedKey(chatID: chatID, project: project) else { return false }
        let targetStatus = status.status
        let cleanActivity = Self.sanitizeNonEmpty(activity, maxBytes: Self.maxActivityBytes)
        let cleanError = Self.sanitizeNonEmpty(error, maxBytes: Self.maxErrorBytes)

        if let existing = records[key] {
            if let runID, existing.runID != runID { return false }
            var updated = existing
            updated.status = targetStatus
            updated.updatedAt = now
            updated.finishedAt = now
            switch targetStatus {
            case .completed:
                updated.lastActivity = cleanActivity ?? "已完成"
                updated.error = nil
            case .failed:
                let resolvedError = cleanError ?? existing.error
                updated.error = resolvedError
                updated.lastActivity = cleanActivity
                    ?? Self.sanitizeNonEmpty(resolvedError, maxBytes: Self.maxActivityBytes)
                    ?? "执行失败"
            case .running:
                break
            }
            var next = records
            next[key] = updated
            Self.applyPrune(to: &next, now: now, protecting: key)
            records = next
            return true
        } else {
            guard runID == nil else { return false }
            var next = records
            next[key] = Self.makeRecord(
                runID: UUID(),
                key: key,
                status: targetStatus,
                activity: activity,
                error: error,
                startedAt: now,
                updatedAt: now
            )
            Self.applyPrune(to: &next, now: now, protecting: key)
            records = next
            return true
        }
    }

    /// Convenience terminal failure transition from a Swift `Error`.
    @discardableResult
    func finish(
        chatID: String,
        project: String,
        error: Error,
        activity: String? = nil,
        runID: UUID? = nil,
        at now: Date = Date()
    ) -> Bool {
        let message = error is CancellationError ? "用户已取消" : error.localizedDescription
        return finish(
            chatID: chatID,
            project: project,
            status: .failed,
            activity: activity,
            error: message,
            runID: runID,
            at: now
        )
    }

    func record(chatID: String, project: String) -> Record? {
        guard let key = Self.validatedKey(chatID: chatID, project: project) else { return nil }
        return records[key]
    }

    func isRunning(chatID: String, project: String) -> Bool {
        record(chatID: chatID, project: project)?.isRunning == true
    }

    func hasRunning(project: String, excludingChatIDs: Set<String> = []) -> Bool {
        records.values.contains {
            $0.project == project && $0.isRunning && !excludingChatIDs.contains($0.chatID)
        }
    }

    func groupSummary(project: String, excludingChatIDs: Set<String> = []) -> GroupSummary? {
        var running = 0
        var failed = 0
        var completed = 0
        var latestRunning: Record?
        var latestFailed: Record?
        var latestCompleted: Record?

        for item in records.values where item.project == project && !excludingChatIDs.contains(item.chatID) {
            switch item.status {
            case .running:
                running += 1
                if Self.isNewer(item, than: latestRunning) { latestRunning = item }
            case .failed:
                failed += 1
                if Self.isNewer(item, than: latestFailed) { latestFailed = item }
            case .completed:
                completed += 1
                if Self.isNewer(item, than: latestCompleted) { latestCompleted = item }
            }
        }

        guard running > 0 || failed > 0 || completed > 0 else { return nil }
        let highlighted = latestRunning ?? latestFailed ?? latestCompleted
        return GroupSummary(
            running: running,
            failed: failed,
            completed: completed,
            lastActivity: highlighted?.summaryText,
            updatedAt: highlighted?.updatedAt ?? Date()
        )
    }

    func hasRunning(projects: [String], excludingChatIDsByProject: [String: Set<String>] = [:]) -> Bool {
        let projectSet = Set(projects)
        return records.values.contains { item in
            guard projectSet.contains(item.project), item.isRunning else { return false }
            let excluded = excludingChatIDsByProject[item.project] ?? []
            return !excluded.contains(item.chatID)
        }
    }

    func groupSummary(
        projects: [String],
        excludingChatIDsByProject: [String: Set<String>] = [:]
    ) -> GroupSummary? {
        let projectSet = Set(projects)
        var running = 0
        var failed = 0
        var completed = 0
        var latestRunning: Record?
        var latestFailed: Record?
        var latestCompleted: Record?

        for item in records.values where projectSet.contains(item.project) {
            let excluded = excludingChatIDsByProject[item.project] ?? []
            guard !excluded.contains(item.chatID) else { continue }
            switch item.status {
            case .running:
                running += 1
                if Self.isNewer(item, than: latestRunning) { latestRunning = item }
            case .failed:
                failed += 1
                if Self.isNewer(item, than: latestFailed) { latestFailed = item }
            case .completed:
                completed += 1
                if Self.isNewer(item, than: latestCompleted) { latestCompleted = item }
            }
        }

        guard running > 0 || failed > 0 || completed > 0 else { return nil }
        let highlighted = latestRunning ?? latestFailed ?? latestCompleted
        return GroupSummary(
            running: running,
            failed: failed,
            completed: completed,
            lastActivity: highlighted?.summaryText,
            updatedAt: highlighted?.updatedAt ?? Date()
        )
    }

    @discardableResult
    func clear(chatID: String, project: String, runID: UUID? = nil) -> Bool {
        guard let key = Self.validatedKey(chatID: chatID, project: project),
              let existing = records[key] else { return false }
        if let runID, existing.runID != runID { return false }
        var next = records
        next.removeValue(forKey: key)
        records = next
        return true
    }

    func clearFinished(project: String? = nil) {
        let removeKeys = records.compactMap { key, value -> Key? in
            guard !value.isRunning else { return nil }
            if let project, value.project != project { return nil }
            return key
        }
        guard !removeKeys.isEmpty else { return }
        var next = records
        for key in removeKeys { next.removeValue(forKey: key) }
        records = next
    }

    func prune(now: Date = Date()) {
        guard Self.needsPrune(records, now: now) else { return }
        var next = records
        Self.applyPrune(to: &next, now: now, protecting: nil)
        if next.count != records.count {
            records = next
        }
    }

    func reset() {
        guard !records.isEmpty else { return }
        records = [:]
    }

    private static func validatedKey(chatID: String, project: String) -> Key? {
        guard !project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !chatID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              project.utf8.count <= maxKeyBytes,
              chatID.utf8.count <= maxKeyBytes else {
            return nil
        }
        return Key(project: project, chatID: chatID)
    }

    private static func makeRecord(
        runID: UUID,
        key: Key,
        status: Status,
        activity: String?,
        error: String?,
        startedAt: Date,
        updatedAt: Date
    ) -> Record {
        let cleanActivity = sanitizeNonEmpty(activity, maxBytes: maxActivityBytes)
        let cleanError = sanitizeNonEmpty(error, maxBytes: maxErrorBytes)
        switch status {
        case .running:
            return Record(
                runID: runID,
                chatID: key.chatID,
                project: key.project,
                status: .running,
                lastActivity: cleanActivity ?? "正在执行…",
                error: cleanError,
                startedAt: startedAt,
                updatedAt: updatedAt,
                finishedAt: nil
            )
        case .completed:
            return Record(
                runID: runID,
                chatID: key.chatID,
                project: key.project,
                status: .completed,
                lastActivity: cleanActivity ?? "已完成",
                error: nil,
                startedAt: startedAt,
                updatedAt: updatedAt,
                finishedAt: updatedAt
            )
        case .failed:
            return Record(
                runID: runID,
                chatID: key.chatID,
                project: key.project,
                status: .failed,
                lastActivity: cleanActivity ?? sanitizeNonEmpty(cleanError, maxBytes: maxActivityBytes) ?? "执行失败",
                error: cleanError,
                startedAt: startedAt,
                updatedAt: updatedAt,
                finishedAt: updatedAt
            )
        }
    }

    private static func isNewer(_ lhs: Record, than rhs: Record?) -> Bool {
        guard let rhs else { return true }
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        if lhs.startedAt != rhs.startedAt { return lhs.startedAt > rhs.startedAt }
        if lhs.project != rhs.project { return lhs.project > rhs.project }
        return lhs.chatID > rhs.chatID
    }

    private static func needsPrune(_ map: [Key: Record], now: Date) -> Bool {
        if map.count > maxTotalRecords { return true }
        var finishedCount = 0
        for item in map.values where !item.isRunning {
            finishedCount += 1
            if now.timeIntervalSince(item.finishedAt ?? item.updatedAt) > finishedRetention {
                return true
            }
        }
        return finishedCount > maxFinishedRecords
    }

    private static func applyPrune(to map: inout [Key: Record], now: Date, protecting protectedKey: Key?) {
        let expiredKeys = map.compactMap { key, value -> Key? in
            guard key != protectedKey, !value.isRunning else { return nil }
            return now.timeIntervalSince(value.finishedAt ?? value.updatedAt) > finishedRetention ? key : nil
        }
        for key in expiredKeys { map.removeValue(forKey: key) }

        let finished = map.values
            .filter { !$0.isRunning }
            .sorted(by: oldestFirst)
        if finished.count > maxFinishedRecords {
            var surplus = finished.count - maxFinishedRecords
            for item in finished where surplus > 0 && item.id != protectedKey {
                map.removeValue(forKey: item.id)
                surplus -= 1
            }
        }

        if map.count > maxTotalRecords {
            let overflowCandidates = map.values.sorted { lhs, rhs in
                if lhs.isRunning != rhs.isRunning { return !lhs.isRunning }
                return oldestFirst(lhs, rhs)
            }
            var surplus = map.count - maxTotalRecords
            for item in overflowCandidates where surplus > 0 && item.id != protectedKey {
                map.removeValue(forKey: item.id)
                surplus -= 1
            }
        }
    }

    private static func oldestFirst(_ lhs: Record, _ rhs: Record) -> Bool {
        let lhsTime = lhs.finishedAt ?? lhs.updatedAt
        let rhsTime = rhs.finishedAt ?? rhs.updatedAt
        if lhsTime != rhsTime { return lhsTime < rhsTime }
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
        if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
        if lhs.project != rhs.project { return lhs.project < rhs.project }
        return lhs.chatID < rhs.chatID
    }

    private static func sanitizeNonEmpty(_ raw: String?, maxBytes: Int) -> String? {
        guard let raw else { return nil }
        var scalars = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            if controlAndNewlines.contains(scalar) || CharacterSet.whitespaces.contains(scalar) {
                if !scalars.isEmpty { pendingSpace = true }
            } else {
                if pendingSpace {
                    scalars.append(" ")
                    pendingSpace = false
                }
                scalars.append(scalar)
            }
        }
        let collapsed = String(scalars)
        guard !collapsed.isEmpty else { return nil }
        return boundUTF8(collapsed, maxBytes: maxBytes)
    }

    private static func boundUTF8(_ text: String, maxBytes: Int) -> String {
        let limit = max(1, maxBytes)
        let bytes = Array(text.utf8)
        guard bytes.count > limit else { return text }
        let suffix = "…"
        let suffixCount = suffix.utf8.count
        guard limit > suffixCount else {
            return truncateUTF8(bytes, maxBytes: limit)
        }
        return truncateUTF8(bytes, maxBytes: limit - suffixCount) + suffix
    }

    private static func truncateUTF8(_ bytes: [UInt8], maxBytes: Int) -> String {
        var end = min(maxBytes, bytes.count)
        while end > 0 && end < bytes.count && (bytes[end] & 0xC0) == 0x80 {
            end -= 1
        }
        return String(decoding: bytes[..<end], as: UTF8.self)
    }
}

extension ProjectChatStatus {
    /// Maps a `ProjectChatExecutor` `Activity` event into a concise sidebar status update.
    /// Does not expose raw reasoning summaries, tool outputs, or full prompts.
    @discardableResult
    func record(
        chatID: String,
        project: String,
        event: Activity,
        runID: UUID? = nil,
        at now: Date = Date()
    ) -> Bool {
        switch event {
        case .thinking(let active):
            guard active else { return false }
            return update(chatID: chatID, project: project, activity: "正在思考…", runID: runID, at: now)
        case .summaryPreview:
            return update(chatID: chatID, project: project, activity: "正在生成思考摘要…", runID: runID, at: now)
        case .summary:
            return update(chatID: chatID, project: project, activity: "已生成思考摘要", runID: runID, at: now)
        case .activity(let entry):
            let title = Self.sanitizeNonEmpty(entry.title, maxBytes: Self.maxActivityBytes) ?? "状态已更新"
            let label = entry.failure == true ? "\(title) · 失败" : title
            return update(chatID: chatID, project: project, activity: label, runID: runID, at: now)
        case .runningTool(let name, let detail):
            if let skill = SaugerSkillActivity(tool: name, output: "处理中…", target: detail) {
                let label = Self.sanitizeNonEmpty(skill.label, maxBytes: Self.maxActivityBytes) ?? skill.label
                return update(chatID: chatID, project: project, activity: label, runID: runID, at: now)
            }
            let tool = Self.sanitizeNonEmpty(name, maxBytes: 80) ?? "工具"
            return update(chatID: chatID, project: project, activity: "正在调用 \(tool)", runID: runID, at: now)
        case .patchSummary(let files):
            guard !files.isEmpty else { return false }
            return update(chatID: chatID, project: project, activity: "已准备 \(files.count) 处改动", runID: runID, at: now)
        case .agent(let name, let status, _):
            let labels = [
                "running": "执行中",
                "completed": "已完成",
                "failed": "失败",
                "queued": "排队中",
                "interrupted": "已中断",
                "stopped": "已关闭"
            ]
            let agentName = Self.sanitizeNonEmpty(name, maxBytes: 60) ?? "子代理"
            let state = labels[status] ?? Self.sanitizeNonEmpty(status, maxBytes: 40) ?? "已更新"
            return update(chatID: chatID, project: project, activity: "子代理 \(agentName) · \(state)", runID: runID, at: now)
        case .worker(let updateEvent):
            let phase: String
            switch updateEvent.phase {
            case .running: phase = "执行中"
            case .done: phase = "已完成"
            case .failed: phase = "失败"
            }
            return update(chatID: chatID, project: project, activity: "协作 · \(updateEvent.role.title) · \(phase)", runID: runID, at: now)
        case .checkpoint:
            return update(chatID: chatID, project: project, activity: "已保存检查点", runID: runID, at: now)
        case .context, .usage:
            return false
        case .delta:
            return update(chatID: chatID, project: project, activity: "正在输出回复…", runID: runID, at: now)
        case .message:
            return update(chatID: chatID, project: project, activity: "已生成回复", runID: runID, at: now)
        case .tool(let name, _, let failed):
            let tool = Self.sanitizeNonEmpty(name, maxBytes: 80) ?? "工具"
            let label = failed ? "\(tool) 失败" : "已完成 \(tool)"
            return update(chatID: chatID, project: project, activity: label, runID: runID, at: now)
        case .plan:
            return update(chatID: chatID, project: project, activity: "已更新计划", runID: runID, at: now)
        }
    }
}
