import Foundation
import XCTest
@testable import SaugerCore

private actor PolicyBox {
    var value: WorkerApprovals.Policy
    init(_ value: WorkerApprovals.Policy) { self.value = value }
    func set(_ value: WorkerApprovals.Policy) { self.value = value }
    func get() -> WorkerApprovals.Policy { value }
}

private actor ReviewStub {
    private(set) var received = [Review]()
    private var answer: String?
    private var gates = [UUID: CheckedContinuation<Void, Never>]()
    private var hold = false

    func configure(hold: Bool, answer: String?) {
        self.hold = hold
        self.answer = answer
    }

    func release() {
        hold = false
        let pending = gates.values
        gates.removeAll()
        for gate in pending {
            gate.resume()
        }
    }

    func review(_ item: Review) async -> String? {
        received.append(item)
        if hold {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if Task.isCancelled {
                        continuation.resume()
                        return
                    }
                    gates[id] = continuation
                }
            } onCancel: {
                Task { await self.cancelGate(id) }
            }
            if Task.isCancelled { return nil }
        }
        return answer
    }

    private func cancelGate(_ id: UUID) {
        gates.removeValue(forKey: id)?.resume()
    }

    func count() -> Int { received.count }
}

final class WorkerApprovalsTests: XCTestCase {
    private func waitUntil(
        timeoutMs: Int = 2000,
        _ predicate: @escaping () async -> Bool
    ) async throws {
        let attempts = max(1, timeoutMs / 10)
        for _ in 0..<attempts {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for condition")
    }

    private func expectFailure(
        _ approvals: WorkerApprovals,
        _ tool: String,
        _ args: Object,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await approvals.run(tool, args)
            XCTFail("Expected Failure for \(tool)", file: file, line: line)
        } catch {
            XCTAssertTrue(error is Failure, "Expected Failure, got \(error)", file: file, line: line)
        }
    }

    private func permissivePolicy(
        coordinatorApprovalEnabled: Bool = true,
        parentScopes: Set<WorkerApprovals.Scope> = [.read, .write, .execute],
        delegatedScopes: Set<WorkerApprovals.Scope> = WorkerApprovals.delegableScopes
    ) -> WorkerApprovals.Policy {
        WorkerApprovals.Policy(
            coordinatorApprovalEnabled: coordinatorApprovalEnabled,
            parentScopes: parentScopes,
            parentCanDelegate: true,
            parentReadOnly: false,
            parentIsolated: false,
            delegatedScopes: delegatedScopes
        )
    }

    private func sampleRequest(
        project: String = "Sauger",
        kind: WorkerApprovals.Kind = .merge,
        target: String = "Sources/A.swift",
        reason: String = "合并已审阅的修改",
        detail: String = "修改 · Sources/A.swift",
        requiredScopes: Set<WorkerApprovals.Scope> = [],
        workerScopes: Set<WorkerApprovals.Scope> = [.read, .write, .execute],
        crossProject: Bool = false
    ) -> WorkerApprovals.Request {
        WorkerApprovals.Request(
            project: project,
            workerName: "worker-1",
            workerID: "id-1",
            kind: kind,
            title: "合并子代理 worker-1 的修改",
            target: target,
            reason: reason,
            detail: detail,
            requiredScopes: requiredScopes,
            workerScopes: workerScopes,
            crossProject: crossProject
        )
    }

