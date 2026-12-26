import Foundation
import XCTest
@testable import SaugerCore

private actor PoolRecorder {
    private(set) var active = 0
    private(set) var peak = 0
    private(set) var calls = [String]()
    private(set) var repeated = false
    private var running = Set<String>()
    private var release = false

    func unblock() { release = true }
    func execute(_ request: AgentPool.Request) async throws -> [Object] {
        active += 1
        peak = max(peak,active)
        if !running.insert(request.id).inserted { repeated = true }
        calls.append(request.message)
        defer { active -= 1; running.remove(request.id) }
        while !release { try await Task.sleep(for:.milliseconds(10)) }
        let context = request.history.compactMap { $0["content"] as? String }
        let reply = [request.taskName,request.model ?? "default",request.writable ? "write" : "read",
                     (context + [request.message]).joined(separator:",")].joined(separator:"/")
        return request.history + [["role":"user","content":request.message],
           ["type":"message","role":"assistant","content":[["type":"output_text","text":reply]]]]
    }
}

final class AgentPoolTests: XCTestCase {
    private func rejected(_ pool: AgentPool,_ tool: String,_ args: Object = [:],
                          file: StaticString = #filePath,line: UInt = #line) async {
        do {
            _ = try await pool.run(tool,args)
            XCTFail("Unexpected acceptance of \(tool)",file:file,line:line)
        } catch { XCTAssertTrue(error is Failure,file:file,line:line) }
    }
    private func rows(_ pool: AgentPool,_ target: String? = nil) async throws -> [Object] {
        var args: Object = ["timeout_ms":4000]
        if let target { args["target"] = target }
        let data = try object(await pool.run("wait_agent",args))
        XCTAssertEqual(data["timed_out"] as? Bool,false)
        return try XCTUnwrap(data["agents"] as? [Object])
    }
    private func ready(_ recorder:PoolRecorder,_ count:Int) async throws {
        for _ in 0..<200 {
            if await recorder.active == count { return }
            try await Task.sleep(for:.milliseconds(10))
        }
        XCTFail("Worker never started")
    }

    func testParallelLimitAndContextIsolation() async throws {
        let recorder = PoolRecorder()
        let pool = AgentPool(limit:2,models:["second"]) { try await recorder.execute($0) }
        let first = try object(await pool.run("spawn_agent",["message":"one","task_name":"first",
                                                            "writable":true,"model":"second"]))
        let id = try XCTUnwrap(first["agent_id"] as? String)
        _ = try await pool.run("spawn_agent",["message":"two","task_name":"第二"])
        _ = try await pool.run("spawn_agent",["message":"three","task_name":"third"])
        try await ready(recorder,2)
        let polled = try object(await pool.run("wait_agent",["timeout_ms":0]))
        XCTAssertEqual(polled["timed_out"] as? Bool,true)
        XCTAssertEqual((polled["agents"] as? [Object])?.last?["status"] as? String,"queued")
        _ = try await pool.run("send_message",["target":id,"message":"four"])
        await recorder.unblock()
        let result = try await rows(pool)
        XCTAssertEqual(result.compactMap { $0["result"] as? String },
                       ["first/second/write/one,four","第二/default/read/two","third/default/read/three"])
        _ = try await pool.run("followup_task",["target":"first","message":"five"])
        let reply = try await rows(pool,id)
        XCTAssertEqual(reply.first?["result"] as? String,"first/second/write/one,four,five")
        let peak = await recorder.peak
        let repeated = await recorder.repeated
        XCTAssertEqual(peak,2)
        XCTAssertFalse(repeated)
        let pending = await pool.hasPending
        XCTAssertFalse(pending)
        await pool.stopAll()
    }

