import Foundation
import XCTest
@testable import SaugerCore

final class BotItemsTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString)
    private let source = BotIdentity(name:"设计")
    private let recipient = BotIdentity(name:"开发")
    private var store: BotStore { BotStore(directory:root) }

    override func setUpWithError() throws {
        try store.upsert(source)
        try store.upsert(recipient)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at:root)
    }

    func testPersistSearchAndEdit() throws {
        let draft = BotItem(botID:source.id,title:"  Review UI ",detail:"重新排版",chatID:"Chat",runID:"Run")
        let item = try BotItems.create(draft,store:store)
        XCTAssertEqual(item.title,"Review UI")
        XCTAssertEqual(item.status,.planned)
        XCTAssertThrowsError(try BotItems.create(draft,store:store))
        let updated = try BotItems.update(item,title:"Test UI",detail:"确认布局",store:store)
        XCTAssertThrowsError(try BotItems.comment(item,text:"旧任务",store:store))
        let commented = try BotItems.comment(updated,text:"iPad 横屏验证",store:store)
        XCTAssertEqual(commented.revision,3)
        XCTAssertEqual(commented.events.map(\.kind),[.created,.edit,.comment])
        XCTAssertTrue(commented.matches("review"))
        XCTAssertTrue(commented.matches("布局"))
        XCTAssertTrue(commented.matches("ipad"))
        XCTAssertFalse(commented.matches("unrelated"))
        XCTAssertEqual(try BotItems.find(draft.id,store:store),commented)
    }

    func testAssignmentMovesOneCardAndRetainsLinks() throws {
        let item = try BotItems.create(BotItem(botID:source.id,title:"发布",chatID:"abc",runID:"def"),store:store)
        let mine = try BotItems.assign(item,to:nil,store:store)
        XCTAssertTrue(mine.assignedToMe)
        XCTAssertEqual(mine.botID,source.id)
        XCTAssertThrowsError(try BotItems.assign(mine,to:"missing",store:store))
        let disabled = BotIdentity(name:"已停用",enabled:false)
        try store.upsert(disabled)
        XCTAssertThrowsError(try BotItems.assign(mine,to:disabled.id,store:store))
        let result = try BotItems.assign(mine,to:recipient.id,store:store)
        XCTAssertFalse(result.assignedToMe)
        XCTAssertEqual(result.creatorID,source.id)
        XCTAssertEqual(result.chatID,"abc")
        XCTAssertEqual(result.runID,"def")
        XCTAssertEqual(result.events.count,3)
        XCTAssertEqual(result.status,item.status)
        XCTAssertEqual(try BotItems.list(botID:source.id,store:store),[])
        XCTAssertEqual(try BotItems.list(botID:recipient.id,store:store),[result])
        XCTAssertThrowsError(try BotItems.assign(mine,to:source.id,store:store))
        XCTAssertNil(result.linkedChatID)
        let linked = try BotItems.link(result,chatID:"new",store:store)
        XCTAssertEqual(linked.linkedChatID,"new")
        let returned = try BotItems.assign(linked,to:source.id,store:store)
        XCTAssertEqual(returned.linkedChatID,"abc")
    }

    func testStatusPreservesCancellation() throws {
        let item = try BotItems.create(BotItem(botID:source.id,title:"发布"),store:store)
        for status in [BotItem.Status.working,.waiting,.needsYou,.canceled] {
            let updated = try BotItems.setStatus(item.id,status:status,note:"检查进度",store:store)
            XCTAssertEqual(updated.status,status)
        }
        let canceled = try XCTUnwrap(BotItems.find(item.id,store:store))
        let late = try BotItems.setStatus(item.id,status:.done,store:store)
        XCTAssertEqual(late,canceled)
        let reopened = try BotItems.setStatus(item.id,status:.planned,revision:late.revision,store:store)
        let done = try BotItems.setStatus(item.id,status:.done,store:store)
        XCTAssertEqual(done.status,.done)
        XCTAssertThrowsError(try BotItems.setStatus(item.id,status:.working,revision:reopened.revision,store:store))
    }

    func testInvalidInputCannotOverwriteCard() throws {
        for name in [" ", "line\nbreak",String(repeating:"a",count:161)] {
            XCTAssertThrowsError(try BotItems.create(BotItem(botID:source.id,title:name),store:store))
        }
        let item = try BotItems.create(BotItem(botID:source.id,title:"保存"),store:store)
        XCTAssertThrowsError(try BotItems.comment(item,text:"  ",store:store))
        XCTAssertThrowsError(try BotItems.comment(item,text:String(repeating:"a",count:8193),store:store))
        XCTAssertThrowsError(try BotItems.update(item,title:"",detail:"丢弃",store:store))
        XCTAssertThrowsError(try BotItems.setStatus("missing",status:.done,store:store))
        XCTAssertEqual(try BotItems.find(item.id,store:store),item)
    }
}
