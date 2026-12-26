import Foundation
import XCTest
@testable import SaugerCore

final class BotConnectorsTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let id = UUID().uuidString
    private var store: BotStore { BotStore(directory:root) }
    private var prefs: UserDefaults { UserDefaults(suiteName:id)! }

    override func tearDownWithError() throws {
        prefs.removePersistentDomain(forName:id)
        if FileManager.default.fileExists(atPath:root.path) { try FileManager.default.removeItem(at:root) }
    }

    func testBrowserFollowsWebConnectorAtDiscoveryAndUse() throws {
        let spec = Tools.function("browser_snapshot","Read the visible page")
        let access = BotConnectors(web:true)
        try access.save(botID:id,store:store)
        XCTAssertEqual(try BotConnectors.filter([spec],botID:id,store:store,defaults:prefs).count,1)
        try BotConnectors.authorize("browser_snapshot",[:],botID:id,store:store)
        try BotConnectors.clear(botID:id,store:store)
        XCTAssertTrue(try BotConnectors.filter([spec],botID:id,store:store,defaults:prefs).isEmpty)
        XCTAssertThrowsError(try BotConnectors.authorize("browser_click",[:],botID:id,store:store))
    }

    func testDisabledByDefaultAndPerBot() throws {
        let names = ["github_head","github_fetch","github_push","actions_runs","actions_dispatch",
                     "web_search","read_webpage","mcp_list_servers","mcp_call_tool","read_file"]
        let specs = names.map { ["name":$0] as Object }
        func visible(_ owner:String) throws -> [String] {
            try BotConnectors.filter(specs,botID:owner,store:store,defaults:prefs).compactMap { $0["name"] as? String }
        }
        XCTAssertEqual(try visible(id),["read_file"])
        for name in names.dropLast() {
            XCTAssertThrowsError(try BotConnectors.authorize(name,[:],botID:id,store:store,defaults:prefs))
        }
        try BotConnectors(github:true).save(botID:id,store:store)
        XCTAssertEqual(try visible(id),Array(names.prefix(5)) + ["read_file"])
        XCTAssertEqual(try visible(UUID().uuidString),["read_file"])
        try BotConnectors.authorize("github_push",[:],botID:id,store:store)
        try BotConnectors(web:true).save(botID:id,store:store)
        XCTAssertEqual(try visible(id),["web_search","read_webpage","read_file"])
        XCTAssertThrowsError(try BotConnectors.authorize("github_push",[:],botID:id,store:store))
        try BotConnectors.clear(botID:id,store:store)
        XCTAssertEqual(try visible(id),["read_file"])
    }

    func testDiscoveryExcludesOtherServersAndAddressChanges() async throws {
        let docs = try MCPServer(name:"docs",address:"https://demo.invalid/docs")
        let other = try MCPServer(name:"private",address:"https://demo.invalid/private")
        try MCPRegistry.save(docs,defaults:prefs)
        try MCPRegistry.save(other,defaults:prefs)
        var access = BotConnectors()
        try access.grant(docs)
        try access.save(botID:id,store:store)
        let listing = try await BotConnectors.runMCP("mcp_list_servers",[:],botID:id,review:{ _ in
            XCTFail("Discovery should be local"); return nil
        },store:store,defaults:prefs)
        XCTAssertEqual(try object(listing)["servers"] as? [String],["docs"])
        XCTAssertThrowsError(try BotConnectors.authorize("mcp_read_resource",["server":"private"],botID:id,store:store,defaults:prefs))
        try BotConnectors.authorize("mcp_list_tools",["server":"docs"],botID:id,store:store,defaults:prefs)
        try MCPRegistry.remove(docs,defaults:prefs)
        let replacement = try MCPServer(name:"docs",address:"https://demo.invalid/changed")
        try MCPRegistry.save(replacement,defaults:prefs)
        XCTAssertThrowsError(try BotConnectors.authorize("mcp_list_tools",["server":"docs"],botID:id,store:store,defaults:prefs))
        XCTAssertTrue(try BotConnectors.filter(MCPTools.definitions,botID:id,store:store,defaults:prefs).isEmpty)
    }

    func testRevocationWhileReviewIsOpenPreventsRequest() async throws {
        let docs = try MCPServer(name:"docs",address:"https://demo.invalid/docs")
        try MCPRegistry.save(docs,defaults:prefs)
        var access = BotConnectors()
        try access.grant(docs)
        try access.save(botID:id,store:store)
        do {
            _ = try await BotConnectors.runMCP("mcp_list_tools",["server":"docs"],botID:id,review:{ _ in
                do { try BotConnectors.clear(botID:self.id,store:self.store) }
                catch { XCTFail(error.localizedDescription); return nil }
                return "ok"
            },store:store,defaults:prefs)
            XCTFail("Unexpected grant")
        } catch { XCTAssertTrue(error.localizedDescription.contains("授权已改变")) }
        XCTAssertThrowsError(try access.save(botID:id,store:store,replacing:access))
    }

    func testDisabledServerAndDamagedStateFailClosed() throws {
        let docs = try MCPServer(name:"docs",address:"https://demo.invalid/docs",enabled:false)
        var access = BotConnectors()
        XCTAssertThrowsError(try access.grant(docs))
        try store.save("invalid",for:"connectors-"+id)
        XCTAssertThrowsError(try BotConnectors.authorize("web_search",[:],botID:id,store:store))
    }
}
