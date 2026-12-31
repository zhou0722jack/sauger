import Foundation

/// Persisted subagent record for normal (non-Bot) project chats.
/// Strictly bound to its real originating `originConversationID` so switching chats
/// or restarting the app never mixes subagents across parent conversations.
/// Never participates in Bot-only 120s auto-commit or cleanup.
struct ProjectSubagentRecord: Codable, Identifiable, Equatable, Sendable {
    struct TranscriptLine: Codable, Identifiable, Equatable, Sendable {
        let id: Int
        let title: String
        let body: String
        let isTool: Bool
    }

    let id: String
    let originConversationID: String
    let project: String
    let endpoint: String
    let taskName: String
    let model: String
    let effort: ReasoningEffort?
    let writable: Bool
    let createdAt: Date
    var startedAt: Date
    var updatedAt: Date
    var completedAt: Date?
    var status: BotWorker.Status
    var message: String
    var lastReport: String?
    var issue: String?
    var turns: Int
    var process: String
    var transcriptLines: [TranscriptLine]
    var payload: Data? = nil
    var rootFingerprint: String? = nil

    var history: [Object] {
        get throws {
            if let payload {
                guard let items = try JSONSerialization.jsonObject(with: payload) as? [Object] else {
                    throw Failure("项目子代理历史不可用")
                }
                try TaskRecovery.validate(items)
                return items
            }
            // Legacy ledgers contain only clipped visible lines, never invent tool calls.
            guard turns > 0 else { return [] }
            return transcriptLines.filter { !$0.isTool }.map {
                ["role": $0.title == "任务" ? "user" : "assistant", "content": $0.body]
            }
        }
    }

    func followUp(_ text: String) throws -> AgentPool.Request {
        guard status != .running else { throw Failure("请等待子任务结束") }
        try BotWorker.check(text)
        return try .init(id: id, taskName: taskName, message: text, model: model,
                         history: history, writable: writable, effort: effort)
    }
}

/// Thread-safe persistent store for normal project-chat subagents.
/// Stored in Application Support outside user project directories.
final class ProjectSubagentStore: @unchecked Sendable {
    static let shared = ProjectSubagentStore()
    private static let defaultProcessID = UUID().uuidString
    private static let lock = NSRecursiveLock()

    private let baseDirectory: URL?
    private let processID: String
    private let fm = FileManager.default

    init(directory: URL? = nil, processID: String? = nil) {
        self.baseDirectory = directory
        self.processID = processID ?? Self.defaultProcessID
    }

