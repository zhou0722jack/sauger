import Foundation
import XCTest
@testable import SaugerCore

final class ProjectChatTakeoverValidationTests: XCTestCase {
    private let base = "Demo\nhttps://relay.invalid/v1/responses\nmodel-A"

    func testValidationRejectsBotAndInvalidInputs() throws {
        XCTAssertEqual(try ProjectChatTakeover.validateScope(base), base)
        let badScopes = [
            "",
            "   \n\t ",
            "Demo\u{0}bad",
            "Demo\rbad",
            "Demo\u{1b}[31m",
            BotChats.scope(base: base, botID: "bot-1"),
            BotChats.homeScope(base: base, botID: "bot-1"),
            "SAUGER.BOT.V1/abc:def/tasks"
        ]
        for scope in badScopes {
            XCTAssertThrowsError(try ProjectChatTakeover.validateScope(scope))
        }

        for id in ["", "  \n ", "a\u{0}b"] {
            XCTAssertThrowsError(try ProjectChatTakeover.validateConversationID(id))
        }
        XCTAssertEqual(try ProjectChatTakeover.validateConversationID("conv-1"), "conv-1")

        let maxTitle = String(repeating: "测", count: ProjectChatTakeover.maxTitleLength)
        XCTAssertEqual(try ProjectChatTakeover.validateTitle(maxTitle), maxTitle)
        XCTAssertEqual(try ProjectChatTakeover.validateTitle("新会话"), "新会话")
        let badTitles = [
            "",
            "   ",
            " 标题",
            "标题 ",
            "a\nb",
            "a\rb",
            "a\tb",
            "a\u{0}b",
            "a\u{2028}b",
            String(repeating: "测", count: ProjectChatTakeover.maxTitleLength + 1),
            String(repeating: "👨\u{200D}👩\u{200D}👧\u{200D}👦", count: 21)
        ]
        for title in badTitles {
            XCTAssertThrowsError(try ProjectChatTakeover.validateTitle(title))
        }

        for prompt in ["", "   \n\t ", "a\u{0}b"] {
            XCTAssertThrowsError(try ProjectChatTakeover.validatePrompt(prompt))
        }
        let multiline = "  第一行\n第二行  "
        XCTAssertEqual(try ProjectChatTakeover.validatePrompt(multiline), multiline)
    }

    func testMakeReviewIncludesContextAndRejectsOversizedPrompt() throws {
        let prompt = "继续排查构建失败\n先看日志"
        let review = try ProjectChatTakeover.makeReview(
            scope: base,
            id: "chat-123",
            title: "构建排查",
            entryCount: 4,
            historyCount: 3,
            draftBytes: 18,
            legacy: true,
            prompt: prompt
        )
        XCTAssertEqual(review.title, "接管并继续现有会话？")
        XCTAssertTrue(review.detail.contains("Demo · https://relay.invalid/v1/responses · model-A"))
        XCTAssertTrue(review.detail.contains("「构建排查」"))
        XCTAssertTrue(review.detail.contains("chat-123"))
        XCTAssertTrue(review.detail.contains("4 条记录，3 条上下文"))
        XCTAssertTrue(review.detail.contains("历史迁移会话"))
        XCTAssertTrue(review.detail.contains("保留现有草稿（18 字节）"))
        XCTAssertTrue(review.detail.contains("不会切换当前活跃会话"))
        XCTAssertTrue(review.detail.contains(prompt))

        let oversized = String(repeating: "a", count: ProjectChatTakeover.maxReviewBytes)
        XCTAssertThrowsError(try ProjectChatTakeover.makeReview(
            scope: base,
            id: "chat-123",
            title: "构建排查",
            entryCount: 0,
            historyCount: 0,
            draftBytes: 0,
            legacy: false,
            prompt: oversized
        ))
    }
}

#if canImport(SQLite3)
import SQLite3

