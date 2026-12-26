import XCTest
import Foundation
@testable import SaugerCore

final class BotRunsTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var ledger: BotRuns { BotRuns(store:BotStore(directory:folder)) }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath:folder.path) { try FileManager.default.removeItem(at:folder) }
    }

    func testReopenRecoveryAndLateReplies() throws {
        let first = BotJob(title:"生成",spec:"生成测试文件")
        let second = BotJob(title:"运行",spec:"检查",dependencies:[first.id])
        let run = try ledger.create(botID:"example",objective:"构建")
        try ledger.update(run.id) {
            try $0.add(first)
            try $0.add(second)
        }
        let attempt = try ledger.update(run.id) { try $0.dispatch(jobID:first.id,workerID:"worker") }
        XCTAssertThrowsError(try ledger.remove(run.id))
        XCTAssertThrowsError(try ledger.update(run.id) {
            try $0.finish(dispatchID:attempt.id,workerID:"another",success:true,result:"incorrect")
        })
        XCTAssertEqual(try ledger.load(run.id).jobs.first?.activeDispatchID,attempt.id)
        XCTAssertEqual(try ledger.update(run.id) { $0.recoverInterrupted() },1)
        XCTAssertEqual(try ledger.update(run.id) { $0.recoverInterrupted() },0)
        let lost = try ledger.load(run.id)
        XCTAssertEqual(lost.jobs.map(\.status),[.failed,.blocked])
        XCTAssertEqual(lost.dispatches.first?.status,.interrupted)
        XCTAssertNotNil(lost.dispatches.first?.finished)
        let retry = try ledger.update(run.id) {
            try $0.retry(jobID:first.id)
            return try $0.dispatch(jobID:first.id,workerID:"worker")
        }
        XCTAssertEqual(retry.attempt,2)
        XCTAssertNotEqual(retry.id,attempt.id)
        XCTAssertThrowsError(try ledger.update(run.id) {
            try $0.finish(dispatchID:attempt.id,workerID:"worker",success:true,result:"late")
        })
        try ledger.update(run.id) {
            try $0.finish(dispatchID:retry.id,workerID:"worker",success:true,result:"done")
        }
        let restored = try ledger.load(run.id)
        XCTAssertEqual(restored.jobs.map(\.status),[.completed,.ready])
        XCTAssertEqual(restored.dispatches.map(\.status),[.interrupted,.succeeded])
        XCTAssertEqual(try ledger.list(botID:"example"),[restored])
        XCTAssertTrue(try ledger.list(botID:"another").isEmpty)
    }

    func testTransactionalEditsAndExplicitHold() throws {
        let run = try ledger.create(botID:"bot",objective:"验证")
        let a = BotJob(title:"A",spec:"A")
        let b = BotJob(title:"B",spec:"B",dependencies:[a.id])
        XCTAssertThrowsError(try ledger.create(run))
        XCTAssertThrowsError(try ledger.update(run.id) { try $0.add(b) })
        XCTAssertThrowsError(try ledger.update(run.id) {
            try $0.add(a)
            try $0.add(a)
        })
        XCTAssertTrue(try ledger.load(run.id).jobs.isEmpty)
        try ledger.update(run.id) {
            try $0.add(a)
            try $0.add(b)
            try $0.block(jobID:b.id,reason:"manual review")
            let attempt = try $0.dispatch(jobID:a.id,workerID:"first")
            try $0.finish(dispatchID:attempt.id,workerID:"first",success:true,result:"ok")
        }
        let blocked = try ledger.load(run.id)
        XCTAssertEqual(blocked.jobs.last?.blockReason,"manual review")
        XCTAssertTrue(blocked.ready.isEmpty)
        XCTAssertThrowsError(try ledger.update(run.id) { try $0.dispatch(jobID:b.id,workerID:"second") })
        try ledger.update(run.id) { try $0.unblock(jobID:b.id) }
        XCTAssertEqual(try ledger.load(run.id).ready.map(\.id),[b.id])
    }

    func testCancellationAndRetryBudget() throws {
        var run = BotRun(botID:"demo",objective:"恢复")
        let task = BotJob(title:"Test",spec:"run")
        let other = BotJob(title:"Test",spec:"run")
        try run.add(task)
        try run.add(other)
        let first = try run.dispatch(jobID:other.id,workerID:"worker")
        XCTAssertThrowsError(try run.dispatch(jobID:task.id,workerID:"worker"))
        try run.cancel(jobID:other.id)
        XCTAssertEqual(run.dispatches.first?.status,.cancelled)
        XCTAssertThrowsError(try run.finish(dispatchID:first.id,workerID:"worker",success:true,result:"late"))
        XCTAssertThrowsError(try run.retry(jobID:other.id))
        for index in 1...BotRun.maxAttempts {
            if index > 1 { try run.retry(jobID:task.id) }
            let attempt = try run.dispatch(jobID:task.id,workerID:"worker")
            XCTAssertEqual(attempt.attempt,index)
            try run.finish(dispatchID:attempt.id,workerID:"worker",success:false,result:String(repeating:"中",count:33000))
            XCTAssertLessThanOrEqual(try XCTUnwrap(run.jobs.first?.result?.utf8.count),32768)
        }
        XCTAssertThrowsError(try run.retry(jobID:task.id))
        try ledger.create(run)
        XCTAssertEqual(try ledger.load(run.id),run)
        try ledger.remove(run.id)
        XCTAssertTrue(try ledger.list().isEmpty)
    }

    func testCorruptGraphRejectedBeforeMutation() throws {
        var run = BotRun(botID:"demo",objective:"执行")
        let first = BotJob(title:"first",spec:"one")
        try run.add(first)
        try run.add(BotJob(title:"second",spec:"two",dependencies:[first.id]))
        try ledger.create(run)
        let store = BotStore(directory:folder)
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with:JSONEncoder().encode(run)) as? [String:Any])
        var jobs = try XCTUnwrap(value["jobs"] as? [[String:Any]])
        jobs[1]["status"] = "ready"
        value["jobs"] = jobs
        let invalid = try JSONDecoder().decode(BotRun.self,from:JSONSerialization.data(withJSONObject:value))
        try store.save([invalid],for:"runs")
        XCTAssertThrowsError(try ledger.update(run.id) { _ in XCTFail("非法记录不能继续编辑") })
        XCTAssertEqual(try store.load("runs",as:[BotRun].self),[invalid])
    }
}
