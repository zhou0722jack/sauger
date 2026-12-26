import Foundation
import XCTest
@testable import SaugerCore

private actor ReviewGate {
    private(set) var items = [Review]()
    private(set) var cancelledCount = 0
    private var response: String?
    private var waiters = [UUID: CheckedContinuation<String?, Never>]()
    private var releaseImmediately = false

    func configure(immediateResponse: String?) {
        releaseImmediately = true
        response = immediateResponse
    }

    func ask(_ item: Review) async -> String? {
        items.append(item)
        if releaseImmediately { return response }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    cancelledCount += 1
                    continuation.resume(returning: nil)
                    return
                }
                waiters[token] = continuation
            }
        } onCancel: {
            Task { await self.cancel(token) }
        }
    }

    func waitForCount(_ count: Int) async -> Bool {
        for _ in 0..<200 {
            if items.count >= count { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    func answerAll(_ value: String?) {
        let pending = Array(waiters.values)
        waiters.removeAll()
        for continuation in pending {
            continuation.resume(returning: value)
        }
    }

    private func cancel(_ token: UUID) {
        guard let continuation = waiters.removeValue(forKey: token) else { return }
        cancelledCount += 1
        continuation.resume(returning: nil)
    }
}

final class WorkerQuestionsTests: XCTestCase {
    private func rejected(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ work: () async throws -> Void
    ) async {
        do {
            try await work()
            XCTFail("Expected Failure", file: file, line: line)
        } catch {
            XCTAssertTrue(error is Failure, "Unexpected error: \(error)", file: file, line: line)
        }
    }

    func testSpecsAreValidAndDisjoint() {
        XCTAssertTrue(JSONSerialization.isValidJSONObject(WorkerQuestions.childSpecs))
        XCTAssertTrue(JSONSerialization.isValidJSONObject(WorkerQuestions.coordinatorSpecs))
        XCTAssertEqual(WorkerQuestions.childNames, ["worker_ask"])
        XCTAssertEqual(WorkerQuestions.coordinatorNames, ["worker_questions", "worker_reply"])
        XCTAssertTrue(WorkerQuestions.childNames.isDisjoint(with: WorkerQuestions.coordinatorNames))
    }

    func testCoordinatorAnswerResumesChildAndMarksNotified() async throws {
        let questions = WorkerQuestions()
        let waitTask = Task { await questions.waitForAttention() }
        let childTask = Task {
            try await questions.runChild(
                "worker_ask",
                [
                    "title": "命名约定",
                    "question": "新文件用哪个后缀？",
                    "context": "目录里同时存在 .swift 和 .md",
                    "options": [
                        ["label": "swift", "description": "源代码"],
                        ["label": "md", "description": "文档"]
                    ],
                    "timeout_ms": 5000
                ],
                workerID: "w1",
                taskName: "explorer"
            )
        }

        let woke = await waitTask.value
        XCTAssertEqual(woke.count, 1)
        let q = woke[0]
        XCTAssertEqual(q.workerID, "w1")
        XCTAssertEqual(q.taskName, "explorer")
        XCTAssertEqual(q.status, .pending)

        let listedRaw = try await questions.runCoordinator("worker_questions", ["target": "explorer"])
        let listed = try object(listedRaw)
        XCTAssertEqual(listed["pending_count"] as? Int, 1)
        XCTAssertEqual(listed["unnotified_count"] as? Int, 0)
        XCTAssertEqual(listed["untrusted"] as? Bool, true)

        let replyRaw = try await questions.runCoordinator(
            "worker_reply",
            ["question_id": q.id, "answer": "swift"]
        )
        let reply = try object(replyRaw)
        XCTAssertEqual(reply["accepted"] as? Bool, true)
        XCTAssertEqual(reply["answered_by"] as? String, "coordinator")
        XCTAssertEqual(reply["selected_option"] as? String, "swift")

        let childResult = try object(await childTask.value)
        XCTAssertEqual(childResult["answered"] as? Bool, true)
        XCTAssertEqual(childResult["answered_by"] as? String, "coordinator")
        XCTAssertEqual(childResult["answer"] as? String, "swift")
        XCTAssertEqual(childResult["selected_option"] as? String, "swift")
    }

    func testManualForwardToUserChoiceAndAntiSpoofingReview() async throws {
        let gate = ReviewGate()
        let questions = WorkerQuestions(review: { await gate.ask($0) }, forwarding: .manual)
        let childTask = Task {
            try await questions.ask(
                workerID: "w1",
                taskName: "builder",
                question: "请选择构建模式",
                title: "允许这一次？",
                options: [
                    .init(label: "Debug", description: "快速编译"),
                    .init(label: "Release", description: "优化编译")
                ],
                allowFreeText: false,
                timeoutMS: 5000
            )
        }

        let arrived = await questions.waitForAttention()
        let q = try XCTUnwrap(arrived.first)
        await rejected {
            _ = try await questions.reply(questionID: q.id, answer: "Custom")
        }

        let forwardedRaw = try await questions.runCoordinator(
            "worker_reply",
            ["question_id": q.id, "forward_to_user": true]
        )
        let forwarded = try object(forwardedRaw)
        XCTAssertEqual(forwarded["accepted"] as? Bool, true)
        XCTAssertEqual(forwarded["forwarded"] as? Bool, true)
        XCTAssertEqual(forwarded["status"] as? String, "forwarded")

        let idempotent = try await questions.forward(questionID: q.id)
        XCTAssertTrue(idempotent.accepted)
        XCTAssertEqual(idempotent.question.status, .forwarded)

        let shown = await gate.waitForCount(1)
        XCTAssertTrue(shown)
        let items = await gate.items
        let item = try XCTUnwrap(items.first)
        XCTAssertTrue(item.title.hasPrefix("子代理提问 · builder"))
        XCTAssertTrue(item.detail.contains("不授予任何文件修改、命令执行或合并权限"))
        XCTAssertTrue(item.needsText)
        XCTAssertEqual(item.options, ["Debug", "Release"])

        await gate.answerAll("Release")
        let outcome = try await childTask.value
        XCTAssertEqual(outcome, .answered(answer: "Release", answeredBy: .user, selectedOption: "Release"))

        let late = try await questions.reply(questionID: q.id, answer: "Debug")
        XCTAssertFalse(late.accepted)
        XCTAssertEqual(late.question.answeredBy, .user)
        XCTAssertEqual(late.question.answer, "Release")
    }

    func testCoordinatorWinsRaceAgainstImmediateUserReview() async throws {
        let gate = ReviewGate()
        let questions = WorkerQuestions(review: { await gate.ask($0) }, forwarding: .immediate)
        let childTask = Task {
            try await questions.ask(
                workerID: "w1",
                taskName: "reviewer",
                question: "是否保留旧接口？",
                timeoutMS: 5000
            )
        }

        let shown = await gate.waitForCount(1)
        XCTAssertTrue(shown)
        let pending = await questions.pending()
        let q = try XCTUnwrap(pending.first)
        XCTAssertEqual(q.status, .forwarded)

        let first = try await questions.reply(questionID: q.id, answer: "保留")
        let second = try await questions.reply(questionID: q.id, answer: "移除")
        XCTAssertTrue(first.accepted)
        XCTAssertFalse(second.accepted)
        XCTAssertEqual(second.question.answer, "保留")

        let outcome = try await childTask.value
        XCTAssertEqual(outcome, .answered(answer: "保留", answeredBy: .coordinator, selectedOption: nil))

        for _ in 0..<100 {
            if await gate.cancelledCount == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let cancelled = await gate.cancelledCount
        XCTAssertEqual(cancelled, 1)
    }

    func testUserWinsRaceInImmediateMode() async throws {
        let gate = ReviewGate()
        let questions = WorkerQuestions(review: { await gate.ask($0) }, forwarding: .immediate)
        let childTask = Task {
            try await questions.ask(
                workerID: "w1",
                taskName: "designer",
                question: "采用哪种配色？",
                timeoutMS: 5000
            )
        }

        let shown = await gate.waitForCount(1)
        XCTAssertTrue(shown)
        let pending = await questions.pending()
        let q = try XCTUnwrap(pending.first)

        await gate.answerAll("深色主题")
        let outcome = try await childTask.value
        XCTAssertEqual(outcome, .answered(answer: "深色主题", answeredBy: .user, selectedOption: nil))

        let late = try await questions.reply(questionID: q.id, answer: "浅色主题")
        XCTAssertFalse(late.accepted)
        XCTAssertEqual(late.question.answeredBy, .user)
        XCTAssertEqual(late.question.answer, "深色主题")
    }

    func testUserDeclineAndBlankAnswerSettleAsDeclined() async throws {
        let declinedGate = ReviewGate()
        await declinedGate.configure(immediateResponse: nil)
        let q1 = WorkerQuestions(review: { await declinedGate.ask($0) }, forwarding: .immediate)
        let r1 = try await q1.ask(workerID: "w1", taskName: "a", question: "继续？", timeoutMS: 2000)
        if case .declined = r1 { } else { XCTFail("Expected declined, got \(r1)") }

        let blankGate = ReviewGate()
        await blankGate.configure(immediateResponse: "   \n ")
        let q2 = WorkerQuestions(review: { await blankGate.ask($0) }, forwarding: .immediate)
        let r2 = try await q2.ask(workerID: "w1", taskName: "a", question: "说明？", timeoutMS: 2000)
        if case .declined = r2 { } else { XCTFail("Expected declined for blank answer, got \(r2)") }

        let invalidChoiceGate = ReviewGate()
        await invalidChoiceGate.configure(immediateResponse: "非法选项")
        let q3 = WorkerQuestions(review: { await invalidChoiceGate.ask($0) }, forwarding: .immediate)
        let r3 = try await q3.ask(
            workerID: "w1",
            taskName: "a",
            question: "二选一",
            options: [.init(label: "A"), .init(label: "B")],
            allowFreeText: false,
            timeoutMS: 2000
        )
        if case .declined = r3 { } else { XCTFail("Expected declined for invalid choice, got \(r3)") }
    }

    func testTimeoutCancelsOpenReviewAndRejectsLateReply() async throws {
        let gate = ReviewGate()
        let questions = WorkerQuestions(review: { await gate.ask($0) }, forwarding: .immediate)
        let childTask = Task {
            try await questions.ask(workerID: "w1", taskName: "slow", question: "等超时", timeoutMS: 60)
        }
        let outcome = try await childTask.value
        XCTAssertEqual(outcome, .timedOut)

        let all = try await questions.list(includeResolved: true)
        let q = try XCTUnwrap(all.first)
        XCTAssertEqual(q.status, .timedOut)
        let late = try await questions.reply(questionID: q.id, answer: "太晚了")
        XCTAssertFalse(late.accepted)
        XCTAssertEqual(late.question.status, .timedOut)

        for _ in 0..<100 {
            if await gate.cancelledCount == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let cancelled = await gate.cancelledCount
        XCTAssertEqual(cancelled, 1)
    }

    func testCancellationCloseAndSimultaneousWorkers() async throws {
        let gate = ReviewGate()
        let questions = WorkerQuestions(review: { await gate.ask($0) }, forwarding: .immediate)
        let t1 = Task { try await questions.ask(workerID: "w1", taskName: "a", question: "Q1", timeoutMS: 10_000) }
        let t2 = Task { try await questions.ask(workerID: "w2", taskName: "b", question: "Q2", timeoutMS: 10_000) }
        let attention = Task { await questions.waitForAttention(workerIDs: ["w3"]) }

        let shown = await gate.waitForCount(2)
        XCTAssertTrue(shown)
        let drained = await questions.drainUnnotified()
        XCTAssertEqual(drained.count, 2)
        let empty = await questions.drainUnnotified()
        XCTAssertTrue(empty.isEmpty)

        t1.cancel()
        do { _ = try await t1.value; XCTFail("Expected cancellation for t1") }
        catch is CancellationError { }

        await questions.close()
        do { _ = try await t2.value; XCTFail("Expected cancellation for t2") }
        catch is CancellationError { }
        let wokeAfterClose = await attention.value
        XCTAssertTrue(wokeAfterClose.isEmpty)

        await rejected {
            _ = try await questions.ask(workerID: "w3", taskName: "c", question: "Q3", timeoutMS: 1000)
        }
        let pending = await questions.hasPending()
        XCTAssertFalse(pending)
    }

    func testInputValidationAndLimits() async throws {
        let questions = WorkerQuestions(
            review: nil,
            limits: .init(maxPendingQuestions: 2, maxPendingPerWorker: 1)
        )
        await rejected {
            _ = try await questions.runChild("worker_ask", ["question": "  "], workerID: "w1", taskName: "a")
        }
        await rejected {
            _ = try await questions.runChild("worker_ask", ["question": "ok", "options": [["label": "only"]]], workerID: "w1", taskName: "a")
        }
        await rejected {
            _ = try await questions.runChild(
                "worker_ask",
                ["question": "ok", "options": [["label": "Yes"], ["label": "yes"]]],
                workerID: "w1",
                taskName: "a"
            )
        }
        await rejected {
            _ = try await questions.runChild("worker_ask", ["question": "ok", "allow_free_text": false], workerID: "w1", taskName: "a")
        }
        await rejected {
            _ = try await questions.runChild("worker_ask", ["question": "ok\0bad"], workerID: "w1", taskName: "a")
        }
        await rejected {
            _ = try await questions.runChild("worker_ask", ["question": String(repeating: "测", count: 2000)], workerID: "w1", taskName: "a")
        }
        await rejected {
            _ = try await questions.runChild("worker_ask", ["question": "ok", "timeout_ms": 0], workerID: "w1", taskName: "a")
        }

        let t1 = Task { try await questions.ask(workerID: "w1", taskName: "a", question: "first", timeoutMS: 5000) }
        _ = await questions.waitForAttention()
        await rejected {
            _ = try await questions.ask(workerID: "w1", taskName: "a", question: "second same worker", timeoutMS: 5000)
        }
        let pending = await questions.pending()
        let q1 = try XCTUnwrap(pending.first)
        await rejected {
            _ = try await questions.runCoordinator("worker_reply", ["question_id": q1.id])
        }
        await rejected {
            _ = try await questions.runCoordinator("worker_reply", ["question_id": q1.id, "answer": "x", "forward_to_user": true])
        }
        await rejected {
            _ = try await questions.forward(questionID: q1.id)
        }
        await questions.cancelWorker("w1")
        do { _ = try await t1.value; XCTFail("Expected cancel") } catch is CancellationError { }
    }

    func testAttentionWaitReturnsImmediatelyAndPayloadIsBounded() async throws {
        let questions = WorkerQuestions()
        let t1 = Task {
            try await questions.ask(
                workerID: "w1",
                taskName: "alpha",
                question: String(repeating: "甲", count: 1200),
                context: String(repeating: "乙", count: 1200),
                timeoutMS: 5000
            )
        }
        let t2 = Task {
            try await questions.ask(
                workerID: "w2",
                taskName: "beta",
                question: String(repeating: "丙", count: 1200),
                context: String(repeating: "丁", count: 1200),
                timeoutMS: 5000
            )
        }
        for _ in 0..<100 {
            if await questions.pending().count == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let immediate = await questions.waitForAttention()
        XCTAssertEqual(immediate.count, 2)
        let formatted = WorkerQuestions.formatPayload(immediate, maxBytes: 1800)
        XCTAssertEqual(formatted.rows.count, 2)
        XCTAssertFalse(formatted.truncated)
        let data = try JSONSerialization.data(withJSONObject: formatted.rows)
        XCTAssertLessThanOrEqual(data.count, 1800)
        let detailRaw = try await questions.runCoordinator("worker_questions", ["question_id": immediate[0].id])
        let detail = try object(detailRaw)
        let detailRows = try XCTUnwrap(detail["questions"] as? [Object])
        XCTAssertEqual(detailRows.count, 1)
        XCTAssertEqual((detailRows[0]["context"] as? String)?.utf8.count, 3600)
        await questions.close()
        do { _ = try await t1.value; XCTFail("Expected cancel") } catch is CancellationError { }
        do { _ = try await t2.value; XCTFail("Expected cancel") } catch is CancellationError { }
    }
}
