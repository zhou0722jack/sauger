import Foundation
import XCTest
@testable import SaugerCore

#if canImport(SQLite3)
final class SplitSessionTests: XCTestCase {
    private var dir: URL!
    private let scope = "Demo\nhttps://relay.invalid/v1/responses\nmodel-primary"

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: dir)
    }

    func testDetachedSplitCreationAndInspectPreservePrimaryState() throws {
        let db = try Journal(directory: dir)
        let primaryID = try db.create(scope: scope)
        try db.begin("主会话任务", id: primaryID)
        let primaryRecovery = try XCTUnwrap(db.interrupt(id: primaryID, draft: "主会话草稿", reason: .cancelled))

        let splitID = try db.createDetached(scope: scope, title: "分屏会话")
        XCTAssertNotEqual(splitID, primaryID)

        let inspected = try db.inspectDetached(scope: scope, id: splitID)
        XCTAssertEqual(inspected.id, splitID)
        XCTAssertTrue(inspected.entries.isEmpty)
        XCTAssertTrue(inspected.history.isEmpty)
        XCTAssertEqual(inspected.draft, "")
        XCTAssertFalse(inspected.interrupted)
        XCTAssertNil(inspected.recovery)

        // Primary remains active with untouched draft and recovery record.
        let primary = try db.restore(scope: scope)
        XCTAssertEqual(primary.id, primaryID)
        XCTAssertEqual(primary.draft, "主会话草稿")
        XCTAssertEqual(primary.recovery, primaryRecovery)
        XCTAssertFalse(primary.interrupted)
    }

    func testInspectDetachedDoesNotConsumePendingTurnOrInjectStoppedEntry() throws {
        let db = try Journal(directory: dir)
        let primaryID = try db.create(scope: scope)
        try db.saveDraft("保持不动", id: primaryID)

        let splitID = try db.createDetached(scope: scope, title: "分屏会话")
        try db.begin("分屏运行中任务", id: splitID)

        let snapshot = try db.inspectDetached(scope: scope, id: splitID)
        XCTAssertTrue(snapshot.interrupted)
        XCTAssertEqual(snapshot.recovery, TaskRecovery(prompt: "分屏运行中任务", reason: .crash, checkpoints: 0))
        XCTAssertEqual(snapshot.entries.count, 1)
        XCTAssertEqual(snapshot.entries.first?.title, "你")
        XCTAssertTrue(try db.isPendingTurn(splitID, prompt: "分屏运行中任务"))

        // Primary remains active without switching to the pending split chat.
        let primary = try db.restore(scope: scope)
        XCTAssertEqual(primary.id, primaryID)
        XCTAssertEqual(primary.draft, "保持不动")
    }

    func testSplitTurnLifecycleAndClearKeepPrimaryIndependent() throws {
        let db = try Journal(directory: dir)
        let primaryID = try db.create(scope: scope)
        try db.saveDraft("主草稿", id: primaryID)

        let splitID = try db.createDetached(scope: scope, title: "分屏会话")
        try db.saveDraft("分屏草稿", id: splitID)
        try db.begin("分析当前目录", id: splitID)
        try db.rename(splitID, title: "分析当前目录")
        let history: [Object] = [
            ["role": "user", "content": "分析当前目录"],
            ["role": "assistant", "content": "已完成目录分析"]
        ]
        try db.write(Entry("Sauger", "已完成目录分析"), id: splitID)
        try db.checkpoint(history, id: splitID, finished: true, draft: "")

        let listed = try db.list(scope: scope)
        let splitRow = try XCTUnwrap(listed.first { $0.id == splitID })
        XCTAssertEqual(splitRow.title, "分析当前目录")
        XCTAssertEqual(splitRow.count, 2)

        // Clearing split chat and inspecting it detached leaves primary active and intact.
        try db.clear(splitID)
        let cleared = try db.inspectDetached(scope: scope, id: splitID)
        XCTAssertTrue(cleared.entries.isEmpty)
        XCTAssertTrue(cleared.history.isEmpty)
        XCTAssertEqual(cleared.draft, "")
        XCTAssertFalse(cleared.interrupted)
        XCTAssertNil(cleared.recovery)

        let primary = try db.restore(scope: scope)
        XCTAssertEqual(primary.id, primaryID)
        XCTAssertEqual(primary.draft, "主草稿")
    }

    @MainActor
    func testTakeoverRejectsPendingSplitConversationWithoutMutatingState() async throws {
        let db = try Journal(directory: dir)
        let primaryID = try db.create(scope: scope)
        let splitID = try db.createDetached(scope: scope, title: "分屏会话")
        try db.begin("进行中", id: splitID)

        var reviewCalled = false
        do {
            _ = try await ProjectChatTakeover.takeover(
                db,
                scope: scope,
                id: splitID,
                prompt: "尝试接管",
                expectedTitle: "分屏会话"
            ) { _ in
                reviewCalled = true
                return "允许"
            }
            XCTFail("Expected takeover to reject pending split conversation")
        } catch {
            XCTAssertFalse(reviewCalled)
        }

        XCTAssertTrue(try db.isPendingTurn(splitID, prompt: "进行中"))
        XCTAssertEqual(try db.inspectDetached(scope: scope, id: splitID).entries.count, 1)
        XCTAssertEqual(try db.restore(scope: scope).id, primaryID)
    }

    func testDeletingPrimaryWithOnlySplitRemainingStillProtectsSplitWhenUsingExplicitFallback() throws {
        let db = try Journal(directory: dir)
        let primaryID = try db.create(scope: scope)
        let splitID = try db.createDetached(scope: scope, title: "分屏会话")
        try db.begin("后台运行", id: splitID)

        // Simulate primary.manage(primaryID, delete: true) + protected reset().
        try db.remove(primaryID)
        let remaining = try db.list(scope: scope)
        XCTAssertEqual(remaining.map(\.id), [splitID])

        let replacement = try db.create(scope: scope)
        let restored = try db.restore(scope: scope, id: replacement)
        XCTAssertEqual(restored.id, replacement)
        XCTAssertNotEqual(restored.id, splitID)

        // Split turn remains pending and intact.
        XCTAssertTrue(try db.isPendingTurn(splitID, prompt: "后台运行"))
        let inspected = try db.inspectDetached(scope: scope, id: splitID)
        XCTAssertTrue(inspected.interrupted)
        XCTAssertEqual(inspected.entries.count, 1)
    }
}
#endif