    private func fileURL() throws -> URL {
        let root = try baseDirectory ?? fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        var dir = root.appendingPathComponent("SaugerProjectSubagents-v1", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        #if os(iOS)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        #endif
        return dir.appendingPathComponent("records.json")
    }

    private func loadLocked() -> [ProjectSubagentRecord] {
        guard let url = try? fileURL(),
              fm.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              var decoded = try? JSONDecoder().decode([ProjectSubagentRecord].self, from: data) else {
            return []
        }
        var changed = false
        for i in decoded.indices where decoded[i].status == .running && decoded[i].process != processID {
            decoded[i].status = .interrupted
            decoded[i].issue = "应用重启时子代理尚未结束，请先核对工作区实际改动。"
            changed = true
        }
        if changed { try? saveLocked(decoded) }
        return decoded
    }

    private func saveLocked(_ records: [ProjectSubagentRecord]) throws {
        // Bound history cleanly to last 200 records without ever deleting running items.
        let running = records.filter { $0.status == .running }
        let settled = records.filter { $0.status != .running }.sorted { $0.updatedAt > $1.updatedAt }
        let kept = running + Array(settled.prefix(max(0, 200 - running.count)))
        let data = try JSONEncoder().encode(kept)
        try data.write(to: try fileURL(), options: .atomic)
    }

    @discardableResult
    func begin(
        id: String,
        originConversationID: String,
        project: String,
        endpoint: String,
        taskName: String,
        model: String,
        effort: ReasoningEffort?,
        writable: Bool,
        message: String,
        rootFingerprint: String? = nil,
        expected: ProjectSubagentRecord? = nil,
        now: Date = Date()
    ) throws -> ProjectSubagentRecord {
        guard !originConversationID.isEmpty, !id.isEmpty, !taskName.isEmpty else {
            throw Failure("缺少有效的子代理来源会话信息")
        }
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var all = loadLocked()
        let clippedMsg = String(message.prefix(2000))
        if let idx = all.firstIndex(where: { $0.id == id && $0.originConversationID == originConversationID }) {
            let prior = all[idx]
            guard prior.status != .running, prior.project == project, prior.endpoint == endpoint,
                  prior.model == model, prior.writable == writable, prior.effort == effort,
                  prior.taskName == taskName, expected == nil || prior == expected,
                  prior.rootFingerprint == nil || prior.rootFingerprint == rootFingerprint else {
                throw Failure("子代理正在运行，或来源、权限、历史已改变")
            }
            all[idx].rootFingerprint = rootFingerprint
            all[idx].status = .running
            all[idx].startedAt = now
            all[idx].updatedAt = now
            all[idx].completedAt = nil
            all[idx].message = clippedMsg
            all[idx].issue = nil
            all[idx].process = processID
            try saveLocked(all)
            return all[idx]
        }
        guard expected == nil else { throw Failure("项目子代理已移除") }
        var record = ProjectSubagentRecord(
            id: id,
            originConversationID: originConversationID,
            project: project,
            endpoint: endpoint,
            taskName: taskName,
            model: model,
            effort: effort,
            writable: writable,
            createdAt: now,
            startedAt: now,
            updatedAt: now,
            completedAt: nil,
            status: .running,
            message: clippedMsg,
            lastReport: nil,
            issue: nil,
            turns: 0,
            process: processID,
            transcriptLines: [
                .init(id: 0, title: "任务", body: clippedMsg, isTool: false)
            ]
        )
        record.rootFingerprint = rootFingerprint
        all.append(record)
        try saveLocked(all)
        return record
    }

    func finish(
        id: String,
        originConversationID: String,
        history: [Object],
        now: Date = Date()
    ) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var all = loadLocked()
        guard let idx = all.firstIndex(where: { $0.id == id && $0.originConversationID == originConversationID }) else { return }
        guard all[idx].status == .running else { throw Failure("子任务已结束") }
        all[idx].payload = try BotWorker.encodeHistory(history)
        all[idx].status = .completed
        all[idx].updatedAt = now
        all[idx].completedAt = now
        all[idx].turns += 1
        all[idx].issue = nil
        let reply = history.suffix(1).first.map { [$0].reply } ?? ""
        all[idx].lastReport = String(reply.prefix(4000))
        all[idx].transcriptLines = Self.extractTranscript(from: history, taskName: all[idx].taskName)
        try saveLocked(all)
    }

    func fail(
        id: String,
        originConversationID: String,
        error: Error,
        now: Date = Date()
    ) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var all = loadLocked()
        guard let idx = all.firstIndex(where: { $0.id == id && $0.originConversationID == originConversationID }) else { return }
        guard all[idx].status == .running else { return }
        let cancelled = error is CancellationError || Task.isCancelled
        all[idx].status = cancelled ? .interrupted : .failed
        all[idx].updatedAt = now
        all[idx].completedAt = now
        all[idx].issue = cancelled
            ? "任务已中断，请核对工作区状态。"
            : String(((error as? Failure)?.errorDescription ?? error.localizedDescription).prefix(1024))
        try saveLocked(all)
    }

    func list(originConversationID: String, project: String? = nil) -> [ProjectSubagentRecord] {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return loadLocked()
            .filter { rec in
                rec.originConversationID == originConversationID &&
                (project == nil || rec.project == project)
            }
            .sorted { lhs, rhs in
                if (lhs.status == .running) != (rhs.status == .running) {
                    return lhs.status == .running
                }
                return lhs.updatedAt > rhs.updatedAt
            }
    }

    func listAll(project: String? = nil) -> [ProjectSubagentRecord] {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return loadLocked()
            .filter { project == nil || $0.project == project }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    func remove(id: String) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var all = loadLocked()
        all.removeAll { $0.id == id && $0.status != .running }
        try saveLocked(all)
    }

    func removeForConversation(id conversationID: String) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var all = loadLocked()
        all.removeAll { $0.originConversationID == conversationID && $0.status != .running }
        try saveLocked(all)
    }

    private static func extractTranscript(from history: [Object], taskName: String) -> [ProjectSubagentRecord.TranscriptLine] {
        var names = [String: String]()
        var lines = [ProjectSubagentRecord.TranscriptLine]()
        for (index, item) in history.enumerated() {
            let callID = item["call_id"] as? String ?? ""
            switch item["type"] as? String ?? "message" {
            case "message":
                guard let role = item["role"] as? String, ["user", "assistant"].contains(role) else { continue }
                let parts = (item["content"] as? [Object] ?? []).compactMap { part -> String? in
                    guard let type = part["type"] as? String, ["input_text", "output_text", "text", "refusal"].contains(type) else { return nil }
                    return part["text"] as? String ?? part["refusal"] as? String
                }
                let text = item["content"] as? String ?? parts.joined(separator: "\n")
                if !text.isEmpty {
                    lines.append(.init(id: index, title: role == "user" ? "任务" : taskName, body: String(text.prefix(4000)), isTool: false))
                }
            case "function_call", "custom_tool_call":
                names[callID] = item["name"] as? String ?? "工具调用"
            case "function_call_output", "custom_tool_call_output":
                let result = item["output"] as? String ?? "非文本结果"
                lines.append(.init(id: index, title: names[callID] ?? "工具结果", body: String(result.prefix(2000)), isTool: true))
            default:
                break
            }
            if lines.count >= 60 { break }
        }
        return lines
    }
}

