import XCTest
@testable import SaugerCore

final class BotUpkeepTests: XCTestCase {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let bot = BotIdentity(name:"整理助手")
    private var store: BotStore { BotStore(directory:dir) }
    private var service: BotUpkeep {
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT:0)!
        return BotUpkeep(store:store,directory:dir,calendar:calendar)
    }
    private var docs: BotDocuments { get throws { try BotDocuments(botID:bot.id,directory:dir) } }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        try store.upsert(bot)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at:dir)
    }

    func testProposalUsesDoneTitlesOnlyAndUndoIsExact() throws {
        let original = "# 规则\r\n- 固定版本\r\n- 固定版本\r\n\r\n```\r\n- A\r\n- A\r\n```\r\n# 其他\r\n- 固定版本\r\n"
        let initial = try docs.save(soul:"保留人格",memory:original,replacing:docs.read())
        for title in ["测试列表","发布 IPA","发布 IPA","api_key=hide","更新文档","修复同步"] {
            try BotItems.create(BotItem(botID:bot.id,title:title,detail:"不要读取详情",status:.done),store:store)
        }
        try BotItems.create(BotItem(botID:bot.id,title:"尚未完成"),store:store)
        try BotItems.create(BotItem(botID:UUID().uuidString,title:"其他 Bot",status:.done),store:store)
        XCTAssertTrue(try service.generate(botID:bot.id))
        XCTAssertEqual(try docs.read(),initial)
        let review = try XCTUnwrap(service.overview(botID:bot.id).proposal)
        XCTAssertEqual(review.duplicates,1)
        XCTAssertEqual(review.additions,4)
        XCTAssertTrue(review.suggested.contains("## 已完成 · 构建与发布\r\n- 发布 IPA"))
        XCTAssertTrue(review.suggested.contains("- A\r\n- A"))
        XCTAssertEqual(review.suggested.components(separatedBy:"- 固定版本").count,3)
        for hidden in ["尚未完成","其他 Bot","不要读取详情","api_key"] {
            XCTAssertFalse(review.suggested.contains(hidden))
        }
        try service.approve(review,botID:bot.id,edited:review.suggested)
        XCTAssertEqual(try docs.read().memory,review.suggested)
        XCTAssertEqual(try docs.read().soul,initial.soul)
        XCTAssertTrue(try service.overview(botID:bot.id).canUndo)
        XCTAssertThrowsError(try service.approve(review,botID:bot.id,edited:review.suggested))
        try service.undo(botID:bot.id)
        XCTAssertEqual(try docs.read().memory,original)
        XCTAssertThrowsError(try service.undo(botID:bot.id))
    }

    func testManualDedupPreservesMultilineItemsThroughApprovalAndUndo() throws {
        let protected = "- A\r\n- B\r\n- A\r\n  - 子项\r\n- C\r\n- D\r\n- C\r\n\r\n  续行\r\n"
        let original = "- 普通\r\n- 普通\r\n" + protected
        let expected = "- 普通\r\n" + protected
        try docs.save(soul:"保持不变",memory:original,replacing:docs.read())
        XCTAssertTrue(try service.generate(botID:bot.id))
        let review = try XCTUnwrap(service.overview(botID:bot.id).proposal)
        XCTAssertEqual(review.duplicates,1)
        XCTAssertEqual(review.suggested,expected)
        try service.approve(review,botID:bot.id,edited:review.suggested)
        XCTAssertEqual(try docs.read().memory,expected)
        XCTAssertFalse(try service.generate(botID:bot.id))
        try service.undo(botID:bot.id)
        XCTAssertEqual(try docs.read().memory,original)
    }

    func testOnlySimpleItemsAreDeduplicated() {
        let prefix = "- A\n- B\n- A\n"
        for continuation in ["  text", "\t- child", "  1. ordered", "\n  > quote", " \n\n    code",
                             "lazy continuation", "#not-a-heading", "  ~~~\n  code\n  ~~~"] {
            let body = prefix + continuation
            let preview = BotUpkeep.chatPreview(body)
            XCTAssertEqual(preview.duplicates,0,continuation)
            XCTAssertEqual(preview.suggested,body,continuation)
        }
        for boundary in ["", "## Heading", "- C", "\nnew paragraph", "~~~\ncode\n~~~"] {
            let preview = BotUpkeep.chatPreview(prefix + boundary)
            XCTAssertEqual(preview.duplicates,1,boundary)
            XCTAssertEqual(preview.suggested,"- A\n- B\n" + boundary,boundary)
        }
    }

    func testStaleApprovalAndUndoDoNotOverwrite() throws {
        let item = try BotItems.create(BotItem(botID:bot.id,title:"更新主页",status:.done),store:store)
        try service.generate(botID:bot.id)
        let old = try XCTUnwrap(service.overview(botID:bot.id).proposal)
        _ = try BotItems.update(item,title:"更新说明",detail:"",store:store)
        XCTAssertTrue(try service.overview(botID:bot.id).stale)
        XCTAssertThrowsError(try service.approve(old,botID:bot.id,edited:old.suggested))
        try service.generate(botID:bot.id)
        let newer = try XCTUnwrap(service.overview(botID:bot.id).proposal)
        XCTAssertThrowsError(try service.discard(old,botID:bot.id))
        try docs.save(soul:"新职责",memory:"原文",replacing:docs.read())
        XCTAssertThrowsError(try service.approve(newer,botID:bot.id,edited:newer.suggested))
        try service.generate(botID:bot.id)
        let fresh = try XCTUnwrap(service.overview(botID:bot.id).proposal)
        try service.approve(fresh,botID:bot.id,edited:"审阅后写入")
        try docs.save(soul:"新职责",memory:"手工保存",replacing:docs.read())
        XCTAssertThrowsError(try service.undo(botID:bot.id))
        XCTAssertEqual(try docs.read().memory,"手工保存")
    }

    func testScheduleAndCatchUp() throws {
        let morning = Date(timeIntervalSince1970:0) // Thursday 00:00 UTC
        let due = morning.addingTimeInterval(3 * 3600)
        try BotItems.create(BotItem(botID:bot.id,title:"完成文档",status:.done),store:store)
        XCTAssertFalse(try service.tick(botID:bot.id,now:morning))
        try service.setFrequency(.daily,botID:bot.id,now:morning)
        XCTAssertEqual(try service.overview(botID:bot.id).next,due)
        XCTAssertFalse(try service.tick(botID:bot.id,now:morning))
        var disabled = bot
        disabled.enabled = false
        try store.upsert(disabled)
        XCTAssertFalse(try service.tick(botID:bot.id,now:due))
        try store.upsert(bot)
        let late = due.addingTimeInterval(3600 * 24 * 5)
        XCTAssertTrue(try service.tick(botID:bot.id,now:late))
        XCTAssertFalse(try service.tick(botID:bot.id,now:late))
        let status = try service.overview(botID:bot.id)
        XCTAssertEqual(status.next,late.addingTimeInterval(86400))
        try service.discard(XCTUnwrap(status.proposal),botID:bot.id)
        XCTAssertFalse(try service.generate(botID:bot.id,now:late))
        XCTAssertEqual(try docs.read().memory,"")
        try service.setFrequency(.weekly,botID:bot.id,now:morning)
        XCTAssertEqual(try service.overview(botID:bot.id).next,due.addingTimeInterval(4 * 86400))
        try service.setFrequency(.off,botID:bot.id,now:morning)
        XCTAssertNil(try service.overview(botID:bot.id).next)
    }

    func testLimitsNeverTruncateOriginal() throws {
        let full = String(repeating:"x",count:8192)
        try docs.save(soul:"",memory:full,replacing:docs.read())
        try BotItems.create(BotItem(botID:bot.id,title:"无法容纳",status:.done),store:store)
        try service.generate(botID:bot.id)
        let review = try XCTUnwrap(service.overview(botID:bot.id).proposal)
        XCTAssertEqual(review.suggested,full)
        XCTAssertEqual(review.skipped,1)
        XCTAssertThrowsError(try service.approve(review,botID:bot.id,edited:full+"x"))
        XCTAssertEqual(try docs.read().memory,full)
    }
}
