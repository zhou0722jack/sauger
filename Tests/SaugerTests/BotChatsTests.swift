import XCTest
@testable import SaugerCore

final class BotChatsTests: XCTestCase {
    private let base = "Sauger\nhttps://example.org/v1/responses\nmodel-A"

    func testKeysDisambiguateBotProjectAndChatKind() {
        let task = BotChats.scope(base: base, botID: "A")
        XCTAssertNotEqual(task, base)
        XCTAssertNotEqual(task, BotChats.homeScope(base: base, botID: "A"))
        XCTAssertNotEqual(task, BotChats.scope(base: base, botID: "B"))
        XCTAssertNotEqual(task, BotChats.scope(base: base + "-other", botID: "A"))
        XCTAssertNotEqual(BotChats.scope(base: "b:c", botID: "a"), BotChats.scope(base: "c", botID: "a:b"))
        XCTAssertEqual(task, BotChats.scope(base: base, botID: "A"))
    }

    func testTaskNamesAreExplicitAndStable() throws {
        XCTAssertEqual(try BotChats.checkedTitle("  修复登录  "), "修复登录")
        for title in ["", " \n", "x\ny", "x\u{0}y", "主会话", "新会话", String(repeating: "测", count: 81)] {
            XCTAssertThrowsError(try BotChats.checkedTitle(title))
        }
    }

    #if canImport(SQLite3)
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testHomeSurvivesSwitchesAndRelaunch() throws {
        let home: String, task: String
        do {
            let db = try Journal(directory: directory)
            XCTAssertTrue(try BotChats.list(db, base: base, botID: "A").isEmpty)
            home = try BotChats.open(db, base: base, botID: "A").id
            try db.begin("主会话提问", id: home)
            try db.checkpoint([["role":"user","content":"主会话提问"]], id: home, finished: true, draft: "主草稿")
            task = try BotChats.create(db, base: base, botID: "A", title: "回归测试")
            let first = try BotChats.open(db, base: base, botID: "A", chatID: task)
            XCTAssertTrue(first.history.isEmpty)
            XCTAssertTrue(first.entries.isEmpty)
            try db.begin("修复测试", id: task)
            try db.checkpoint([["role":"user","content":"修复测试"]], id: task, finished: true, draft: "任务草稿")
        }
        let db = try Journal(directory: directory)
        let reopened = try BotChats.open(db, base: base, botID: "A")
        XCTAssertEqual(reopened.id, home)
        XCTAssertEqual(reopened.draft, "主草稿")
        XCTAssertEqual(reopened.entries.map(\.text), ["主会话提问"])
        XCTAssertEqual(try BotChats.open(db, base: base, botID: "A", chatID: home).id, home)
        let second = try BotChats.open(db, base: base, botID: "A", chatID: task)
        XCTAssertEqual(second.draft, "任务草稿")
        XCTAssertEqual(second.history.first?["content"] as? String, "修复测试")
        XCTAssertEqual(try BotChats.list(db, base: base, botID: "A").map(\.title), ["主会话","回归测试"])
        XCTAssertTrue(try db.list(scope: base).isEmpty)
    }

    func testScopeGuardsAndTaskManagement() throws {
        let db = try Journal(directory: directory)
        let id = try BotChats.create(db, base: base, botID: "A", title: "第一项")
        XCTAssertNil(try BotChats.home(db, base: base, botID: "A"))
        let other = try BotChats.create(db, base: base, botID: "A", title: "第二项")
        let main = try BotChats.open(db, base: base, botID: "A").id
        XCTAssertThrowsError(try BotChats.open(db, base: base, botID: "B", chatID: id))
        XCTAssertThrowsError(try BotChats.open(db, base: base + "B", botID: "A", chatID: main))
        XCTAssertThrowsError(try BotChats.update(db, base: base, botID: "B", chatID: id, change: .remove))
        XCTAssertThrowsError(try BotChats.update(db, base: base, botID: "A", chatID: main, change: .remove))
        try BotChats.update(db, base: base, botID: "A", chatID: id, change: .togglePin)
        try BotChats.update(db, base: base, botID: "A", chatID: id, change: .rename("修改标题"))
        XCTAssertEqual(try BotChats.list(db, base: base, botID: "A").map(\.title), ["主会话","修改标题","第二项"])
        try BotChats.update(db, base: base, botID: "A", chatID: other, change: .remove)
        XCTAssertThrowsError(try BotChats.open(db, base: base, botID: "A", chatID: other))
        XCTAssertEqual(try BotChats.list(db, base: base, botID: "A").map(\.id), [main,id])
    }

    func testListingDoesNotConsumePendingWork() throws {
        let db = try Journal(directory: directory)
        let task = try BotChats.create(db, base: base, botID: "A", title: "任务")
        try db.begin("尚未完成", id: task)
        _ = try BotChats.list(db, base: base, botID: "A")
        _ = try BotChats.open(db, base: base, botID: "A")
        let restored = try BotChats.open(db, base: base, botID: "A", chatID: task)
        XCTAssertTrue(restored.interrupted)
        XCTAssertEqual(restored.recovery?.prompt, "尚未完成")
    }
    #endif
}
