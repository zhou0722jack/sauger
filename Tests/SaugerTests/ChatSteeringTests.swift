import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import SaugerCore

private actor SteeringRelay: Transport {
    enum Step { case text, tools, failure }
    var inputs = [[Object]]()
    private var steps: [Step]
    init(_ steps: [Step]) { self.steps = steps }
    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? Object)
        inputs.append(try XCTUnwrap(body["input"] as? [Object]))
        guard !steps.isEmpty else { throw Failure("unexpected request") }
        switch steps.removeFirst() {
        case .failure: throw URLError(.networkConnectionLost)
        case .text: return [["type":"message","role":"assistant","content":[["type":"output_text","text":"answer"]]]]
        case .tools: return ["first","second"].map { id in
            ["type":"function_call","call_id":id,"name":"curr_time","arguments":"{}"]
        }
        }
    }
}

final class ChatSteeringTests: XCTestCase {
    func testResumeBlocksEquivalentCompletedWritesButAllowsInspectionAndNewInputs() throws {
        let guardrail = ChatTurnControl(take:{ _ in [] },received:{ _,_ in },before:{ _ in true },
                                        checkpoint:{ _,_ in },completedCalls:["a","b","c"])
        let patch: Object = ["type":"custom_tool_call","name":"apply_patch","call_id":"a","input":"change"]
        let commit: Object = ["type":"function_call","name":"exec_command","call_id":"b","arguments":"{\"cmd\":\"git commit -m test\"}"]
        let inspect: Object = ["type":"function_call","name":"exec_command","call_id":"c","arguments":"{\"cmd\":\"git status\"}"]
        let history: [Object] = [patch,commit,inspect,
            ["type":"custom_tool_call_output","call_id":"a","output":"ok"],
            ["type":"function_call_output","call_id":"b","output":"ok"],
            ["type":"function_call_output","call_id":"c","output":"ok"]]
        try TaskRecovery.validate(history)
        XCTAssertTrue(guardrail.wouldReplay(["name":"apply_patch","arguments":"{\"patch\":\"change\"}"],history:history))
        XCTAssertTrue(guardrail.wouldReplay(["name":"exec_command","arguments":"{\"yield_time_ms\":500,\"cmd\":\"git commit -m test\"}"],history:history))
        XCTAssertFalse(guardrail.wouldReplay(inspect,history:history))
        XCTAssertFalse(guardrail.wouldReplay(["name":"apply_patch","input":"different"],history:history))
        XCTAssertFalse(guardrail.wouldReplay(commit,history:[commit]))
    }

    private func run(_ relay: SteeringRelay, files: [ChatAttachment] = [], control: ChatTurnControl) async throws -> [Object] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let agent = Agent(connection:try Connection("https://example.org",model:"test",key:"demo"),relay:relay)
        let tools = LocalTools(workspace:try Workspace(dir),shell:Shell(root:dir),review:{ _ in nil },emit:{ _ in })
        return try await agent.turn("initial",tools:tools,attachments:files,control:control)
    }

    @MainActor
    func testSteeringAtFinalBoundaryKeepsProgressAndAttachmentsUntilAcknowledged() async throws {
        let relay = SteeringRelay([.text,.tools,.text])
        let file = try ChatAttachment(name:"A",data:Data("AAA".utf8),kind:.text)
        let other = try ChatAttachment(name:"B",data:Data("BBB".utf8),kind:.text)
        let input = ChatTurnControl.Input(id:UUID(),prompt:"$new\nchange",files:[other])
        var offered = false
        var delivered = [UUID]()
        var records = [String]()
        var closed = false
        let control = ChatTurnControl(take:{ ending in
            if ending && !offered { offered = true; return [input] }
            if ending { closed = true }
            return []
        }, received:{ ids, history in
            XCTAssertEqual(history.last?["content"] as? String,"$new\nchange\n📎 B")
            delivered += ids
        }, before:{ _ in true },checkpoint:{ tool, history in
            try TaskRecovery.validate(history)
            if let tool { records.append(tool.id) }
        })
        let history = try await run(relay,files:[file],control:control)
        let requests = await relay.inputs
        XCTAssertEqual(requests.count,3)
        XCTAssertTrue(closed)
        XCTAssertEqual(delivered,[input.id])
        XCTAssertEqual(records,["first","second"])
        XCTAssertEqual(history.filter { $0["role"] as? String == "user" }.count,2)
        XCTAssertFalse(try json(history).contains("AAA"))
        XCTAssertFalse(try json(history).contains("BBB"))
        for request in requests.dropFirst() {
            let text = try json(request)
            XCTAssertTrue(text.contains("AAA"))
            XCTAssertTrue(text.contains("BBB"))
            XCTAssertEqual(text.components(separatedBy:"$new").count,2)
        }
    }

    @MainActor
    func testInterruptionBetweenCallsSkipsStaleToolAndPreservesPairedCheckpoint() async throws {
        let relay = SteeringRelay([.tools,.text])
        let change = ChatTurnControl.Input(id:UUID(),prompt:"cancel second",files:[])
        var pending = false
        var executed: [String] = []
        var delivered = 0
        let control = ChatTurnControl(take:{ _ in
            if pending { pending = false; return [change] }
            return []
        }, received:{ ids,_ in delivered += ids.count },before:{ tool in
            if pending { return false }
            executed.append(tool.id)
            return true
        }, checkpoint:{ tool, items in
            try TaskRecovery.validate(items)
            let expected = tool == nil ? "Not executed" : "No confirmed output"
            XCTAssertTrue((items.last?["output"] as? String)?.contains(expected) == true)
            if tool?.id == "first" { pending = true }
        })
        let history = try await run(relay,control:control)
        XCTAssertEqual(executed,["first"])
        XCTAssertEqual(delivered,1)
        XCTAssertEqual(history.filter { $0["call_id"] as? String == "first" }.count,2)
        XCTAssertEqual(history.filter { $0["call_id"] as? String == "second" }.count,2)
        try TaskRecovery.validate(history)
    }

    @MainActor
    func testFailedRequestNeverAcknowledgesOrAutomaticallyReplaysSteering() async throws {
        let relay = SteeringRelay([.failure])
        let item = ChatTurnControl.Input(id:UUID(),prompt:"follow",files:[])
        var taken = 0
        let control = ChatTurnControl(take:{ _ in taken += 1; return [item] },
            received:{ _,_ in XCTFail("false receipt") },before:{ _ in true },checkpoint:{ _,_ in XCTFail() })
        do {
            _ = try await run(relay,control:control)
            XCTFail("expected network failure")
        } catch { XCTAssertEqual((error as? URLError)?.code,.networkConnectionLost) }
        XCTAssertEqual(taken,1)
        let requests = await relay.inputs
        XCTAssertEqual(requests.count,1)
    }

    @MainActor
    func testPersistenceFailureStopsBeforeNextTool() async throws {
        let relay = SteeringRelay([.tools])
        var calls: [String] = []
        let control = ChatTurnControl(take:{ _ in [] },received:{ _,_ in XCTFail() },
            before:{ tool in calls.append(tool.id); return true },
            checkpoint:{ _,_ in throw Failure("disk full") })
        do {
            _ = try await run(relay,control:control)
            XCTFail("expected checkpoint failure")
        } catch { XCTAssertEqual(error.localizedDescription,"disk full") }
        XCTAssertEqual(calls,["first"])
    }
}
