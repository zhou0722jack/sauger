import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private actor ReviewTransport: Transport {
    private(set) var calls = 0
    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        calls += 1
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? Object)
        XCTAssertEqual(body["model"] as? String, "review-model")
        let instructions = try XCTUnwrap(body["instructions"] as? String)
        XCTAssertTrue(instructions.contains(ChatVisual.guidance))
        XCTAssertTrue(instructions.contains(FileShareLink.toolName))
        let input = try XCTUnwrap(body["input"] as? [Object])
        let prompt = try XCTUnwrap(input.last?["content"] as? String)
        XCTAssertTrue(prompt.contains("review-original"))
        XCTAssertTrue(prompt.contains("review-index"))
        XCTAssertFalse(prompt.contains("review-resolved"))
        let answer = "~~~mermaid\nflowchart TD\nA --> B\n~~~"
        return [["role":"assistant", "type":"message", "content":[["type":"output_text", "text":answer]]]]
    }
}

final class DiffReviewTests: XCTestCase {
    private let report = """
    未暂存
    diff --git a/File A.swift b/File A.swift
    @@ -7,3 +10,4 @@
    -one
    -two
    +apple
    +pear
    +kiwi
     shared
    已暂存
    diff --git a/File A.swift b/File A.swift
    @@ -6,1 +9,1 @@
    -banana
    +orange
    """

    func testBothSidesAndStalePositions() throws {
        let files = SideBySideDiff(report: report).files
        let anchor = try DiffReview.Anchor(file: files[0], side: .new, row: 1, count: 3)
        XCTAssertEqual(anchor.location, "File A.swift · 未暂存 · 新文 L10–12")
        XCTAssertEqual(anchor.lines, ["apple","pear","kiwi"])
        XCTAssertEqual(anchor.position(in: files[0])?.row, 1)
        XCTAssertEqual(anchor.position(in: files[0])?.current, true)
        XCTAssertNil(anchor.position(in: files[1]))
        let old = try DiffReview.Anchor(file: files[0], side: .old, row: 1, count: 2)
        XCTAssertEqual(old.start, 7)
        XCTAssertEqual(old.lines, ["one", "two"])
        XCTAssertThrowsError(try DiffReview.Anchor(file: files[0], side: .old, row: 1, count: 3))
        XCTAssertThrowsError(try DiffReview.Anchor(file: files[0], side: .new, row: 3, count: 2))
        XCTAssertThrowsError(try DiffReview.Anchor(file: files[0], side: .new, row: 0, count: 1))
        let modified = SideBySideDiff(report: report.replacingOccurrences(of: "+pear", with: "+melon"))
        XCTAssertEqual(anchor.position(in: modified.files[0])?.current, false)
        let shifted = SideBySideDiff(report: report.replacingOccurrences(of: "+10,", with: "+20,"))
        XCTAssertEqual(anchor.position(in: shifted.files[0])?.current, false)
    }

    func testSnapshotSkippedLinesAndGitAreDifferentCoordinates() throws {
        let change = TurnSnapshot.Change(path: "File A.swift", before: nil,
                                         after: Data("first\nsecond\n".utf8), beforeMode: nil, afterMode: nil)
        let edits = try XCTUnwrap(LineEdits(change))
        let file = SideBySideDiff(snapshotID: "snapshot-one", path: change.path, edits: edits).files[0]
        let anchor = try DiffReview.Anchor(file: file, side: .new, row: 0, count: 2)
        XCTAssertTrue(anchor.location.contains("聊天快照"))
        XCTAssertEqual(anchor.lines, ["first", "second"])
        XCTAssertNil(anchor.position(in: SideBySideDiff(report: report).files[0]))
        let other = SideBySideDiff(snapshotID: "snapshot-two", path: change.path, edits: edits)
        XCTAssertNil(anchor.position(in: other.files[0]))
        let gap = TurnSnapshot.Change(path: change.path, before: Data("same\n".utf8),
                                      after: Data("a\nsame\nb\n".utf8), beforeMode: nil, afterMode: nil)
        let sparse = SideBySideDiff(snapshotID: "gap", path: change.path, edits: try XCTUnwrap(LineEdits(gap)))
        XCTAssertEqual(sparse.files[0].rows.count, 2)
        XCTAssertThrowsError(try DiffReview.Anchor(file: sparse.files[0], side: .new, row: 0, count: 2))
        XCTAssertEqual(try DiffReview.Anchor(file: sparse.files[0], side: .new, row: 1, count: 1).start, 3)
    }

    func testReadOnlyPlanBlocksRepairUntilExitAndKeepsOriginalPlan() throws {
        let file = SideBySideDiff(report: report).files[0]
        var review = DiffReview()
        try review.save("repair", at: .init(file: file, side: .new, row: 1, count: 1))
        var box = ChatOutbox(scope: "project", conversation: "chat")
        let plan = ChatPlan(subject: "original", text: "original plan", needsAnswer: true)
        box.plan = plan
        let notice = try XCTUnwrap(DiffReview.planningNotice(for: box))
        XCTAssertTrue(notice.contains("只读规划"))
        XCTAssertTrue(notice.contains("/plan exit"))
        XCTAssertThrowsError(try review.prepare(in: box)) {
            XCTAssertEqual($0.localizedDescription, notice)
        }
        XCTAssertEqual(box.plan, plan)
        XCTAssertNil(box.active)
        XCTAssertTrue(box.waiting.isEmpty)
        XCTAssertNil(review.pending.first?.lastModel)

        box.plan?.active = false
        XCTAssertNil(DiffReview.planningNotice(for: box))
        var prepared = try review.prepare(in: box)
        let prompt = try XCTUnwrap(prepared.active?.prompt)
        XCTAssertTrue(prompt.contains("repair"))
        prepared.recordWorkflowReply([
            ["role": "user", "content": prompt],
            ["role": "assistant", "content": [["type": "output_text", "text": "review reply"]]]
        ])
        try prepared.finish()
        XCTAssertEqual(prepared.plan, box.plan)
        XCTAssertEqual(prepared.plan?.text, "original plan")
    }

