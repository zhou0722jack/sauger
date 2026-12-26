import XCTest
import Foundation
@testable import SaugerCore

final class BotIdentityTests: XCTestCase {
    func testStoreRetainsIdentityAndRejectsDuplicateName() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let store = BotStore(directory:root)
        var bot = BotIdentity(name:"Review")
        try store.upsert(bot)
        XCTAssertThrowsError(try store.upsert(BotIdentity(name:"review ")))
        XCTAssertEqual(try store.bots(),[bot])
        bot.enabled = false
        bot.name = "审核员"
        bot.purpose = "检查代码差异"
        try store.upsert(bot)
        let reopened = BotStore(directory:root)
        XCTAssertEqual(try reopened.bots(),[bot])
        try reopened.deleteBot(bot.id)
        XCTAssertTrue(try store.bots().isEmpty)
    }

    func testCreateEditPauseAndRoundTrip() throws {
        let initial = BotIdentity(name:" 帮手 ")
        XCTAssertNotNil(Foundation.UUID(uuidString:initial.id))
        XCTAssertEqual(initial.effort,.automatic)
        XCTAssertEqual(initial.model,"")
        XCTAssertTrue(initial.enabled)
        var draft = try initial.validated()
        XCTAssertEqual(draft.name,"帮手")
        draft.name = "前端"
        draft.avatar = "👩🏽‍💻"
        draft.model = "  org/coder  "
        draft.effort = .high
        draft.enabled = false
        draft.purpose = "  审查界面\n检查无障碍支持  "
        let updated = try draft.validated(among:[initial])
        XCTAssertEqual(updated.id,initial.id)
        XCTAssertEqual(updated.model,"org/coder")
        XCTAssertEqual(updated.purpose,"审查界面\n检查无障碍支持")
        let encoded = try JSONEncoder().encode(updated)
        let loaded = try JSONDecoder().decode(BotIdentity.self,from:encoded)
        XCTAssertEqual(loaded,updated)
        XCTAssertFalse(loaded.enabled)
    }

    func testRejectConflictingMentionsButAllowEditingSelf() throws {
        let bot = BotIdentity(name:"Builder")
        let conflicting = BotIdentity(name:" builder  ")
        XCTAssertNotEqual(bot.id,conflicting.id)
        XCTAssertThrowsError(try conflicting.validated(among:[bot]))
        var renamed = bot
        renamed.name = "BUILDER"
        XCTAssertNoThrow(try renamed.validated(among:[bot]))
        XCTAssertNoThrow(try BotIdentity(name:"Tester").validated(among:[bot]))
    }

    func testInvalidIdentityAndInputBoundaries() throws {
        for name in ["  ", "Alpha\nBeta", "my@bot", String(repeating:"A",count:49)] {
            XCTAssertThrowsError(try BotIdentity(name:name).validated())
        }
        for avatar in ["", "ABC", "🤖🤖", "4"] {
            XCTAssertThrowsError(try BotIdentity(name:"Test",avatar:avatar).validated())
        }
        for avatar in ["🤖","❤️","🇨🇳","🧑‍🔬"] {
            XCTAssertNoThrow(try BotIdentity(name:"Test",avatar:avatar).validated())
        }
        for model in ["demo\nmodel","https://service.invalid","model id"] {
            XCTAssertThrowsError(try BotIdentity(name:"Test",model:model).validated())
        }
        let limit = String(repeating:"a",count:BotIdentity.purposeLimit)
        XCTAssertNoThrow(try BotIdentity(name:"Test",purpose:limit).validated())
        XCTAssertThrowsError(try BotIdentity(name:"Test",purpose:limit+"字").validated())
        let bytes = try JSONEncoder().encode(BotIdentity(name:"Test"))
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with:bytes) as? [String:Any])
        fields["id"] = "../invalid"
        let item = try JSONDecoder().decode(BotIdentity.self,from:JSONSerialization.data(withJSONObject:fields))
        XCTAssertThrowsError(try item.validated())
    }
}
