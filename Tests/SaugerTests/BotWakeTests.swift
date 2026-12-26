import Foundation
import XCTest
@testable import SaugerCore

final class BotWakeTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString)
    private let bot = BotIdentity(name:"排程助手")
    private let endpoint = "https://example.invalid/v1/responses"
    private let now = Date(timeIntervalSince1970:1_800_000_000)
    private var store: BotStore { BotStore(directory:directory) }
    private var queue: BotWake { BotWake(store:store) }

    override func setUpWithError() throws {
        try store.upsert(bot)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at:directory)
    }

    func testAutomaticIsScopedAndOrdered() throws {
        let later = try queue.enqueue(botID:bot.id,key:"later",kind:"schedule",prompt:"稍后",at:now.addingTimeInterval(10))
        let first = try queue.enqueue(botID:bot.id,key:"first",kind:"mail",prompt:"现在",at:now)
        XCTAssertFalse(try queue.automatic(botID:bot.id))
        XCTAssertNil(try queue.claim(botID:bot.id,project:"Repo",endpoint:endpoint,now:now))
        try queue.setAutomatic(true,botID:bot.id,project:"Repo",endpoint:endpoint)
        XCTAssertNil(try queue.claim(botID:bot.id,project:"Elsewhere",endpoint:endpoint,now:now))
        XCTAssertNil(try queue.claim(botID:bot.id,project:"Repo",endpoint:endpoint+"/other",now:now))
        let running = try XCTUnwrap(queue.claim(botID:bot.id,project:"Repo",endpoint:endpoint,now:now))
        XCTAssertEqual(running.id,first.id)
        XCTAssertEqual(running.status,.running)
        XCTAssertNil(try queue.claim(botID:bot.id,project:"Repo",endpoint:endpoint,now:now.addingTimeInterval(20)))
        try queue.finish(running,success:true,result:"done")
        XCTAssertNil(try queue.claim(botID:bot.id,project:"Repo",endpoint:endpoint,now:now))
        let second = try queue.claim(botID:bot.id,project:"Repo",endpoint:endpoint,now:now.addingTimeInterval(15))
        XCTAssertEqual(second?.id,later.id)
        XCTAssertEqual(try queue.list(botID:bot.id).first?.result,"done")
    }

    func testCrashRequiresReviewAndFencesStaleCallbacks() throws {
        let first = BotWake(store:store,process:"before")
        let second = BotWake(store:store,process:"after")
        let initial = try first.enqueue(botID:bot.id,key:"rerun",kind:"github",prompt:"查看构建",at:now)
        try first.setAutomatic(true,botID:bot.id,project:"Repo",endpoint:endpoint)
        let running = try XCTUnwrap(first.claim(initial,project:"Repo",endpoint:endpoint,now:now))
        XCTAssertEqual(try first.recoverInterrupted(),0)
        XCTAssertEqual(try second.recoverInterrupted(),1)
        XCTAssertEqual(try second.recoverInterrupted(),0)
        XCTAssertNil(try second.claim(botID:bot.id,project:"Repo",endpoint:endpoint,now:now))
        let interrupted = try XCTUnwrap(second.list(botID:bot.id).first)
        XCTAssertEqual(interrupted.status,.interrupted)
        try second.retry(interrupted,now:now)
        XCTAssertNil(try second.claim(initial,project:"Repo",endpoint:endpoint,now:now))
        let retry = try XCTUnwrap(second.claim(botID:bot.id,project:"Repo",endpoint:endpoint,now:now))
        XCTAssertEqual(retry.attempt,2)
        XCTAssertThrowsError(try first.finish(running,success:true,result:"stale"))
        try second.finish(retry,success:false,result:"network")
        XCTAssertThrowsError(try second.finish(retry,success:true,result:"duplicate"))
        XCTAssertThrowsError(try second.retry(interrupted))
        XCTAssertNil(try second.claim(botID:bot.id,project:"Repo",endpoint:endpoint,now:now))
        XCTAssertEqual(try second.list(botID:bot.id).first?.result,"network")
    }

    func testDeduplicationAndHistoryRemoval() throws {
        let other = BotIdentity(name:"同事")
        try store.upsert(other)
        let event = try queue.enqueue(botID:bot.id,key:"key",kind:"mail",prompt:"任务A")
        let another = try queue.enqueue(botID:other.id,key:"key",kind:"mail",prompt:"任务B")
        XCTAssertNotEqual(event.id,another.id)
        XCTAssertEqual(try queue.enqueue(botID:bot.id,key:"key",kind:"mail",prompt:"任务A").id,event.id)
        XCTAssertThrowsError(try queue.cancel(id:event.id,botID:other.id))
        try queue.cancel(id:event.id,botID:bot.id)
        try queue.clearHistory(botID:bot.id)
        XCTAssertEqual(try queue.enqueue(botID:bot.id,key:"key",kind:"mail",prompt:"任务A").id,event.id)
        XCTAssertTrue(try queue.list(botID:bot.id).isEmpty)
        XCTAssertEqual(try queue.list(botID:other.id).count,1)
        try queue.remove(botID:other.id)
        XCTAssertTrue(try queue.list(botID:other.id).isEmpty)
    }

    func testManualClaimCannotChangeTargetOrRunPausedBot() throws {
        let event = try queue.enqueue(botID:bot.id,key:"gh:42",kind:"github",prompt:"CI",at:now,
                                      project:"Repo",endpoint:endpoint)
        XCTAssertNil(try queue.claim(event,project:"Repo",endpoint:"https://different.invalid",now:now))
        XCTAssertNil(try queue.claim(event,project:"Other",endpoint:endpoint,now:now))
        XCTAssertNil(try queue.claim(event,project:"Repo",endpoint:endpoint,now:now.addingTimeInterval(-1)))
        var paused = bot
        paused.enabled = false
        try store.upsert(paused)
        XCTAssertNil(try queue.claim(event,project:"Repo",endpoint:endpoint,now:now))
        try store.upsert(bot)
        XCTAssertNotNil(try queue.claim(id:event.id,botID:bot.id,project:"Repo",endpoint:endpoint,now:now))
        XCTAssertThrowsError(try queue.cancel(id:event.id,botID:bot.id))
    }

    func testConcurrentDeliveryAndClaims() throws {
        let queue = self.queue, botID = bot.id, now = self.now, endpoint = self.endpoint
        try queue.setAutomatic(true,botID:botID,project:"Repo",endpoint:endpoint)
        DispatchQueue.concurrentPerform(iterations:12) { _ in
            do {
                try queue.enqueue(botID:botID,key:"same",kind:"mail",prompt:"查看收件箱",at:now)
                if let event = try queue.claim(botID:botID,project:"Repo",endpoint:endpoint,now:now) {
                    try queue.finish(event,success:true,result:"ok")
                }
            } catch { XCTFail(error.localizedDescription) }
        }
        let events = try queue.list(botID:botID)
        XCTAssertEqual(events.count,1)
        XCTAssertEqual(events.first?.attempt,1)
        XCTAssertEqual(events.first?.status,.succeeded)
        try queue.clearHistory(botID:botID)
        let receipt = try queue.enqueue(botID:botID,key:"same",kind:"mail",prompt:"查看收件箱",at:now)
        XCTAssertEqual(receipt.status,.succeeded)
        XCTAssertTrue(receipt.prompt.isEmpty)
        XCTAssertNil(try queue.claim(botID:botID,project:"Repo",endpoint:endpoint,now:now))
    }

    func testCompletionNotificationOnlyAfterCommit() throws {
        let completed = expectation(description:"completed event persisted")
        let queue = self.queue, botID = bot.id
        let token = NotificationCenter.default.addObserver(forName:.botWakeChanged,object:nil,queue:nil) { note in
            guard note.object as? String == botID else { return }
            XCTAssertNil(note.userInfo)
            if let saved = try? queue.list(botID:botID).first, saved.status == .succeeded {
                XCTAssertEqual(saved.result,"完成")
                completed.fulfill()
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        let event = try queue.enqueue(botID:botID,key:"notice",kind:"worker",prompt:"查看任务")
        let running = try XCTUnwrap(queue.claim(event,project:"Repo",endpoint:endpoint))
        try queue.finish(running,success:true,result:"完成")
        _ = try queue.enqueue(botID:botID,key:"notice",kind:"worker",prompt:"查看任务")
        wait(for:[completed],timeout:1)
    }

    func testRejectBadInputs() throws {
        XCTAssertThrowsError(try queue.enqueue(botID:bot.id,key:"",kind:"mail",prompt:"x"))
        XCTAssertThrowsError(try queue.enqueue(botID:bot.id,key:"mail",kind:"mail",prompt:String(repeating:"x",count:16385)))
        XCTAssertThrowsError(try queue.enqueue(botID:bot.id,key:"file",kind:"mail",prompt:"x",project:"../other"))
        XCTAssertThrowsError(try queue.enqueue(botID:bot.id,key:"url",kind:"mail",prompt:"x",endpoint:"https://owner:password@example.invalid"))
        XCTAssertThrowsError(try queue.setAutomatic(true,botID:bot.id))
        XCTAssertTrue(try queue.list(botID:bot.id).isEmpty)
    }
}
