import Foundation

/// A value snapshot scoped to exactly one ordinary conversation. Files live in
/// separate SQLite rows, so reordering and per-tool checkpoints only write IDs.
struct ChatOutbox: Codable {
    struct Item: Identifiable, Codable, Equatable {
        let id: UUID
        var text: String
        var skills: [String]
        var attachments: [UUID]
        // The composer prepends built-in skills and quotes to text. Keep the
        // boundary through queue persistence, independent of what the user typed.
        // Older items have no boundary and use the legacy transcript parser.
        var userTextOffset: Int?
        // UTF-8 ranges of generated prefixes in a merged item. No copy of the
        // quoted text is stored and the model prompt never uses these ranges.
        var tabPrefixes: [Range<Int>]?

        fileprivate var prefixRanges: [Range<Int>] {
            if let tabPrefixes {
                return tabPrefixes.filter { $0.lowerBound >= 0 && $0.upperBound <= text.utf8.count }
            }
            let end = userTextOffset ?? (text.utf8.count - ChatTabTitle.legacyQueueBody(in: text).utf8.count)
            return end > 0 && end <= text.utf8.count ? [0..<end] : []
        }

        var tabPreview: String? {
            if let tabPrefixes {
                var start = 0
                var preview = ""
                for range in tabPrefixes + [text.utf8.count..<text.utf8.count] {
                    guard range.lowerBound >= start, range.upperBound <= text.utf8.count else { return nil }
                    let bytes = text.utf8.dropFirst(start).prefix(range.lowerBound - start)
                    let body = ChatTabTitle.preview(String(decoding: bytes, as: UTF8.self))
                    if !body.isEmpty {
                        if !preview.isEmpty { preview += " " }
                        preview += body
                        if preview.count > 10 { break }
                    }
                    start = range.upperBound
                }
                return String(preview.prefix(11))
            }
            guard let userTextOffset, userTextOffset >= 0, userTextOffset <= text.utf8.count else { return nil }
            if userTextOffset == 0 { return ChatTabTitle.preview(text) }
            return ChatTabTitle.preview(String(decoding: text.utf8.dropFirst(userTextOffset), as: UTF8.self))
        }

