import Foundation
import XCTest
@testable import SaugerCore

final class BotMonitorTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let bot = BotIdentity(name:"CI")
    private let endpoint = "https://relay.invalid/v1/responses"
    private var store: BotStore { BotStore(directory:root) }
    private var config: BotMonitor.Settings {
        .init(repository:"example/project", project:"Demo", endpoint:endpoint,pushes:true)
    }
    private var start: Date { Date(timeIntervalSince1970:1_700_000_000) }

    override func setUpWithError() throws {
        try store.upsert(bot)
        try BotConnectors(github:true).save(botID:bot.id,store:store)
        try BotMonitor.enable(botID:bot.id,settings:config,store:store)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at:root)
    }

    private func runData(_ status:String,_ attempt:Int) -> Data {
        let sha = String(repeating:"d",count:40)
        return Data(#"{"workflow_runs":[{"id":21,"run_number":1,"run_attempt":\#(attempt),"name":"never send","head_branch":"sensitive","head_sha":"\#(sha)","created_at":"now","status":"\#(status)","conclusion":"failure","event":"push"}]}"#.utf8)
    }

    func testBaselineNewEventsAndReruns() async throws {
        var status = "in_progress", attempt = 1
        var events = [#"{"id":"9","type":"PushEvent"}"#]
        var calls = 0
        func check(_ seconds:Double) async throws -> Int {
            try await BotMonitor.tick(botID:bot.id,project:"Demo",endpoint:endpoint,store:store,
                now:start.addingTimeInterval(seconds),fetch:{ key,path in
                    calls += 1
                    XCTAssertEqual(key,"fixture")
                    if path == "/repos/example/project/events?per_page=100" {
                        return Data(("[" + events.joined(separator:",") + "]").utf8)
                    }
                    XCTAssertEqual(path,"/repos/example/project/actions/runs?per_page=30&page=1")
                    return self.runData(status,attempt)
                },token:{ "fixture" })
        }
        let initial = try await check(0)
        XCTAssertEqual(initial,0)
        status = "completed"
        events += [#"{"id":"10","type":"PushEvent","payload":{"content":"never send"}}"#,
                   #"{"id":"11","type":"IssuesEvent"}"#,
                   #"{"id":"10","type":"PushEvent"}"#]
        let early = try await check(120)
        XCTAssertEqual(early,0)
        XCTAssertEqual(calls,2)
        let changed = try await check(300)
        XCTAssertEqual(changed,2)
        let repeated = try await check(600)
        XCTAssertEqual(repeated,0)
        attempt = 2
        let rerun = try await check(900)
        XCTAssertEqual(rerun,1)
        let messages = try BotWake(store:store).list(botID:bot.id)
        XCTAssertEqual(messages.count,3)
        XCTAssertTrue(messages.allSatisfy { $0.project == "Demo" && $0.endpoint == endpoint })
        XCTAssertFalse(messages.contains { $0.prompt.contains("never send") || $0.prompt.contains("sensitive") })
    }

    func testNoAccessOutsideConfiguredScope() async throws {
        let invalid = BotMonitor.Settings(repository:"../demo",project:"Demo",endpoint:endpoint)
        XCTAssertThrowsError(try BotMonitor.enable(botID:bot.id,settings:invalid,store:store))
        func check(_ project:String,_ address:String) async throws {
            let count = try await BotMonitor.tick(botID:bot.id,project:project,endpoint:address,store:store,
                fetch:{ _,_ in XCTFail("unexpected network request"); return Data() },
                token:{ XCTFail("unexpected token request");return "" })
            XCTAssertEqual(count,0)
        }
        try await check("Other",endpoint)
        try await check("Demo","https://other.invalid/v1/responses")
        try BotConnectors().save(botID:bot.id,store:store)
        try await check("Demo",endpoint)
        XCTAssertThrowsError(try BotMonitor.enable(botID:bot.id,settings:config,store:store))
        try BotMonitor.disable(botID:bot.id,store:store)
        XCTAssertNil(try BotMonitor.load(botID:bot.id,store:store))
    }

    func testStopInFlightAndSanitizeFailure() async throws {
        do {
            _ = try await BotMonitor.tick(botID:bot.id,project:"Demo",endpoint:endpoint,store:store,
                fetch:{ _,_ in throw Failure("fake-token") },token:{ "fixture" })
            XCTFail("expected failure")
        } catch { XCTAssertFalse(error.localizedDescription.contains("fake-token")) }
        let result = try XCTUnwrap(BotMonitor.load(botID:bot.id,store:store))
        XCTAssertNil(result.lastSuccess)
        XCTAssertNotNil(result.issue)
        do {
            _ = try await BotMonitor.tick(botID:bot.id,project:"Demo",endpoint:endpoint,force:true,store:store,
                fetch:{ _,_ in
                    try BotMonitor.disable(botID:self.bot.id,store:self.store)
                    return self.runData("completed",1)
                },token:{ "fixture" })
            XCTFail("expected cancellation")
        } catch is CancellationError {}
        XCTAssertNil(try BotMonitor.load(botID:bot.id,store:store))
        XCTAssertTrue(try BotWake(store:store).list(botID:bot.id).isEmpty)
    }
}
