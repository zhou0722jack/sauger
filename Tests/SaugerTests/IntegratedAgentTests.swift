import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private actor DelegatingRelay: Transport {
    var models = Set<String>()
    var leadStep = 0
    var children = 0
    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? Object)
        let input = try XCTUnwrap(body["input"] as? [Object])
        let specs = try XCTUnwrap(body["tools"] as? [Object])
        let names = specs.compactMap { $0["name"] as? String }
        XCTAssertEqual(names.count,Set(names).count)
        XCTAssertEqual(request.url?.absoluteString,"https://demo.invalid/v1/responses")
        let model = try XCTUnwrap(body["model"] as? String)
        models.insert(model)
        func action(_ name:String, _ args:Object) throws -> Object {
            ["type":"function_call","name":name,"arguments":try json(args),"call_id":UUID().uuidString]
        }
        func reply(_ text:String) -> [Object] {
            [["role":"assistant","type":"message","content":[["type":"output_text","text":text]]]]
        }
        if model == "lead" {
            XCTAssertTrue(names.contains("spawn_agent"))
            XCTAssertTrue(names.contains("native_build"))
            XCTAssertTrue(names.contains("read_skill"))
            XCTAssertTrue(names.contains("propose_memory"))
            XCTAssertTrue(names.contains("read_webpage"))
            XCTAssertTrue((body["instructions"] as? String)?.contains("LOCAL_NOTE") == true)
            defer { leadStep += 1 }
            switch leadStep {
            case 0: return try ["alpha","beta"].map {
                try action("spawn_agent",["task_name":$0,"message":"Write \($0).txt","model":"specialist","writable":true])
            }
            case 1: return [try action("wait_agent",[:])]
            default:
                let reports = try object(XCTUnwrap(input.last?["output"] as? String))
                XCTAssertEqual(reports["pending"] as? Bool,false)
                XCTAssertEqual((reports["agents"] as? [Object])?.count,2)
                return reply("verified")
            }
        }
        // The first-level worker still has delegation depth, but cannot build or use network tools.
        XCTAssertTrue(names.contains("spawn_agent"))
        XCTAssertFalse(names.contains("native_build") || names.contains("web_search") || names.contains("github_push"))
        XCTAssertTrue(names.contains("apply_patch"))
        XCTAssertTrue(names.contains("exec_command"))
        XCTAssertFalse((body["instructions"] as? String)?.contains("LOCAL_NOTE") == true)
        let task = try XCTUnwrap(input.first?["content"] as? String)
        let file = task.contains("alpha") ? "alpha.txt" : "beta.txt"
        if input.count == 1 {
            children += 1
            return [try action("apply_patch",["patch":"*** Begin Patch\n*** Add File: \(file)\n+ok\n*** End Patch"])]
        }
        if input.count == 3 {
            XCTAssertTrue((input.last?["output"] as? String)?.contains(file) == true)
            return [try action("exec_command",["cmd":"test-python"])]
        }
        XCTAssertNotNil(input.last?["output"])
        return reply("done")
    }
}

final class IntegratedAgentTests: XCTestCase {
    func testDispatchReviewAndIsolatedMerge() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dir = base.appendingPathComponent("project")
        defer { try? FileManager.default.removeItem(at:base) }
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        let config = try Connection("https://demo.invalid",model:"lead",key:"demo")
        let memory = try ProjectMemory(root:dir,endpoint:config.endpoint,directory:base)
        var profile = try memory.load()
        profile.allowedModels = ["specialist"]
        profile.notes = "LOCAL_NOTE"
        _ = try memory.save(profile,replacing:memory.load())
        let relay = DelegatingRelay()
        let agent = Agent(connection:config,relay:relay)
        let ws = try Workspace(dir)
        var tools = LocalTools(workspace:ws,shell:Shell(root:dir),review:{ item in
            XCTAssertTrue(item.title.contains("合并子代理"))
            return item.title.contains("alpha") ? "yes" : nil
        },emit:{ _ in })
        tools.features = try TurnTools(agent:agent,tools:tools,autonomous:true,memoryDirectory:base) {
            XCTFail("must not request a credential"); return ""
        }
        let history = try await agent.turn("two tasks",tools:tools)
        XCTAssertEqual(history.reply,"verified")
        XCTAssertFalse(try json(history).contains("LOCAL_NOTE"))
        XCTAssertEqual(try ws.read("alpha.txt"),"ok\n")
        XCTAssertThrowsError(try ws.read("beta.txt"))
        let models = await relay.models
        let children = await relay.children
        XCTAssertEqual(models,["lead","specialist"])
        XCTAssertEqual(children,2)
    }

    func testChildCommandsAndProtocolPaths() throws {
        for blocked in ["curl https://example.com","python -m pip install x","run a.sh","git push","python a.py && echo ok","source helper","python a.py > output"] {
            XCTAssertThrowsError(try LocalTools.checkIsolatedCommand(blocked),blocked)
        }
        XCTAssertNoThrow(try LocalTools.checkIsolatedCommand("python -m unittest discover"))
        let prefix = "https://demo.invalid/prefix/v1"
        for (kind,path) in [(ModelProtocol.chat,"chat/completions"),(.responses,"responses"),(.anthropic,"messages")] {
            let url = try Connection.resolve(prefix+"/responses",using:kind)
            XCTAssertEqual(url.absoluteString,prefix+"/"+path)
            XCTAssertEqual(try Connection.resolve(url.absoluteString),url)
            let req = try Connection.modelRequest(url.absoluteString,key:"fake")
            XCTAssertEqual(req.url?.absoluteString,prefix+"/models")
            XCTAssertEqual(req.value(forHTTPHeaderField:"x-api-key"),kind == .anthropic ? "fake" : nil)
            XCTAssertEqual(req.value(forHTTPHeaderField:"Authorization"),kind == .anthropic ? nil : "Bearer fake")
        }
    }
}
