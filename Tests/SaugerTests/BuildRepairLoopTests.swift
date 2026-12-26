#if SAUGER_NATIVE_GIT
import XCTest
import Foundation
@testable import SaugerCore

// Real project edits and libgit2 commits. Only the model and remote endpoints
// are simulated. No CI workflow is dispatched against a user's account.
private final class RepairFixture: Transport {
    var tip = ""
    var original = ""
    var step = 0
    var approvals = [String]()
    var pushes = 0
    func response(_ path:String) throws -> Data {
        let failed = tip == original
        let result = failed ? "failure" : "success"
        let id = failed ? 10 : 11
        if path.hasSuffix("/runs/\(id)") {
            return Data(#"{"id":\#(id),"workflow_id":42,"run_attempt":1,"event":"push","head_sha":"\#(tip)","status":"completed","conclusion":"\#(result)","head_branch":"main"}"#.utf8)
        }
        if path.contains("/runs/\(id)/jobs?") {
            return Data(#"{"jobs":[{"id":77,"name":"Build","status":"completed","conclusion":"\#(result)"}]}"#.utf8)
        }
        if path.contains("/runs/11/artifacts?") {
            return Data(#"{"artifacts":[{"name":"Sample.ipa","id":777,"expired":false,"size_in_bytes":2048}]}"#.utf8)
        }
        throw Failure("unexpected path: \(path)")
    }

    func send(_ request: URLRequest,delta:@escaping (String)->Void) async throws -> [Object] {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? Object)
        let history = try XCTUnwrap(body["input"] as? [Object])
        let text = history.last?["output"] as? String ?? ""
        XCTAssertFalse(text.contains("fake-credential") || text.hasPrefix("error:"),text)
        func call(_ name:String,_ args:Object) throws -> [Object] {
            [["type":"function_call","name":name,"arguments":try json(args),"call_id":"job\(step)"]]
        }
        defer { step += 1 }
        switch step {
        case 0: return try call("github_head",[:])
        case 1:
            XCTAssertTrue(text.contains(original))
            return try call("actions_wait",["run_id":10,"seconds":0,"expected_sha":original])
        case 2:
            XCTAssertTrue(text.contains("failure"))
            return try call("actions_log",["run_id":10,"job_id":77])
        case 3:
            XCTAssertTrue(text.contains("wrong answer"))
            return try call("apply_patch",["patch":"*** Begin Patch\n*** Update File: demo.js\n@@\n-console.log(0)\n+console.log(42)\n*** End Patch"])
        case 4: return try call("exec_command",["cmd":"run demo.js","yield_time_ms":30000])
        case 5:
            XCTAssertTrue(text.contains("42") && text.contains("exit_code=0"),text)
            return try call("exec_command",["cmd":"git add demo.js"])
        case 6: return try call("exec_command",["cmd":"git commit -m repair"])
        case 7: return try call("github_push",[:])
        case 8:
            XCTAssertNotEqual(tip,original)
            XCTAssertTrue(text.contains(tip))
            return try call("actions_wait",["run_id":11,"seconds":0,"expected_sha":tip])
        case 9:
            XCTAssertTrue(text.contains("success"))
            return try call("actions_artifacts",["run_id":11])
        default:
            XCTAssertTrue(text.contains("Sample.ipa"))
            return [["role":"assistant","type":"message","content":[["type":"output_text","text":"repaired"]]]]
        }
    }
}

final class BuildRepairLoopTests: XCTestCase {
    #if SAUGER_WASI
    func testFromFailedJobToNewCommitAndArtifact() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let root = try await ProjectStore(documents:base).create("Lab").url
        let ws = try Workspace(root)
        let author = GitAuthor(name:"Tester",email:"tester@example.invalid")
        try "console.log(0)\n".write(to:ws.url("demo.js"),atomically:true,encoding:.utf8)
        _ = try RepositoryReport.action(root,"add","demo.js")
        _ = try RepositoryReport.action(root,"commit","first",author:author)
        let remote = RepairFixture()
        remote.original = try RepositoryReport.action(root,"head-oid")
        remote.tip = remote.original
        let agent = Agent(connection:try Connection("https://demo.invalid",model:"lead",key:"fixture"),relay:remote)
        var tools = LocalTools(workspace:ws,shell:Shell(root:root,author:author),
                               review:{ remote.approvals.append($0.title);return "yes" },emit:{ _ in },fullAccess:{true})
        var ops = GitHubTools.Operations()
        ops.origin = { _ in "https://github.com/example/demo.git" }
        ops.transfer = { root,op,_,_,_ in
            XCTAssertEqual(op,"push")
            remote.pushes += 1
            remote.tip = try RepositoryReport.action(root,"head-oid")
            return "ok"
        }
        let builds = BuildTools(access:.init(origin:ops.origin,request:{ _,path,verb,_ in
            XCTAssertEqual(verb,"GET")
            return try remote.response(path)
        },log:{ _,_,job in
            XCTAssertEqual(job,77)
            return Data("fake-credential\nerror: wrong answer".utf8)
        }))
        tools.features = try TurnTools(agent:agent,tools:tools,autonomous:false,memoryDirectory:base,
                                       github:ops,builds:builds,token:{ "fake-credential" })
        let history = try await agent.turn("repair",tools:tools)
        XCTAssertEqual(history.reply,"repaired")
        XCTAssertEqual(remote.pushes,1)
        XCTAssertEqual(remote.approvals.count,5)
        XCTAssertTrue(remote.approvals.contains { $0.contains("推送") })
        XCTAssertEqual(try ws.read("demo.js"),"console.log(42)\n")
        try TaskRecovery.validate(history)
    }
    #endif
}
#endif
