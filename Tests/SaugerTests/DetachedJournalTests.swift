import Foundation
import XCTest
@testable import SaugerCore

#if canImport(SQLite3)
import SQLite3

final class DetachedJournalTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: dir)
    }

    func testCreateDetachedPreservesActiveDraftAndRecovery() throws {
        let scope = "Demo\nhttps://relay.invalid/v1/responses\nmodel"
        let db = try Journal(directory: dir)
        let active = try db.create(scope: scope)
        try db.begin("原任务", id: active)
        let originalRecovery = try XCTUnwrap(db.interrupt(id: active, draft: "保留草稿", reason: .cancelled))

        let detached = try db.createDetached(scope: scope, title: "  排查构建  ")
        XCTAssertNotEqual(detached, active)

        let listed = try db.list(scope: scope)
        XCTAssertEqual(listed.count, 2)
        let detachedRow = try XCTUnwrap(listed.first { $0.id == detached })
        XCTAssertEqual(detachedRow.title, "排查构建")
        XCTAssertEqual(detachedRow.count, 0)

        let current = try db.restore(scope: scope)
        XCTAssertEqual(current.id, active)
        XCTAssertEqual(current.draft, "保留草稿")
        XCTAssertEqual(current.recovery, originalRecovery)
        XCTAssertFalse(current.interrupted)

        let opened = try db.restore(scope: scope, id: detached)
        XCTAssertEqual(opened.id, detached)
        XCTAssertTrue(opened.entries.isEmpty)
        XCTAssertTrue(opened.history.isEmpty)
        XCTAssertEqual(opened.draft, "")
        XCTAssertNil(opened.recovery)
        XCTAssertFalse(opened.interrupted)
        XCTAssertFalse(opened.legacy)
    }

    func testCreateDetachedWithPromptSetsPendingTurnAndRecoveryAtomically() throws {
        let scope = "Demo\nhttps://relay.invalid/v1/responses\nmodel"
        let db = try Journal(directory: dir)
        let active = try db.create(scope: scope)
        try db.begin("活跃会话任务", id: active)
        try db.saveDraft("当前草稿", id: active)

        let initialPrompt = "  分析崩溃日志\n并给出修复方案  "
        let detached = try db.createDetached(scope: scope, title: "  崩溃分析  ", prompt: initialPrompt)
        XCTAssertNotEqual(detached, active)

        let listed = try db.list(scope: scope)
        let detachedRow = try XCTUnwrap(listed.first { $0.id == detached })
        XCTAssertEqual(detachedRow.title, "崩溃分析")
        XCTAssertEqual(detachedRow.count, 1)

        // Existing active conversation, draft, and recovery remain untouched.
        XCTAssertThrowsError(try db.begin("冲突", id: active))
        XCTAssertThrowsError(try db.begin("冲突", id: detached))

        let openedActive = try db.restore(scope: scope)
        XCTAssertEqual(openedActive.id, active)
        XCTAssertTrue(openedActive.interrupted)
        XCTAssertEqual(openedActive.draft, "当前草稿")
        XCTAssertEqual(openedActive.recovery?.prompt, "活跃会话任务")

        // Detached pending turn stays unconsumed until explicitly opened.
        let reloaded = try Journal(directory: dir)
        let reopenedDetached = try reloaded.restore(scope: scope, id: detached)
        XCTAssertEqual(reopenedDetached.id, detached)
        XCTAssertTrue(reopenedDetached.interrupted)
        XCTAssertEqual(reopenedDetached.draft, initialPrompt)
        XCTAssertEqual(reopenedDetached.recovery, TaskRecovery(prompt: initialPrompt, reason: .crash, checkpoints: 0))
        XCTAssertEqual(reopenedDetached.entries.first?.title, "你")
        XCTAssertEqual(reopenedDetached.entries.first?.text, initialPrompt)
        XCTAssertEqual(try reloaded.list(scope: scope).first { $0.id == detached }?.title, "崩溃分析")
    }

    func testCreateDetachedMigratesLegacyEntriesWithoutHidingThem() throws {
        let scope = "legacy-scope"
        let db = try Journal(directory: dir)
        try db.write(Entry("你", "旧问题"), id: scope)
        try db.write(Entry("exec_command", "输出"), id: scope)
        try db.write(Entry("Sauger", "旧回答"), id: scope)

        let detached = try db.createDetached(scope: scope, title: "新任务", prompt: "执行检查")

        let legacyState = try db.restore(scope: scope)
        XCTAssertNotEqual(legacyState.id, detached)
        XCTAssertTrue(legacyState.legacy)
        XCTAssertEqual(legacyState.entries.count, 3)
        XCTAssertEqual(legacyState.history.count, 2)
        XCTAssertNil(legacyState.recovery)
        XCTAssertFalse(legacyState.interrupted)

        let listed = try db.list(scope: scope)
        XCTAssertEqual(listed.count, 2)
        XCTAssertEqual(listed.first { $0.id == legacyState.id }?.title, "历史会话")
        XCTAssertEqual(listed.first { $0.id == detached }?.title, "新任务")

        let detachedState = try db.restore(scope: scope, id: detached)
        XCTAssertTrue(detachedState.interrupted)
        XCTAssertEqual(detachedState.recovery?.prompt, "执行检查")
    }

    func testCreateDetachedOnEmptyScopeAndValidationRejectsInvalidInputs() throws {
        let scope = "empty-scope"
        let db = try Journal(directory: dir)
        let badTitles = [
            "",
            "   \n\t ",
            "a\nb",
            "a\rb",
            "a\u{0}b",
            "a\u{2028}b",
            "a\tb",
            "新会话",
            " 新会话 ",
            String(repeating: "测", count: 81),
            String(repeating: "👨\u{200D}👩\u{200D}👧\u{200D}👦", count: 21)
        ]
        for title in badTitles {
            XCTAssertThrowsError(try db.createDetached(scope: scope, title: title))
            XCTAssertThrowsError(try db.createDetached(scope: scope, title: title, prompt: "有效消息"))
        }
        for prompt in ["", "   \n\t  "] {
            XCTAssertThrowsError(try db.createDetached(scope: scope, title: "有效标题", prompt: prompt))
        }
        XCTAssertTrue(try db.list(scope: scope).isEmpty)

        // Legacy entries must not be migrated by a rejected call.
        try db.write(Entry("你", "旧记录"), id: "legacy-untouched")
        XCTAssertThrowsError(try db.createDetached(scope: "legacy-untouched", title: "新会话"))
        XCTAssertThrowsError(try db.createDetached(scope: "legacy-untouched", title: "有效", prompt: " "))
        XCTAssertTrue(try db.list(scope: "legacy-untouched").isEmpty)

        let maxTitle = String(repeating: "测", count: 80)
        let first = try db.createDetached(scope: scope, title: "  \(maxTitle)  ")
        let list = try db.list(scope: scope)
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.first?.id, first)
        XCTAssertEqual(list.first?.title, maxTitle)
    }

    func testCreateDetachedLeavesLegacyEntriesUntouchedWhenAlreadyMigrated() throws {
        let scope = "legacy-once"
        let db = try Journal(directory: dir)
        try db.write(Entry("你", "一次"), id: scope)
        let first = try db.restore(scope: scope)
        let detached = try db.createDetached(scope: scope, title: "后续")
        XCTAssertNotEqual(first.id, detached)
        XCTAssertEqual(try db.list(scope: scope).count, 2)
        XCTAssertEqual(try db.restore(scope: scope).id, first.id)
    }
}
#endif
