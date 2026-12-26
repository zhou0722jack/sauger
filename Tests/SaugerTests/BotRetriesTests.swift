import Foundation
import XCTest
@testable import SaugerCore

final class BotRetriesTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let bot = "retry-owner"
    private let endpoint = "https://example.invalid/v1/responses"
    private var store: BotStore { BotStore(directory:folder) }
    private var ledger: BotRuns { BotRuns(store:store) }
    private var service: BotRetries { BotRetries(botID:bot,store:store) }
    private var workers: BotWorkers { BotWorkers(botID:bot,project:"demo",endpoint:endpoint,store:store) }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath:folder.path) { try FileManager.default.removeItem(at:folder) }
    }

    private func fixture() throws -> (String,String) {
        let run = try ledger.create(botID:bot,objective:"构建")
        let job = BotJob(title:"编译",spec:"确认产物")
        try ledger.update(run.id) { try $0.add(job) }
        return (run.id,job.id)
    }

    private func fail(_ runID: String, _ jobID: String, worker: String = "test") throws {
        try ledger.update(runID) { run in
            let dispatch = try run.dispatch(jobID:jobID,workerID:worker)
            try run.finish(dispatchID:dispatch.id,workerID:worker,success:false,result:"failed")
        }
    }

    func testRetryLimitSurvivesReloadAndStaleApprovals() throws {
        let (run,job) = try fixture()
        try fail(run,job)
        let first = try service.preview(runID:run,jobID:job)
        XCTAssertTrue(first.summary.contains("编译"))
        XCTAssertFalse(first.exhausted)
        XCTAssertFalse(first.uncertain)
        XCTAssertTrue(try service.finishedRuns().isEmpty)
        let foreign = BotRetries(botID:"other",store:store)
        XCTAssertThrowsError(try foreign.preview(runID:run,jobID:job))
        XCTAssertThrowsError(try foreign.requeue(first))
        try service.requeue(first)
        XCTAssertEqual(try ledger.load(run).ready.map(\.id),[job])
        XCTAssertEqual(try ledger.load(run).dispatches.count,1)
        XCTAssertThrowsError(try service.requeue(first))
        try fail(run,job)
        XCTAssertThrowsError(try service.requeue(first))
        try service.requeue(service.preview(runID:run,jobID:job))
        try fail(run,job)
        let last = try XCTUnwrap(service.failures().first)
        XCTAssertTrue(last.exhausted)
        XCTAssertThrowsError(try service.requeue(last,checkedInterrupted:true))
        XCTAssertThrowsError(try ledger.update(run) { try $0.retry(jobID:job) })
        XCTAssertEqual(try ledger.load(run).dispatches.count,3)
    }

    func testInterruptedDispatchNeverAutoReplaysOrCleans() throws {
        let (run,job) = try fixture()
        try ledger.update(run) { try $0.dispatch(jobID:job,workerID:"lost") }
        XCTAssertTrue(try service.failures().isEmpty)
        XCTAssertThrowsError(try service.removeRun(ledger.load(run)))
        try ledger.update(run) { $0.recoverInterrupted() }
        let plan = try service.preview(runID:run,jobID:job)
        XCTAssertTrue(plan.uncertain)
        XCTAssertThrowsError(try service.requeue(plan))
        XCTAssertThrowsError(try service.removeRun(ledger.load(run)))
        XCTAssertTrue(try ledger.load(run).ready.isEmpty)
        try service.requeue(plan,checkedInterrupted:true)
        XCTAssertEqual(try ledger.load(run).dispatches.count,1)
        XCTAssertEqual(try ledger.load(run).ready.map(\.id),[job])
    }

    func testCleanupChecksTheReviewedRunAgain() throws {
        let (id,job) = try fixture()
        try ledger.update(id) { try $0.cancel(jobID:job) }
        let plan = try XCTUnwrap(service.finishedRuns().first)
        XCTAssertThrowsError(try BotRetries(botID:"foreign",store:store).removeRun(plan))
        let later = BotJob(title:"复核",spec:"检查改动")
        try ledger.update(id) { try $0.add(later) }
        XCTAssertThrowsError(try service.removeRun(plan))
        try ledger.update(id) { try $0.cancel(jobID:later.id) }
        XCTAssertThrowsError(try service.removeRun(plan))
        try service.removeRun(ledger.load(id))
        XCTAssertTrue(try ledger.list().isEmpty)
    }

    func testWorkerCleanupFencesScopesAttemptsAndUnresolvedWork() throws {
        let request = AgentPool.Request(id:"helper",taskName:"qa",message:"test",model:nil,history:[],writable:true)
        let live = try workers.begin(request,model:"test")
        XCTAssertThrowsError(try service.removeWorker(live,project:"demo",endpoint:endpoint))
        try workers.fail(live,error:Failure("failed"))
        let prior = try XCTUnwrap(service.finishedWorkers(project:"demo",endpoint:endpoint).first)
        XCTAssertThrowsError(try service.removeWorker(prior,project:"different",endpoint:endpoint))
        XCTAssertThrowsError(try service.removeWorker(prior,project:"demo",endpoint:"https://other.invalid"))
        let next = try workers.begin(prior.followUp(message:"again"),model:"test")
        try workers.finish(next,history:[["role":"assistant","content":"ok"]])
        XCTAssertThrowsError(try service.removeWorker(prior,project:"demo",endpoint:endpoint))
        let done = try XCTUnwrap(workers.list().first)
        let (run,job) = try fixture()
        try fail(run,job,worker:done.id)
        XCTAssertThrowsError(try service.removeWorker(done,project:"demo",endpoint:endpoint))
        try service.requeue(service.preview(runID:run,jobID:job))
        try ledger.update(run) { run in
            let attempt = try run.dispatch(jobID:job,workerID:"other")
            try run.finish(dispatchID:attempt.id,workerID:"other",success:true,result:"ok")
        }
        try service.removeWorker(done,project:"demo",endpoint:endpoint)
        XCTAssertTrue(try workers.list().isEmpty)
        let active = try workers.begin(request,model:"test")
        try workers.fail(active,error:CancellationError())
        XCTAssertTrue(try service.finishedWorkers(project:"demo",endpoint:endpoint).isEmpty)
        XCTAssertThrowsError(try service.removeWorker(XCTUnwrap(workers.list().first),project:"demo",endpoint:endpoint))
    }
}