    func testSpecsValidityAndDefaultPolicyIsFailClosed() throws {
        XCTAssertEqual(WorkerApprovals.specs.count, 3)
        XCTAssertEqual(
            Set(WorkerApprovals.specs.compactMap { $0["name"] as? String }),
            WorkerApprovals.names
        )
        XCTAssertEqual(WorkerApprovals.names, ["worker_approvals", "worker_approve", "worker_deny"])
        XCTAssertTrue(JSONSerialization.isValidJSONObject(WorkerApprovals.specs))
        for toolName in ["worker_approve", "worker_deny"] {
            let spec = WorkerApprovals.specs.first { $0["name"] as? String == toolName }
            let params = spec?["parameters"] as? Object
            XCTAssertEqual(params?["required"] as? [String], ["reason", "request_id", "target"])
        }

        let defaultPolicy = WorkerApprovals.Policy()
        XCTAssertFalse(defaultPolicy.coordinatorApprovalEnabled)
        XCTAssertTrue(defaultPolicy.parentScopes.isEmpty)
        XCTAssertFalse(defaultPolicy.parentCanDelegate)
        XCTAssertTrue(defaultPolicy.parentReadOnly)
        XCTAssertTrue(defaultPolicy.parentIsolated)

        let readOnlyBot = WorkerApprovals.Policy.from(
            coordinatorApprovalEnabled: true,
            parentReadOnly: false,
            parentIsolated: false,
            parentCanDelegate: true,
            parentCanWrite: true,
            parentCanExecute: true,
            botPolicy: BotPolicy(mode: .readOnly, canDelegate: true)
        )
        XCTAssertFalse(readOnlyBot.coordinatorApprovalEnabled)
        XCTAssertEqual(readOnlyBot.parentScopes, [.read])

        let reviewBot = WorkerApprovals.Policy.from(
            coordinatorApprovalEnabled: true,
            parentReadOnly: false,
            parentIsolated: false,
            parentCanDelegate: true,
            parentCanWrite: true,
            parentCanExecute: true,
            botPolicy: BotPolicy(mode: .review, canDelegate: true)
        )
        XCTAssertFalse(reviewBot.coordinatorApprovalEnabled)
        XCTAssertEqual(reviewBot.parentScopes, [.read, .write, .execute])

        let fullBot = WorkerApprovals.Policy.from(
            coordinatorApprovalEnabled: true,
            parentReadOnly: false,
            parentIsolated: false,
            parentCanDelegate: true,
            parentCanWrite: true,
            parentCanExecute: true,
            botPolicy: BotPolicy(mode: .fullAccess, canDelegate: true),
            delegatedScopes: [.read, .write, .network, .crossProject]
        )
        XCTAssertTrue(fullBot.coordinatorApprovalEnabled)
        XCTAssertEqual(fullBot.delegatedScopes, [.read, .write])
    }

    func testCoordinatorApprovalRequiresExplicitSettingAndMatchesTargetAndReason() async throws {
        let policy = PolicyBox(permissivePolicy(coordinatorApprovalEnabled: false))
        let review = ReviewStub()
        await review.configure(hold: true, answer: "ok")
        let approvals = try WorkerApprovals(
            project: "Sauger",
            fallbackDelay: .milliseconds(500),
            policy: { await policy.get() },
            review: { await review.review($0) }
        )

        let pendingTask = Task { try await approvals.request(sampleRequest()) }
        try await waitUntil { await review.count() == 1 }

        let list = try object(await approvals.run("worker_approvals", [:]))
        let rows = try XCTUnwrap(list["approvals"] as? [Object])
        XCTAssertEqual(rows.count, 1)
        let id = try XCTUnwrap(rows[0]["request_id"] as? String)
        XCTAssertEqual(rows[0]["coordinator_approvable"] as? Bool, false)
        XCTAssertEqual(rows[0]["user_review_started"] as? Bool, true)

        await expectFailure(approvals, "worker_approve", [
            "request_id": id,
            "target": "Sources/A.swift",
            "reason": "尝试在未开启设置时批准"
        ])
        await expectFailure(approvals, "worker_approve", [
            "request_id": id,
            "target": "Sources/OTHER.swift",
            "reason": "错误目标"
        ])

        await policy.set(permissivePolicy(coordinatorApprovalEnabled: true))
        let approvedJSON = try object(await approvals.run("worker_approve", [
            "request_id": id,
            "target": "Sources/A.swift",
            "reason": "差异已核对且在授权范围内"
        ]))
        XCTAssertEqual(approvedJSON["decision"] as? String, "approved")
        XCTAssertEqual(approvedJSON["resolved_by"] as? String, "coordinator")

        let decision = try await pendingTask.value
        XCTAssertTrue(decision.isApproved)
        XCTAssertEqual(decision.resolvedBy, .coordinator)
        XCTAssertEqual(decision.target, "Sources/A.swift")
        XCTAssertEqual(decision.reason, "差异已核对且在授权范围内")

        await expectFailure(approvals, "worker_deny", [
            "request_id": id,
            "target": "Sources/A.swift",
            "reason": "晚到的拒绝"
        ])
        await approvals.close()
    }

