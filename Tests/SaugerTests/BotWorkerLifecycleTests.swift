import Foundation
import XCTest
@testable import SaugerCore

final class BotWorkerLifecycleTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let endpoint = "https://example.invalid/v1/responses"
    private let project = "app"
    private var store: BotStore { BotStore(directory: folder) }

    private func makeBot(name: String = "WorkerBot", enabled: Bool = true) throws -> BotIdentity {
        let bot = BotIdentity(name: name, enabled: enabled)
        try store.upsert(bot)
        return bot
    }

    private func makeWorkers(botID: String, project: String? = nil, endpoint: String? = nil,
                             process: String? = nil) -> BotWorkers {
        BotWorkers(botID: botID, project: project ?? self.project, endpoint: endpoint ?? self.endpoint,
                   store: store, process: process)
    }

    private func sampleHistory(output: String = "text output", reply: String = "done") -> [Object] {
        [
            ["role": "user", "content": "test app"],
            ["type": "reasoning", "encrypted_content": "fixture-opaque"],
            ["type": "function_call", "call_id": "c1", "arguments": "{}", "name": "read_file"],
            ["type": "function_call_output", "call_id": "c1", "output": output],
            ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": reply]]]
        ]
    }

    private func decodeJSON(_ text: String) throws -> Object {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object)
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
    }

    func testLegacyRecordDecodingPreservesCompatibility() throws {
        let bot = try makeBot()
        let historyData = try JSONSerialization.data(withJSONObject: sampleHistory(), options: .sortedKeys)
        let now = Date()
        let legacy: [Object] = [
            [
                "id": "legacy-done",
                "botID": bot.id,
                "taskName": "old-worker",
                "project": project,
                "endpoint": endpoint,
                "model": "m1",
                "writable": false,
                "created": now.timeIntervalSinceReferenceDate,
                "updated": now.timeIntervalSinceReferenceDate,
                "attempt": "a1",
                "message": "legacy task",
                "status": "completed",
                "turns": 1,
                "process": "old-process",
                "payload": historyData.base64EncodedString()
            ],
            [
                "id": "legacy-running",
                "botID": bot.id,
                "taskName": "old-running",
                "project": project,
                "endpoint": endpoint,
                "model": "m1",
                "writable": true,
                "created": now.timeIntervalSinceReferenceDate,
                "updated": now.timeIntervalSinceReferenceDate,
                "attempt": "a2",
                "message": "was running",
                "status": "running",
                "turns": 0,
                "process": "other-process",
                "payload": Data("[]".utf8).base64EncodedString()
            ]
        ]
        let dir = folder.appendingPathComponent("SaugerBots", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let raw = try JSONSerialization.data(withJSONObject: legacy)
        try raw.write(to: dir.appendingPathComponent("workers-\(bot.id).json"))

        let sameProcess = makeWorkers(botID: bot.id, process: "other-process")
        let allSame = try sameProcess.list()
        let activeLegacy = try XCTUnwrap(allSame.first { $0.id == "legacy-running" })
        XCTAssertEqual(activeLegacy.status, .running)
        XCTAssertEqual(activeLegacy.lifecycle, .open)
        XCTAssertFalse(activeLegacy.isKeptOpen)

        let reopened = makeWorkers(botID: bot.id, process: "new-process")
        let records = try reopened.list()
        let done = try XCTUnwrap(records.first { $0.id == "legacy-done" })
        XCTAssertEqual(done.status, .completed)
        XCTAssertEqual(done.lifecycle, .dormant)
        XCTAssertTrue(done.hasContext)
        XCTAssertEqual(try done.transcript().map(\.body), ["test app", "text output", "done"])
        XCTAssertNoThrow(try done.followUp(message: "next"))

        let interrupted = try XCTUnwrap(records.first { $0.id == "legacy-running" })
        XCTAssertEqual(interrupted.status, .interrupted)
        XCTAssertEqual(interrupted.lifecycle, .dormant)
        XCTAssertTrue(interrupted.canAbandon)
    }

    func testKeepOpenAndDormantTransitionsAndRunningGuard() throws {
        let bot = try makeBot()
        let workers = makeWorkers(botID: bot.id)
        let req = AgentPool.Request(id: "w1", taskName: "runner", message: "run", model: nil, history: [], writable: true)
        let running = try workers.begin(req, model: "m1")
        XCTAssertEqual(running.status, .running)
        XCTAssertEqual(running.lifecycle, .open)
        XCTAssertThrowsError(try workers.markDormant(running))

        let pinnedRunning = try workers.keepOpen(running, note: "保留供后续追问")
        XCTAssertEqual(pinnedRunning.status, .running)
        XCTAssertTrue(pinnedRunning.isKeptOpen)
        XCTAssertEqual(pinnedRunning.lifecycleNote, "保留供后续追问")

        // Pinning must not stop or break settling the active attempt.
        try workers.finish(running, history: sampleHistory())
        let finished = try XCTUnwrap(workers.list().first)
        XCTAssertEqual(finished.status, .completed)
        XCTAssertEqual(finished.lifecycle, .open)
        XCTAssertTrue(finished.isKeptOpen)

        // Follow-up preserves explicit keep-open pin.
        let next = try workers.begin(finished.followUp(message: "again"), model: "m1")
        try workers.finish(next, history: sampleHistory(reply: "done 2"))
        let second = try XCTUnwrap(workers.list().first)
        XCTAssertEqual(second.lifecycle, .open)
        XCTAssertTrue(second.isKeptOpen)
        XCTAssertEqual(second.turns, 2)

        // Stale snapshot is fenced.
        XCTAssertThrowsError(try workers.markDormant(finished))

        let dormant = try workers.markDormant(second, note: "暂时休眠")
        XCTAssertEqual(dormant.lifecycle, .dormant)
        XCTAssertFalse(dormant.isKeptOpen)
        XCTAssertNil(dormant.keptOpenAt)
        XCTAssertTrue(dormant.hasContext)
        XCTAssertEqual(dormant.lifecycleNote, "暂时休眠")
        XCTAssertNoThrow(try dormant.followUp(message: "wake"))
    }

    func testReleaseAndAbandonGuards() throws {
        let bot = try makeBot()
        let workers = makeWorkers(botID: bot.id)
        let req = AgentPool.Request(id: "w-rel", taskName: "rel", message: "task", model: nil, history: [], writable: false)
        let running = try workers.begin(req, model: "m1")
        XCTAssertThrowsError(try workers.release(running))
        XCTAssertThrowsError(try workers.abandon(running, reviewed: true))

        try workers.finish(running, history: sampleHistory())
        let completed = try XCTUnwrap(workers.list().first)
        XCTAssertThrowsError(try workers.abandon(completed, reviewed: true))
        let priorBytes = completed.contextBytes
        let released = try workers.release(completed, note: "已审阅归档")
        XCTAssertEqual(released.lifecycle, .released)
        XCTAssertEqual(released.status, .completed)
        XCTAssertFalse(released.hasContext)
        XCTAssertEqual(released.contextBytes, 0)
        XCTAssertEqual(released.releasedBytes, priorBytes)
        XCTAssertEqual(try released.history.count, 0)
        XCTAssertEqual(try released.transcript().count, 0)
        XCTAssertThrowsError(try released.followUp(message: "nope"))
        XCTAssertThrowsError(try workers.keepOpen(released))
        XCTAssertThrowsError(try workers.markDormant(released))
        XCTAssertThrowsError(try workers.release(released))

        let reqInt = AgentPool.Request(id: "w-int", taskName: "int", message: "cut", model: nil, history: [], writable: true)
        let active = try workers.begin(reqInt, model: "m1")
        try workers.fail(active, error: CancellationError())
        let interrupted = try XCTUnwrap(workers.list().first { $0.id == "w-int" })
        XCTAssertEqual(interrupted.status, .interrupted)
        XCTAssertThrowsError(try workers.release(interrupted))
        XCTAssertThrowsError(try workers.abandon(interrupted, reviewed: false))
        let abandoned = try workers.abandon(interrupted, note: "已核对文件无残留", reviewed: true)
        XCTAssertEqual(abandoned.lifecycle, .abandoned)
        XCTAssertEqual(abandoned.status, .interrupted)
        XCTAssertNotNil(abandoned.reviewedAt)
        XCTAssertFalse(abandoned.hasContext)
        XCTAssertThrowsError(try abandoned.followUp(message: "nope"))
        XCTAssertThrowsError(try workers.abandon(abandoned, reviewed: true))
        XCTAssertThrowsError(try workers.keepOpen(abandoned))
    }

    func testLifecycleModelToolsScopeReviewAndBoundedOutput() async throws {
        let bot = try makeBot()
        let otherBot = try makeBot(name: "OtherBot")
        let workers = makeWorkers(botID: bot.id)
        let foreignWorkers = makeWorkers(botID: bot.id, project: "other-project")

        let expectedNames: Set<String> = [
            "worker_list", "worker_show", "worker_read",
            "worker_keep_open", "worker_release", "worker_abandon"
        ]
        XCTAssertEqual(BotWorkers.toolNames, expectedNames)
        XCTAssertEqual(BotWorkers.readOnlyToolNames, ["worker_list", "worker_show", "worker_read"])

        let longText = String(repeating: "中文输出", count: 400)
        let r1 = try workers.begin(AgentPool.Request(id: "t1", taskName: "alpha", message: "first task", model: nil, history: [], writable: false), model: "m1")
        try workers.finish(r1, history: sampleHistory(output: longText, reply: "finished alpha"))
        let r2 = try workers.begin(AgentPool.Request(id: "t2", taskName: "beta", message: "interrupted task", model: nil, history: [], writable: true), model: "m1")
        try workers.fail(r2, error: CancellationError())
        let rf = try foreignWorkers.begin(AgentPool.Request(id: "tf", taskName: "foreign", message: "secret", model: nil, history: [], writable: false), model: "m1")
        try foreignWorkers.finish(rf, history: sampleHistory(reply: "other project"))

        // Read-only list/show/read work and exclude foreign project records.
        let listOut = try decodeJSON(try await workers.runTool("worker_list", ["limit": 1, "offset": 0], bot: bot) { _ in
            XCTFail("worker_list should not request review")
            return nil
        })
        XCTAssertEqual(listOut["total"] as? Int, 2)
        XCTAssertEqual(listOut["next_offset"] as? Int, 1)
        XCTAssertEqual(listOut["untrusted_data"] as? Bool, true)

        // Wrong bot is rejected.
        do {
            _ = try await workers.runTool("worker_list", [:], bot: otherBot) { _ in nil }
            XCTFail("Expected wrong bot rejection")
        } catch {}

        // Foreign project worker_id is invisible.
        do {
            _ = try await workers.runTool("worker_show", ["worker_id": "tf"], bot: bot) { _ in nil }
            XCTFail("Expected scope rejection")
        } catch {}

        // Bounded UTF-8 safe worker_read excludes opaque reasoning.
        let readOut = try decodeJSON(try await workers.runTool("worker_read", ["worker_id": "t1", "offset": 0, "limit": 10, "max_bytes": 256], bot: bot) { _ in
            XCTFail("worker_read should not request review")
            return nil
        })
        XCTAssertEqual(readOut["untrusted_data"] as? Bool, true)
        XCTAssertEqual(readOut["total_lines"] as? Int, 3)
        let lines = try XCTUnwrap(readOut["lines"] as? [Object])
        XCTAssertFalse(lines.isEmpty)
        let totalBodyBytes = lines.reduce(0) { $0 + (($1["body"] as? String)?.utf8.count ?? 0) }
        XCTAssertLessThanOrEqual(totalBodyBytes, 256)
        XCTAssertNotNil(readOut["next_offset"])

        // Read-only policy allows inspection but blocks mutating lifecycle tools.
        try BotGates.save(BotPolicy(mode: .readOnly, canDelegate: true), botID: bot.id, store: store)
        _ = try await workers.runTool("worker_show", ["worker_id": "t1"], bot: bot) { _ in nil }
        do {
            _ = try await workers.runTool("worker_keep_open", ["worker_id": "t1"], bot: bot) { _ in nil }
            XCTFail("Expected readOnly policy rejection")
        } catch {}

        // Restore write+delegate policy.
        try BotGates.save(BotPolicy(mode: .review, canDelegate: true), botID: bot.id, store: store)
        let keptOut = try decodeJSON(try await workers.runTool("worker_keep_open", ["worker_id": "t1", "note": "keep"], bot: bot) { _ in
            XCTFail("worker_keep_open should not request review")
            return nil
        })
        XCTAssertEqual(keptOut["kept_open"] as? Bool, true)

        // Denial leaves record intact.
        var reviewCount = 0
        do {
            _ = try await workers.runTool("worker_release", ["worker_id": "t1"], bot: bot) { _ in
                reviewCount += 1
                return nil
            }
            XCTFail("Expected denial failure")
        } catch {}
        XCTAssertEqual(reviewCount, 1)
        XCTAssertTrue(try XCTUnwrap(workers.list().first { $0.id == "t1" }).hasContext)

        // Invalid status rejects before prompting review.
        reviewCount = 0
        do {
            _ = try await workers.runTool("worker_release", ["worker_id": "t2"], bot: bot) { _ in
                reviewCount += 1
                return "ok"
            }
            XCTFail("Expected interrupted rejection")
        } catch {}
        XCTAssertEqual(reviewCount, 0)

        // Policy revoked during review aborts release.
        do {
            _ = try await workers.runTool("worker_release", ["worker_id": "t1"], bot: bot) { _ in
                try? BotGates.save(BotPolicy(mode: .readOnly, canDelegate: true), botID: bot.id, store: self.store)
                return "ok"
            }
            XCTFail("Expected post-review policy failure")
        } catch {}
        try BotGates.save(BotPolicy(mode: .review, canDelegate: true), botID: bot.id, store: store)
        XCTAssertTrue(try XCTUnwrap(workers.list().first { $0.id == "t1" }).hasContext)

        // Approved release clears context and worker_read reports empty notice.
        let relOut = try decodeJSON(try await workers.runTool("worker_release", ["worker_id": "t1", "note": "done"], bot: bot) { req in
            XCTAssertTrue(req.detail.contains("t1"))
            return "ok"
        })
        XCTAssertEqual(relOut["lifecycle"] as? String, "released")
        let readAfter = try decodeJSON(try await workers.runTool("worker_read", ["worker_id": "t1"], bot: bot) { _ in nil })
        XCTAssertEqual(readAfter["has_context"] as? Bool, false)
        XCTAssertNotNil(readAfter["notice"])

        // Approved abandon clears interrupted context and records reviewed_at.
        let abOut = try decodeJSON(try await workers.runTool("worker_abandon", ["worker_id": "t2", "note": "checked"], bot: bot) { req in
            XCTAssertTrue(req.detail.contains("t2"))
            return "ok"
        })
        XCTAssertEqual(abOut["lifecycle"] as? String, "abandoned")
        XCTAssertNotNil(abOut["reviewed_at"])
    }

    func testCorruptedLifecycleRecordsRejected() throws {
        let bot = try makeBot()
        let bad: [Object] = [[
            "id": "bad-1",
            "botID": bot.id,
            "taskName": "bad",
            "project": project,
            "endpoint": endpoint,
            "model": "m1",
            "writable": false,
            "created": Date().timeIntervalSinceReferenceDate,
            "updated": Date().timeIntervalSinceReferenceDate,
            "attempt": "a1",
            "message": "bad",
            "status": "completed",
            "turns": 1,
            "process": "p",
            "payload": Data("[]".utf8).base64EncodedString(),
            "lifecycle": "abandoned"
        ]]
        let dir = folder.appendingPathComponent("SaugerBots", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: bad)
            .write(to: dir.appendingPathComponent("workers-\(bot.id).json"))
        XCTAssertThrowsError(try makeWorkers(botID: bot.id).list())
    }
}
