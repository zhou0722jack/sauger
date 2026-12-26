import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private final class Script: Transport {
    var advertised: [[String]] = []
    var steps: [([Object]) throws -> [Object]]
    init(_ steps: [([Object]) throws -> [Object]]) { self.steps = steps }

    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? Object)
        advertised.append(try XCTUnwrap(body["tools"] as? [Object]).compactMap { $0["name"] as? String })
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"),"Bearer demo")
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertFalse(steps.isEmpty)
        guard !steps.isEmpty else { throw Failure("unexpected request") }
        let items = try steps.removeFirst()(XCTUnwrap(body["input"] as? [Object]))
        var stream = EventStream()
        let response: Object = ["type":"response.completed","response":["status":"completed","output":items] as Object]
        _ = try stream.line("data: " + json(response),delta:delta)
        return try XCTUnwrap(stream.line("",delta:delta))
    }
}

private func call(_ name: String, _ id: String, _ args: Object) throws -> Object {
    ["type":"function_call","call_id":id,"name":name,"arguments":try json(args)]
}

private func say(_ text: String) -> [Object] {
    [["type":"message","role":"assistant","content":[["type":"output_text","text":text]]]]
}

final class AgentTests: XCTestCase {
    func testCommandStatusAndDisplaySurviveTinyModelBudget() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let command = "echo example && false"
        let script = Script([{ _ in
            [try call("exec_command","cmd",["cmd":command,"max_output_tokens":1])]
        },{ input in
            XCTAssertEqual(input.last?["output"] as? String,"exi\n[输出已截断]")
            return say("结束")
        }])
        var entries = [Entry]()
        var original: String?
        let tools = LocalTools(workspace:try Workspace(dir),shell:Shell(root:dir),review:{ _ in "" },emit:{ event in
            switch event {
            case .runningTool(_,let cmd): original = cmd
            case .tool(let name,let detail,let failed):
                entries.append(Entry(name,detail,command:original,kind:.tool,failure:failed))
            default: break
            }
        })
        let config = try Connection("https://example.org",model:"test",key:"demo")
        _ = try await Agent(connection:config,relay:script).turn("test",tools:tools)
        XCTAssertEqual(entries.first?.command,command)
        XCTAssertTrue(entries.first?.text.contains("example") == true)
        XCTAssertEqual(entries.first?.failed,true)
    }

    func testSummaryFallbackAndDisabledDisplay() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let config = try Connection("https://example.org",model:"test",key:"demo")
        for enabled in [true,false] {
            var events = [String]()
            let script = Script([{ _ in
                if enabled { throw UnsupportedSummary() }
                return [["type":"reasoning","summary":[["type":"summary_text","text":"关闭"]]]] + say("完成")
            },{ _ in
                ResponseSummary.current?.consume(["type":"response.reasoning_summary_text.delta","delta":"核对"])
                return say("完成")
            }])
            let tools = LocalTools(workspace:try Workspace(dir),shell:Shell(root:dir),review:{ _ in nil },emit:{ event in
                switch event {
                case .summaryPreview(let text): events.append("预览" + text)
                case .summary(let text,_,_): events.append("摘要" + text)
                case .message(let text): events.append(text)
                default: break
                }
            })
            _ = try await Agent(connection:config,relay:script,showSummary:enabled).turn("测试",tools:tools)
            XCTAssertEqual(events,enabled ? ["预览核对","摘要核对","完成"] : ["完成"])
        }
    }

    func testEditorAttachmentAgentAndUndo() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:directory) }
        let root = try await ProjectStore(documents:directory).create("Review").url
        let tree = try ProjectTreeModel(root:root)
        let file = try tree.create("demo.py",in:".",folder:false)
        var docs = EditorDocuments(root:root)
        try docs.open(file)
        docs.edit(file,text:"print(1)\n")
        let edits = try docs.write()
        docs.acknowledge(edits)
        let before = try TurnSnapshot.begin(root:root,conversation:"trial",directory:directory)
        let script = Script([
            { _ in [try call("apply_patch","a",["patch":"*** Begin Patch\n*** Update File: demo.py\n@@\n-print(1)\n+print(42)\n*** End Patch"])] },
            { _ in say("ok") }
        ])
        let ws = try Workspace(root)
        let agent = Agent(connection:try Connection("https://example.org",model:"test",key:"demo"),relay:script)
        let tools = LocalTools(workspace:ws,shell:Shell(root:root),review:{ _ in "" },emit:{_ in})
        let attachment = try ChatAttachment(name:"brief.txt",data:Data("private sample".utf8),kind:.text)
        let history = try await agent.turn("repair",tools:tools,attachments:[attachment])
        XCTAssertFalse(try json(history).contains("private sample"))
        try before.finish()
        XCTAssertEqual(try ws.read(file),"print(42)\n")
        docs.edit(file,text:"stale draft")
        XCTAssertThrowsError(try docs.write())
        XCTAssertNil(try TurnUndo.latest(root:root,conversation:"other",directory:directory))
        let undo = try XCTUnwrap(TurnUndo.latest(root:root,conversation:"trial",directory:directory))
        try undo.apply()
        XCTAssertEqual(try ws.read(file),"print(1)\n")
        XCTAssertNil(try TurnUndo.latest(root:root,conversation:"trial",directory:directory))
    }

    #if SAUGER_WASI
    func testJavaScriptRepairLoop() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let ws = try Workspace(root)
        try "const n=1;\nif(n!==2)throw Error('wrong result');\nconsole.log('verified');\n"
            .write(to:ws.url("test.js"),atomically:true,encoding:.utf8)
        let cmd: Object = ["cmd":"run test.js","yield_time_ms":15000]
        let mock = Script([
            { _ in [try call("exec_command","1",cmd)] },
            { input in
                let output = try XCTUnwrap(input.last?["output"] as? String)
                XCTAssertTrue(output.contains("exit_code=1") && output.contains("wrong result"),output)
                return [try call("apply_patch","2",["patch":"*** Begin Patch\n*** Update File: test.js\n@@\n-const n=1;\n+const n=2;\n*** End Patch"])]
            },
            { _ in [try call("exec_command","3",cmd)] },
            { input in
                let output = try XCTUnwrap(input.last?["output"] as? String)
                XCTAssertTrue(output.contains("exit_code=0") && output.contains("verified"),output)
                return say("ok")
            }
        ])
        let tools = LocalTools(workspace:ws,shell:Shell(root:root),review:{ _ in "" },emit:{_ in})
        let agent = Agent(connection:try Connection("https://example.org",model:"test",key:"demo"),relay:mock)
        _ = try await agent.turn("repair",tools:tools)
        XCTAssertTrue(mock.steps.isEmpty)
    }
    #endif
    func testFullAccessCanChangeDuringATurnWithoutAnsweringQuestions() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let workspace = try Workspace(dir)
        let shell = Shell(root:dir)
        var enabled = false
        var requests = [String]()
        let tools = LocalTools(workspace:workspace,shell:shell,review:{ item in
            requests.append(item.title)
            return item.needsText ? "A" : nil
        },emit:{_ in},fullAccess:{ enabled })
        let cmd: Object = ["cmd":"echo hello > file.txt"]
        do {
            _ = try await tools.run("exec_command",cmd)
            XCTFail("Command ran without approval")
        } catch { XCTAssertThrowsError(try workspace.read("file.txt")) }
        enabled = true
        _ = try await tools.run("exec_command",cmd)
        XCTAssertEqual(try workspace.read("file.txt"),"hello\n")
        let patch: Object = ["patch":"*** Begin Patch\n*** Delete File: file.txt\n*** End Patch"]
        _ = try await tools.run("apply_patch",patch)
        XCTAssertThrowsError(try workspace.read("file.txt"))
        let waiting = try await tools.run("exec_command",["cmd":"read v && echo $v"]) as? String
        let id = try XCTUnwrap(Int(waiting?.split(separator:"\n").first?.dropFirst("session_id=".count) ?? ""))
        let output = try await tools.run("write_stdin",["session_id":id,"chars":"ok\n"]) as? String
        XCTAssertTrue(output?.contains("ok") == true)
        XCTAssertEqual(requests.count,1)
        let question: Object = ["id":"choice","header":"选择","question":"请选择",
            "options":[["label":"A","description":"first"],["label":"B","description":"second"]]]
        let answer = try await tools.run("request_user_input",["questions":[question]]) as? String
        XCTAssertEqual(requests.last,"选择")
        XCTAssertTrue(answer?.contains("A") == true)
        enabled = false
        do {
            _ = try await tools.run("exec_command",cmd)
            XCTFail("Revocation did not take effect")
        } catch { XCTAssertThrowsError(try workspace.read("file.txt")) }
        XCTAssertEqual(requests.count,3)
        await shell.stopAll()
    }

    func testDisabledCommandsPreserveEditing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let store = try ProjectStore(documents:root)
        let created = try await store.create("1")
        XCTAssertFalse(created.report.contains("失败"))
        let ws = try Workspace(created.url)
        let shell = Shell(enabled:false)
        let script = Script([
            { _ in [try call("exec_command","denied",["cmd":"echo unexpected"]),
                    try call("read_file","read",["path":"README.md"])] },
            { input in
                XCTAssertTrue((input.last?["output"] as? String)?.contains("# 1") == true)
                return [try call("apply_patch","edit",["patch":"*** Begin Patch\n*** Update File: README.md\n@@\n-# 1\n+# Demo\n*** End Patch"])]
            },
            { _ in say("已修改 README.md") }
        ])
        var reviews: [String] = []
        let tools = LocalTools(workspace:ws,shell:shell,review:{ reviews.append($0.title); return "" },emit:{_ in})
        let agent = Agent(connection:try Connection("https://example.org",model:"test",key:"demo"),relay:script)
        _ = try await agent.turn("edit",tools:tools)
        XCTAssertEqual(try ws.read("README.md"),"# Demo\n")
        XCTAssertEqual(reviews.count,1)
        XCTAssertTrue(reviews.first?.contains("审阅") == true)
        for names in script.advertised {
            XCTAssertFalse(names.contains("exec_command") || names.contains("write_stdin"))
            XCTAssertTrue(names.contains("apply_patch"))
            #if SAUGER_NATIVE_GIT
            XCTAssertTrue(names.contains("git_status") && names.contains("git_diff"))
            #endif
        }
        do {
            _ = try await shell.start("echo unexpected",cwd:created.url)
            XCTFail("Should not start a disabled shell")
        } catch { XCTAssertTrue(error.localizedDescription.contains("未启用")) }
    }

    func testToolContract() async throws {
        let specs = Tools.specs(customPatch:false)
        let names = specs.compactMap { $0["name"] as? String }
        XCTAssertEqual(names.count,Set(names).count)
        let exec = try XCTUnwrap(specs.first { $0["name"] as? String == "exec_command" })
        try Tools.validate(object(#"{"cmd":"ls","tty":true,"yield_time_ms":1}"#),against:exec)
        XCTAssertThrowsError(try Tools.validate(["cmd":"ls","unexpected":false],against:exec))
        XCTAssertThrowsError(try Tools.validate(["cmd":123],against:exec))
        let stdin = try XCTUnwrap(specs.first { $0["name"] as? String == "write_stdin" })
        try Tools.validate(["session_id":1],against:stdin)
        let question: Object = ["id":"mode","header":"模式","question":"选择一种模式",
            "options":[["label":"A","description":"first"],["label":"B","description":"second"]]]
        let tools = LocalTools(workspace:try Workspace(FileManager.default.temporaryDirectory),shell:Shell(),
                               review:{ $0.options.last },emit:{_ in})
        let answer = try await tools.run("request_user_input",["questions":[question]])
        XCTAssertEqual(answer as? String,#"{"answers":{"mode":{"answers":["B"]}}}"#)
    }

    func testURLAndSSE() throws {
        for (value,expected) in [("","/v1/responses"),("/v1/","/v1/responses"),("/proxy/v1/responses","/proxy/v1/responses")] {
            XCTAssertEqual(try Connection.resolve("https://example.org"+value).path,expected)
        }
        for url in ["http://example.org","https://name:secret@example.org","https://example.org?key=secret"] {
            XCTAssertThrowsError(try Connection.resolve(url))
        }
        var s = EventStream()
        var out = ""
        for line in [": ping","",#"data: {"type":"response.output_text.delta","#,
                     #"data: "delta":"你好"}"#,"",#"data: {"type":"response.function_call_arguments.delta","delta":"{"}"#,""] {
            XCTAssertNil(try s.line(line){out += $0})
        }
        XCTAssertEqual(out,"你好")
        _ = try s.line("data: [DONE]"){ _ in }
        XCTAssertThrowsError(try s.line(""){_ in})
    }

    func testProbe() async throws {
        let mock = Script([{ _ in [try call("probe_echo","abc",[:])] }, { input in
            XCTAssertEqual(input.last?["call_id"] as? String,"abc")
            return say(try XCTUnwrap(input.last?["output"] as? String))
        }])
        let agent = Agent(connection:try Connection("https://example.org",model:"test",key:"demo"),relay:mock)
        let report = try await agent.probe()
        XCTAssertTrue(report.contains("通过"))
    }

    func testRepair() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let w = try Workspace(dir)
        try "no\n".write(to: w.url("value.txt"),atomically:true,encoding:.utf8)
        let test: Object = ["cmd":"grep -q yes value.txt","yield_time_ms":5000]
        let mock = Script([
            { _ in [try call("read_file","1",["path":"value.txt"]),try call("exec_command","2",test)] },
            { input in
                XCTAssertEqual(input.suffix(2).compactMap { $0["call_id"] as? String }, ["1","2"])
                XCTAssertTrue((input.last?["output"] as? String)?.contains("exit_code=1") == true)
                return [["type":"custom_tool_call","name":"apply_patch","call_id":"3",
                         "input":"*** Begin Patch\n*** Update File: value.txt\n@@\n-no\n+yes\n*** End Patch"]]
            },
            { input in
                XCTAssertEqual(input.last?["type"] as? String,"custom_tool_call_output")
                return [try call("exec_command","4",test)]
            },
            { input in
                XCTAssertTrue((input.last?["output"] as? String)?.contains("exit_code=0") == true)
                return say("ok")
            }
        ])
        let agent = Agent(connection:try Connection("https://example.org",model:"test",key:"demo",customPatch:true),relay:mock)
        var count = 0
        let tools = LocalTools(workspace:w,shell:Shell(),review:{_ in count += 1; return ""},emit:{_ in})
        let result = try await agent.turn("repair",tools:tools)
        XCTAssertEqual(result.reply,"ok")
        XCTAssertEqual(count,3)
        XCTAssertEqual(try w.read("value.txt"),"yes\n")
    }

    func testDeniedAndDuplicate() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let w = try Workspace(dir)
        let patch = try call("apply_patch","1",["patch":"*** Begin Patch\n*** Add File: b\n+v\n*** End Patch"])
        let mock = Script([{_ in [patch]},{ input in
            XCTAssertTrue((input.last?["output"] as? String)?.contains("拒绝") == true)
            return [patch]
        }])
        var count = 0
        let tools = LocalTools(workspace:w,shell:Shell(),review:{ _ in count += 1; return nil },emit:{_ in})
        let agent = Agent(connection:try Connection("https://example.org",model:"test",key:"demo"),relay:mock)
        do {
            _ = try await agent.turn("write",tools:tools)
            XCTFail("duplicate should be blocked")
        } catch { XCTAssertTrue(error.localizedDescription.contains("重复")) }
        XCTAssertEqual(count,1)
        XCTAssertThrowsError(try w.read("b"))
    }
}