/// Persist only routing information. The ledger remains the sole source of history and permissions.
struct SubagentRoute: Codable, Hashable, Sendable {
    let botID: String?
    let project: String
    let endpoint: String
    let origin: String
    let workerID: String

    func resolve(in items: [ConversationSubagent]) -> ConversationSubagent? {
        guard !origin.isEmpty, !workerID.isEmpty else { return nil }
        return items.first { $0.route == self }
    }

    func permitsSend(origin: String?, botID: String?, project: String?, endpoint: String) -> Bool {
        !self.origin.isEmpty && self.origin == origin && self.botID == botID &&
            self.project == project && self.endpoint == endpoint
    }
}

/// Unified read model representing a subagent bound to a specific originating conversation.
/// Both Bot Home/Task chats and normal Project chats resolve to the exact same underlying records
/// used by BotWorkersView, BotPanelView, and Inspector.
struct ConversationSubagent: Identifiable, Equatable, Hashable, Sendable {
    enum Source: Equatable, Sendable {
        case bot(BotWorker, botName: String)
        case project(ProjectSubagentRecord)
    }

    let source: Source

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    var id: String {
        switch source {
        case .bot(let w, _): return "bot:" + w.id
        case .project(let p): return "project:" + p.id
        }
    }

    var route: SubagentRoute {
        switch source {
        case .bot(let w, _):
            return .init(botID: w.botID, project: w.project, endpoint: w.endpoint,
                         origin: w.originConversationID ?? "", workerID: w.id)
        case .project(let p):
            return .init(botID: nil, project: p.project, endpoint: p.endpoint,
                         origin: p.originConversationID, workerID: p.id)
        }
    }

    var turnEndedAt: Date? {
        guard !isRunning else { return nil }
        switch source {
        case .bot(let w, _): return w.completedAt
        case .project(let p): return p.completedAt
        }
    }

    func chatEntries() throws -> [Entry] {
        let lines: [BotWorker.Line]
        let message: String
        let issue: String?
        var entries: [Entry] = []
        switch source {
        case .bot(let w, _):
            guard w.hasContext else { return [Entry("提示", w.lifecycle.title)] }
            lines = try w.transcript()
            message = w.message
            issue = w.issue
        case .project(let p):
            if p.payload == nil && p.turns > 0 {
                entries.append(Entry("提示", "旧记录仅保留部分可见消息，将基于这些消息继续。"))
            }
            lines = BotWorker.transcript(try p.history, taskName: taskName)
            message = p.message
            issue = p.issue
        }
        for line in lines {
            if line.isTool {
                entries.append(Entry("工具 · " + line.title, line.body, kind: .tool))
            } else if line.title == "任务" {
                if line.body.hasPrefix(ContextWindow.projectPrefix) { continue }
                let body = line.body
                let prefix = "Worker \(taskName). "
                let text = body.hasPrefix(prefix) && body.contains("Return concise findings in the user's language.\n")
                    ? String(body.drop(while: { $0 != "\n" }).dropFirst()) : body
                entries.append(Entry("你", text))
            } else {
                entries.append(Entry("Sauger", line.body))
            }
        }
        if status != .completed || lines.isEmpty { entries.append(Entry("你", message)) }
        if let issue { entries.append(Entry("已停止", issue, failure: true)) }
        return entries
    }

    var rawID: String {
        switch source {
        case .bot(let w, _): return w.id
        case .project(let p): return p.id
        }
    }

    var originConversationID: String? {
        switch source {
        case .bot(let w, _): return w.originConversationID
        case .project(let p): return p.originConversationID
        }
    }

    var taskName: String {
        switch source {
        case .bot(let w, _): return w.taskName
        case .project(let p): return p.taskName
        }
    }

    var model: String {
        switch source {
        case .bot(let w, _): return w.model
        case .project(let p): return p.model
        }
    }

    var status: BotWorker.Status {
        switch source {
        case .bot(let w, _): return w.status
        case .project(let p): return p.status
        }
    }

