import Foundation
import XCTest
@testable import SaugerCore

final class ChatReceiptsTests: XCTestCase {
    private var dir: URL!
    private let source = ChatReceipt.ChatRef(
        project: "OriginApp",
        scope: "OriginApp\nhttps://relay.invalid/v1/responses\nmodel-a",
        chatID: "origin-chat-1",
        title: "主开发会话"
    )
    private let otherSource = ChatReceipt.ChatRef(
        project: "OtherApp",
        scope: "OtherApp\nhttps://relay.invalid/v1/responses\nmodel-a",
        chatID: "origin-chat-2",
        title: "其他会话"
    )
    private let target = ChatReceipt.ChatRef(
        project: "BackendService",
        scope: "BackendService\nhttps://relay.invalid/v1/responses\nmodel-b",
        chatID: "target-chat-1",
        title: "排查接口超时"
    )

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir, FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    func testPersistDedupConflictAndReloadAcrossInstances() throws {
        let store = ChatReceipts(directory: dir)
        let t1 = Date(timeIntervalSince1970: 1_766_700_000)

        final class Count: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() { lock.lock(); defer { lock.unlock() }; count += 1 }
            var value:Int { lock.lock(); defer { lock.unlock() }; return count }
        }
        let notifications = Count()
        let token = NotificationCenter.default.addObserver(
            forName: .chatReceiptsChanged,
            object: nil,
            queue: nil
        ) { note in
            notifications.increment()
            XCTAssertNil(note.userInfo)
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let first = try store.record(
            requestID: "req-001",
            source: source,
            target: target,
            outcome: .succeeded,
            answer: "  已完成修复并核对日志。  ",
            createdAt: t1
        )
        guard case .stored(let receipt) = first else {
            return XCTFail("Expected .stored")
        }
        XCTAssertEqual(receipt.requestID, "req-001")
        XCTAssertEqual(receipt.source, source)
        XCTAssertEqual(receipt.target, target)
        XCTAssertEqual(receipt.outcome, .succeeded)
        XCTAssertEqual(receipt.answer, "已完成修复并核对日志。")
        XCTAssertFalse(receipt.answerTruncated)
        XCTAssertEqual(receipt.createdAt, t1)
        XCTAssertNil(receipt.consumedAt)
        XCTAssertFalse(receipt.isConsumed)
        XCTAssertEqual(notifications.value, 1)

        // Identical retry (even if display title changed) deduplicates without emitting.
        let renamedTarget = ChatReceipt.ChatRef(
            project: target.project,
            scope: target.scope,
            chatID: target.chatID,
            title: "新标题"
        )
        let retry = try store.record(
            requestID: "req-001",
            source: source,
            target: renamedTarget,
            outcome: .succeeded,
            answer: "已完成修复并核对日志。",
            createdAt: t1.addingTimeInterval(30)
        )
        guard case .duplicate(let existing) = retry else {
            return XCTFail("Expected .duplicate")
        }
        XCTAssertEqual(existing, receipt)
        XCTAssertEqual(notifications.value, 1)

        // Conflicting reuse of requestID throws.
        XCTAssertThrowsError(try store.record(
            requestID: "req-001",
            source: source,
            target: target,
            outcome: .failed,
            answer: "已完成修复并核对日志。"
        ))
        XCTAssertThrowsError(try store.record(
            requestID: "req-001",
            source: otherSource,
            target: target,
            outcome: .succeeded,
            answer: "已完成修复并核对日志。"
        ))
        XCTAssertThrowsError(try store.record(
            requestID: "req-001",
            source: source,
            target: target,
            outcome: .succeeded,
            answer: "不同答复"
        ))

        // Reload from a fresh instance.
        let reloaded = ChatReceipts(directory: dir)
        XCTAssertEqual(try reloaded.receipt(requestID: "req-001"), receipt)
        XCTAssertEqual(try reloaded.pendingCount(for: source.scope, chatID: source.chatID, project: source.project), 1)
        XCTAssertEqual(try reloaded.pendingCount(for: otherSource.scope, chatID: otherSource.chatID, project: otherSource.project), 0)
        XCTAssertEqual(try reloaded.pendingCount(for: source.scope, chatID: source.chatID, project: "WrongProject"), 0)
    }