    func testOneOrdinaryTurnPreservesDraftAndExcludesResolved() throws {
        let files = SideBySideDiff(report: report).files
        let a = try DiffReview.Anchor(file: files[0], side: .new, row: 1, count: 2)
        let b = try DiffReview.Anchor(file: files[1], side: .old, row: 1, count: 1)
        var value = DiffReview()
        XCTAssertThrowsError(try value.prompt())
        XCTAssertThrowsError(try value.save("\n ", at: a))
        try value.save("first issue", at: a)
        try value.save("second issue", at: b)
        let first = value.notes[0].id
        var original = ChatOutbox(scope: "one", conversation: "chat")
        let draft = try ChatAttachment(name: "draft.txt", data: Data("private draft".utf8), kind: .text)
        try original.stage(files: [draft], skills: ["draft-skill"])
        let turn = try value.prepare(in: original)
        XCTAssertNil(original.active)
        XCTAssertEqual(turn.draftFiles, [draft.id])
        XCTAssertEqual(turn.draftSkills, ["draft-skill"])
        XCTAssertEqual(turn.active?.attachments, [])
        XCTAssertTrue(turn.waiting.isEmpty)
        let prompt = try XCTUnwrap(turn.active?.prompt)
        XCTAssertTrue(prompt.contains("first issue"))
        XCTAssertTrue(prompt.contains("second issue"))
        XCTAssertTrue(prompt.contains("已暂存 · 原文 L6"))
        XCTAssertTrue(prompt.contains("新文 L10–11"))
        XCTAssertFalse(prompt.contains("private draft"))
        XCTAssertThrowsError(try value.prepare(in: turn))
        try original.enqueue(text: "next", files: [])
        XCTAssertThrowsError(try value.prepare(in: original))
        value.recordSubmission(model: "test")
        XCTAssertEqual(value.pending.count, 2)
        value.toggle(first)
        XCTAssertFalse(try value.prompt().contains("first issue"))
        XCTAssertTrue(try value.prompt().contains("second issue"))
        try value.save("follow-up", at: a, editing: first)
        XCTAssertEqual(value.pending.count, 2)
        XCTAssertNil(value.notes[0].lastModel)
        XCTAssertEqual(value.notes[1].lastModel, "test")
        XCTAssertTrue(try value.prompt().contains("follow-up"))
    }

    func testStoreSurvivesReopenAndRejectsCrossTreeOrStaleWrite() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let tree = base.appendingPathComponent("project")
        let other = base.appendingPathComponent("other")
        for url in [tree, other] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        let store = try DiffReviewStore(root: tree, directory: base)
        let stale = try store.load()
        let anchor = try DiffReview.Anchor(file: SideBySideDiff(report: report).files[0],
                                           side: .old, row: 2, count: 1)
        let next = try store.save(stale) { try $0.save("please fix", at: anchor) }
        XCTAssertEqual(try DiffReviewStore(root: tree, directory: base).load(), next)
        XCTAssertTrue(try DiffReviewStore(root: other, directory: base).load().notes.isEmpty)
        XCTAssertThrowsError(try store.save(stale) { try $0.save("conflict", at: anchor) })
        XCTAssertThrowsError(try DiffReviewStore(root: tree, directory: tree))
        let resolved = try store.save(next) { $0.toggle(next.notes[0].id) }
        XCTAssertTrue(try store.load().pending.isEmpty)
        XCTAssertEqual(try store.save(resolved) { $0.toggle(next.notes[0].id) }.pending.count, 1)
        try fm.moveItem(at: tree, to: base.appendingPathComponent("old"))
        try fm.createDirectory(at: tree, withIntermediateDirectories: true)
        XCTAssertThrowsError(try store.load())
        XCTAssertTrue(try DiffReviewStore(root: tree, directory: base).load().notes.isEmpty)
    }

    func testLocalAgentReceivesOneReviewAndReturnsInlineVisual() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("worktree")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let relay = ReviewTransport()
        let config = try Connection("https://review.invalid", model: "review-model", key: "test")
        let agent = Agent(connection: config, relay: relay)
        var tools = LocalTools(workspace: try Workspace(root), shell: Shell(root: root, enabled: false),
                               review: { _ in nil }, emit: { _ in })
        tools.dynamicToolLoading = true
        tools.features = try TurnTools(agent: agent, tools: tools, autonomous: false,
                                       memoryDirectory: base.appendingPathComponent("memory")) { "" }
        var review = DiffReview()
        let files = SideBySideDiff(report: report).files
        try review.save("review-original", at: .init(file: files[0], side: .old, row: 1, count: 2))
        try review.save("review-index", at: .init(file: files[1], side: .new, row: 1, count: 1))
        try review.save("review-resolved", at: .init(file: files[0], side: .new, row: 1, count: 1))
        review.toggle(review.notes[2].id)
        let turn = try review.prepare(in: ChatOutbox(scope: "a", conversation: "b"))
        let history = try await agent.turn(XCTUnwrap(turn.active?.prompt), tools: tools)
        let calls = await relay.calls
        XCTAssertEqual(calls, 1)
        guard case let .code(language, source) = ChatMarkdown.blocks(history.reply).first else { return XCTFail() }
        guard case .graph(let graph) = try XCTUnwrap(ChatVisual.format(language)).parse(source) else { return XCTFail() }
        XCTAssertEqual(graph.edges.count, 1)
    }
}
