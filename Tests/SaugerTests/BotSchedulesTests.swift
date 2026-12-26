import Foundation
import XCTest
@testable import SaugerCore

final class BotSchedulesTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let bot = BotIdentity(name:"自动化测试")
    private var store: BotStore { BotStore(directory:root) }
    private var time: Date { date("2026-01-02T01:00:00Z") } // Friday 09:00 in Hong Kong
    private func date(_ text:String) -> Date { ISO8601DateFormatter().date(from:text)! }

    override func setUpWithError() throws { try store.upsert(bot) }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at:root) }

    private func fixture() -> BotSchedule {
        var item = BotSchedule(botID:bot.id,project:"Sauger",endpoint:"https://example.org/v1/responses")
        item.title = "日程"
        item.prompt = "列出待办"
        item.zoneID = "Asia/Hong_Kong"
        return item
    }

    func testZoneAndStrictNextOccurrence() throws {
        var item = fixture()
        XCTAssertEqual(try item.next(after:time),date("2026-01-03T01:00:00Z"))
        XCTAssertEqual(try item.next(after:time.addingTimeInterval(-1)),time)
        item.frequency = .hourly
        XCTAssertEqual(try item.next(after:time),date("2026-01-02T02:00:00Z"))
        item.frequency = .weekdays
        XCTAssertEqual(try item.next(after:time),date("2026-01-05T01:00:00Z"))
        item.frequency = .weekly
        item.weekday = 6
        XCTAssertEqual(try item.next(after:time),date("2026-01-09T01:00:00Z"))
        item.zoneID = "invalid"
        XCTAssertThrowsError(try item.next(after:time))
    }

    func testDaylightTransitionsAndLeapDay() throws {
        var item = fixture()
        item.zoneID = "America/New_York"
        item.minute = 30
        item.hour = 2
        XCTAssertEqual(try item.next(after:date("2026-03-08T05:00:00Z")),date("2026-03-09T06:30:00Z"))
        item.hour = 1
        XCTAssertEqual(try item.next(after:date("2026-11-01T04:00:00Z")),date("2026-11-01T05:30:00Z"))
        XCTAssertEqual(try item.next(after:date("2026-11-01T05:30:00Z")),date("2026-11-02T06:30:00Z"))
        item.zoneID = "UTC"
        item.frequency = .cron
        item.expression = "0 9 29 2 *"
        XCTAssertEqual(try item.next(after:time),date("2028-02-29T09:00:00Z"))
    }

    func testRuleSubsets() throws {
        var item = fixture()
        item.frequency = .cron
        item.expression = "*/15 9-17 * * 1-5"
        XCTAssertEqual(try item.next(after:time),date("2026-01-02T01:15:00Z"))
        item.expression = "0 9 * * 0,7"
        XCTAssertEqual(try item.next(after:time),date("2026-01-04T01:00:00Z"))
        for spec in ["*/0 * * * *","0 24 * * *","0 9 31 2 *","* * * *","* * * * */-1","* * * * 6-3"] {
            item.expression = spec
            XCTAssertThrowsError(try item.next(after:time),spec)
        }
        item.frequency = .rrule
        item.expression = "RRULE:FREQ=WEEKLY;BYDAY=MO,WE;BYHOUR=10;BYMINUTE=5,35"
        XCTAssertEqual(try item.next(after:time),date("2026-01-05T02:05:00Z"))
        for spec in ["FREQ=DAILY;INTERVAL=2","FREQ=DAILY;COUNT=1","FREQ=WEEKLY","FREQ=HOURLY;BYMINUTE=*","FREQ=DAILY;BYDAY=XYZ"] {
            item.expression = spec
            XCTAssertThrowsError(try item.next(after:time),spec)
        }
    }

    func testCoalescingAndPersistentDeduplication() throws {
        let schedules = BotSchedules(store:store)
        let initial = try schedules.save(fixture(),now:time.addingTimeInterval(-60))
        XCTAssertEqual(try schedules.tick(botID:bot.id,now:time.addingTimeInterval(-1)),0)
        let later = date("2026-01-09T01:05:00Z")
        XCTAssertEqual(try schedules.tick(botID:bot.id,now:later),1)
        XCTAssertEqual(try BotSchedules(store:store).tick(botID:bot.id,now:later),0)
        let latest = try XCTUnwrap(schedules.list(botID:bot.id).first)
        XCTAssertEqual(latest.nextFire,date("2026-01-10T01:00:00Z"))
        XCTAssertThrowsError(try schedules.save(initial,now:later))
        // Simulate interruption between saving the event and saving nextFire.
        try store.save([initial],for:"schedules-"+bot.id)
        _ = try schedules.tick(botID:bot.id,now:later)
        let events = try BotWake(store:store).list(botID:bot.id)
        XCTAssertEqual(events.count,1)
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(event.project,initial.project)
        XCTAssertEqual(event.endpoint,initial.endpoint)
        XCTAssertEqual(event.prompt,initial.prompt)
        XCTAssertEqual(event.dueAt,time)
    }

    func testPauseResumeEditAndDelete() throws {
        let schedules = BotSchedules(store:store)
        var item = fixture()
        item.enabled = false
        item = try schedules.save(item,now:time)
        XCTAssertNil(item.nextFire)
        let later = date("2026-01-15T01:00:00Z")
        XCTAssertEqual(try schedules.tick(botID:bot.id,now:later),0)
        item.enabled = true
        item.prompt = "更新后的指令"
        item = try schedules.save(item,now:later)
        XCTAssertEqual(item.nextFire,date("2026-01-16T01:00:00Z"))
        var disabled = bot
        disabled.enabled = false
        try store.upsert(disabled)
        XCTAssertEqual(try schedules.tick(botID:bot.id,now:try XCTUnwrap(item.nextFire)),0)
        try schedules.remove(item)
        XCTAssertTrue(try schedules.list(botID:bot.id).isEmpty)
        XCTAssertThrowsError(try schedules.save(item,now:later))
    }
}