    func testMarkConsumedIsolationAndBatchConsume() throws {
        let store = ChatReceipts(directory: dir)
        let t1 = Date(timeIntervalSince1970: 1_766_700_010)
        let t2 = Date(timeIntervalSince1970: 1_766_700_020)
        let t3 = Date(timeIntervalSince1970: 1_766_700_030)

        try store.record(requestID: "r2", source: source, target: target, outcome: .failed, answer: "超时", createdAt: t2)
        try store.record(requestID: "r1", source: source, target: target, outcome: .succeeded, answer: "完成", createdAt: t1)
        try store.record(requestID: "r3", source: otherSource, target: target, outcome: .cancelled, answer: "已取消", createdAt: t3)

        // Cannot consume another chat's receipt.
        XCTAssertThrowsError(try store.markConsumed(
            requestID: "r3",
            sourceScope: source.scope,
            chatID: source.chatID,
            project: source.project
        ))

        // Pending list is sorted chronologically by createdAt.
        let pendingBefore = try store.pending(for: source.scope, chatID: source.chatID, project: source.project)
        XCTAssertEqual(pendingBefore.map(\.requestID), ["r1", "r2"])

        let ackTime = Date(timeIntervalSince1970: 1_766_700_100)
        let consumed = try store.markConsumed(
            requestID: "r1",
            sourceScope: source.scope,
            chatID: source.chatID,
            project: source.project,
            at: ackTime
        )
        XCTAssertEqual(consumed.consumedAt, ackTime)
        XCTAssertTrue(consumed.isConsumed)

        // Repeat markConsumed preserves original timestamp.
        let repeatAck = try store.markConsumed(
            requestID: "r1",
            sourceScope: source.scope,
            chatID: source.chatID,
            project: source.project,
            at: ackTime.addingTimeInterval(60)
        )
        XCTAssertEqual(repeatAck.consumedAt, ackTime)

        let newly = try store.markAllConsumed(
            for: source.scope,
            chatID: source.chatID,
            project: source.project,
            at: ackTime.addingTimeInterval(10)
        )
        XCTAssertEqual(newly.map(\.requestID), ["r2"])
        XCTAssertTrue(try store.pending(for: source.scope, chatID: source.chatID, project: source.project).isEmpty)
        XCTAssertEqual(try store.receipts(for: source.scope, chatID: source.chatID, project: source.project).map(\.requestID), ["r1", "r2"])
        XCTAssertEqual(try store.pendingCount(for: otherSource.scope, chatID: otherSource.chatID, project: otherSource.project), 1)
    }

    func testEvictionPrefersConsumedAndPreservesRetiredDedup() throws {
        let store = ChatReceipts(directory: dir, maxReceipts: 2, maxAnswerBytes: 64, maxRetired: 8)
        let t1 = Date(timeIntervalSince1970: 1_766_700_100)
        let t2 = Date(timeIntervalSince1970: 1_766_700_200)
        let t3 = Date(timeIntervalSince1970: 1_766_700_300)
        let t4 = Date(timeIntervalSince1970: 1_766_700_400)

        try store.record(requestID: "e1", source: source, target: target, outcome: .succeeded, answer: "一", createdAt: t1)
        try store.record(requestID: "e2", source: source, target: target, outcome: .succeeded, answer: "二", createdAt: t2)
        // Consume the newer one (e2); e3 should evict consumed e2 before unconsumed e1.
        try store.markConsumed(requestID: "e2", sourceScope: source.scope, chatID: source.chatID, project: source.project, at: t2)

        try store.record(requestID: "e3", source: source, target: target, outcome: .succeeded, answer: "三", createdAt: t3)
        XCTAssertEqual(try store.all().map(\.requestID), ["e1", "e3"])

        // When all remaining receipts are unconsumed, oldest createdAt (e1) is evicted.
        try store.record(requestID: "e4", source: source, target: target, outcome: .succeeded, answer: "四", createdAt: t4)
        XCTAssertEqual(try store.all().map(\.requestID), ["e3", "e4"])

        // A newly stored backdated receipt remains live (evicting oldest existing e3 instead).
        let backdated = try store.record(
            requestID: "e5",
            source: source,
            target: target,
            outcome: .succeeded,
            answer: "五",
            createdAt: t1.addingTimeInterval(-10)
        )
        guard case .stored(let storedBackdated) = backdated else {
            return XCTFail("Expected .stored")
        }
        XCTAssertEqual(try store.receipt(requestID: "e5"), storedBackdated)
        XCTAssertEqual(try store.all().map(\.requestID), ["e5", "e4"])

        // Retrying evicted e2 returns .alreadyRetired rather than resurrecting it.
        let retryEvicted = try store.record(
            requestID: "e2",
            source: source,
            target: target,
            outcome: .succeeded,
            answer: "二",
            createdAt: t2
        )
        guard case .alreadyRetired(let retiredID, _, let retiredOutcome) = retryEvicted else {
            return XCTFail("Expected .alreadyRetired")
        }
        XCTAssertEqual(retiredID, "e2")
        XCTAssertEqual(retiredOutcome, .succeeded)

        // Conflicting reuse of evicted requestID throws.
        XCTAssertThrowsError(try store.record(
            requestID: "e2",
            source: source,
            target: target,
            outcome: .succeeded,
            answer: "篡改后的答复"
        ))
    }

