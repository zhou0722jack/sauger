import Foundation
import XCTest
@testable import SaugerCore

final class BotWorkersTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let endpoint = "https://example.invalid/v1/responses"
    private var workers: BotWorkers {
        BotWorkers(botID:"demo",project:"app",endpoint:endpoint,store:BotStore(directory:folder))
    }
    private var request: AgentPool.Request {
        AgentPool.Request(id:"abc",taskName:"worker",message:"test app",model:nil,history:[],writable:true)
    }
    private var history: [Object] {
        [
            ["role":"user","content":"test app"],
            ["type":"reasoning","encrypted_content":"fixture-opaque"],
            ["type":"function_call","call_id":"c1","arguments":"{}","name":"read_file"],
            ["type":"function_call_output","call_id":"c1","output":"text output"],
            ["type":"message","role":"assistant","content":[["type":"output_text","text":"done"]]]
        ]
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath:folder.path) { try FileManager.default.removeItem(at:folder) }
    }

    func testHistoryAfterParentPoolCloses() async throws {
        let service = workers
        let answer = history
        let pool = AgentPool { task in
            let worker = try service.begin(task,model:"default")
            try service.finish(worker,history:answer)
            return answer
        }
        _ = try await pool.run("spawn_agent",["task_name":"worker","message":"test app","writable":true])
        _ = try await pool.run("wait_agent",[:])
        await pool.stopAll()
        let saved = try XCTUnwrap(workers.list().first)
        XCTAssertEqual(saved.status,.completed)
        XCTAssertEqual(saved.turns,1)
        XCTAssertEqual(try saved.transcript().map(\.body), ["test app","text output","done"])
        let follow = try saved.followUp(message:"continue")
        XCTAssertEqual(follow.id,saved.id)
        XCTAssertEqual(follow.model,"default")
        XCTAssertTrue(follow.writable)
        XCTAssertEqual(try json(follow.history),try json(history))
        let next = try workers.begin(follow,model:"default")
        let full = history + [["role":"user","content":"continue"],["role":"assistant","content":"done 2"]]
        try workers.finish(next,history:full)
        XCTAssertEqual(try workers.list().first?.turns,2)
        XCTAssertThrowsError(try workers.begin(follow,model:"default"))
        XCTAssertThrowsError(try workers.remove(saved))
        XCTAssertEqual(try workers.list().count,1)
    }

    func testAttemptsFencedAndInvalidHistoryNotSaved() throws {
        let ticket = try workers.begin(request,model:"default")
        XCTAssertThrowsError(try ticket.followUp(message:"wait"))
        XCTAssertThrowsError(try workers.begin(request,model:"default"))
        XCTAssertThrowsError(try workers.remove(ticket))
        try workers.finish(ticket,history:history)
        let saved = try XCTUnwrap(workers.list().first)
        let next = try workers.begin(saved.followUp(message:"test"),model:"default")
        XCTAssertThrowsError(try workers.fail(ticket,error:Failure("old")))
        var broken = history
        broken.remove(at:3)
        XCTAssertThrowsError(try workers.finish(next,history:broken))
        try workers.fail(next,error:Failure("could not finish"))
        let after = try XCTUnwrap(workers.list().first)
        XCTAssertEqual(after.status,.failed)
        XCTAssertEqual(after.issue,"could not finish")
        XCTAssertEqual(try json(after.history),try json(history))
        XCTAssertThrowsError(try workers.finish(next,history:history))
        try workers.remove(after)
        XCTAssertTrue(try workers.list().isEmpty)
        XCTAssertThrowsError(try workers.begin(saved.followUp(message:"test"),model:"default"))
    }

    func testInterruptAndResumeAcrossLaunches() throws {
        let first = try workers.begin(request,model:"modelA")
        let reopened = BotWorkers(botID:"demo",project:"app",endpoint:endpoint,
                                  store:BotStore(directory:folder),process:"second-launch")
        let interrupted = try XCTUnwrap(reopened.list().first)
        XCTAssertEqual(interrupted.status,.interrupted)
        XCTAssertEqual(interrupted.message,"test app")
        XCTAssertTrue(try interrupted.history.isEmpty)
        XCTAssertThrowsError(try reopened.finish(first,history:history))
        let current = try reopened.begin(interrupted.followUp(message:"inspect"),model:"modelA")
        try reopened.fail(current,error:CancellationError())
        XCTAssertEqual(try reopened.list().first?.status,.interrupted)
    }

    func testOwnerEndpointProjectAndModeCannotChange() throws {
        let worker = try workers.begin(request,model:"original")
        try workers.finish(worker,history:history)
        let saved = try XCTUnwrap(workers.list().first)
        let follow = try saved.followUp(message:"continue")
        for (owner,project,site) in [("other","app",endpoint),("demo","app2",endpoint),
                                     ("demo","app","https://other.invalid/v1/responses")] {
            let other = BotWorkers(botID:owner,project:project,endpoint:site,store:BotStore(directory:folder))
            XCTAssertTrue(try other.list().isEmpty)
            XCTAssertThrowsError(try other.begin(follow,model:"original"))
        }
        for (model,write) in [("changed",true),("original",false)] {
            let invalid = AgentPool.Request(id:saved.id,taskName:saved.taskName,message:"test",
                                            model:model,history:history,writable:write)
            XCTAssertThrowsError(try workers.begin(invalid,model:model))
        }
        XCTAssertThrowsError(try saved.followUp(message:"   "))
        XCTAssertThrowsError(try saved.followUp(message:String(repeating:"x",count:16385)))
    }
}