    func testInterruptStopAndShutdown() async throws {
        let recorder = PoolRecorder()
        let pool = AgentPool(limit:1) { try await recorder.execute($0) }
        _ = try await pool.run("spawn_agent",["task_name":"a","message":"run"])
        try await ready(recorder,1)
        _ = try await pool.run("send_message",["target":"a","message":"skip"])
        _ = try await pool.run("spawn_agent",["task_name":"b","message":"skip2"])
        _ = try await pool.run("stop_agent",["target":"b"])
        _ = try await pool.run("interrupt_agent",["target":"a"])
        let result = try await rows(pool)
        XCTAssertEqual(result.compactMap { $0["status"] as? String },["interrupted","stopped"])
        await rejected(pool,"followup_task",["target":"b","message":"invalid"])
        _ = try await pool.run("followup_task",["target":"a","message":"resume"])
        try await ready(recorder,1)
        await pool.stopAll()
        let calls = await recorder.calls
        let active = await recorder.active
        XCTAssertEqual(calls,["run","resume"])
        XCTAssertEqual(active,0)
        await rejected(pool,"list_agents")
    }

    func testValidationErrorsAndModelAllowlist() async throws {
        let pool = AgentPool(models:["small"]) { request in
            if request.message == "fail" { throw Failure("未通过验证") }
            return []
        }
        XCTAssertEqual(AgentPool.specs.count,AgentPool.names.count)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(AgentPool.specs))
        let info = try object(await pool.run("list_agent_models",[:]))
        XCTAssertEqual(info["models"] as? [String],["small"])
        await rejected(pool,"spawn_agent",["task_name":"bad/name","message":"invalid"])
        await rejected(pool,"spawn_agent",["task_name":"a","message":"x","model":"not-listed"])
        await rejected(pool,"spawn_agent",["task_name":"a","message":"x","writable":"true"])
        await rejected(pool,"spawn_agent",["task_name":"a","message":"x","history":["extra"]])
        await rejected(pool,"spawn_agent",["task_name":"a","message":" "])
        await rejected(pool,"wait_agent",["timeout_ms":-1])
        await rejected(pool,"wait_agent",["target":"ghost"])
        await rejected(pool,"exec_command",["cmd":"ls"])
        _ = try await pool.run("spawn_agent",["task_name":"a","message":"fail"])
        await rejected(pool,"spawn_agent",["task_name":"a","message":"again"])
        _ = try await pool.run("spawn_agent",["task_name":"b","message":"empty"])
        let result = try await rows(pool)
        XCTAssertEqual(result.compactMap { $0["status"] as? String },["failed","failed"])
        XCTAssertEqual(result.first?["error"] as? String,"未通过验证")
        XCTAssertTrue(result.allSatisfy { $0["result"] == nil })
        await pool.stopAll()
    }

    func testWaitCancellationAndQueueBudget() async throws {
        let recorder = PoolRecorder()
        let pool = AgentPool(limit:1) { try await recorder.execute($0) }
        for i in 0..<12 {
            _ = try await pool.run("spawn_agent",["task_name":"agent\(i)","message":"task"])
        }
        try await ready(recorder,1)
        await rejected(pool,"spawn_agent",["task_name":"extra","message":"task"])
        for _ in 0..<4 { _ = try await pool.run("send_message",["target":"agent0","message":"queued"]) }
        await rejected(pool,"send_message",["target":"agent0","message":"overload"])
        let timeout = try object(await pool.run("wait_agent",["target":"agent0","timeout_ms":5]))
        XCTAssertEqual(timeout["timed_out"] as? Bool,true)
        let wait = Task { try await pool.run("wait_agent",["timeout_ms":5000]) }
        try await Task.sleep(for:.milliseconds(30))
        wait.cancel()
        do { _ = try await wait.value; XCTFail("Cancelled wait returned normally") }
        catch is CancellationError { }
        let pending = await pool.hasPending
        XCTAssertTrue(pending)
        let waitForQueued = Task { try await pool.run("wait_agent",["target":"agent11","timeout_ms":2000]) }
        _ = try await pool.run("stop_agent",["target":"agent11"])
        let stopped = try object(await waitForQueued.value)
        XCTAssertEqual(stopped["timed_out"] as? Bool,false)
        await pool.stopAll()
        let calls = await recorder.calls
        XCTAssertEqual(calls,["task"])
    }
}