    var startedAt: Date {
        switch source {
        case .bot(let w, _): return w.startedAt ?? w.created
        case .project(let p): return p.startedAt
        }
    }

    var updatedAt: Date {
        switch source {
        case .bot(let w, _): return w.updated
        case .project(let p): return p.updatedAt
        }
    }

    var writable: Bool {
        switch source {
        case .bot(let w, _): return w.writable
        case .project(let p): return p.writable
        }
    }

    var isBotOwned: Bool {
        if case .bot = source { return true }
        return false
    }

    var autoCommit: BotWorkerAutoCommit? {
        if case .bot(let w, _) = source { return w.autoCommit }
        return nil
    }

    var isRunning: Bool { status == .running }

    var isCountdownActive: Bool {
        autoCommit?.isCountdownActive == true
    }

    var isRetainedWithNotice: Bool {
        autoCommit?.state == .retained
    }

    var compactStatusLabel: String {
        if status == .running { return "工作中" }
        if let ac = autoCommit {
            switch ac.state {
            case .scheduled: return "待自动提交"
            case .processing: return "本地提交中"
            case .committed:
                return ac.shortCommitSHA.map { "已提交 \($0)" } ?? "已自动提交"
            case .skippedNoChanges: return "无变更已清理"
            case .retained: return "已保留现场"
            case .cancelled: return "已取消提交"
            case .notApplicable: break
            }
        }
        return status.title
    }

    func formattedTimer(at now: Date) -> String {
        let seconds: Int
        if status == .running {
            seconds = max(0, Int(now.timeIntervalSince(startedAt)))
        } else if let ac = autoCommit, ac.isCountdownActive {
            seconds = ac.remainingSeconds(at: now)
        } else {
            seconds = max(0, Int(updatedAt.timeIntervalSince(startedAt)))
        }
        let mins = seconds / 60
        let secs = seconds % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}

/// Strictly scoped queries preventing cross-conversation leakage on chat switch or app restart.
enum ConversationSubagentQuery {
    static func flatten(_ groups: [String: [ConversationSubagent]]) -> [ConversationSubagent] {
        let all: [ConversationSubagent] = groups.values.flatMap { $0 }
        return all.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.id < rhs.id
        }
    }

    static func forConversation(
        conversationID: String,
        bot: BotIdentity?,
        project: String?,
        botStore: BotStore = .shared,
        projectStore: ProjectSubagentStore = .shared
    ) -> [ConversationSubagent] {
        guard !conversationID.isEmpty else { return [] }
        if let bot {
            let owner = BotWorkers(botID: bot.id, project: "", endpoint: "", store: botStore)
            let workers = (try? owner.list(allScopes: true)) ?? []
            return workers
                .filter { $0.originConversationID == conversationID }
                .sorted(by: sortWorkers)
                .map { ConversationSubagent(source: .bot($0, botName: bot.name)) }
        }
        let records = projectStore.list(originConversationID: conversationID, project: project)
        return records.map { ConversationSubagent(source: .project($0)) }
    }

    /// Lists all subagents for a Bot grouped by their real originating conversation ID.
    static func byConversationForBot(
        bot: BotIdentity,
        botStore: BotStore = .shared
    ) -> [String: [ConversationSubagent]] {
        let owner = BotWorkers(botID: bot.id, project: "", endpoint: "", store: botStore)
        let workers = (try? owner.list(allScopes: true)) ?? []
        var grouped = [String: [ConversationSubagent]]()
        for worker in workers.sorted(by: sortWorkers) {
            guard let origin = worker.originConversationID, !origin.isEmpty else { continue }
            grouped[origin, default: []].append(ConversationSubagent(source: .bot(worker, botName: bot.name)))
        }
        return grouped
    }

    /// Lists all subagents for a normal project grouped by their real originating conversation ID.
    static func byConversationForProject(
        project: String,
        projectStore: ProjectSubagentStore = .shared
    ) -> [String: [ConversationSubagent]] {
        let records = projectStore.listAll(project: project)
        var grouped = [String: [ConversationSubagent]]()
        for record in records {
            grouped[record.originConversationID, default: []].append(ConversationSubagent(source: .project(record)))
        }
        return grouped
    }

    private static func sortWorkers(_ lhs: BotWorker, _ rhs: BotWorker) -> Bool {
        if (lhs.status == .running) != (rhs.status == .running) {
            return lhs.status == .running
        }
        let lhsCountdown = lhs.autoCommit?.isCountdownActive == true
        let rhsCountdown = rhs.autoCommit?.isCountdownActive == true
        if lhsCountdown != rhsCountdown {
            return lhsCountdown
        }
        return lhs.updated > rhs.updated
    }
}
