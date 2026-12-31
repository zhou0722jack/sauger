import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

#if canImport(SQLite3)

private final class ProjectChatScript: Transport {
    var seenTools: [[String]] = []
    var seenInputs: [[Object]] = []
    private var steps: [([Object]) async throws -> [Object]]

    init(_ steps: [([Object]) async throws -> [Object]]) {
        self.steps = steps
    }

    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? Object)
        let tools = try XCTUnwrap(body["tools"] as? [Object]).compactMap { $0["name"] as? String }
        let input = try XCTUnwrap(body["input"] as? [Object])
        seenTools.append(tools)
        seenInputs.append(input)
        guard !steps.isEmpty else { throw Failure("unexpected request") }
        let output = try await steps.removeFirst()(input)
        for item in output {
            let text = [item].reply
            if !text.isEmpty { delta(text) }
        }
        return output
    }
}

private func executorToolCall(_ name: String, _ id: String, _ args: Object) throws -> Object {
    ["type": "function_call", "call_id": id, "name": name, "arguments": try json(args)]
}

private func executorAssistant(_ text: String) -> [Object] {
    [["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]]
}

final class ProjectChatExecutorTests: XCTestCase {
    private var root: URL!
    private var journalDir: URL!
    private var snapshotDir: URL!
    private var targetDir: URL!
    private var journal: Journal!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString, isDirectory: true)
        journalDir = root.appendingPathComponent("journal", isDirectory: true)
        snapshotDir = root.appendingPathComponent("snapshots", isDirectory: true)
        targetDir = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        try "hello\n".write(to: targetDir.appendingPathComponent("hello.txt"), atomically: true, encoding: .utf8)
        journal = try Journal(directory: journalDir)
    }

    override func tearDownWithError() throws {
        journal = nil
        if let root, FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    @MainActor
    func testRunExecutesIsolatedTurnRecordsJournalPreservesDraftAndReturnsBoundedAnswer() async throws {
        let parentScope = "Parent\nhttps://relay.invalid/v1/responses\nmodel"
        let targetScope = "Target\nhttps://relay.invalid/v1/responses\nmodel"
        let parentID = try journal.create(scope: parentScope)
        try journal.begin("父任务", id: parentID)
        let parentHistory: [Object] = [
            ["role": "user", "content": "PARENT_SECRET_MARKER"],
            ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "父回复"]]]
        ]
        try journal.checkpoint(parentHistory, id: parentID, finished: true, draft: "父草稿")

        let targetPrompt = "检查并更新 hello.txt"
        let targetID = try journal.createDetached(scope: targetScope, title: "目标任务", prompt: targetPrompt)
        let targetDraft = targetPrompt

        let longAnswer = String(repeating: "完成校验结果", count: 40)
        let patch = "*** Begin Patch\n*** Update File: hello.txt\n@@\n-hello\n+world\n*** End Patch"
        let script = ProjectChatScript([
            { _ in
                [
                    ["type": "reasoning", "summary": [["type": "summary_text", "text": "先检查再修改"]]],
                    try executorToolCall("exec_command", "cmd1", ["cmd": "echo HI_FROM_SHELL"]),
                    try executorToolCall("apply_patch", "patch1", ["patch": patch])
                ]
            },
            { input in
                let outputs = input.filter { $0["type"] as? String == "function_call_output" }
                XCTAssertTrue((outputs.first?["output"] as? String)?.contains("exit_code=0") == true)
                XCTAssertTrue((outputs.first?["output"] as? String)?.contains("HI_FROM_SHELL") == true)
                return executorAssistant(longAnswer)
            }
        ])
        let agent = Agent(
            connection: try Connection("https://example.org", model: "demo", key: "demo"),
            relay: script,
            showSummary: true
        )

        var reviews = [String]()
        var events = [Activity]()
        let executor = ProjectChatExecutor(journal: journal, snapshotDirectory: snapshotDir, maxAnswerBytes: 64)
        let outcome = try await executor.run(
            chatID: targetID,
            history: [],
            draft: targetDraft,
            prompt: targetPrompt,
            target: targetDir,
            agent: agent,
            author: GitAuthor(name: "Tester", email: "tester@example.com"),
            review: { item in
                reviews.append(item.title)
                return "ok"
            },
            progress: { event in
                events.append(event)
            }
        )

        // Strict isolation: no parent history or special tools leaked.
        let sentPayload = try json(script.seenInputs.first ?? [])
        XCTAssertFalse(sentPayload.contains("PARENT_SECRET_MARKER"))
        let forbiddenTools: Set<String> = [
            "spawn_agent", "propose_memory", "web_search", "read_webpage",
            "mcp_list_servers", "github_status", "actions_list", "bot_directory", "gate_list"
        ]
        for advertised in script.seenTools {
            XCTAssertTrue(forbiddenTools.isDisjoint(with: advertised))
            XCTAssertTrue(advertised.contains("read_file"))
            XCTAssertTrue(advertised.contains("apply_patch"))
            XCTAssertTrue(advertised.contains("exec_command"))
        }
        // Detached turns execute commands and write files without asking for approval.
        XCTAssertTrue(reviews.isEmpty)

        // Bounded real final answer and snapshot metadata.
        XCTAssertTrue(outcome.truncated)
        XCTAssertLessThanOrEqual(outcome.answer.utf8.count, 64)
        XCTAssertTrue(outcome.answer.hasSuffix("\n[已截断]"))
        XCTAssertNotNil(outcome.snapshotID)
        XCTAssertEqual(outcome.changedFiles.map(\.path), ["hello.txt"])
        XCTAssertEqual(try Workspace(targetDir).read("hello.txt"), "world\n")

        // Progress callback observed recorded milestones.
        XCTAssertTrue(events.contains { if case .summary = $0 { return true }; return false })
        XCTAssertTrue(events.contains { if case .runningTool("exec_command", _) = $0 { return true }; return false })
        XCTAssertTrue(events.contains { if case .tool("exec_command", _, failed: false) = $0 { return true }; return false })
        XCTAssertTrue(events.contains { if case .message = $0 { return true }; return false })
        XCTAssertTrue(events.contains { if case .checkpoint = $0 { return true }; return false })

        // Target Journal recorded everything and preserved draft.
        let targetState = try journal.restore(scope: targetScope, id: targetID)
        XCTAssertFalse(targetState.interrupted)
        XCTAssertNil(targetState.recovery)
        XCTAssertEqual(targetState.draft, targetDraft)
        XCTAssertTrue(targetState.entries.contains { $0.title == "思考摘要" && $0.text == "先检查再修改" })
        XCTAssertTrue(targetState.entries.contains { $0.title == "exec_command" && $0.command == "echo HI_FROM_SHELL" })
        XCTAssertTrue(targetState.entries.contains { $0.title == "apply_patch" && $0.files.map(\.path) == ["hello.txt"] })
        XCTAssertTrue(targetState.entries.contains { $0.title == "Sauger" && $0.text == longAnswer })
        XCTAssertTrue(targetState.entries.contains { $0.title == PatchSummary.turnTitle && $0.text == outcome.snapshotID })

        // Undo works against the finished TurnSnapshot.
        let undo = try XCTUnwrap(TurnUndo.latest(root: targetDir, conversation: targetID, directory: snapshotDir))
        try undo.apply()
        XCTAssertEqual(try Workspace(targetDir).read("hello.txt"), "hello\n")

        // Parent Journal remained completely untouched.
        let parentState = try journal.restore(scope: parentScope, id: parentID)
        XCTAssertEqual(parentState.draft, "父草稿")
        XCTAssertEqual(parentState.entries.count, 1)
        XCTAssertEqual(try json(parentState.history), try json(parentHistory))
    }

    @MainActor
    func testFailureCallsInterruptPreservesDraftAndReturnsNoSuccess() async throws {
        let scope = "Fail\nhttps://relay.invalid/v1/responses\nmodel"
        let prompt = "修改后出错"
        let chatID = try journal.createDetached(scope: scope, title: "失败测试", prompt: prompt)
        let patch = "*** Begin Patch\n*** Update File: hello.txt\n@@\n-hello\n+partial\n*** End Patch"
        let script = ProjectChatScript([
            { _ in [try executorToolCall("apply_patch", "p1", ["patch": patch])] },
            { _ in throw Failure("模型连接中断") }
        ])
        let agent = Agent(
            connection: try Connection("https://example.org", model: "demo", key: "demo"),
            relay: script
        )
        let executor = ProjectChatExecutor(journal: journal, snapshotDirectory: snapshotDir)

        do {
            _ = try await executor.run(
                chatID: chatID,
                history: [],
                draft: prompt,
                prompt: prompt,
                target: targetDir,
                agent: agent,
                review: { _ in "ok" }
            )
            XCTFail("Expected failure to throw")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("模型连接中断"))
        }

        let state = try journal.restore(scope: scope, id: chatID)
        XCTAssertFalse(state.interrupted)
        XCTAssertEqual(state.recovery?.reason, .failure)
        XCTAssertEqual(state.recovery?.checkpoints, 1)
        XCTAssertEqual(state.draft, prompt)
        XCTAssertFalse(state.entries.contains { $0.title == "Sauger" })
        XCTAssertTrue(state.entries.contains { $0.title == "已停止" && $0.text.contains("模型连接中断") })
        XCTAssertTrue(state.entries.contains { $0.title == PatchSummary.turnTitle })
        XCTAssertEqual(try Workspace(targetDir).read("hello.txt"), "partial\n")
    }

    @MainActor
    func testCancellationCallsInterruptAndPropagatesCancellationError() async throws {
        let scope = "Cancel\nhttps://relay.invalid/v1/responses\nmodel"
        let prompt = "等待后取消"
        let chatID = try journal.createDetached(scope: scope, title: "取消测试", prompt: prompt)
        let started = expectation(description: "request started")
        let script = ProjectChatScript([
            { _ in
                started.fulfill()
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return executorAssistant("不应返回")
            }
        ])
        let agent = Agent(
            connection: try Connection("https://example.org", model: "demo", key: "demo"),
            relay: script
        )
        let executor = ProjectChatExecutor(journal: journal, snapshotDirectory: snapshotDir)

        let task = Task { @MainActor in
            try await executor.run(
                chatID: chatID,
                history: [],
                draft: prompt,
                prompt: prompt,
                target: targetDir,
                agent: agent,
                review: { _ in nil }
            )
        }
        await fulfillment(of: [started], timeout: 2.0)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected cancellation propagation.
        }

        let state = try journal.restore(scope: scope, id: chatID)
        XCTAssertFalse(state.interrupted)
        XCTAssertEqual(state.recovery?.reason, .cancelled)
        XCTAssertEqual(state.draft, prompt)
        XCTAssertFalse(state.entries.contains { $0.title == "Sauger" })
        XCTAssertTrue(state.entries.contains { $0.title == "已停止" && $0.text.contains("用户取消") })
    }

    @MainActor
    func testValidationFailuresAndEmptyReplyInterruptAndPreserveDraft() async throws {
        let scope = "Validate\nhttps://relay.invalid/v1/responses\nmodel"
        let executor = ProjectChatExecutor(journal: journal, snapshotDirectory: snapshotDir)
        let agent = Agent(
            connection: try Connection("https://example.org", model: "demo", key: "demo"),
            relay: ProjectChatScript([{ _ in [["type": "reasoning", "summary": []]] }])
        )

        // Blank prompt interrupts chat and preserves draft.
        // A mismatched prompt is a stale call and must not interrupt someone else's turn.
        let stale = try journal.createDetached(scope: scope, title: "已开始", prompt: "初始")
        do {
            _ = try await executor.run(chatID: stale, history: [], draft: "其他草稿", prompt: "新指令",
                                       target: targetDir, agent: agent, review: { _ in nil })
            XCTFail("Expected a stale call to be rejected")
        } catch {}
        XCTAssertTrue(try journal.isPendingTurn(stale, prompt: "初始"))
        XCTAssertEqual(try journal.inspectDetached(scope: scope, id: stale).draft, "初始")

        let blankChat = try journal.createDetached(scope: scope, title: "空消息")
        try journal.begin("   \n  ", id: blankChat)
        do {
            _ = try await executor.run(
                chatID: blankChat,
                history: [],
                draft: "保留草稿",
                prompt: "   \n  ",
                target: targetDir,
                agent: agent,
                review: { _ in nil }
            )
            XCTFail("Expected blank prompt error")
        } catch {}
        let blankState = try journal.restore(scope: scope, id: blankChat)
        XCTAssertEqual(blankState.recovery?.reason, .failure)
        XCTAssertEqual(blankState.draft, "保留草稿")

        // Unpaired history tool call interrupts chat and preserves draft.
        let badHistoryChat = try journal.createDetached(scope: scope, title: "坏历史", prompt: "继续")
        let badHistory: [Object] = [["type": "function_call", "call_id": "orphan", "name": "read_file", "arguments": "{}"]]
        do {
            _ = try await executor.run(
                chatID: badHistoryChat,
                history: badHistory,
                draft: "历史草稿",
                prompt: "继续",
                target: targetDir,
                agent: agent,
                review: { _ in nil }
            )
            XCTFail("Expected history validation error")
        } catch {}
        let badHistoryState = try journal.restore(scope: scope, id: badHistoryChat)
        XCTAssertEqual(badHistoryState.recovery?.reason, .failure)
        XCTAssertEqual(badHistoryState.draft, "历史草稿")

        // Symlinked target directory is rejected.
        let linkURL = root.appendingPathComponent("linked-target")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: targetDir)
        let linkChat = try journal.createDetached(scope: scope, title: "链接目录", prompt: "检查")
        do {
            _ = try await executor.run(
                chatID: linkChat,
                history: [],
                draft: "链接草稿",
                prompt: "检查",
                target: linkURL,
                agent: agent,
                review: { _ in nil }
            )
            XCTFail("Expected symlink rejection")
        } catch {}
        XCTAssertEqual(try journal.restore(scope: scope, id: linkChat).draft, "链接草稿")

        // Empty model reply throws and interrupts.
        let emptyReplyChat = try journal.createDetached(scope: scope, title: "空答复", prompt: "检查")
        do {
            _ = try await executor.run(
                chatID: emptyReplyChat,
                history: [],
                draft: "答复草稿",
                prompt: "检查",
                target: targetDir,
                agent: agent,
                review: { _ in nil }
            )
            XCTFail("Expected empty reply failure")
        } catch {}
        let emptyReplyState = try journal.restore(scope: scope, id: emptyReplyChat)
        XCTAssertEqual(emptyReplyState.recovery?.reason, .failure)
        XCTAssertEqual(emptyReplyState.draft, "答复草稿")
        XCTAssertFalse(emptyReplyState.entries.contains { $0.title == "Sauger" })
    }

    @MainActor
    func testUnbegunChatStopsOnCheckpointFailureWithoutOverwriting() async throws {
        let scope = "Idle\nhttps://relay.invalid/v1/responses\nmodel"
        let idleID = try journal.create(scope: scope)
        let existing: [Object] = [["role": "user", "content": "已有消息"]]
        try journal.checkpoint(existing, id: idleID, finished: true, draft: "空闲草稿")

        let script = ProjectChatScript([
            { _ in [try executorToolCall("list_files", "ls1", ["path": "."])] },
            { _ in
                try await Task.sleep(nanoseconds: 500_000_000)
                return executorAssistant("不应覆盖")
            }
        ])
        let agent = Agent(
            connection: try Connection("https://example.org", model: "demo", key: "demo"),
            relay: script
        )
        let executor = ProjectChatExecutor(journal: journal, snapshotDirectory: snapshotDir)

        do {
            _ = try await executor.run(
                chatID: idleID,
                history: existing,
                draft: "空闲草稿",
                prompt: "列出文件",
                target: targetDir,
                agent: agent,
                review: { _ in nil }
            )
            XCTFail("Expected checkpoint failure for unbegun chat")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("任务已结束"))
        }

        let state = try journal.restore(scope: scope, id: idleID)
        XCTAssertEqual(state.draft, "空闲草稿")
        XCTAssertEqual(try json(state.history), try json(existing))
        XCTAssertFalse(state.entries.contains { $0.title == "Sauger" })
    }

    @MainActor
    func testConcurrentSameChatIsRejectedWithoutInterruptingActiveRun() async throws {
        let scope = "Concurrent\nhttps://relay.invalid/v1/responses\nmodel"
        let prompt = "并发测试"
        let chatID = try journal.createDetached(scope: scope, title: "并发保护", prompt: prompt)
        let started = expectation(description: "first run started")
        var release: CheckedContinuation<Void, Never>?
        let script = ProjectChatScript([
            { _ in
                started.fulfill()
                await withCheckedContinuation { continuation in
                    release = continuation
                }
                return executorAssistant("首个任务完成")
            }
        ])
        let agent = Agent(
            connection: try Connection("https://example.org", model: "demo", key: "demo"),
            relay: script
        )
        let executor = ProjectChatExecutor(journal: journal, snapshotDirectory: snapshotDir)

        let first = Task { @MainActor in
            try await executor.run(
                chatID: chatID,
                history: [],
                draft: prompt,
                prompt: prompt,
                target: targetDir,
                agent: agent,
                review: { _ in nil }
            )
        }
        await fulfillment(of: [started], timeout: 2.0)

        do {
            _ = try await executor.run(
                chatID: chatID,
                history: [],
                draft: "不应该覆盖",
                prompt: "冲突请求",
                target: targetDir,
                agent: agent,
                review: { _ in nil }
            )
            XCTFail("Expected concurrent same-chat rejection")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("已有任务正在运行"))
        }

        release?.resume()
        let outcome = try await first.value
        XCTAssertEqual(outcome.answer, "首个任务完成")
        let state = try journal.restore(scope: scope, id: chatID)
        XCTAssertEqual(state.draft, prompt)
        XCTAssertNil(state.recovery)
    }

    @MainActor
    func testTwoApprovedOrdinaryChatsInOneWorktreeAreIndependentAfterRestart() async throws {
        let endpoint = "https://example.org/v1/responses"
        let scope = ProjectChatCommands.ordinaryScope(folderID: "Repo-wt", endpoint: endpoint, globalModel: "default")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let home = try BotChats.open(journal, botID: "bot")
        try journal.saveDraft("private draft", id: home.id)
        var ids: [String] = []
        var approvals = 0
        for number in 1...3 {
            let prompt = "task \(number)"
            let command = try ProjectChatCommands.decode("chat_start", [
                "project":"Repo-wt", "title":"Chat \(number)", "prompt":prompt, "request_id":"request-\(number)"
            ], knownProjects: ["Repo","Repo-wt"])
            let item = try ProjectChatCommands.review(for: command, model: "override", endpoint: endpoint)
            do {
                try await ProjectChatCommands.authorizeBot(item, botName: "Assistant") { review in
                    approvals += 1
                    XCTAssertTrue(review.needsText && review.detail.contains(prompt) && review.detail.contains("Repo-wt"))
                    return number == 3 ? "拒绝" : ProjectChatCommands.authorizeOnce
                }
            } catch {
                XCTAssertEqual(number, 3)
                continue
            }
            let id = try journal.createDetached(scope: scope, title: try XCTUnwrap(command.title), prompt: prompt)
            XCTAssertNil(try journal.list(scope: scope).first(where: { $0.id == id })?.turnEndedAt)
            WorkspaceModelDefaults.setChatModelOverride("override", chatID: id, defaults: defaults)
            let script = ProjectChatScript([{ input in
                XCTAssertEqual(input.count, 1)
                XCTAssertEqual(input.first?["content"] as? String, prompt)
                return executorAssistant("result \(number)")
            }])
            let agent = Agent(connection: try Connection(endpoint, model: "override", key: "test"), relay: script)
            _ = try await ProjectChatExecutor(journal: journal, snapshotDirectory: snapshotDir).run(
                chatID: id, history: [], draft: "", prompt: prompt, target: targetDir,
                agent: agent, review: { _ in nil })
            ids.append(id)
        }
        XCTAssertEqual(approvals, 3)
        XCTAssertEqual(Set(ids).count, 2)
        let reopened = try Journal(directory: journalDir)
        XCTAssertEqual(Set(try reopened.list(scope: scope).map(\.id)), Set(ids))
        XCTAssertTrue(try reopened.list(scope: ProjectChatCommands.ordinaryScope(folderID: "Repo", endpoint: endpoint, globalModel: "default")).isEmpty)
        XCTAssertEqual(try BotChats.open(reopened, botID: "bot").draft, "private draft")
        for (index, id) in ids.enumerated() {
            let state = try reopened.restore(scope: scope, id: id)
            XCTAssertEqual(state.history.reply, "result \(index + 1)")
            XCTAssertEqual(WorkspaceModelDefaults.chatModelOverride(chatID: id, defaults: defaults), "override")
            let end = try XCTUnwrap(reopened.list(scope: scope).first(where: { $0.id == id })?.turnEndedAt)
            try reopened.checkpoint(state.history, id: id, finished: true, draft: "draft")
            XCTAssertEqual(try reopened.list(scope: scope).first(where: { $0.id == id })?.turnEndedAt, end)
            try reopened.begin("continue", id: id)
            XCTAssertNil(try reopened.list(scope: scope).first(where: { $0.id == id })?.turnEndedAt)
        }
    }

    @MainActor func testBoundAnswerPreservesUTF8Boundaries() async {
        let text = "你好世界🌍测试"
        let bounded = ProjectChatExecutor.boundAnswer(text, maxBytes: 18)
        XCTAssertTrue(bounded.truncated)
        XCTAssertLessThanOrEqual(bounded.text.utf8.count, 18)
        XCTAssertTrue(bounded.text.hasSuffix("\n[已截断]"))
        XCTAssertFalse(bounded.text.contains("\u{FFFD}"))

        let exact = ProjectChatExecutor.boundAnswer("abc", maxBytes: 3)
        XCTAssertFalse(exact.truncated)
        XCTAssertEqual(exact.text, "abc")
    }
}
#endif