    func testBoundingSanitizationValidationAndEntryPresentation() throws {
        let store = ChatReceipts(directory: dir, maxReceipts: 8, maxAnswerBytes: 24)
        let dirty = "  你好\u{0000}\u{001B}\u{202E}世界🌍测试结果\r\n第二行  "
        let outcome = try store.record(
            requestID: "bound-1",
            source: source,
            target: target,
            outcome: .interrupted,
            answer: dirty,
            createdAt: Date(timeIntervalSince1970: 1_766_700_500)
        )
        guard case .stored(let receipt) = outcome else {
            return XCTFail("Expected .stored")
        }
        XCTAssertTrue(receipt.answerTruncated)
        XCTAssertLessThanOrEqual(receipt.answer.utf8.count, 24)
        XCTAssertTrue(receipt.answer.hasSuffix("\n[已截断]"))
        XCTAssertFalse(receipt.answer.contains("\u{FFFD}"))
        XCTAssertFalse(receipt.answer.contains("\u{0000}"))
        XCTAssertFalse(receipt.answer.contains("\u{001B}"))
        XCTAssertFalse(receipt.answer.contains("\u{202E}"))

        let entry = receipt.entry()
        XCTAssertEqual(entry.id, receipt.id)
        XCTAssertEqual(entry.kind, .message)
        XCTAssertEqual(entry.failed, true)
        XCTAssertEqual(entry.title, "任务回执 · 已中断")
        XCTAssertTrue(entry.text.contains("目标项目：BackendService · 会话：排查接口超时"))
        XCTAssertTrue(entry.text.contains("状态：已中断"))
        XCTAssertTrue(entry.text.contains("[已截断]"))
        XCTAssertFalse(entry.text.contains("https://relay.invalid"))
        XCTAssertFalse(entry.text.contains("model-a"))
        XCTAssertFalse(entry.text.contains("model-b"))
        XCTAssertFalse(entry.text.contains("OriginApp"))
        XCTAssertFalse(entry.text.contains("bound-1"))
        XCTAssertFalse(entry.text.contains("origin-chat-1"))
        XCTAssertFalse(entry.text.contains("target-chat-1"))

        // Empty answer on success stays honest and non-failing.
        guard case .stored(let emptyReceipt) = try store.record(
            requestID: "empty-1",
            source: source,
            target: target,
            outcome: .succeeded,
            answer: " \n\t ",
            answerTruncated: true
        ) else {
            return XCTFail("Expected .stored")
        }
        let emptyEntry = emptyReceipt.entry()
        XCTAssertEqual(emptyEntry.failed, false)
        XCTAssertTrue(emptyEntry.text.contains("未附带答复内容（原内容已截断）。"))

        // Invalid inputs rejected.
        let badTarget = ChatReceipt.ChatRef(
            project: "../escape",
            scope: target.scope,
            chatID: target.chatID,
            title: target.title
        )
        XCTAssertThrowsError(try store.record(requestID: "bad-1", source: source, target: badTarget, outcome: .succeeded, answer: "ok"))
        XCTAssertThrowsError(try store.record(requestID: "bad space", source: source, target: target, outcome: .succeeded, answer: "ok"))
        let bidiTitle = ChatReceipt.ChatRef(
            project: target.project,
            scope: target.scope,
            chatID: target.chatID,
            title: "正常\u{202E}反转"
        )
        XCTAssertThrowsError(try store.record(requestID: "bad-2", source: source, target: bidiTitle, outcome: .succeeded, answer: "ok"))

        // Remove cleans live and retired entries for that source chat only.
        try store.record(requestID: "other-1", source: otherSource, target: target, outcome: .succeeded, answer: "保留")
        let removed = try store.remove(for: source.scope, chatID: source.chatID, project: source.project)
        XCTAssertEqual(removed, 2)
        XCTAssertEqual(try store.all().map(\.requestID), ["other-1"])
    }

    func testCorruptFileIsRejectedWithoutOverwriting() throws {
        let folder = dir.appendingPathComponent("ChatReceipts", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("receipts-v1.json")
        let garbage = Data("not-json".utf8)
        try garbage.write(to: file)

        let store = ChatReceipts(directory: dir)
        XCTAssertThrowsError(try store.all())
        XCTAssertEqual(try Data(contentsOf: file), garbage)
    }
}
