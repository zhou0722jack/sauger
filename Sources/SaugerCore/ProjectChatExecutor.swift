import Foundation

#if canImport(SQLite3)
@MainActor
final class ProjectChatExecutor {
    struct Outcome {
        let answer: String
        let truncated: Bool
        let history: [Object]
        let changedFiles: [PatchSummary]
        let snapshotID: String?
        let usage: TokenUsage?
    }

    nonisolated static let defaultMaxAnswerBytes = 12_000
    static let hardMaxAnswerBytes = 64_000
    private static let truncationSuffix = "\n[已截断]"

    private let journal: Journal
    private let snapshotDirectory: URL?
    private let maxAnswerBytes: Int
    private var runningChatIDs = Set<String>()

    init(
        journal: Journal,
        snapshotDirectory: URL? = nil,
        maxAnswerBytes: Int = ProjectChatExecutor.defaultMaxAnswerBytes
    ) {
        self.journal = journal
        self.snapshotDirectory = snapshotDirectory
        self.maxAnswerBytes = min(Self.hardMaxAnswerBytes, max(1, maxAnswerBytes))
    }

    /// Executes one turn against an already-begun target `Journal` chat.
    /// No parent history, permissions, attachments, or `TurnTools` are inherited.
    func run(
        chatID: String,
        history: [Object],
        draft: String,
        prompt: String,
        target: URL,
        agent: Agent,
        author: GitAuthor = GitAuthor(),
        review: @escaping (Review) async -> String?,
        validateTarget: @escaping @MainActor () throws -> Void = {},
        progress: @escaping (Activity) -> Void = { _ in }
    ) async throws -> Outcome {
        guard !chatID.isEmpty,
              chatID.utf8.count <= 80,
              chatID.trimmingCharacters(in: .whitespacesAndNewlines) == chatID else {
            throw Failure("会话标识无效")
        }
        guard runningChatIDs.insert(chatID).inserted else {
            throw Failure("该会话已有任务正在运行")
        }
        defer { runningChatIDs.remove(chatID) }

        guard try journal.isPendingTurn(chatID,prompt:prompt) else {
            throw Failure("任务已结束或目标会话没有对应的待处理任务")
        }
        var snapshot: TurnSnapshot?
        var toolsStarted = false
        var activeShell: Shell?
        var agentTask: Task<[Object], Error>?
        var eventContinuation: AsyncStream<Activity>.Continuation?
        var renderer: Task<Void, Never>?
        var recorder: EventRecorder?

        do {
            try Task.checkCancellation()
            guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Failure("任务消息不能为空")
            }
            try TaskRecovery.validate(history)
            let workspace = try Self.validatedWorkspace(target)
            try Task.checkCancellation()

            try validateTarget()
            snapshot = try await startSnapshot(root: workspace.root, chatID: chatID)
            try validateTarget()
            try Task.checkCancellation()

            let shell = Shell(root: workspace.root, author: author)
            activeShell = shell
            let events = AsyncStream<Activity>.makeStream()
            eventContinuation = events.continuation
            var tools = LocalTools(
                workspace: workspace,
                shell: shell,
                review: review,
                emit: { event in events.continuation.yield(event) },
                fullAccess: { @MainActor in !Task.isCancelled && (try? validateTarget()) != nil },
                readOnly: false,
                isolated: false,
                features: nil
            )
            tools.dynamicToolLoading = true
            tools.validateTarget = validateTarget

            toolsStarted = true
            let turnTask = Task {
                try await agent.turn(prompt, history: history, tools: tools, workers: 0, attachments: [])
            }
            agentTask = turnTask

            let eventRecorder = EventRecorder(
                journal: journal,
                chatID: chatID,
                progress: progress,
                onJournalError: {
                    turnTask.cancel()
                    Task { await shell.stopAll() }
                }
            )
            recorder = eventRecorder

            let renderTask = Task { @MainActor in
                for await event in events.stream {
                    eventRecorder.handle(event)
                }
            }
            renderer = renderTask

            let completed = try await withTaskCancellationHandler {
                try await turnTask.value
            } onCancel: {
                turnTask.cancel()
                Task { await shell.stopAll() }
            }

            events.continuation.finish()
            eventContinuation = nil
            await renderTask.value
            renderer = nil
            await shell.stopAll()
            activeShell = nil

            try Task.checkCancellation()
            try validateTarget()
            if let journalError = eventRecorder.journalError {
                throw journalError
            }
            guard let rawAnswer = Self.extractFinalAnswer(from: completed) else {
                throw Failure("未收到有效的最终答复")
            }
            let bounded = Self.boundAnswer(rawAnswer, maxBytes: maxAnswerBytes)

            try journal.checkpoint(completed, id: chatID, finished: true, draft: draft)
            progress(.checkpoint(completed))

            let finalized = await finalizeSnapshot(
                snapshot,
                chatID: chatID,
                hadPendingFiles: eventRecorder.hadPendingFiles,
                writeEntry: true,
                progress: progress
            )
            snapshot = nil

            return Outcome(
                answer: bounded.text,
                truncated: bounded.truncated,
                history: completed,
                changedFiles: finalized.files,
                snapshotID: finalized.snapshotID,
                usage: eventRecorder.lastUsage
            )
        } catch {
            agentTask?.cancel()
            eventContinuation?.finish()
            if let renderer {
                await renderer.value
            }
            if let activeShell {
                await activeShell.stopAll()
            }

            let cancelled = Task.isCancelled || (error is CancellationError && recorder?.journalError == nil)
            let reportedError: Error
            if cancelled {
                reportedError = CancellationError()
            } else if error is CancellationError, let journalError = recorder?.journalError {
                reportedError = journalError
            } else {
                reportedError = error
            }

            let reason: TaskRecovery.Reason = cancelled ? .cancelled : .failure
            var interruptWarning = ""
            do {
                _ = try journal.interrupt(id: chatID, draft: draft, reason: reason)
            } catch let interruptError {
                interruptWarning = "\n（中断状态未能写入本地记录：" + interruptError.localizedDescription + "）"
            }

            let detail = (cancelled ? "用户取消" : reportedError.localizedDescription)
                + "。已保留最近一次完整上下文，本轮已完成的文件改动不会回滚。请先检查变更。"
                + interruptWarning
            let stopped = Entry("已停止", detail)
            if recorder?.journalError == nil {
                if (try? journal.write(stopped, id: chatID)) != nil {
                    progress(.activity(stopped))
                }
            } else {
                progress(.activity(stopped))
            }

            if let snapshot {
                if toolsStarted {
                    _ = await finalizeSnapshot(
                        snapshot,
                        chatID: chatID,
                        hadPendingFiles: recorder?.hadPendingFiles ?? false,
                        writeEntry: recorder?.journalError == nil,
                        progress: progress
                    )
                } else {
                    try? snapshot.discard()
                }
            }

            throw reportedError
        }
    }

    static func boundAnswer(_ text: String, maxBytes: Int) -> (text: String, truncated: Bool) {
        let limit = max(1, maxBytes)
        let bytes = Array(text.utf8)
        guard bytes.count > limit else { return (text, false) }
        guard limit > truncationSuffix.utf8.count else {
            return (truncateUTF8(bytes, maxBytes: limit), true)
        }
        let clipped = truncateUTF8(bytes, maxBytes: limit - truncationSuffix.utf8.count)
        return (clipped + truncationSuffix, true)
    }

    private static func truncateUTF8(_ bytes: [UInt8], maxBytes: Int) -> String {
        var end = min(maxBytes, bytes.count)
        while end > 0 && end < bytes.count && (bytes[end] & 0xC0) == 0x80 {
            end -= 1
        }
        return String(decoding: bytes[..<end], as: UTF8.self)
    }

    private static func validatedWorkspace(_ target: URL) throws -> Workspace {
        guard target.isFileURL else { throw Failure("目标项目必须是本地目录") }
        var path = target.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        let fm = FileManager.default
        if (try? fm.destinationOfSymbolicLink(atPath: path)) != nil {
            throw Failure("不允许访问符号链接项目")
        }
        let attrs = try fm.attributesOfItem(atPath: path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory else {
            throw Failure("请选择有效的项目目录")
        }
        return try Workspace(target)
    }

    private static func extractFinalAnswer(from history: [Object]) -> String? {
        var tailStart = history.endIndex
        for index in history.indices.reversed() {
            let item = history[index]
            let type = item["type"] as? String ?? "message"
            if type == "function_call_output" || type == "custom_tool_call_output" ||
               type == "function_call" || type == "custom_tool_call" {
                break
            }
            if type == "message", let role = item["role"] as? String, role == "user" {
                break
            }
            tailStart = index
        }
        guard tailStart < history.endIndex else { return nil }
        let trailing = history[tailStart...]
        let texts = trailing.compactMap { item -> String? in
            let type = item["type"] as? String ?? "message"
            guard type == "message" else { return nil }
            if let role = item["role"] as? String, role != "assistant" { return nil }
            if let content = item["content"] as? String { return content }
            return [item].reply
        }.filter { !$0.isEmpty }
        let joined = texts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }

    private func startSnapshot(
        root: URL,
        chatID: String
    ) async throws -> TurnSnapshot? {
        let directory = snapshotDirectory
        do {
            let created = try await Task.detached(priority: .userInitiated) {
                try TurnSnapshot.begin(root: root, conversation: chatID, directory: directory)
            }.value
            if Task.isCancelled {
                try? created.discard()
                throw CancellationError()
            }
            return created
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            let warning = Entry("快照", "未能创建快照，继续执行，本轮无法撤销。" + error.localizedDescription, kind: .activity)
            try journal.write(warning, id: chatID)
            return nil
        }
    }

    private func finalizeSnapshot(
        _ snapshot: TurnSnapshot?,
        chatID: String,
        hadPendingFiles: Bool,
        writeEntry: Bool,
        progress: (Activity) -> Void
    ) async -> (files: [PatchSummary], snapshotID: String?) {
        guard let snapshot else { return ([], nil) }
        do {
            let files = try await Task.detached(priority: .utility) {
                try snapshot.finish().map(PatchSummary.from)
            }.value
            if !files.isEmpty || hadPendingFiles {
                let entry = Entry(PatchSummary.turnTitle, snapshot.id, files: files)
                if writeEntry {
                    if (try? journal.write(entry, id: chatID)) != nil {
                        progress(.activity(entry))
                    }
                } else {
                    progress(.activity(entry))
                }
            }
            return (files, files.isEmpty ? nil : snapshot.id)
        } catch {
            let warning = Entry("快照", "未完成快照，无法安全撤销本轮修改。" + error.localizedDescription)
            if writeEntry {
                if (try? journal.write(warning, id: chatID)) != nil {
                    progress(.activity(warning))
                }
            } else {
                progress(.activity(warning))
            }
            return ([], nil)
        }
    }

    @MainActor
    private final class EventRecorder {
        private let journal: Journal
        private let chatID: String
        private let progress: (Activity) -> Void
        private let onJournalError: () -> Void
        private var summaryPreviewID: UUID?
        private var hasSummaryPreview = false
        private var pendingTool: (id: UUID, name: String, command: String?)?
        private var pendingPatchFiles = [PatchSummary]()
        private(set) var hadPendingFiles = false
        private(set) var lastUsage: TokenUsage?
        private(set) var journalError: Error?

        init(
            journal: Journal,
            chatID: String,
            progress: @escaping (Activity) -> Void,
            onJournalError: @escaping () -> Void
        ) {
            self.journal = journal
            self.chatID = chatID
            self.progress = progress
            self.onJournalError = onJournalError
        }

        func handle(_ event: Activity) {
            switch event {
            case .thinking(let active):
                if active {
                    if summaryPreviewID == nil { summaryPreviewID = UUID() }
                } else if !hasSummaryPreview {
                    summaryPreviewID = nil
                }
                progress(event)
            case .summaryPreview:
                if summaryPreviewID == nil { summaryPreviewID = UUID() }
                hasSummaryPreview = true
                progress(event)
            case .summary(let text, let duration, let tokens):
                let id = summaryPreviewID ?? UUID()
                summaryPreviewID = nil
                hasSummaryPreview = false
                record(
                    Entry(
                        "思考摘要",
                        text,
                        thinkingSeconds: duration,
                        reasoningTokens: tokens,
                        kind: .thinking,
                        id: id
                    ),
                    forwarding: event
                )
            case .runningTool(let name, let command):
                pendingTool = (id: UUID(), name: name, command: command)
                progress(event)
            case .patchSummary(let files):
                pendingPatchFiles = files
                progress(event)
            case .tool(let name, let detail, let failed):
                let matched = pendingTool?.name == name ? pendingTool : nil
                pendingTool = nil
                let files = name == "apply_patch" ? pendingPatchFiles : []
                if name == "apply_patch" {
                    if !files.isEmpty { hadPendingFiles = true }
                    pendingPatchFiles = []
                }
                record(
                    Entry(
                        name,
                        detail,
                        command: matched?.command,
                        files: files,
                        kind: .tool,
                        failure: failed,
                        id: matched?.id ?? UUID()
                    ),
                    forwarding: event
                )
            case .message(let text):
                record(Entry("Sauger", text), forwarding: event)
            case .plan(let text):
                record(Entry("计划", text), forwarding: event)
            case .activity(let entry):
                record(entry, forwarding: event)
            case .checkpoint(let complete):
                do {
                    try journal.checkpoint(complete, id: chatID, finished: false)
                    progress(event)
                } catch {
                    captureJournalError(error)
                }
            case .usage(let usage):
                lastUsage = usage
                progress(event)
            case .context, .delta, .agent, .worker:
                progress(event)
            }
        }

        private func record(_ entry: Entry, forwarding event: Activity) {
            do {
                try journal.write(entry, id: chatID)
                progress(event)
            } catch {
                captureJournalError(error)
            }
        }

        private func captureJournalError(_ error: Error) {
            if journalError == nil {
                journalError = error
                onJournalError()
            }
        }
    }
}
#endif
