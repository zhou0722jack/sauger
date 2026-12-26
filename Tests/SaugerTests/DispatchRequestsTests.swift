import Foundation
import XCTest
@testable import SaugerCore

final class DispatchRequestsTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(Foundation.UUID().uuidString)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let endpoint = "https://example.invalid/v1/responses"
    private var store: BotStore { BotStore(directory: directory) }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private func makeRequest(
        origin: String = "bot:alpha",
        requestKey: String = "req-1",
        action: String = "chat_start",
        project: String? = "DemoApp",
        targetChatID: String? = nil,
        title: String? = "修复构建",
        prompt: String? = "请排查失败原因",
        model: String? = "gpt-5",
        endpoint: String? = nil,
        parameters: [String: String] = ["mode": "safe"]
    ) -> DispatchRequests.Request {
        DispatchRequests.Request(
            origin: origin,
            requestKey: requestKey,
            action: action,
            project: project,
            targetChatID: targetChatID,
            title: title,
            prompt: prompt,
            model: model,
            endpoint: endpoint ?? self.endpoint,
            parameters: parameters
        )
    }

    func testReserveStartFinishAndExactReplay() throws {
        let ledger = DispatchRequests(store: store, process: "proc-1")
        let req = makeRequest()
        let first = try ledger.reserve(req, now: now)
        guard case let .reserved(lease, reserved) = first else {
            return XCTFail("首次预留应返回 .reserved")
        }
        XCTAssertEqual(reserved.status, .reserved)
        XCTAssertNil(reserved.chatID)
        XCTAssertTrue(reserved.argsDigest.hasPrefix("sha256:"))

        let started = try ledger.markStarted(lease, chatID: "chat-001", now: now.addingTimeInterval(1))
        XCTAssertEqual(started.status, .started)
        XCTAssertEqual(started.chatID, "chat-001")
        XCTAssertThrowsError(try ledger.markStarted(lease, chatID: "chat-001", now: now.addingTimeInterval(2)))

        let finished = try ledger.finish(
            lease,
            chatID: "chat-001",
            resultSummary: "已创建会话并完成首轮答复",
            now: now.addingTimeInterval(3)
        )
        XCTAssertEqual(finished.status, .succeeded)
        XCTAssertEqual(finished.chatID, "chat-001")
        XCTAssertEqual(finished.resultSummary, "已创建会话并完成首轮答复")
        XCTAssertThrowsError(try ledger.finish(lease, chatID: "chat-001", resultSummary: "重复"))

        let replay = try ledger.reserve(req, now: now.addingTimeInterval(4))
        guard case let .duplicate(existing) = replay else {
            return XCTFail("相同参数重试应返回 .duplicate")
        }
        XCTAssertEqual(existing, finished)

        let shown = try XCTUnwrap(ledger.lookup(origin: "bot:alpha", requestKey: "req-1"))
        let fields = shown.fields()
        XCTAssertEqual(fields["status"] as? String, "succeeded")
        XCTAssertEqual(fields["chat_id"] as? String, "chat-001")
        XCTAssertEqual(fields["can_execute"] as? Bool, false)
        XCTAssertNil(fields["attemptToken"])
        XCTAssertNil(fields["process"])

        let variants: [DispatchRequests.Request] = [
            makeRequest(action: "chat_create"),
            makeRequest(project: "OtherApp"),
            makeRequest(targetChatID: "chat-001"),
            makeRequest(title: "不同标题"),
            makeRequest(prompt: "不同提示词"),
            makeRequest(model: "gpt-other"),
            makeRequest(endpoint: "https://other.invalid/v1/responses"),
            makeRequest(parameters: ["mode": "strict"])
        ]
        for variant in variants {
            let outcome = try ledger.reserve(variant, now: now.addingTimeInterval(5))
            guard case let .conflict(record) = outcome else {
                return XCTFail("参数不一致的复用应返回 .conflict")
            }
            XCTAssertEqual(record, finished)
        }
    }

    func testOriginsAreIsolatedAndBounded() throws {
        let ledger = DispatchRequests(
            store: store,
            process: "proc-1",
            maxEntriesPerOrigin: 2,
            maxOrigins: 2,
            maxTotalEntries: 3
        )

        guard case let .reserved(alpha1, _) = try ledger.reserve(makeRequest(origin: "bot:a", requestKey: "k1"), now: now) else {
            return XCTFail("应成功预留 bot:a/k1")
        }
        try ledger.finish(alpha1, resultSummary: "ok", now: now.addingTimeInterval(1))

        guard case let .reserved(beta1, _) = try ledger.reserve(makeRequest(origin: "bot:b", requestKey: "k1"), now: now.addingTimeInterval(2)) else {
            return XCTFail("不同来源使用相同 requestKey 应互不影响")
        }
        try ledger.fail(beta1, error: "模拟失败", now: now.addingTimeInterval(3))

        XCTAssertEqual(try ledger.lookup(origin: "bot:a", requestKey: "k1")?.status, .succeeded)
        XCTAssertEqual(try ledger.lookup(origin: "bot:b", requestKey: "k1")?.status, .failed)
        XCTAssertNil(try ledger.lookup(origin: "bot:c", requestKey: "k1"))

        guard case let .reserved(alpha2, _) = try ledger.reserve(makeRequest(origin: "bot:a", requestKey: "k2"), now: now.addingTimeInterval(4)) else {
            return XCTFail("应成功预留 bot:a/k2")
        }
        try ledger.finish(alpha2, resultSummary: "ok2", now: now.addingTimeInterval(5))

        // Per-origin limit (2) and global limit (3) both fail closed.
        XCTAssertThrowsError(try ledger.reserve(makeRequest(origin: "bot:a", requestKey: "k3"), now: now.addingTimeInterval(6)))
        XCTAssertThrowsError(try ledger.reserve(makeRequest(origin: "bot:c", requestKey: "k1"), now: now.addingTimeInterval(6)))

        // Prune only succeeded entries; failed record for bot:b must remain.
        XCTAssertEqual(try ledger.pruneSucceeded(origin: "bot:b"), 0)
        XCTAssertEqual(try ledger.pruneSucceeded(origin: "bot:a", keepLatest: 1), 1)
        XCTAssertNil(try ledger.lookup(origin: "bot:a", requestKey: "k1"))
        XCTAssertEqual(try ledger.lookup(origin: "bot:a", requestKey: "k2")?.status, .succeeded)
        XCTAssertEqual(try ledger.lookup(origin: "bot:b", requestKey: "k1")?.status, .failed)

        // With total entries back to 2, a new origin is refused only if maxOrigins reached.
        XCTAssertThrowsError(try ledger.reserve(makeRequest(origin: "bot:c", requestKey: "k1"), now: now.addingTimeInterval(7)))
        XCTAssertEqual(try ledger.pruneSucceeded(origin: "bot:a"), 1)
        guard case .reserved = try ledger.reserve(makeRequest(origin: "bot:c", requestKey: "k1"), now: now.addingTimeInterval(8)) else {
            return XCTFail("清理完成后应允许新来源预留")
        }
    }

    func testFailureAndCrashRecoveryNeverReExecute() throws {
        let before = DispatchRequests(store: store, process: "before")
        let after = DispatchRequests(store: store, process: "after")

        guard case let .reserved(failedLease, _) = try before.reserve(makeRequest(requestKey: "failed-req"), now: now) else {
            return XCTFail("应预留 failed-req")
        }
        try before.fail(failedLease, error: "远端拒绝", now: now.addingTimeInterval(1))
        guard case let .duplicate(failedRecord) = try after.reserve(makeRequest(requestKey: "failed-req"), now: now.addingTimeInterval(2)) else {
            return XCTFail("失败请求重试不得再次执行")
        }
        XCTAssertEqual(failedRecord.status, .failed)

        guard case let .reserved(startedLease, _) = try before.reserve(makeRequest(requestKey: "started-req"), now: now) else {
            return XCTFail("应预留 started-req")
        }
        try before.markStarted(startedLease, chatID: "chat-started", now: now.addingTimeInterval(1))

        guard case let .reserved(reservedLease, _) = try before.reserve(makeRequest(requestKey: "reserved-req"), now: now) else {
            return XCTFail("应预留 reserved-req")
        }

        // Lookup must stay read-only before recoverInterrupted runs.
        XCTAssertEqual(try after.lookup(origin: "bot:alpha", requestKey: "started-req")?.status, .started)
        XCTAssertEqual(try before.recoverInterrupted(now: now.addingTimeInterval(5)), 0)
        XCTAssertEqual(try after.recoverInterrupted(now: now.addingTimeInterval(5)), 2)
        XCTAssertEqual(try after.recoverInterrupted(now: now.addingTimeInterval(6)), 0)

        let startedRecovered = try XCTUnwrap(after.lookup(origin: "bot:alpha", requestKey: "started-req"))
        XCTAssertEqual(startedRecovered.status, .interrupted)
        XCTAssertEqual(startedRecovered.chatID, "chat-started")

        let reservedRecovered = try XCTUnwrap(after.lookup(origin: "bot:alpha", requestKey: "reserved-req"))
        XCTAssertEqual(reservedRecovered.status, .interrupted)
        XCTAssertNil(reservedRecovered.chatID)

        // Stale leases cannot mutate recovered records.
        XCTAssertThrowsError(try before.finish(startedLease, chatID: "chat-started", resultSummary: "stale"))
        XCTAssertThrowsError(try after.finish(startedLease, chatID: "chat-started", resultSummary: "cross-process"))
        XCTAssertThrowsError(try before.markStarted(reservedLease, chatID: "chat-late"))

        guard case let .duplicate(retryInterrupted) = try after.reserve(makeRequest(requestKey: "started-req"), now: now.addingTimeInterval(7)) else {
            return XCTFail("中断请求重试不得再次执行")
        }
        XCTAssertEqual(retryInterrupted.status, .interrupted)
        XCTAssertEqual(retryInterrupted.chatID, "chat-started")

        // Stale active record encountered before explicit recoverInterrupted also transitions safely.
        guard case .reserved = try before.reserve(makeRequest(requestKey: "unrecovered-req"), now: now.addingTimeInterval(8)) else {
            return XCTFail("应预留 unrecovered-req")
        }
        guard case let .duplicate(autoInterrupted) = try after.reserve(makeRequest(requestKey: "unrecovered-req"), now: now.addingTimeInterval(9)) else {
            return XCTFail("跨进程未恢复的预留不得重复执行")
        }
        XCTAssertEqual(autoInterrupted.status, .interrupted)
    }

    func testConcurrentDuplicatesGrantExactlyOneLease() throws {
        let ledger = DispatchRequests(store: store, process: "proc-concurrent")
        let req = makeRequest(requestKey: "race-key")
        let lock = NSLock()
        var reservedCount = 0
        var duplicateCount = 0

        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            do {
                switch try ledger.reserve(req, now: now) {
                case .reserved(let lease, _):
                    lock.lock()
                    reservedCount += 1
                    lock.unlock()
                    try ledger.markStarted(lease, chatID: "chat-race", now: now.addingTimeInterval(1))
                    try ledger.finish(lease, chatID: "chat-race", resultSummary: "唯一执行", now: now.addingTimeInterval(2))
                case .duplicate:
                    lock.lock()
                    duplicateCount += 1
                    lock.unlock()
                case .conflict:
                    XCTFail("并发相同请求不应冲突")
                }
            } catch {
                XCTFail(error.localizedDescription)
            }
        }

        XCTAssertEqual(reservedCount, 1)
        XCTAssertEqual(duplicateCount, 15)
        XCTAssertEqual(try ledger.list(origin: "bot:alpha").count, 1)
        XCTAssertEqual(try ledger.lookup(origin: "bot:alpha", requestKey: "race-key")?.status, .succeeded)
    }

    func testNoPromptTitleEndpointOrSecretPersisted() throws {
        let storageKey = "dispatch-requests-privacy"
        let ledger = DispatchRequests(store: store, storageKey: storageKey, process: "proc-privacy")
        let secretPrompt = "PRIVATE-PROMPT-TOKEN-99481"
        let secretTitle = "SECRET-TITLE-77312"
        let secretParam = "TOP-SECRET-PARAM-55210"
        let secretEndpoint = "https://private-relay.invalid/v1/responses"

        let req = makeRequest(
            requestKey: "privacy-1",
            title: secretTitle,
            prompt: secretPrompt,
            endpoint: secretEndpoint,
            parameters: ["token_hint": secretParam]
        )
        guard case let .reserved(lease, _) = try ledger.reserve(req, now: now) else {
            return XCTFail("应成功预留")
        }
        try ledger.finish(lease, chatID: "chat-priv", resultSummary: "完成", now: now.addingTimeInterval(1))

        let fileURL = directory.appendingPathComponent("SaugerBots/\(storageKey).json")
        let raw = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertFalse(raw.contains(secretPrompt))
        XCTAssertFalse(raw.contains(secretTitle))
        XCTAssertFalse(raw.contains(secretParam))
        XCTAssertFalse(raw.contains(secretEndpoint))
        XCTAssertTrue(raw.contains("sha256:"))
    }

    func testValidationAndCorruptLedgerFailClosed() throws {
        let storageKey = "dispatch-requests-validation"
        let ledger = DispatchRequests(store: store, storageKey: storageKey, process: "proc-val")

        XCTAssertThrowsError(try ledger.reserve(makeRequest(origin: " bad origin")))
        XCTAssertThrowsError(try ledger.reserve(makeRequest(requestKey: "../escape")))
        XCTAssertThrowsError(try ledger.reserve(makeRequest(action: "chat/send")))
        XCTAssertThrowsError(try ledger.reserve(makeRequest(project: "../Repo")))
        XCTAssertThrowsError(try ledger.reserve(makeRequest(endpoint: "https://user:pass@example.invalid/v1/responses")))

        guard case let .reserved(sendLease, _) = try ledger.reserve(
            makeRequest(requestKey: "send-1", action: "chat_send", targetChatID: "chat-expected"),
            now: now
        ) else {
            return XCTFail("应成功预留 send-1")
        }
        XCTAssertThrowsError(try ledger.markStarted(sendLease, chatID: "chat-wrong", now: now))
        let interrupted = try ledger.markInterrupted(sendLease, chatID: "chat-expected", reason: String(repeating: "中", count: 500), now: now.addingTimeInterval(1))
        XCTAssertEqual(interrupted.status, .interrupted)
        XCTAssertLessThanOrEqual(try XCTUnwrap(interrupted.errorSummary?.utf8.count), DispatchRequests.maxErrorBytes)

        // NFC and NFD origins remain distinct keys.
        let nfc = "bot:\u{00E9}"
        let nfd = "bot:e\u{0301}"
        guard case .reserved = try ledger.reserve(makeRequest(origin: nfc, requestKey: "norm"), now: now),
              case .reserved = try ledger.reserve(makeRequest(origin: nfd, requestKey: "norm"), now: now) else {
            return XCTFail("NFC 与 NFD 来源应严格按 UTF-8 区分")
        }

        // Corrupt the persisted file and confirm fail-closed behavior.
        let fileURL = directory.appendingPathComponent("SaugerBots/\(storageKey).json")
        try Data("{\"version\":1,\"entries\":[{\"origin\":\"bad\"}]}".utf8).write(to: fileURL)
        XCTAssertThrowsError(try ledger.lookup(origin: "bot:alpha", requestKey: "send-1"))
        XCTAssertThrowsError(try ledger.reserve(makeRequest(requestKey: "after-corrupt"), now: now))
    }

    func testInjectableStorageKeysAndDirectFinish() throws {
        let firstLedger = DispatchRequests(store: store, storageKey: "dispatch-a", process: "p1")
        let secondLedger = DispatchRequests(store: store, storageKey: "dispatch-b", process: "p1")

        guard case let .reserved(lease, _) = try firstLedger.reserve(
            makeRequest(requestKey: "empty-create", action: "chat_create", prompt: nil),
            now: now
        ) else {
            return XCTFail("应成功预留 empty-create")
        }
        let done = try firstLedger.finish(lease, chatID: "chat-empty", resultSummary: "已创建空会话", now: now.addingTimeInterval(1))
        XCTAssertEqual(done.status, .succeeded)
        XCTAssertEqual(done.chatID, "chat-empty")
        XCTAssertNil(try secondLedger.lookup(origin: "bot:alpha", requestKey: "empty-create"))
    }
}