        fileprivate mutating func replaceText(_ replacement: String) {
            // Edits can shift or remove whole decorations. Only retain exact
            // generated lines, never infer a new quote from the edited body.
            let ranges = prefixRanges
            if let last = ranges.last, !replacement.utf8.starts(with: text.utf8.prefix(last.upperBound)) {
                var remaining = replacement.split(whereSeparator: \.isNewline)[...]
                var retained = [Range<Int>]()
                for range in ranges {
                    let bytes = text.utf8.dropFirst(range.lowerBound).prefix(range.count)
                    for line in String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline) {
                        guard let index = remaining.firstIndex(of: line) else { continue }
                        let match = remaining[index]
                        let start = replacement[..<match.startIndex].utf8.count
                        retained.append(start..<(start + match.utf8.count))
                        remaining = remaining[(index + 1)...]
                    }
                }
                tabPrefixes = retained
                userTextOffset = nil
            }
            text = replacement
        }
        func validateMessage() throws {
            try ChatSlashCommandParser.requireOrdinaryMessage(text)
        }
        var prompt: String {
            let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let tags = skills.map { "$" + $0 }.joined(separator: " ")
            return [tags, body.isEmpty && tags.isEmpty ? "请分析所附文件。" : body]
                .filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    struct Tool: Codable, Equatable {
        let id: String
        let name: String
        var failed: Bool?
        var operation: Data?
        var output: String?
        var sessionID: Int?
        var exitCode: Int?
        var finalCallID: String?
        var requiresCheck: Bool { (isShell && exitCode == nil) || (failed != false && !LocalTools.workerTools.contains(name)) }
        var summary: String {
            if isShell, exitCode == nil, let sessionID { return "\(name) · 会话 \(sessionID) 未确认退出" }
            let status = failed.map { $0 ? "返回错误，可能部分生效" : "已返回结果" } ?? "结果未知"
            return "\(name) · \(status)"
        }
    }

    let scope: String
    let conversation: String
    var revision = 0
    var waiting: [Item] = []
    var active: Item?
    var steering: [Item] = []
    var submitting: [Item] = []
    var delivered: [Item] = []
    var lastTool: Tool?
    var uncertain: Tool?
    var completedCalls = Set<String>()
    // Optional for decoding snapshots saved before these fields existed.
    var receipts: [String:Tool]?
    var runningCommands: [Int:String]?
    var pauseAfterActive: Bool?
    var singleWaiting: UUID?
    var draftFiles: [UUID] = []
    var draftSkills: [String] = []
    var goal: ChatGoal?
    var plan: ChatPlan?
    /// Persistent read-only mode for /btw, including later follow-ups.
    var sideQuestion: Bool?
    var files: [UUID: ChatAttachment] = [:]

    private enum CodingKeys: CodingKey {
        case scope, conversation, revision, waiting, active, steering, submitting, delivered
        case receipts, runningCommands, pauseAfterActive, singleWaiting
        case lastTool, uncertain, completedCalls, draftFiles, draftSkills, goal, plan, sideQuestion
    }

    init(scope: String, conversation: String) {
        self.scope = scope
        self.conversation = conversation
    }

    var occupied: [Item] { [active].compactMap { $0 } + delivered + submitting + steering }
    var fileIDs: Set<UUID> { Set(draftFiles + (waiting + occupied).flatMap(\.attachments)) }
    func nextRevision() -> Self {
        var next = self
        next.revision += 1
        if let singleWaiting, !waiting.contains(where: { $0.id == singleWaiting }) { next.singleWaiting = nil }
        let keep = fileIDs
        next.files = files.filter { keep.contains($0.key) }
        return next
    }
    func resolve(_ ids: [UUID]) throws -> [ChatAttachment] {
        try ids.map { id in
            guard let file = files[id] else { throw Failure("缺少本地附件，请核对后再发送") }
            return file
        }
    }

    mutating func stage(files selected: [ChatAttachment], skills: [String]) throws {
        try ChatAttachment.validate(selected)
        for file in selected { files[file.id] = file }
        draftFiles = selected.map(\.id)
        draftSkills = skills
    }

    @discardableResult
    mutating func enqueue(text: String, files selected: [ChatAttachment], skills: [String] = [],
                          steer: Bool = false, userText: String? = nil) throws -> Item {
        guard sideQuestion != true || selected.isEmpty else { throw Failure("只读旁支暂不支持附件。") }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        try ChatSlashCommandParser.requireOrdinaryMessage(text)
        guard !text.isEmpty || !selected.isEmpty || !skills.isEmpty else { throw Failure("消息不能为空") }
        try ChatAttachment.validate(selected)
        if steer {
            guard active != nil else { throw Failure("本轮已经结束，请排队发送") }
            try ChatAttachment.validate(resolve(occupied.flatMap(\.attachments)) + selected)
        }
        for file in selected { files[file.id] = file }
        let body = userText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? text
        let offset = body.isEmpty || text.hasSuffix(body) ? text.utf8.count - body.utf8.count : nil
        let item = Item(id: UUID(), text: text, skills: skills, attachments: selected.map(\.id),
                        userTextOffset: offset)
        if steer { steering.append(item) } else { waiting.append(item) }
        return item
    }

    private func index(_ id: UUID) throws -> Int {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { throw Failure("消息已发送或已变化") }
        return index
    }

    mutating func edit(_ id: UUID, text: String) throws {
        let i = try index(id)
        try ChatSlashCommandParser.requireOrdinaryMessage(text)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                !waiting[i].attachments.isEmpty || !waiting[i].skills.isEmpty else { throw Failure("消息不能为空") }
        waiting[i].replaceText(text)
    }

    mutating func remove(_ id: UUID) throws { waiting.remove(at: try index(id)) }

    mutating func move(_ id: UUID, to target: UUID) throws {
        let i = try index(id), j = try index(target)
        let item = waiting.remove(at: i)
        waiting.insert(item, at: j)
    }

    mutating func steer(_ id: UUID) throws {
        guard active != nil else { throw Failure("本轮已经结束，请排队发送") }
        let i = try index(id)
        try waiting[i].validateMessage()
        try ChatAttachment.validate(resolve(occupied.flatMap(\.attachments) + waiting[i].attachments))
        steering.append(waiting.remove(at: i))
    }

    @discardableResult
    mutating func merge(_ ids: Set<UUID>) throws -> Item {
        let selected = waiting.filter { ids.contains($0.id) }
        guard selected.count == ids.count, selected.count >= 2, let first = selected.first else {
            throw Failure("请选择至少两条仍在等待的消息")
        }
        for item in selected { try item.validateMessage() }
        let attachments = selected.flatMap(\.attachments)
        try ChatAttachment.validate(resolve(attachments))
        let position = try index(first.id)
        var seen = Set<String>()
        let separator = "\n\n"
        var base = 0
        var prefixes = [Range<Int>]()
        for item in selected {
            prefixes += item.prefixRanges.map { (base + $0.lowerBound)..<(base + $0.upperBound) }
            base += item.text.utf8.count + separator.utf8.count
        }
        let merged = Item(id: UUID(), text: selected.map(\.text).joined(separator: separator),
                          skills: selected.flatMap(\.skills).filter { seen.insert($0).inserted }, attachments: attachments,
                          tabPrefixes: prefixes)
        try merged.validateMessage()
        waiting.removeAll { ids.contains($0.id) }
        waiting.insert(merged, at: position)
        return merged
    }

    mutating func start(_ id: UUID, single: Bool = false) throws {
        guard active == nil else { throw Failure("当前任务尚未结束，请先处理恢复记录") }
        let i = try index(id)
        try waiting[i].validateMessage()
        active = waiting.remove(at:i)
        pauseAfterActive = single || singleWaiting == id
        if single || singleWaiting == id { singleWaiting = nil }
        lastTool = nil
        uncertain = nil
    }

    mutating func prioritizeSingle(_ id: UUID) throws {
        guard let first = waiting.first else { throw Failure("队列为空") }
        try waiting[index(id)].validateMessage()
        try move(id,to:first.id)
        singleWaiting = id
    }

    mutating func claimSteering() throws -> [Item] {
        guard active != nil, submitting.isEmpty else { throw Failure("插话状态已变化，请核对本轮记录") }
        for item in steering { try item.validateMessage() }
        submitting = steering
        steering = []
        return submitting
    }

    mutating func acknowledge(_ ids: [UUID]) throws {
        guard !ids.isEmpty, ids == submitting.map(\.id) else { throw Failure("插话回执与当前请求不匹配") }
        delivered += submitting
        submitting = []
    }

    mutating func record(_ value: Tool) {
        var tool = value
        if tool.isShell && tool.exitCode == nil && tool.failed == false { tool.failed = nil }
        lastTool = tool
        if tool.output != nil {
            if receipts == nil { receipts = [:] }
            receipts?[tool.id] = tool
        }
        if tool.name == "exec_command", let sid = tool.sessionID, tool.exitCode == nil {
            if runningCommands == nil { runningCommands = [:] }
            runningCommands?[sid] = tool.id
        }
        if tool.name == "write_stdin", let sid = tool.sessionID, let code = tool.exitCode,
           let origin = runningCommands?.removeValue(forKey:sid), var command = receipts?[origin] {
            command.exitCode = code
            command.failed = code != 0
            command.finalCallID = tool.id
            receipts?[origin] = command
            if code == 0 { completedCalls.insert(origin) }
            else { uncertain = command }
        }
        if tool.requiresCheck && (tool.failed == true || (tool.isShell && tool.output != nil && tool.sessionID == nil)) {
            uncertain = tool
        }
        if tool.failed == false { completedCalls.insert(tool.id) }
    }

    /// A retry is a fresh model request against validated history. Never run a
    /// stored call. Claimed but unacknowledged input needs explicit review.
    var requiresCheck: Bool {
        lastTool?.requiresCheck == true || uncertain != nil || !submitting.isEmpty || runningCommands?.isEmpty == false
    }

    func missingLegacyReceipt(in history: [Object]) -> Bool {
        guard receipts == nil, let tool = lastTool, tool.failed != nil else { return false }
        return !history.contains { $0["call_id"] as? String == tool.id && $0["output"] != nil } &&
            history.contains { ($0["content"] as? String)?.hasPrefix(ContextWindow.summaryPrefix) == true }
    }

    mutating func resume(_ recovery: TaskRecovery, history: [Object], verified: Bool) throws {
        try TaskRecovery.validate(history)
        // A legacy active item or unacknowledged steer must be checked before
        // the continuation wraps its original text in a generated preamble.
        for item in occupied { try item.validateMessage() }
        guard let original = active, verified || !requiresCheck else {
            throw Failure("请先核对未确认的工具结果或插话")
        }
        if let tool = lastTool, tool.failed != nil {
            guard receipts?[tool.id]?.output != nil ||
                    history.contains(where: { $0["call_id"] as? String == tool.id && $0["output"] != nil }) ||
                    (verified && missingLegacyReceipt(in:history)) else {
                throw Failure("上次工具结果与检查点不一致，请核对历史记录")
            }
        }
        var text = TaskRecovery(prompt:original.prompt,reason:recovery.reason,checkpoints:recovery.checkpoints).continuation
        if let tool = lastTool { text += "\n最近工具：" + tool.summary + "。先核对记录和实际状态，已完成的操作不得重复执行。" }
        if let commands = runningCommands, !commands.isEmpty {
            text += "\n上次会话未确认退出：" + commands.keys.sorted().map(String.init).joined(separator:"、") + "。不要假设命令成功或自动重放。"
        }
        if !delivered.isEmpty { text += "\n继续遵循历史中已送达的插话。" }
        for item in submitting { text += "\n用户已核对的补充要求：" + item.prompt }
        active = Item(id: original.id, text: text, skills: [],
                      attachments: ([original] + delivered + submitting).flatMap(\.attachments))
        submitting = []
        delivered = []
        uncertain = nil
        lastTool = nil
        runningCommands = nil // Never associate old session IDs with a fresh Shell.
    }

    mutating func finish() throws {
        guard steering.isEmpty, submitting.isEmpty else { throw Failure("仍有插话等待确认") }
        guard runningCommands?.isEmpty != false else { throw Failure("命令尚未确认退出，请核对实际状态") }
        active = nil
        delivered = []
        completedCalls = []
        receipts = nil
        runningCommands = nil
        pauseAfterActive = nil
        uncertain = nil
        lastTool = nil
    }

    mutating func abandon() {
        if activeGoal != nil { goal = nil }
        completedCalls = []
        receipts = nil
        runningCommands = nil
        pauseAfterActive = nil
        waiting.insert(contentsOf: steering, at: 0)
        steering = []
        submitting = []
        delivered = []
        lastTool = nil
        uncertain = nil
        active = nil
    }
}