final class ProjectChatTakeoverTests: XCTestCase {
    private var dir: URL!
    private let scope = "Demo\nhttps://relay.invalid/v1/responses\nmodel-A"
    private let sampleHistory: [Object] = [
        ["role": "user", "content": "检查项目"],
        ["type": "function_call", "call_id": "call-1", "name": "read_file", "arguments": "{}"],
        ["type": "function_call_output", "call_id": "call-1", "output": "ok"],
        ["role": "assistant", "content": "已完成检查"]
    ]

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: dir)
    }

    private func execSQL(_ sql: String) throws {
        var raw: OpaquePointer?
        let path = dir.appendingPathComponent("activity.sqlite").path
        XCTAssertEqual(sqlite3_open(path, &raw), SQLITE_OK)
        defer { sqlite3_close(raw) }
        XCTAssertEqual(sqlite3_exec(raw, sql, nil, nil, nil), SQLITE_OK)
    }

    func testInspectDetachedIsNonmutatingAcrossPendingAndScopes() throws {
        let db = try Journal(directory: dir)
        let idle = try db.create(scope: scope)
        try db.rename(idle, title: "空闲会话")
        try db.begin("检查项目", id: idle)
        try db.write(Entry("Sauger", "已完成检查"), id: idle)
        try db.checkpoint(sampleHistory, id: idle, finished: true, draft: "保留草稿")

        let pending = try db.create(scope: scope)
        try db.rename(pending, title: "运行中会话")
        try db.begin("尚未完成", id: pending)

        let active = try db.create(scope: scope)
        try db.saveDraft("活跃草稿", id: active)

        let inspectedIdle = try db.inspectDetached(scope: scope, id: idle)
        XCTAssertEqual(inspectedIdle.id, idle)
        XCTAssertEqual(inspectedIdle.entries.count, 2)
        XCTAssertEqual(try json(inspectedIdle.history), try json(sampleHistory))
        XCTAssertEqual(inspectedIdle.draft, "保留草稿")
        XCTAssertFalse(inspectedIdle.interrupted)
        XCTAssertFalse(inspectedIdle.legacy)
        XCTAssertNil(inspectedIdle.recovery)

        // Inspecting a pending chat must not clear pending, insert "已停止", or switch active.
        let inspectedPending = try db.inspectDetached(scope: scope, id: pending)
        XCTAssertEqual(inspectedPending.id, pending)
        XCTAssertTrue(inspectedPending.interrupted)
        XCTAssertEqual(inspectedPending.entries.count, 1)
        XCTAssertEqual(inspectedPending.recovery, TaskRecovery(prompt: "尚未完成", reason: .crash, checkpoints: 0))

        // Active chat remains untouched.
        let current = try db.restore(scope: scope)
        XCTAssertEqual(current.id, active)
        XCTAssertEqual(current.draft, "活跃草稿")

        // Wrong scope and unmigrated legacy entries are refused without mutating.
        XCTAssertThrowsError(try db.inspectDetached(scope: scope + "-other", id: idle))
        XCTAssertThrowsError(try db.inspectDetached(scope: scope, id: "missing"))
        try db.write(Entry("你", "旧记录"), id: "legacy-only")
        XCTAssertThrowsError(try db.inspectDetached(scope: "legacy-only", id: "legacy-only"))
        XCTAssertTrue(try db.list(scope: "legacy-only").isEmpty)

        // Legacy pending row without task_recovery row stays unmutated on inspect.
        try execSQL("DELETE FROM task_recovery WHERE conversation='\(pending)'")
        let upgraded = try db.inspectDetached(scope: scope, id: pending)
        XCTAssertTrue(upgraded.interrupted)
        XCTAssertNil(upgraded.recovery)
        XCTAssertEqual(upgraded.entries.count, 1)
    }

    func testBeginDetachedPreservesDraftHistoryAndActiveChatAtomically() throws {
        let db = try Journal(directory: dir)
        let target = try db.create(scope: scope)
        try db.rename(target, title: "原普通会话")
        try db.begin("检查项目", id: target)
        try db.write(Entry("Sauger", "已完成检查"), id: target)
        try db.checkpoint(sampleHistory, id: target, finished: true, draft: "未发送草稿")

        let active = try db.create(scope: scope)
        try db.begin("活跃任务", id: active)
        let activeRecovery = try XCTUnwrap(db.interrupt(id: active, draft: "活跃草稿", reason: .cancelled))

        let followUp = "  继续修复\n第二行  "
        let started = try db.beginDetached(scope: scope, id: target, prompt: followUp)
        XCTAssertEqual(started.id, target)
        XCTAssertEqual(started.entries.count, 3)
        XCTAssertEqual(started.entries.last?.title, "你")
        XCTAssertEqual(started.entries.last?.text, followUp)
        XCTAssertEqual(try json(started.history), try json(sampleHistory))
        XCTAssertEqual(started.draft, "未发送草稿")
        XCTAssertFalse(started.interrupted)
        XCTAssertFalse(started.legacy)
        XCTAssertEqual(started.recovery, TaskRecovery(prompt: followUp, reason: .crash, checkpoints: 0))

        // Active conversation, draft, and recovery remain untouched.
        let current = try db.restore(scope: scope)
        XCTAssertEqual(current.id, active)
        XCTAssertEqual(current.draft, "活跃草稿")
        XCTAssertEqual(current.recovery, activeRecovery)
        XCTAssertEqual(try db.list(scope: scope).first { $0.id == target }?.title, "原普通会话")

        // Pending and recovery conflicts are refused without modifying target.
        XCTAssertThrowsError(try db.beginDetached(scope: scope, id: target, prompt: "重复开始"))
        let interrupted = try XCTUnwrap(db.interrupt(id: target, draft: "中断保留草稿", reason: .failure))
        XCTAssertEqual(interrupted.reason, .failure)
        XCTAssertThrowsError(try db.beginDetached(scope: scope, id: target, prompt: "存在恢复记录"))
        XCTAssertEqual(try db.inspectDetached(scope: scope, id: target).entries.count, 3)

        // Clearing recovery permits another detached checkout while preserving draft.
        try db.dismissRecovery(id: target)
        let next = try db.beginDetached(scope: scope, id: target, prompt: "再次跟进")
        XCTAssertEqual(next.draft, "中断保留草稿")
        XCTAssertEqual(next.entries.count, 4)

        // Pending row with missing task_recovery row is still refused.
        let noRecoveryRow = try db.create(scope: scope)
        try db.begin("无恢复行", id: noRecoveryRow)
        try execSQL("DELETE FROM task_recovery WHERE conversation='\(noRecoveryRow)'")
        XCTAssertThrowsError(try db.beginDetached(scope: scope, id: noRecoveryRow, prompt: "冲突"))
        XCTAssertEqual(try db.inspectDetached(scope: scope, id: noRecoveryRow).entries.count, 1)

        // Invalid scope and corrupt / incomplete history are refused without mutation.
        XCTAssertThrowsError(try db.beginDetached(scope: scope + "-wrong", id: target, prompt: "跨作用域"))
        let corrupt = try db.create(scope: scope)
        try execSQL("UPDATE conversations SET history='[{\"type\":\"function_call\",\"call_id\":\"orphan\"}]', draft='原草稿' WHERE id='\(corrupt)'")
        XCTAssertThrowsError(try db.beginDetached(scope: scope, id: corrupt, prompt: "损坏历史"))
        XCTAssertThrowsError(try db.inspectDetached(scope: scope, id: corrupt))
    }

    func testTakeoverConsentConflictsTOCTOUAndSuccess() async throws {
        let db = try Journal(directory: dir)
        let target = try db.create(scope: scope)
        try db.rename(target, title: "现有调试会话")
        try db.begin("检查项目", id: target)
        try db.write(Entry("Sauger", "已完成检查"), id: target)
        try db.checkpoint(sampleHistory, id: target, finished: true, draft: "保留的草稿")

        let active = try db.create(scope: scope)
        try db.saveDraft("当前草稿", id: active)

        // Denied consent makes zero changes.
        var sawReview: Review?
        do {
            _ = try await ProjectChatTakeover.takeover(
                db, scope: scope, id: target, prompt: "继续排查", expectedTitle: "现有调试会话"
            ) { item in
                sawReview = item
                return nil
            }
            XCTFail("Expected denial error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("未批准"))
        }
        XCTAssertNotNil(sawReview)
        XCTAssertTrue(sawReview?.detail.contains("「现有调试会话」") == true)
        XCTAssertTrue(sawReview?.detail.contains("继续排查") == true)
        let unchanged = try db.inspectDetached(scope: scope, id: target)
        XCTAssertEqual(unchanged.entries.count, 2)
        XCTAssertFalse(unchanged.interrupted)
        XCTAssertNil(unchanged.recovery)
        XCTAssertEqual(unchanged.draft, "保留的草稿")

        // Mismatched expectedTitle, Bot scope, and invalid stored title are rejected.
        XCTAssertThrowsError(try ProjectChatTakeover.prepare(
            db, scope: scope, id: target, prompt: "继续", expectedTitle: "旧标题"
        ))
        XCTAssertThrowsError(try ProjectChatTakeover.validateScope(BotChats.workspaceHomeScope(botID: "bot-1")))
        XCTAssertThrowsError(try ProjectChatTakeover.validateScope(BotChats.workspaceTaskScope(botID: "bot-1")))
        let botScope = BotChats.scope(base: scope, botID: "bot-1")
        let botChat = try BotChats.create(db, base: scope, botID: "bot-1", title: "Bot任务")
        XCTAssertThrowsError(try ProjectChatTakeover.prepare(
            db, scope: botScope, id: botChat, prompt: "继续"
        ))
        let badTitleChat = try db.createDetached(scope: scope, title: "待校验标题")
        try db.rename(badTitleChat, title: "标题\n伪造行")
        XCTAssertThrowsError(try ProjectChatTakeover.prepare(
            db, scope: scope, id: badTitleChat, prompt: "继续"
        ))

        // Mutation during review is rejected before beginDetached executes.
        do {
            _ = try await ProjectChatTakeover.takeover(
                db, scope: scope, id: target, prompt: "继续排查", expectedTitle: "现有调试会话"
            ) { _ in
                try? db.write(Entry("Sauger", "中途插入"), id: target)
                return "approved"
            }
            XCTFail("Expected TOCTOU error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("已变化"))
        }
        XCTAssertFalse(try db.inspectDetached(scope: scope, id: target).interrupted)
        XCTAssertEqual(try db.inspectDetached(scope: scope, id: target).entries.count, 3)

        // Approved takeover returns validated state, preserves draft, and does not activate target.
        let taken = try await ProjectChatTakeover.takeover(
            db, scope: scope, id: target, prompt: "执行下一步", expectedTitle: "现有调试会话"
        ) { _ in "approved" }
        XCTAssertEqual(taken.id, target)
        XCTAssertEqual(taken.entries.count, 4)
        XCTAssertEqual(taken.entries.last?.title, "你")
        XCTAssertEqual(taken.entries.last?.text, "执行下一步")
        XCTAssertEqual(try json(taken.history), try json(sampleHistory))
        XCTAssertEqual(taken.draft, "保留的草稿")
        XCTAssertFalse(taken.interrupted)
        XCTAssertEqual(taken.recovery, TaskRecovery(prompt: "执行下一步", reason: .crash, checkpoints: 0))
        XCTAssertEqual(try db.restore(scope: scope).id, active)

        // Pending chat cannot be prepared or taken over again.
        XCTAssertThrowsError(try ProjectChatTakeover.prepare(
            db, scope: scope, id: target, prompt: "再次接管"
        ))
    }

    func testTakeoverWorksOnLegacyOrdinaryChatAndPreservesLegacyFlag() async throws {
        let db = try Journal(directory: dir)
        let legacyScope = "legacy-project\nhttps://relay.invalid/v1/responses\nmodel-B"
        try db.write(Entry("你", "旧问题"), id: legacyScope)
        try db.write(Entry("Sauger", "旧回答"), id: legacyScope)
        let legacyState = try db.restore(scope: legacyScope)
        XCTAssertTrue(legacyState.legacy)

        let started = try await ProjectChatTakeover.takeover(
            db, scope: legacyScope, id: legacyState.id, prompt: "继续旧会话", expectedTitle: "历史会话"
        ) { review in
            review.detail.contains("历史迁移会话") ? "ok" : nil
        }
        XCTAssertTrue(started.legacy)
        XCTAssertEqual(started.id, legacyState.id)
        XCTAssertEqual(started.history.count, 2)
        XCTAssertEqual(started.entries.count, 3)
        XCTAssertEqual(started.entries.last?.text, "继续旧会话")
    }
}
#endif