    func testBlocksPrivilegeEscalationAndUnattendedCrossProjectApproval() async throws {
        let policy = PolicyBox(permissivePolicy(
            coordinatorApprovalEnabled: true,
            parentScopes: [.read, .write, .execute, .network, .crossProject],
            delegatedScopes: Set(WorkerApprovals.Scope.allCases)
        ))
        let review = ReviewStub()
        await review.configure(hold: true, answer: "用户同意")
        let approvals = try WorkerApprovals(
            project: "Sauger",
            fallbackDelay: .seconds(5),
            policy: { await policy.get() },
            review: { await review.review($0) }
        )

        // Read-only worker attempting write escalation is denied immediately.
        let escalated = try await approvals.request(sampleRequest(workerScopes: [.read]))
        XCTAssertFalse(escalated.isApproved)
        XCTAssertEqual(escalated.resolvedBy, .policy)
        let reviewCountAfterEscalation = await review.count()
        XCTAssertEqual(reviewCountAfterEscalation, 0)

        // Non-delegable scope (network) cannot be approved by coordinator.
        let netTask = Task {
            try await approvals.request(sampleRequest(
                kind: .network,
                target: "https://example.invalid",
                workerScopes: [.read, .network]
            ))
        }
        try await waitUntil { await review.count() == 1 }
        let netList = try object(await approvals.run("worker_approvals", [:]))
        let netID = try XCTUnwrap((netList["approvals"] as? [Object])?.first?["request_id"] as? String)
        await expectFailure(approvals, "worker_approve", [
            "request_id": netID,
            "target": "https://example.invalid",
            "reason": "尝试代审联网"
        ])
        _ = try await approvals.run("worker_deny", [
            "request_id": netID,
            "target": "https://example.invalid",
            "reason": "拒绝联网"
        ])
        let netDecision = try await netTask.value
        XCTAssertFalse(netDecision.isApproved)
        XCTAssertEqual(netDecision.resolvedBy, .coordinator)

        // Cross-project (including case mismatch) never allows unattended coordinator approval.
        let crossTask = Task {
            try await approvals.request(sampleRequest(
                project: "sauger",
                target: "Other/File.swift"
            ))
        }
        try await waitUntil { await review.count() == 2 }
        let crossReview = await review.received.last
        XCTAssertTrue(crossReview?.title.contains("跨项目") == true)
        XCTAssertTrue(crossReview?.detail.contains("跨项目操作") == true)
        let crossList = try object(await approvals.run("worker_approvals", [:]))
        let crossID = try XCTUnwrap((crossList["approvals"] as? [Object])?.first?["request_id"] as? String)
        await expectFailure(approvals, "worker_approve", [
            "request_id": crossID,
            "target": "Other/File.swift",
            "reason": "尝试跨项目代审"
        ])
        await review.release()
        let crossDecision = try await crossTask.value
        XCTAssertTrue(crossDecision.isApproved)
        XCTAssertEqual(crossDecision.resolvedBy, .user)
        XCTAssertTrue(crossDecision.crossProject)

        // Parent losing write scope causes immediate denial.
        await policy.set(permissivePolicy(coordinatorApprovalEnabled: true, parentScopes: [.read]))
        let missingParent = try await approvals.request(sampleRequest(target: "Sources/B.swift"))
        XCTAssertFalse(missingParent.isApproved)
        XCTAssertEqual(missingParent.resolvedBy, .policy)
        await approvals.close()
    }

