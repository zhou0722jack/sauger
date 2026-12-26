import Foundation
import XCTest
@testable import SaugerCore

private actor DAGProbe {
    var started = [String]()
    var finished = [String]()
    var active = 0
    var peak = 0
    var paused = true

    func release() { paused = false }

    func run(_ job: BotJob) async throws -> String {
        started.append(job.id)
        active += 1
        peak = max(peak,active)
        defer { active -= 1 }
        guard job.dependencies.allSatisfy(finished.contains) else { throw Failure("提前执行了后置任务") }
        while paused { try await Task.sleep(for:.milliseconds(10)) }
        finished.append(job.id)
        return job.title
    }
}

final class BotDAGTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var store: BotStore { BotStore(directory:root) }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath:root.path) {
            try FileManager.default.removeItem(at:root)
        }
    }

    private func group(_ jobs: [BotJob]) throws -> BotRun {
        var run = BotRun(botID:UUID().uuidString,objective:"测试调度")
        for job in jobs { try run.add(job) }
        return try BotRuns(store:store).create(run)
    }

    private func waitFor(_ probe:DAGProbe, count:Int) async throws {
        for _ in 0..<300 {
            if await probe.active >= count { return }
            try await Task.sleep(for:.milliseconds(10))
        }
        throw Failure("等待调度超时")
    }

    func testTopology() throws {
        try BotDAG.validate(["finish":["left","right"],"right":["start"],"left":["start"],"start":[]])
        for invalid in [["a":["a"]],["a":["b"],"b":["c"],"c":["a"]],["a":["missing"]],["a":[],"b":["a","a"]]] {
            XCTAssertThrowsError(try BotDAG.validate(invalid))
        }
    }

    func testForkJoinAndExclusiveRun() async throws {
        let children = (1...5).map { BotJob(title:"并发任务 \($0)",spec:"分析") }
        let final = BotJob(title:"总览",spec:"等待全部结果",dependencies:children.map(\.id))
        let run = try group(children + [final])
        let store = self.store
        let probe = DAGProbe()
        let owner = Task {
            try await BotDAG.execute(runID:run.id,limit:2,store:store) { job,_ in try await probe.run(job) }
        }
        defer { owner.cancel() }
        try await waitFor(probe,count:2)
        do {
            try await BotDAG.execute(runID:run.id,store:store) { _,_ in XCTFail("重复派发"); return "" }
            XCTFail("同一个任务组不应由两个执行器同时负责")
        } catch { XCTAssertTrue(error is Failure) }
        await probe.release()
        let settled = try await owner.value
        let peak = await probe.peak
        let started = await probe.started
        XCTAssertEqual(peak,2)
        XCTAssertEqual(started.last,final.id)
        XCTAssertEqual(Set(started).count,6)
        XCTAssertTrue(settled.jobs.allSatisfy { $0.status == .completed })
        let repeated = try await BotDAG.execute(runID:run.id,store:store) { _,_ in XCTFail("重放已完成任务"); return "" }
        XCTAssertEqual(repeated.dispatches.count,6)
    }

    func testFailuresBlockOnlyDependentJobsAndRetry() async throws {
        let bad = BotJob(title:"构建",spec:"执行")
        let child = BotJob(title:"测试",spec:"检查",dependencies:[bad.id])
        let independent = BotJob(title:"文档",spec:"读取")
        let run = try group([bad,child,independent])
        let result = try await BotDAG.execute(runID:run.id,store:store) { job,_ in
            if job.id == bad.id { throw Failure("构建失败") }
            XCTAssertEqual(job.id,independent.id)
            return "done"
        }
        XCTAssertEqual(result.jobs.map(\.status),[.failed,.blocked,.completed])
        try BotRuns(store:store).update(run.id) { try $0.retry(jobID:bad.id) }
        let completed = try await BotDAG.execute(runID:run.id,store:store) { job,attempt in
            XCTAssertNotEqual(job.id,independent.id)
            if job.id == bad.id { XCTAssertEqual(attempt.attempt,2) }
            return "ok"
        }
        XCTAssertTrue(completed.jobs.allSatisfy { $0.status == .completed })
        XCTAssertEqual(completed.dispatches.count,4)
    }

    func testCancellationLeavesQueuedWorkUndispatched() async throws {
        let run = try group([BotJob(title:"一",spec:"执行"),BotJob(title:"二",spec:"执行")])
        let probe = DAGProbe()
        let store = self.store
        let owner = Task {
            try await BotDAG.execute(runID:run.id,limit:1,store:store) { job,_ in try await probe.run(job) }
        }
        defer { owner.cancel() }
        try await waitFor(probe,count:1)
        owner.cancel()
        do { _ = try await owner.value; XCTFail("应报告取消") }
        catch { XCTAssertTrue(error is CancellationError) }
        let result = try BotRuns(store:store).load(run.id)
        XCTAssertEqual(result.dispatches.count,1)
        XCTAssertEqual(result.dispatches.first?.status,.cancelled)
        XCTAssertEqual(result.ready.count,1)
        XCTAssertFalse(result.jobs.contains { $0.activeDispatchID != nil })
    }
}
