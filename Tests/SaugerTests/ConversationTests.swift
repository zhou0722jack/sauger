import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private actor Overlap {
    var live = 0
    var peak = 0
    var lead = ""
    func enter() { live += 1; peak = max(peak,live) }
    func leave() { live -= 1 }
    func finish(_ text: String) { lead = text }
}

private struct TeamMock: Transport {
    let tracker: Overlap
    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let raw = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with:raw) as? Object)
        let input = try XCTUnwrap(body["input"] as? [Object])
        let task = try XCTUnwrap(input.first?["content"] as? String)
        let names = Set(try XCTUnwrap(body["tools"] as? [Object]).compactMap { $0["name"] as? String })
        if names.contains("apply_patch") {
            await tracker.finish(task)
            return [["type":"message","role":"assistant","content":[["type":"output_text","text":"merged"]]]]
        }
        XCTAssertTrue(names.isSubset(of:LocalTools.workerTools))
        if input.count == 1 {
            await tracker.enter()
            try await Task.sleep(nanoseconds:120_000_000)
            await tracker.leave()
            if task.contains("the reviewer assisting") { throw Failure("worker offline") }
            return [["type":"function_call","name":"read_file","arguments":#"{"path":"demo.txt"}"#,"call_id":"local"]]
        }
        XCTAssertTrue((input.last?["output"] as? String)?.contains("sample") == true)
        let role = task.contains("the explorer assisting") ? "exploration" : "testing"
        return [["type":"message","role":"assistant","content":[["type":"output_text","text":role]]]]
    }
}

final class ConversationTests: XCTestCase {
    func testWorkerRequestsOverlapAndLeadReceivesReports() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        try "sample".write(to:dir.appendingPathComponent("demo.txt"),atomically:true,encoding:.utf8)
        let tracker = Overlap()
        let tools = LocalTools(workspace:try Workspace(dir),shell:Shell(),review:{ _ in XCTFail("unexpected approval"); return nil },emit:{_ in})
        let agent = Agent(connection:try Connection("https://example.invalid",model:"demo",key:"demo"),relay:TeamMock(tracker:tracker))
        let result = try await agent.turn("Inspect the sample",tools:tools,workers:3)
        let peak = await tracker.peak
        let lead = await tracker.lead
        XCTAssertEqual(peak,3)
        XCTAssertTrue(lead.contains("exploration") && lead.contains("testing") && lead.contains("未完成"))
        XCTAssertTrue(lead.contains("Inspect the sample"))
        XCTAssertEqual(result.reply,"merged")
        var readonly = tools
        readonly.readOnly = true
        readonly.fullAccess = { true }
        for name in ["apply_patch","exec_command","write_stdin","request_user_input"] {
            do { _ = try await readonly.run(name,[:]); XCTFail(name) }
            catch { XCTAssertTrue(error.localizedDescription.contains("仅可读取")) }
        }
    }
}

#if canImport(SQLite3)
import SQLite3

private struct ResumeMock: Transport {
    let expected: String
    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? Object)
        let input = try XCTUnwrap(body["input"] as? [Object])
        XCTAssertEqual(try json(Array(input.dropLast())),expected)
        XCTAssertEqual(input.last?["content"] as? String,"继续")
        return [["type":"message","role":"assistant","content":[["type":"output_text","text":"下一步"]]]]
    }
}

final class JournalTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at:dir) }

    func testRestoredItemsAreActuallyUsedOnNextTurn() async throws {
        let items: [Object] = [
            ["role":"assistant","content":ContextWindow.summaryPrefix+"已完成编辑"],
            ["role":"user","content":"查文件"],
            ["type":"reasoning","encrypted_content":"sealed"],
            ["type":"function_call","call_id":"read","name":"read_file","arguments":"{}"],
            ["type":"function_call_output","call_id":"read","output":"result"],
            ["type":"message","role":"assistant","content":[["type":"output_text","text":"完成"]]]
        ]
        do {
            let db = try Journal(directory:dir)
            let id = try db.create(scope:"one")
            try db.checkpoint(items,id:id,finished:true)
        }
        let state = try Journal(directory:dir).restore(scope:"one")
        let agent = Agent(connection:try Connection("https://test.invalid",model:"demo",key:"test"),
                          relay:ResumeMock(expected:try json(items)))
        let tools = LocalTools(workspace:try Workspace(dir),shell:Shell(),review:{_ in XCTFail(); return nil},emit:{_ in})
        let result = try await agent.turn("继续",history:state.history,tools:tools)
        XCTAssertTrue(result.reply.contains("下一步"))
    }

    func testThreadContextSurvivesReopenAndDeletionIsScoped() throws {
        let scope = "Demo\nhttps://relay.invalid/v1/responses\nmodel"
        let history: [Object] = [
            ["role":"user","content":"记住项目"],
            ["type":"reasoning","encrypted_content":"sealed"],
            ["type":"function_call","name":"read_file","arguments":"{}","call_id":"a"],
            ["type":"function_call_output","call_id":"a","output":"真实输出"],
            ["type":"message","role":"assistant","content":[["type":"output_text","text":"answer"]]]
        ]
        let first: String, second: String
        do {
            let db = try Journal(directory:dir)
            first = try db.restore(scope:scope).id
            try db.begin("第一个任务",id:first)
            for i in 0..<100 { try db.write(Entry("Sauger","reply \(i)"),id:first) }
            try db.checkpoint(history,id:first,finished:true,draft:"未发送")
            second = try db.create(scope:scope)
            try db.rename(second,title:"另一个会话")
            try db.pin(first)
        }
        let db = try Journal(directory:dir)
        let empty = try db.restore(scope:scope)
        XCTAssertEqual(empty.id,second)
        XCTAssertTrue(empty.history.isEmpty)
        XCTAssertEqual(try db.list(scope:scope).first?.id,first)
        XCTAssertThrowsError(try db.restore(scope:scope+"other",id:first))
        let old = try db.restore(scope:scope,id:first)
        XCTAssertEqual(old.entries.count,101)
        XCTAssertEqual(old.draft,"未发送")
        XCTAssertEqual(try json(old.history),try json(history))
        try db.remove(second)
        XCTAssertEqual(try db.list(scope:scope).count,1)
        try db.begin("意外中断",id:first)
        try db.checkpoint(history,id:first,finished:false)
        let recovered = try Journal(directory:dir).restore(scope:scope)
        XCTAssertTrue(recovered.interrupted)
        XCTAssertEqual(recovered.draft,"意外中断")
        XCTAssertEqual(try json(recovered.history),try json(history))
        XCTAssertFalse(try db.restore(scope:scope).interrupted)
        try db.clear(first)
        XCTAssertTrue(try db.restore(scope:scope).entries.isEmpty)
        XCTAssertTrue(try db.restore(scope:scope).history.isEmpty)
    }

    func testLegacyMigrationOnlyOnce() throws {
        let db = try Journal(directory:dir)
        try db.write(Entry("你","hello"),id:"old")
        try db.write(Entry("exec_command","output"),id:"old")
        try db.write(Entry("Sauger","world"),id:"old")
        let saved = try db.restore(scope:"old")
        XCTAssertTrue(saved.legacy)
        XCTAssertEqual(saved.history.count,2)
        XCTAssertEqual(saved.entries.count,3)
        XCTAssertEqual(try db.restore(scope:"old").id,saved.id)
        try db.remove(saved.id)
        XCTAssertTrue(try db.restore(scope:"old").entries.isEmpty)
    }
}
#endif
