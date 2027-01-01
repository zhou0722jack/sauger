import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

/// Only the model responses are scripted. Dispatch, workspaces, merges and storage are real.
private actor BotScript: Transport {
    func send(_ request:URLRequest,delta:@escaping(String)->Void) async throws -> [Object] {
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? Object)
        let input = try XCTUnwrap(payload["input"] as? [Object])
        let tools = try XCTUnwrap(payload["tools"] as? [Object])
        let names = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertFalse(names.contains("spawn_agent") || names.contains("github_push") || names.contains("run_execute"))
        let prompt = input.last?["content"] as? String ?? ""
        if prompt.contains("write-source") {
            let patch = "*** Begin Patch\n*** Add File: answer.txt\n+42\n*** End Patch"
            return [["type":"function_call","call_id":"edit","name":"apply_patch","arguments":try json(["patch":patch])]]
        }
        if prompt.contains("check-source") {
            XCTAssertTrue(prompt.contains("worker finished"))
            return [["type":"function_call","call_id":"check","name":"read_file","arguments":try json(["path":"answer.txt"])]]
        }
        if input.last?["call_id"] as? String == "check" {
            XCTAssertTrue((input.last?["output"] as? String)?.contains("42") == true)
        }
        return [["type":"message","role":"assistant","content":[["type":"output_text","text":"worker finished"]]]]
    }
}

final class BotIntegrationTests: XCTestCase {
    func testRestrictedWorkerCannotUseHostGrantBeforeFeaturesAreAttached() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let root = base.appendingPathComponent("demo")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let store = BotStore(directory:base)
        let bot = BotIdentity(name:"Restricted")
        try store.upsert(bot)
        try BotGates.save(.init(mode:.review),botID:bot.id,store:store)
        let agent = Agent(connection:try Connection("https://example.invalid",model:"demo",key:"mock"),relay:BotScript())
        let runtime = try BotRuntime(bot:bot,agent:agent,root:root,store:store,documentsDirectory:base)
        var reviews = 0
        let captured = LocalTools(workspace:try Workspace(root),shell:Shell(root:root),review:{ item in
            XCTAssertFalse(item.needsText)
            reviews += 1
            return "拒绝"
        },emit:{_ in},fullAccess:{ true })
        let request = AgentPool.Request(id:"restricted",taskName:"writer",message:"write-source",
                                        model:nil,history:[],writable:true)
        do {
            _ = try await runtime.worker(request,parent:captured)
            XCTFail("The captured parent bypassed the Bot's review policy")
        } catch { XCTAssertTrue(error.localizedDescription.contains("未批准合并")) }
        XCTAssertEqual(reviews,1)
        XCTAssertThrowsError(try captured.workspace.read("answer.txt"))
    }

    func testFromPlanToMergedFileAndFollowUp() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let root = base.appendingPathComponent("demo")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let store = BotStore(directory:base)
        let bot = BotIdentity(name:"BotTest",purpose:"Verify changes")
        try store.upsert(bot)
        let config = try Connection("https://example.invalid",model:"demo",key:"mock")
        let agent = Agent(connection:config,relay:BotScript())
        let runtime = try BotRuntime(bot:bot,agent:agent,root:root,store:store,documentsDirectory:base)
        var parent = LocalTools(workspace:try Workspace(root),shell:Shell(root:root),review:{_ in
            XCTFail("Unexpected consent for an authorized Bot run or follow-up"); return nil
        },emit:{_ in},fullAccess:{ true })
        parent.features = try TurnTools(agent:agent,tools:parent,autonomous:true,botRuntime:runtime,memoryDirectory:base) {
            XCTFail("credential read"); return ""
        }
        let specs = try runtime.filter(TurnTools.specs(autonomous:true))
        let names = specs.compactMap { $0["name"] as? String }
        XCTAssertEqual(Set(names).count,names.count)
        XCTAssertTrue(names.contains("run_execute"))
        XCTAssertTrue(names.contains("bot_send"))
        XCTAssertFalse(names.contains("web_search"))
        let ledger = BotRuns(store:store)
        var run = BotRun(botID:bot.id,objective:"offline integration")
        let first = BotJob(title:"Source",spec:"write-source")
        try run.add(first)
        try run.add(BotJob(title:"Review",spec:"check-source",dependencies:[first.id]))
        _ = try ledger.create(run)
        _ = try await parent.run("run_execute",["run_id":run.id])
        let saved = try BotRuns(store:BotStore(directory:base)).load(run.id)
        XCTAssertEqual(saved.jobs.map(\.status),[.completed,.completed],saved.jobs.compactMap(\.result).joined())
        XCTAssertEqual(try parent.workspace.read("answer.txt"),"42\n")
        let records = try runtime.workers.list()
        XCTAssertEqual(records.count,2)
        let follow = try XCTUnwrap(records.first).followUp(message:"one more question")
        _ = try await runtime.worker(follow,parent:parent)
        XCTAssertEqual(try runtime.workers.list().first(where:{$0.id == follow.id})?.turns,2)
        try BotGates.save(BotPolicy(mode:.readOnly,canDelegate:false),botID:bot.id,store:store)
        XCTAssertThrowsError(try runtime.validate())
        let restricted = try BotRuntime(bot:bot,agent:agent,root:root,store:store,documentsDirectory:base)
        for tool in ["exec_command","apply_patch","spawn_agent","run_execute","task_create","bot_send"] {
            XCTAssertFalse(restricted.permits(tool))
        }
        try store.deleteBot(bot.id)
        XCTAssertTrue(try runtime.workers.list().isEmpty)
        XCTAssertThrowsError(try restricted.validate())
    }
}
