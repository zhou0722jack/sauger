import Foundation
import XCTest
@testable import SaugerCore

private final class TempDirectoryBox {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sauger-nested-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

private func assistantReply(_ text: String) -> [Object] {
    [["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]]
}

final class NestedWorkersTests: XCTestCase {
    private func expectFailure(_ action: () async throws -> Void,
                               file: StaticString = #filePath,
                               line: UInt = #line) async {
        do {
            try await action()
            XCTFail("Expected Failure", file: file, line: line)
        } catch {
            XCTAssertTrue(error is Failure, "Unexpected error: \(error)", file: file, line: line)
        }
    }

    func testRecursiveDelegationSharesBudgetAndDepthGuards() async throws {
        let dir = try TempDirectoryBox()
        let budget = NestedWorkers.Budget(maxDepth: 2, maxTotalAgents: 3, maxTotalTasks: 4, maxConcurrency: 1)
        let rootScope = try NestedWorkers.Scope.root(
            workspace: dir.url,
            canWrite: true,
            models: ["lead", "fast"],
            efforts: [.automatic, .low, .high],
            modelEfforts: ["fast": [.automatic, .low]],
            budget: budget
        )
        XCTAssertTrue(rootScope.canDelegate)
        XCTAssertEqual(rootScope.remainingDepth, 2)

        let rootPool = NestedWorkers(scope: rootScope) { request, nextScope in
            XCTAssertEqual(nextScope.depth, 1)
            XCTAssertEqual(nextScope.remainingDepth, 1)
            let childPool = NestedWorkers(scope: nextScope) { grandReq, grandScope in
                XCTAssertEqual(grandScope.depth, 2)
                XCTAssertFalse(grandScope.canDelegate)
                XCTAssertEqual(grandScope.models, ["fast"])
                let leafPool = NestedWorkers(scope: grandScope) { _, _ in
                    XCTFail("Depth limit must prevent spawning depth 3")
                    return assistantReply("unreachable")
                }
                XCTAssertTrue(leafPool.specs.isEmpty)
                XCTAssertTrue(leafPool.instructions.isEmpty)
                do {
                    _ = try await leafPool.run("spawn_agent", ["task_name": "leaf", "message": "boom"])
                    XCTFail("Expected depth guard failure")
                } catch {
                    XCTAssertTrue(error is Failure)
                }
                await leafPool.stopAll()
                return assistantReply("grand:\(grandReq.taskName)")
            }
            _ = try await childPool.run("spawn_agent", [
                "task_name": "grand_a",
                "message": "nested work",
                "model": "fast",
                "effort": "low"
            ])
            let waited = try object(await childPool.run("wait_agent", ["timeout_ms": 5000]))
            XCTAssertEqual(waited["pending"] as? Bool, false)
            try await childPool.requireSettled()
            await childPool.stopAll()
            return assistantReply("child:\(request.taskName)")
        }

        let info = try object(await rootPool.run("list_agent_models", [:]))
        XCTAssertEqual(info["depth"] as? Int, 0)
        XCTAssertEqual(info["max_depth"] as? Int, 2)
        XCTAssertEqual(info["remaining_agents"] as? Int, 3)
        XCTAssertEqual(info["remaining_tasks"] as? Int, 4)

        _ = try await rootPool.run("spawn_agent", ["task_name": "child_a", "message": "work a", "model": "fast"])
        let waited = try object(await rootPool.run("wait_agent", ["timeout_ms": 5000]))
        XCTAssertEqual(waited["pending"] as? Bool, false)

        // Total agents used so far: child_a + grand_a = 2 of 3.
        let afterFirst = await budget.snapshot()
        XCTAssertEqual(afterFirst.spawnedAgents, 2)
        XCTAssertEqual(afterFirst.dispatchedTasks, 2)

        // child_b is agent 3 of 3; its nested spawn must fail against the shared root budget.
        _ = try await rootPool.run("spawn_agent", ["task_name": "child_b", "message": "work b", "model": "fast"])
        let secondWait = try object(await rootPool.run("wait_agent", ["target": "child_b", "timeout_ms": 5000]))
        let secondRow = try XCTUnwrap((secondWait["agents"] as? [Object])?.first)
        XCTAssertEqual(secondRow["status"] as? String, "failed")
        let afterSecond = await budget.snapshot()
        XCTAssertEqual(afterSecond.spawnedAgents, 3)
        XCTAssertEqual(afterSecond.dispatchedTasks, 3)
        XCTAssertEqual(afterSecond.activeWorkers, 0)
        await rootPool.stopAll()
    }

    func testCapabilityWorkspaceModelAndToolNarrowing() throws {
        let parentDir = try TempDirectoryBox()
        let siblingDir = try TempDirectoryBox()
        let subDir = parentDir.url.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let budget = NestedWorkers.Budget(maxDepth: 2, maxTotalAgents: 8, maxTotalTasks: 16, maxConcurrency: 2)
        let readOnlyRoot = try NestedWorkers.Scope.root(
            workspace: parentDir.url,
            canWrite: false,
            models: ["lead", "fast"],
            efforts: [.automatic, .low],
            budget: budget
        )
        let writeRequest = AgentPool.Request(id: "w1", taskName: "writer", message: "m", model: "fast", history: [], writable: true)
        XCTAssertThrowsError(try readOnlyRoot.child(for: writeRequest))

        let readRequest = AgentPool.Request(id: "r1", taskName: "reader", message: "m", model: "fast", history: [], writable: false)
        let child = try readOnlyRoot.child(for: readRequest, workspace: .withinParent(subDir))
        XCTAssertFalse(child.canWrite)
        XCTAssertEqual(child.models, ["fast"])
        XCTAssertEqual(child.workspaceRoot.pathComponents, subDir.standardizedFileURL.resolvingSymlinksInPath().pathComponents)

        // Child cannot expand model or workspace or write capability.
        let escalateModel = AgentPool.Request(id: "r2", taskName: "escalate", message: "m", model: "lead", history: [], writable: false)
        XCTAssertThrowsError(try child.child(for: escalateModel))
        XCTAssertThrowsError(try child.child(for: escalateModel, allowedModels: ["lead", "fast"]))
        XCTAssertThrowsError(try child.narrowed(to: siblingDir.url))
        XCTAssertThrowsError(try child.narrowed(to: parentDir.url))

        // Cycle guards catch duplicate IDs and ancestor task names (case-insensitive).
        let sameID = AgentPool.Request(id: "r1", taskName: "other", message: "m", model: "fast", history: [], writable: false)
        let sameName = AgentPool.Request(id: "r3", taskName: "READER", message: "m", model: "fast", history: [], writable: false)
        XCTAssertThrowsError(try child.child(for: sameID))
        XCTAssertThrowsError(try child.child(for: sameName))

        // Strict allowlist strips network, bot, memory, and lead tools.
        let candidateSpecs: [Object] = [
            Tools.function("read_file", "ok"),
            Tools.function("apply_patch", "write"),
            Tools.function("spawn_agent", "delegate"),
            Tools.function("web_search", "net"),
            Tools.function("read_webpage", "net"),
            Tools.function("mcp_call", "net"),
            Tools.function("github_pr", "net"),
            Tools.function("actions_run", "net"),
            Tools.function("bot_send", "bot"),
            Tools.function("gate_decide", "bot"),
            Tools.function("propose_memory", "lead"),
            Tools.function("request_user_input", "lead")
        ]
        let roNames = Set(NestedWorkers.filterSpecs(candidateSpecs, writable: false, canDelegate: false).compactMap { $0["name"] as? String })
        XCTAssertEqual(roNames, Set(["read_file"]))
        let rwDelNames = Set(NestedWorkers.filterSpecs(candidateSpecs, writable: true, canDelegate: true).compactMap { $0["name"] as? String })
        XCTAssertEqual(rwDelNames, Set(["read_file", "apply_patch", "spawn_agent"]))
    }

    func testInvalidSpawnRefundsBudgetAndStopAllCancelsPending() async throws {
        let dir = try TempDirectoryBox()
        let budget = NestedWorkers.Budget(maxDepth: 2, maxTotalAgents: 2, maxTotalTasks: 2, maxConcurrency: 1)
        let rootScope = try NestedWorkers.Scope.root(
            workspace: dir.url,
            canWrite: false,
            models: ["fast"],
            budget: budget
        )
        let pool = NestedWorkers(scope: rootScope) { _, _ in
            try await Task.sleep(for: .seconds(30))
            return assistantReply("never")
        }

        await expectFailure {
            _ = try await pool.run("spawn_agent", ["task_name": "bad", "message": "x", "writable": true])
        }
        await expectFailure {
            _ = try await pool.run("spawn_agent", ["task_name": "bad", "message": "x", "model": "other"])
        }
        let before = await budget.snapshot()
        XCTAssertEqual(before.spawnedAgents, 0)
        XCTAssertEqual(before.dispatchedTasks, 0)

        _ = try await pool.run("spawn_agent", ["task_name": "slow", "message": "wait forever"])
        let pending = await pool.hasPending
        XCTAssertTrue(pending)
        await expectFailure {
            try await pool.requireSettled()
        }

        await pool.stopAll()
        let settled = await pool.hasPending
        XCTAssertFalse(settled)
    }

    func testUnwaitedGrandchildIsStoppedAndRejectedAndBudgetCancelPropagates() async throws {
        let dir = try TempDirectoryBox()
        let budget = NestedWorkers.Budget(maxDepth: 2, maxTotalAgents: 4, maxTotalTasks: 8, maxConcurrency: 1)
        let rootScope = try NestedWorkers.Scope.root(
            workspace: dir.url,
            canWrite: false,
            models: ["fast"],
            budget: budget
        )
        let rootPool = NestedWorkers(scope: rootScope) { _, nextScope in
            let childPool = NestedWorkers(scope: nextScope) { _, _ in
                try await Task.sleep(for: .seconds(30))
                return assistantReply("never")
            }
            // Deliberately return without waiting or calling stopAll.
            _ = try await childPool.run("spawn_agent", ["task_name": "orphan", "message": "sleep"])
            return assistantReply("returned-too-early")
        }

        _ = try await rootPool.run("spawn_agent", ["task_name": "parent_a", "message": "spawn orphan"])
        let waited = try object(await rootPool.run("wait_agent", ["target": "parent_a", "timeout_ms": 5000]))
        let row = try XCTUnwrap((waited["agents"] as? [Object])?.first)
        XCTAssertEqual(row["status"] as? String, "failed")
        let pending = await rootPool.hasPending
        XCTAssertFalse(pending)
        await expectFailure {
            _ = try await rootPool.run("send_message", ["target": "missing", "message": "hi"])
        }
        let after = await budget.snapshot()
        XCTAssertEqual(after.spawnedAgents, 2)
        XCTAssertEqual(after.dispatchedTasks, 2)
        XCTAssertEqual(after.activeWorkers, 0)

        await budget.cancelAll()
        do {
            _ = try await rootPool.run("list_agents", [:])
            XCTFail("Expected CancellationError after budget.cancelAll()")
        } catch {
            XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)")
        }
        await rootPool.stopAll()
    }
}
