import Foundation
import XCTest
@testable import SaugerCore

final class BotGroupsTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let one = BotIdentity(name:"Ada")
    private let two = BotIdentity(name:"Ada Review")
    private let three = BotIdentity(name:"助理")
    private var store: BotStore { BotStore(directory:directory) }
    private var groups: BotGroups { BotGroups(project:"P",endpoint:"https://test.invalid/v1/responses",store:store) }

    override func setUpWithError() throws {
        for bot in [one,two,three] { try store.upsert(bot) }
    }
    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at:directory)
    }

    func testMentionsAreExplicitAndStable() throws {
        let bots = [one,two,three]
        XCTAssertEqual(try BotGroups.recipients(for:"问 @Ada Review，@助理。@ada review",members:bots),[two,three])
        XCTAssertEqual(try BotGroups.recipients(for:"note foo@example.org",members:bots),bots)
        XCTAssertThrowsError(try BotGroups.recipients(for:"@AdaMore",members:bots))
        XCTAssertThrowsError(try BotGroups.recipients(for:"@外人 你好",members:bots))
        var paused = two
        paused.enabled = false
        XCTAssertThrowsError(try BotGroups.recipients(for:"@Ada Review 请回复",members:[one,paused]))
        XCTAssertEqual(try BotGroups.recipients(for:"all",members:[one,paused]),[one])
    }

    func testIndependentRepliesAndPersistentHistory() throws {
        var room = try groups.save(nil,name:"Test",members:[one.id,two.id])
        let plan = try groups.prepare(room,text:"@Ada 单独问题")
        try groups.begin(plan)
        XCTAssertThrowsError(try groups.begin(plan))
        XCTAssertThrowsError(try groups.complete(plan,memberID:two.id,text:"wrong",cancelled:false))
        room = try groups.complete(plan,memberID:one.id,text:"第一条回答",cancelled:false)
        let broadcast = try groups.prepare(room,text:"继续")
        XCTAssertTrue(broadcast.prompt(for:one).contains("第一条回答"))
        XCTAssertFalse(broadcast.prompt(for:two).contains("单独问题"))
        try groups.begin(broadcast)
        try groups.complete(broadcast,memberID:two.id,text:"第二条回答",cancelled:false)
        try groups.complete(broadcast,memberID:one.id,text:nil,cancelled:false)
        room = try XCTUnwrap(groups.list().first)
        XCTAssertEqual(room.turns.last?.replies.map(\.status),[.failed,.answered])
        XCTAssertFalse(room.pending)
        XCTAssertThrowsError(try groups.complete(broadcast,memberID:two.id,text:"duplicate",cancelled:false))
        XCTAssertEqual(try groups.list().first?.turns.last?.replies.last?.text,"第二条回答")
    }

    func testRevalidateOnApprovalAndScope() throws {
        let room = try groups.save(nil,name:"Test",members:[one.id,two.id])
        let plan = try groups.prepare(room,text:"问题")
        let other = BotGroups(project:"P",endpoint:"https://other.invalid",store:store)
        XCTAssertTrue(try other.list().isEmpty)
        XCTAssertThrowsError(try other.prepare(room,text:"test"))
        XCTAssertThrowsError(try other.begin(plan))
        XCTAssertThrowsError(try other.remove(room))
        var renamed = two
        renamed.name = "reviewer"
        try store.upsert(renamed)
        XCTAssertThrowsError(try groups.begin(plan))
        let changed = try groups.save(room,name:"New",members:[one.id,three.id])
        XCTAssertThrowsError(try groups.remove(room))
        XCTAssertThrowsError(try groups.prepare(changed,text:"@reviewer hello"))
        try groups.remove(changed)
        XCTAssertTrue(try groups.list().isEmpty)
    }

    func testCancellationDoesNotReplayOrOverwriteCompletedReply() throws {
        let room = try groups.save(nil,name:"Test",members:[one.id,two.id])
        let plan = try groups.prepare(room,text:"分析代码")
        let pending = try groups.begin(plan)
        XCTAssertThrowsError(try groups.prepare(pending,text:"more"))
        XCTAssertThrowsError(try groups.remove(pending))
        try groups.complete(plan,memberID:one.id,text:"Done",cancelled:false)
        try groups.interrupt(room.id,turnID:plan.id)
        let saved = try XCTUnwrap(groups.list().first)
        XCTAssertEqual(saved.turns.first?.replies.map(\.status),[.answered,.interrupted])
        XCTAssertEqual(saved.turns.first?.replies.first?.text,"Done")
        XCTAssertThrowsError(try groups.complete(plan,memberID:two.id,text:"late",cancelled:false))
        XCTAssertThrowsError(try groups.begin(plan))
    }
}
