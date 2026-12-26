import Foundation
import XCTest
@testable import SaugerCore

final class BotRunBindingTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let otherDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let bot = BotIdentity(name: "Coordinator")
    private let otherBot = BotIdentity(name: "Reviewer")
    private let project = "Sauger"
    private let endpoint = "https://relay.invalid/v1/responses"
    private var store: BotStore { BotStore(directory: directory) }
    private var otherStore: BotStore { BotStore(directory: otherDirectory) }
    private var ledger: BotRuns { BotRuns(store: store) }

    override func setUpWithError() throws {
        try store.upsert(bot)
        try store.upsert(otherBot)
        try otherStore.upsert(bot)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: otherDirectory)
    }

    private func invoke(_ name: String, _ args: Object = [:],
                        botID: String? = nil,
                        conversation: String = "chat-1",
                        project: String? = nil,
                        endpoint: String? = nil,
                        store: BotStore? = nil,
                        review: @escaping (Review) async -> String? = { _ in
                            XCTFail("Unexpected approval"); return nil
                        }) async throws -> Object {
        try object(await BotRunBinding.run(
            name, args,
            botID: botID ?? bot.id,
            conversation: conversation,
            project: project ?? self.project,
            endpoint: endpoint ?? self.endpoint,
            review: review,
            store: store ?? self.store
        ))
    }

    private func reject(_ name: String, _ args: Object = [:],
                        botID: String? = nil,
                        conversation: String = "chat-1",
                        project: String? = nil,
                        endpoint: String? = nil,
                        store: BotStore? = nil,
                        review: @escaping (Review) async -> String? = { _ in
                            XCTFail("Unexpected approval"); return nil
                        },
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await invoke(
                name, args,
                botID: botID, conversation: conversation,
                project: project, endpoint: endpoint,
                store: store, review: review
            )
            XCTFail("Should have rejected \(name)", file: file, line: line)
        } catch {
            XCTAssertTrue(error is Failure, error.localizedDescription, file: file, line: line)
        }
    }

    private func makeBusyRun(botID: String, objective: String) throws -> BotRun {
        var run = BotRun(botID: botID, objective: objective)
        let job = BotJob(title: "Work", spec: "Do work")
        try run.add(job)
        _ = try run.dispatch(jobID: job.id, workerID: "worker-1")
        return try ledger.create(run)
    }

    func testSpecsAndEmptyUnboundState() async throws {
        let catalog = BotRunBinding.specs()
        XCTAssertEqual(catalog.count, 3)
        XCTAssertEqual(BotRunBinding.names, Set(["run_current", "run_use", "run_unbind"]))
        XCTAssertEqual(BotRunBinding.readOnlyNames, Set(["run_current"]))
        XCTAssertNoThrow(try json(catalog))

        let current = try await invoke("run_current")
        XCTAssertEqual(current["bound"] as? Bool, false)
        XCTAssertEqual(current["stale"] as? Bool, false)

        let unbind = try await invoke("run_unbind")
        XCTAssertEqual(unbind["bound"] as? Bool, false)
        XCTAssertEqual(unbind["changed"] as? Bool, false)

        await reject("run_unbind", ["run_id": UUID().uuidString])
        await reject("run_current", ["run_id": UUID().uuidString])
        await reject("run_use", ["run_id": UUID().uuidString, "bot_id": otherBot.id])
        await reject("run_unknown", [:])
    }

    func testValidationRejectsInvalidCoordinatorAndRunID() async throws {
        let validRun = try ledger.create(botID: bot.id, objective: "Plan")
        await reject("run_current", project: "a/b")
        await reject("run_current", project: "..")
        await reject("run_current", endpoint: "http://relay.invalid/v1/responses")
        await reject("run_current", endpoint: "https://user:pass@relay.invalid/v1/responses")
        await reject("run_current", endpoint: "https://relay.invalid/v1/responses?token=1")
        await reject("run_current", conversation: " ")
        await reject("run_current", conversation: "chat\n1")
        await reject("run_use", ["run_id": "not-a-uuid"])
        XCTAssertThrowsError(try BotRunBinding.owner(of: validRun.id + "\n", store: store))
    }

    func testBindCreatedAndMutationAuthority() async throws {
        try BotRunBinding.ensureUnbound(botID: bot.id, conversation: "chat-1", project: project, endpoint: endpoint, store: store)
        let first = try ledger.create(botID: bot.id, objective: "First")
        let second = try ledger.create(botID: bot.id, objective: "Second")
        let foreign = try ledger.create(botID: otherBot.id, objective: "Foreign")

        // Unbound run fails closed for mutation authority.
        XCTAssertThrowsError(try BotRunBinding.requireMutation(
            runID: first.id, botID: bot.id, conversation: "chat-1", project: project, endpoint: endpoint, store: store
        ))

        let bound = try BotRunBinding.bindCreated(
            runID: first.id, botID: bot.id, conversation: "chat-1", project: project, endpoint: endpoint, store: store
        )
        XCTAssertEqual(bound.runID, first.id)
        // Idempotent retry on same coordinator + run succeeds.
        let retried = try BotRunBinding.bindCreated(
            runID: first.id, botID: bot.id, conversation: "chat-1", project: project, endpoint: endpoint, store: store
        )
        XCTAssertEqual(retried, bound)

        // Already bound coordinator cannot create or auto-bind another run.
        XCTAssertThrowsError(try BotRunBinding.ensureUnbound(
            botID: bot.id, conversation: "chat-1", project: project, endpoint: endpoint, store: store
        ))
        XCTAssertThrowsError(try BotRunBinding.bindCreated(
            runID: second.id, botID: bot.id, conversation: "chat-1", project: project, endpoint: endpoint, store: store
        ))
        // Different coordinator cannot auto-bind a run already bound to chat-1.
        XCTAssertThrowsError(try BotRunBinding.bindCreated(
            runID: first.id, botID: bot.id, conversation: "chat-2", project: project, endpoint: endpoint, store: store
        ))
        // Cannot bind foreign run.
        XCTAssertThrowsError(try BotRunBinding.bindCreated(
            runID: foreign.id, botID: bot.id, conversation: "chat-2", project: project, endpoint: endpoint, store: store
        ))

        // Authorized coordinator passes mutation check; others fail closed.
        let checked = try BotRunBinding.requireMutation(
            runID: first.id, botID: bot.id, conversation: "chat-1", project: project, endpoint: endpoint, store: store
        )
        XCTAssertEqual(checked.id, first.id)
        XCTAssertThrowsError(try BotRunBinding.requireMutation(
            runID: first.id, botID: bot.id, conversation: "chat-2", project: project, endpoint: endpoint, store: store
        ))
        XCTAssertThrowsError(try BotRunBinding.requireMutation(
            runID: first.id, botID: bot.id, conversation: "chat-1", project: "OtherProject", endpoint: endpoint, store: store
        ))
        XCTAssertThrowsError(try BotRunBinding.requireMutation(
            runID: second.id, botID: bot.id, conversation: "chat-1", project: project, endpoint: endpoint, store: store
        ))

        // Policy ceiling: canDelegate = false blocks orchestration mutations, allows gate mutations when requested.
        try BotGates.save(BotPolicy(mode: .review, canDelegate: false), botID: bot.id, store: store)
        XCTAssertThrowsError(try BotRunBinding.requireMutation(
            runID: first.id, botID: bot.id, conversation: "chat-1", project: project, endpoint: endpoint, store: store
        ))
        XCTAssertNoThrow(try BotRunBinding.requireMutation(
            runID: first.id, botID: bot.id, conversation: "chat-1", project: project, endpoint: endpoint,
            requiresDelegate: false, store: store
        ))
        // Read-only bot still passes run_current and fails mutation.
        try BotGates.save(BotPolicy(mode: .readOnly, canDelegate: true), botID: bot.id, store: store)
        let current = try await invoke("run_current")
        XCTAssertEqual(current["run_id"] as? String, first.id)
        await reject("run_unbind")
        XCTAssertThrowsError(try BotRunBinding.requireMutation(
            runID: first.id, botID: bot.id, conversation: "chat-1", project: project, endpoint: endpoint,
            requiresDelegate: false, store: store
        ))
    }

    func testMultiRunIsolationAndStoreIndependence() async throws {
        let runA = try ledger.create(botID: bot.id, objective: "Run A")
        let runB = try ledger.create(botID: bot.id, objective: "Run B")
        let otherStoreRun = try BotRuns(store: otherStore).create(botID: bot.id, objective: "Other store")

        _ = try await invoke("run_use", ["run_id": runA.id], conversation: "chat-A") { _ in "ok" }
        _ = try await invoke("run_use", ["run_id": runB.id], conversation: "chat-B") { _ in "ok" }
        _ = try await invoke("run_use", ["run_id": otherStoreRun.id], conversation: "chat-A", store: otherStore) { _ in "ok" }

        let currentA = try await invoke("run_current", conversation: "chat-A")
        XCTAssertEqual(currentA["run_id"] as? String, runA.id)
        let currentB = try await invoke("run_current", conversation: "chat-B")
        XCTAssertEqual(currentB["run_id"] as? String, runB.id)
        let currentOther = try await invoke("run_current", conversation: "chat-A", store: otherStore)
        XCTAssertEqual(currentOther["run_id"] as? String, otherStoreRun.id)
    }

    func testTakeoverApprovalSwitchAndTOCTOU() async throws {
        let runA = try ledger.create(botID: bot.id, objective: "Alpha")
        let runB = try ledger.create(botID: bot.id, objective: "Beta")
        let foreign = try ledger.create(botID: otherBot.id, objective: "Private")

        await reject("run_use", ["run_id": foreign.id], conversation: "chat-1")
        // Denied initial bind leaves unbound.
        await reject("run_use", ["run_id": runA.id], conversation: "chat-1") { review in
            XCTAssertEqual(review.title, "绑定已有任务组？")
            return nil
        }
        XCTAssertNil(try BotRunBinding.owner(of: runA.id, store: store))

        // Approved initial bind of previous unbound run.
        let boundA = try await invoke("run_use", ["run_id": runA.id], conversation: "chat-1") { _ in "ok" }
        XCTAssertEqual(boundA["bound"] as? Bool, true)
        XCTAssertEqual(boundA["changed"] as? Bool, true)
        XCTAssertEqual(boundA["took_over"] as? Bool, false)

        // Re-binding same run is an idempotent no-op without approval.
        let same = try await invoke("run_use", ["run_id": runA.id], conversation: "chat-1")
        XCTAssertEqual(same["changed"] as? Bool, false)
        XCTAssertEqual(same["took_over"] as? Bool, false)

        // Target changed during takeover approval is refused without changing owner.
        await reject("run_use", ["run_id": runA.id], conversation: "chat-2") { review in
            XCTAssertEqual(review.title, "接管任务组绑定？")
            XCTAssertTrue(review.detail.contains("chat-1"))
            try? self.ledger.update(runA.id) { try $0.add(BotJob(title: "Late", spec: "Changed")) }
            return "ok"
        }
        XCTAssertEqual(try BotRunBinding.owner(of: runA.id, store: store)?.conversation, "chat-1")

        // Target becoming busy during takeover approval is refused.
        await reject("run_use", ["run_id": runA.id], conversation: "chat-2") { _ in
            try? self.ledger.update(runA.id) { run in
                if let job = run.jobs.first { _ = try run.dispatch(jobID: job.id, workerID: "w-1") }
            }
            return "ok"
        }
        XCTAssertEqual(try BotRunBinding.owner(of: runA.id, store: store)?.conversation, "chat-1")

        // Finish dispatched job so takeover can proceed.
        try ledger.update(runA.id) { run in
            if let d = run.dispatches.first {
                try run.finish(dispatchID: d.id, workerID: d.workerID, success: true, result: "done")
            }
        }

        // Approved takeover transfers exclusivity atomically.
        _ = try BotRunBinding.bindCreated(runID: runB.id, botID: bot.id, conversation: "chat-2", project: project, endpoint: endpoint, store: store)
        let taken = try await invoke("run_use", ["run_id": runA.id], conversation: "chat-2") { review in
            XCTAssertEqual(review.title, "接管任务组绑定？")
            XCTAssertTrue(review.detail.contains(runB.id))
            return "ok"
        }
        XCTAssertEqual(taken["took_over"] as? Bool, true)
        XCTAssertEqual(taken["replaced_run_id"] as? String, runB.id)
        XCTAssertEqual(try BotRunBinding.owner(of: runA.id, store: store)?.conversation, "chat-2")
        XCTAssertNil(try BotRunBinding.owner(of: runB.id, store: store))
        XCTAssertNil(try BotRunBinding.current(botID: bot.id, conversation: "chat-1", project: project, endpoint: endpoint, store: store))

        // Bot config change during review is refused.
        await reject("run_use", ["run_id": runB.id], conversation: "chat-1") { _ in
            var updated = self.bot
            updated.purpose = "Changed purpose"
            try? self.store.upsert(updated)
            return "ok"
        }
        XCTAssertNil(try BotRunBinding.owner(of: runB.id, store: store))
    }

    func testBusyRunsRefusedAndStaleBindingHandledCleanly() async throws {
        let busy = try makeBusyRun(botID: bot.id, objective: "Running job")
        let idle = try ledger.create(botID: bot.id, objective: "Idle job")
        await reject("run_use", ["run_id": busy.id], conversation: "chat-1")

        _ = try BotRunBinding.bindCreated(runID: idle.id, botID: bot.id, conversation: "chat-1", project: project, endpoint: endpoint, store: store)
        try ledger.update(idle.id) { run in
            let job = BotJob(title: "Active", spec: "Run")
            try run.add(job)
            _ = try run.dispatch(jobID: job.id, workerID: "w-2")
        }
        let inspected = try await invoke("run_current", conversation: "chat-1")
        XCTAssertEqual(inspected["bound"] as? Bool, true)
        XCTAssertEqual(inspected["busy"] as? Bool, true)
        await reject("run_use", ["run_id": idle.id], conversation: "chat-1")
        await reject("run_unbind", [:], conversation: "chat-1")
        XCTAssertThrowsError(try BotRunBinding.requireMutation(
            runID: idle.id, botID: bot.id, conversation: "chat-1", project: project, endpoint: endpoint, store: store
        ))
        XCTAssertNoThrow(try BotRunBinding.requireMutation(
            runID: idle.id, botID: bot.id, conversation: "chat-1", project: project, endpoint: endpoint,
            allowBusy: true, store: store
        ))

        // Deleting a bound idle run produces a stale binding reported by run_current and cleared by run_unbind.
        let removable = try ledger.create(botID: bot.id, objective: "Removable")
        _ = try BotRunBinding.bindCreated(runID: removable.id, botID: bot.id, conversation: "chat-stale", project: project, endpoint: endpoint, store: store)
        try ledger.remove(removable.id)
        let stale = try await invoke("run_current", conversation: "chat-stale")
        XCTAssertEqual(stale["bound"] as? Bool, false)
        XCTAssertEqual(stale["stale"] as? Bool, true)
        XCTAssertEqual(stale["stale_run_id"] as? String, removable.id)
        let cleared = try await invoke("run_unbind", ["run_id": removable.id], conversation: "chat-stale")
        XCTAssertEqual(cleared["changed"] as? Bool, true)
        XCTAssertEqual(cleared["stale"] as? Bool, true)
        XCTAssertNil(try BotRunBinding.current(botID: bot.id, conversation: "chat-stale", project: project, endpoint: endpoint, store: store))
    }

    func testCorruptedLedgerRejected() async throws {
        let run = try ledger.create(botID: bot.id, objective: "Target")
        let coordA: Object = [
            "botID": bot.id, "conversation": "c1", "project": project, "endpoint": endpoint
        ]
        let coordB: Object = [
            "botID": bot.id, "conversation": "c2", "project": project, "endpoint": endpoint
        ]
        let now = Date().timeIntervalSinceReferenceDate
        let duplicate: Object = [
            "version": 1,
            "bindings": [
                ["coordinator": coordA, "runID": run.id, "boundAt": now, "updatedAt": now] as Object,
                ["coordinator": coordB, "runID": run.id, "boundAt": now, "updatedAt": now] as Object
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: duplicate)
        let file = directory.appendingPathComponent("SaugerBots/run-bindings-v1.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)

        XCTAssertThrowsError(try BotRunBinding.owner(of: run.id, store: store))
        await reject("run_current", conversation: "c1")
    }
}
