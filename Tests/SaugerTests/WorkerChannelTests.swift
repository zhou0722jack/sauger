import Foundation
import XCTest
@testable import SaugerCore

final class WorkerChannelTests: XCTestCase {
    private func expectFailure(_ block: () async throws -> Void,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await block()
            XCTFail("Expected Failure to be thrown", file: file, line: line)
        } catch {
            XCTAssertTrue(error is Failure, "Expected Failure, got \(error)", file: file, line: line)
        }
    }

    func testRegistrationValidationAndLifecycle() async throws {
        let channel = WorkerChannel(rootID: "root-1", maxWorkers: 2)
        let alpha = try await channel.register(id: "w1", name: "Alpha", rootID: "root-1", activity: .idle)
        XCTAssertEqual(alpha.id, "w1")
        XCTAssertEqual(alpha.name, "Alpha")
        XCTAssertEqual(alpha.activity, .idle)

        await expectFailure { _ = try await channel.register(id: "w1", name: "Other", rootID: "root-1") }
        await expectFailure { _ = try await channel.register(id: "w2", name: "alpha", rootID: "root-1") }
        await expectFailure { _ = try await channel.register(id: "alpha", name: "Beta", rootID: "root-1") }
        await expectFailure { _ = try await channel.register(id: "w2", name: "w1", rootID: "root-1") }
        await expectFailure { _ = try await channel.register(id: "@w2", name: "Beta", rootID: "root-1") }
        await expectFailure { _ = try await channel.register(id: "w2", name: "@all", rootID: "root-1") }
        await expectFailure { _ = try await channel.register(id: "w2", name: "Beta", rootID: "root-2") }
        await expectFailure { _ = try await channel.register(id: "w2", name: "Beta", rootID: "root-1", parentID: "w2") }

        let beta = try await channel.register(id: "w2", name: "Beta", rootID: "root-1", activity: .running)
        XCTAssertEqual(beta.activity, .running)
        await expectFailure { _ = try await channel.register(id: "w3", name: "Gamma", rootID: "root-1") }

        let updated = try await channel.updateActivity(id: "w2", activity: .idle)
        XCTAssertEqual(updated.activity, .idle)
        _ = try await channel.updateActivity(id: "w2", activity: .stopped)
        _ = try await channel.updateActivity(id: "w2", activity: .stopped)
        await expectFailure { _ = try await channel.updateActivity(id: "w2", activity: .running) }
        await expectFailure { _ = try await channel.updateActivity(id: "missing", activity: .idle) }

        await channel.unregister(id: "w2")
        await channel.unregister(id: "w2")
        let nilParticipant = await channel.participant(id: "w2")
        XCTAssertNil(nilParticipant)

        let gamma = try await channel.register(id: "w3", name: "Beta", rootID: "root-1", activity: .idle)
        XCTAssertEqual(gamma.id, "w3")
    }

    func testRootIsolationExcludeSelfAndPeerBroadcast() async throws {
        let channel = WorkerChannel()
        try await channel.register(id: "a1", name: "A1", rootID: "root-a", parentID: "team-1", activity: .idle)
        try await channel.register(id: "a2", name: "A2", rootID: "root-a", parentID: "team-1", activity: .running)
        try await channel.register(id: "a3", name: "A3", rootID: "root-a", parentID: "team-2", activity: .idle)
        try await channel.register(id: "a4", name: "A4", rootID: "root-a", parentID: "team-1", activity: .stopped)
        try await channel.register(id: "b1", name: "B1", rootID: "root-b", parentID: "team-1", activity: .idle)

        let peersOfA1 = try await channel.participants(for: "a1").map(\.id)
        XCTAssertEqual(peersOfA1, ["a2", "a3", "a4"])

        await expectFailure {
            _ = try await channel.send(from: "a1", target: "a1", message: "self")
        }
        await expectFailure {
            _ = try await channel.send(from: "a1", target: "b1", message: "cross-root-id")
        }
        await expectFailure {
            _ = try await channel.send(from: "a1", target: "B1", message: "cross-root-name")
        }
        await expectFailure {
            _ = try await channel.send(from: "a1", target: "a4", message: "stopped")
        }
        await expectFailure {
            _ = try await channel.send(from: "a4", target: "a2", message: "from-stopped")
        }

        let allReceipt = try await channel.broadcast(from: "a1", target: .all, message: "hello all", key: "k-all")
        XCTAssertFalse(allReceipt.deduplicated)
        XCTAssertEqual(allReceipt.receipt.deliveries.map(\.recipientID), ["a2", "a3"])

        let idleReceipt = try await channel.broadcast(from: "a1", target: .idle, message: "hello idle", key: "k-idle")
        XCTAssertEqual(idleReceipt.receipt.deliveries.map(\.recipientID), ["a3"])

        let peerText = try await channel.run("worker_broadcast",
                                             ["target": "peers", "message": "hello peers", "key": "k-peers"],
                                             senderID: "a1")
        let peerJSON = try object(peerText)
        let peerDeliveries = try XCTUnwrap(peerJSON["deliveries"] as? [Object])
        XCTAssertEqual(peerDeliveries.compactMap { $0["recipient_id"] as? String }, ["a2"])
        XCTAssertEqual(peerJSON["target"] as? String, "@peers")

        let b1Unread = await channel.unreadCount(for: "b1")
        let a1Unread = await channel.unreadCount(for: "a1")
        let a4Unread = await channel.unreadCount(for: "a4")
        XCTAssertEqual(b1Unread, 0)
        XCTAssertEqual(a1Unread, 0)
        XCTAssertEqual(a4Unread, 0)

        await expectFailure {
            _ = try await channel.receipt(id: allReceipt.receipt.id, senderID: "b1")
        }
        await expectFailure {
            _ = try await channel.receipt(id: allReceipt.receipt.id, senderID: "a2")
        }
    }

    func testBoundedFIFOInboxReadReceiptsAndDropOnUnregister() async throws {
        let channel = WorkerChannel(maxUnreadPerWorker: 2)
        try await channel.register(id: "s", name: "Sender", rootID: "r", activity: .running)
        try await channel.register(id: "r1", name: "Recv1", rootID: "r", activity: .idle)
        try await channel.register(id: "r2", name: "Recv2", rootID: "r", activity: .idle)

        let first = try await channel.send(from: "s", target: "Recv1", message: "first", key: "m1")
        let second = try await channel.send(from: "s", target: "r1", message: "second", key: "m2")
        await expectFailure {
            _ = try await channel.send(from: "s", target: "r1", message: "third", key: "m3")
        }

        // Rejected direct send must not consume dedup key.
        let peeked = try await channel.inbox(for: "r1", peek: true)
        XCTAssertEqual(peeked.messages.map(\.body), ["first", "second"])
        XCTAssertEqual(peeked.remainingUnread, 2)

        let consumedOne = try await channel.inbox(for: "r1", limit: 1, peek: false)
        XCTAssertEqual(consumedOne.messages.map(\.body), ["first"])
        XCTAssertEqual(consumedOne.remainingUnread, 1)

        let firstReceipt = try await channel.receipt(id: first.receipt.id, senderID: "s")
        XCTAssertEqual(firstReceipt.deliveries.first?.status, .read)
        XCTAssertNotNil(firstReceipt.deliveries.first?.readAt)

        // Now key m3 succeeds because one FIFO slot opened.
        let third = try await channel.send(from: "s", target: "r1", message: "third", key: "m3")
        XCTAssertEqual(third.receipt.deliveries.first?.status, .delivered)

        // Broadcast handles full r1 and available r2 accurately.
        let broadcast = try await channel.broadcast(from: "s", target: .all, message: "sync", key: "b1")
        let byRecipient = Dictionary(uniqueKeysWithValues: broadcast.receipt.deliveries.map { ($0.recipientID, $0) })
        XCTAssertEqual(byRecipient["r1"]?.status, .queueFull)
        XCTAssertNil(byRecipient["r1"]?.messageID)
        XCTAssertEqual(byRecipient["r2"]?.status, .delivered)
        XCTAssertNotNil(byRecipient["r2"]?.messageID)

        let secondBeforeUnregister = try await channel.receipt(id: second.receipt.id, senderID: "s")
        XCTAssertEqual(secondBeforeUnregister.deliveries.first?.status, .delivered)
        await channel.unregister(id: "r1")
        let secondAfterUnregister = try await channel.receipt(id: second.receipt.id, senderID: "s")
        XCTAssertEqual(secondAfterUnregister.deliveries.first?.status, .dropped)
    }

    func testDedupConflictsReplyValidationAndAuthorityBoundaries() async throws {
        let channel = WorkerChannel()
        try await channel.register(id: "a", name: "Alice", rootID: "r", activity: .idle)
        try await channel.register(id: "b", name: "Bob", rootID: "r", activity: .idle)
        try await channel.register(id: "c", name: "Carol", rootID: "r", activity: .idle)

        let send1 = try await channel.run("worker_send",
                                          ["target": "Bob", "message": "hello\r\nworld", "key": "dup-1"],
                                          senderID: "a")
        let obj1 = try object(send1)
        let send1Retry = try await channel.run("worker_send",
                                               ["target": "b", "message": "hello\nworld", "key": "dup-1"],
                                               senderID: "a")
        let obj2 = try object(send1Retry)
        XCTAssertEqual(obj1["receipt_id"] as? String, obj2["receipt_id"] as? String)
        XCTAssertEqual(obj2["deduplicated"] as? Bool, true)
        let bobUnread = await channel.unreadCount(for: "b")
        XCTAssertEqual(bobUnread, 1)

        // Same key with different body or target fails.
        await expectFailure {
            _ = try await channel.run("worker_send",
                                      ["target": "b", "message": "different", "key": "dup-1"],
                                      senderID: "a")
        }
        await expectFailure {
            _ = try await channel.run("worker_broadcast",
                                      ["target": "@all", "message": "hello\nworld", "key": "dup-1"],
                                      senderID: "a")
        }

        // Same key from a different sender is allowed.
        let carolSend = try await channel.send(from: "c", target: "b", message: "from carol", key: "dup-1")
        XCTAssertFalse(carolSend.deduplicated)

        // Spoofed authority/sender fields are rejected by schema validation.
        await expectFailure {
            _ = try await channel.run("worker_send",
                                      ["target": "b", "message": "hi", "from": "c"],
                                      senderID: "a")
        }
        await expectFailure {
            _ = try await channel.run("worker_send",
                                      ["target": "b", "message": "hi", "writable": true],
                                      senderID: "a")
        }
        await expectFailure {
            _ = try await channel.run("worker_send",
                                      ["target": "@all", "message": "hi"],
                                      senderID: "a")
        }
        await expectFailure {
            _ = try await channel.run("worker_send",
                                      ["target": "b", "message": "bad\0byte"],
                                      senderID: "a")
        }

        // Reply validation: Bob can reply to Alice's message; Carol cannot.
        let messageID = try XCTUnwrap(obj1["message_id"] as? String)
        await expectFailure {
            _ = try await channel.send(from: "c", target: "a", message: "spoof reply", replyTo: messageID)
        }
        let reply = try await channel.send(from: "b", target: "a", message: "ack", replyTo: messageID)
        XCTAssertEqual(reply.receipt.deliveries.first?.status, .delivered)

        // Inbox payloads explicitly mark messages untrusted.
        let aliceInbox = try object(await channel.run("worker_inbox", ["limit": 10], senderID: "a"))
        XCTAssertEqual(aliceInbox["untrusted"] as? Bool, true)
        let messages = try XCTUnwrap(aliceInbox["messages"] as? [Object])
        XCTAssertEqual(messages.first?["reply_to"] as? String, messageID)
        XCTAssertEqual(messages.first?["untrusted"] as? Bool, true)
    }

    func testEmptyBroadcastReceiptEvictionCloseAndConcurrency() async throws {
        let channel = WorkerChannel(maxUnreadPerWorker: 64, maxReceipts: 16)
        try await channel.register(id: "w1", name: "W1", rootID: "r", activity: .running)
        try await channel.register(id: "w2", name: "W2", rootID: "r", activity: .running)

        let empty = try await channel.broadcast(from: "w1", target: .idle, message: "anyone?", key: "empty")
        XCTAssertTrue(empty.receipt.deliveries.isEmpty)
        let emptyRetry = try await channel.broadcast(from: "w1", target: .idle, message: "anyone?", key: "empty")
        XCTAssertTrue(emptyRetry.deduplicated)
        XCTAssertEqual(empty.receipt.id, emptyRetry.receipt.id)

        // Send 20 messages to trigger FIFO receipt eviction (maxReceipts = 16).
        for i in 0..<20 {
            _ = try await channel.send(from: "w1", target: "w2", message: "msg-\(i)", key: "evict-\(i)")
        }
        await expectFailure {
            _ = try await channel.receipt(id: empty.receipt.id, senderID: "w1")
        }

        // Concurrent sends produce strictly unique sequence numbers.
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<10 {
                group.addTask {
                    _ = try? await channel.send(from: "w1", target: "w2", message: "conc-\(i)")
                }
            }
        }
        let drained = try await channel.inbox(for: "w2", limit: 64, peek: false)
        XCTAssertEqual(drained.messages.count, 30)
        let sequences = drained.messages.map(\.sequence)
        XCTAssertEqual(sequences.count, Set(sequences).count)
        XCTAssertEqual(sequences, sequences.sorted())

        await channel.close()
        let closed = await channel.isClosed
        XCTAssertTrue(closed)
        await expectFailure {
            _ = try await channel.send(from: "w1", target: "w2", message: "after close")
        }
        await expectFailure {
            _ = try await channel.inbox(for: "w2")
        }
    }
}