    func testBlockedCoordinatorTriggersImmediateFallbackAndUserWinsRace() async throws {
        let policy = PolicyBox(permissivePolicy(coordinatorApprovalEnabled: true))
        let review = ReviewStub()
        await review.configure(hold: true, answer: "用户先拒绝")
        let approvals = try WorkerApprovals(
            project: "Sauger",
            fallbackDelay: .seconds(30),
            policy: { await policy.get() },
            review: { await review.review($0) }
        )

        let task = Task { try await approvals.request(sampleRequest()) }
        try await waitUntil { await approvals.pendingCount == 1 }
        let beforeBlock = await review.count()
        XCTAssertEqual(beforeBlock, 0)

        await approvals.setCoordinatorBlocked(true)
        try await waitUntil { await review.count() == 1 }

        let list = try object(await approvals.run("worker_approvals", [:]))
        let id = try XCTUnwrap((list["approvals"] as? [Object])?.first?["request_id"] as? String)

        await review.configure(hold: false, answer: nil)
        await review.release()
        let decision = try await task.value
        XCTAssertFalse(decision.isApproved)
        XCTAssertEqual(decision.resolvedBy, .user)

        await expectFailure(approvals, "worker_approve", [
            "request_id": id,
            "target": "Sources/A.swift",
            "reason": "晚到的批准"
        ])
        await approvals.close()
    }

    func testUserApprovalRevalidatesLivePolicyAndRejectsDowngrade() async throws {
        let policy = PolicyBox(permissivePolicy(coordinatorApprovalEnabled: false))
        let review = ReviewStub()
        await review.configure(hold: true, answer: "用户批准")
        let approvals = try WorkerApprovals(
            project: "Sauger",
            fallbackDelay: .zero,
            policy: { await policy.get() },
            review: { await review.review($0) }
        )

        let task = Task { try await approvals.request(sampleRequest(target: "Sources/Downgrade.swift")) }
        try await waitUntil { await review.count() == 1 }

        await policy.set(permissivePolicy(coordinatorApprovalEnabled: false, parentScopes: [.read]))
        await review.release()

        let decision = try await task.value
        XCTAssertFalse(decision.isApproved)
        XCTAssertEqual(decision.resolvedBy, .policy)
        XCTAssertTrue(decision.reason.contains("权限已变化"))
        await approvals.close()
    }

    func testCancellationAndCloseCancelPendingReview() async throws {
        let policy = PolicyBox(permissivePolicy(coordinatorApprovalEnabled: true))
        let review = ReviewStub()
        await review.configure(hold: true, answer: "允许")
        let approvals = try WorkerApprovals(
            project: "Sauger",
            fallbackDelay: .zero,
            policy: { await policy.get() },
            review: { await review.review($0) }
        )

        let cancelledTask = Task { try await approvals.request(sampleRequest(target: "Sources/Cancel.swift")) }
        try await waitUntil { await review.count() == 1 }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
        }

        let closingTask = Task { try await approvals.request(sampleRequest(target: "Sources/Close.swift")) }
        try await waitUntil { await review.count() == 2 }
        await approvals.close()
        do {
            _ = try await closingTask.value
            XCTFail("Expected CancellationError on close")
        } catch is CancellationError {
        }
        await expectFailure(approvals, "worker_approvals", [:])
    }

    func testMergeRequestHelperAndValidationRejectBadFields() async throws {
        let worker = AgentPool.Request(
            id: "w-1",
            taskName: "editor",
            message: "edit",
            model: nil,
            history: [],
            writable: true
        )
        let req = WorkerApprovals.mergeRequest(
            project: "Sauger",
            worker: worker,
            paths: Array(repeating: "Sources/VeryLongFileNameComponent.swift", count: 40),
            summary: "修改 · Sources/A.swift"
        )
        XCTAssertEqual(req.kind, .merge)
        XCTAssertEqual(req.workerScopes, [.read, .write, .execute])
        XCTAssertLessThanOrEqual(req.target.utf8.count, WorkerApprovals.maxTargetBytes)

        let policy = PolicyBox(permissivePolicy())
        let review = ReviewStub()
        let approvals = try WorkerApprovals(
            project: "Sauger",
            fallbackDelay: .zero,
            policy: { await policy.get() },
            review: { await review.review($0) }
        )
        do {
            _ = try await approvals.request(sampleRequest(target: "bad\u{202E}target"))
            XCTFail("Expected bidi target rejection")
        } catch {
            XCTAssertTrue(error is Failure)
        }
        do {
            _ = try await approvals.request(sampleRequest(reason: "   "))
            XCTFail("Expected empty reason rejection")
        } catch {
            XCTAssertTrue(error is Failure)
        }
        await approvals.close()
    }
}
