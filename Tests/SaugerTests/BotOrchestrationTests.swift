import Foundation
import XCTest
@testable import SaugerCore

final class BotOrchestrationTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let bot = BotIdentity(name:"Coordinator")
    private var store: BotStore { BotStore(directory:directory) }
    private var ledger: BotRuns { BotRuns(store:store) }

    override func setUpWithError() throws { try store.upsert(bot) }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at:directory) }

    private func invoke(_ name:String,_ args:Object = [:],
                        review:@escaping (Review) async -> String? = { _ in XCTFail("Unexpected approval"); return nil },
                        execute:@escaping (String) async throws -> String = { _ in XCTFail("Unexpected dispatch"); return "" }) async throws -> Object {
        try object(await BotOrchestration.run(name,args,bot:bot,review:review,execute:execute,store:store))
    }

    private func reject(_ name:String,_ args:Object,review:@escaping (Review) async -> String? = {
        _ in XCTFail("Unexpected approval"); return nil
    }, file:StaticString = #filePath,line:UInt = #line) async {
        do {
            _ = try await invoke(name,args,review:review)
            XCTFail("Should have rejected \(name)",file:file,line:line)
        } catch {
            XCTAssertTrue(error is Failure,error.localizedDescription,file:file,line:line)
        }
    }

    func testToolGraphDispatchAndInspection() async throws {
        let catalog = BotOrchestration.specs()
        XCTAssertEqual(catalog.count,BotOrchestration.names.count)
        XCTAssertTrue(BotOrchestration.readOnlyNames.isSubset(of:BotOrchestration.names))
        XCTAssertNoThrow(try json(catalog))
        let created = try await invoke("run_create",["objective":"Review patch"])
        let run = try XCTUnwrap(created["run_id"] as? String)
        XCTAssertEqual(created["all_completed"] as? Bool,false)
        let a = try await invoke("task_create",["run_id":run,"title":"Write","spec":"edit"])
        let task = try XCTUnwrap(a["task_id"] as? String)
        let b = try await invoke("task_create",["run_id":run,"title":"Check","spec":"test","dependencies":task])
        XCTAssertEqual(b["status"] as? String,"pending")
        let ready = try await invoke("task_list",["run_id":run,"ready_only":true])
        XCTAssertEqual(ready["total"] as? Int,1)
        let database = store
        let result = try await invoke("run_execute",["run_id":run],review:{ approval in
            XCTAssertTrue(approval.detail.contains("edit") && approval.detail.contains("test"))
            return "ok"
        },execute:{ id in
            XCTAssertEqual(run,id)
            let finished = try await BotDAG.execute(runID:id,store:database) { job,_ in "done " + job.title }
            XCTAssertEqual(finished.dispatches.map(\.jobID),finished.jobs.map(\.id))
            return "scheduler returned"
        })
        XCTAssertEqual(result["all_completed"] as? Bool,true)
        let attempts = try await invoke("dispatch_list",["run_id":run,"task_id":task])
        let id = try XCTUnwrap((attempts["dispatches"] as? [Object])?.first?["dispatch_id"] as? String)
        let status = try await invoke("dispatch_show",["run_id":run,"dispatch_id":id])
        XCTAssertEqual(status["result"] as? String,"done Write")
        let detail = try await invoke("task_show",["run_id":run,"task_id":task])
        XCTAssertEqual(detail["attempts"] as? Int,1)
        await reject("run_execute",["run_id":run])
    }

    func testOwnershipSchemaAndPermissionLimits() async throws {
        let foreign = try ledger.create(botID:UUID().uuidString,objective:"private")
        await reject("run_show",["run_id":foreign.id])
        await reject("task_create",["run_id":foreign.id,"title":"other","spec":"test"])
        await reject("run_list",["offset":-1])
        await reject("run_create",["objective":"ok","bot_id":foreign.botID])
        await reject("task_update",["run_id":foreign.id,"task_id":"x","action":"completed"])
        await reject("dispatch_finish",[:])
        let local = try ledger.create(botID:bot.id,objective:"mine")
        await reject("task_create",["run_id":local.id,"spec":"test","title":"bad","dependencies":"unknown"])
        try BotGates.save(BotPolicy(mode:.readOnly),botID:bot.id,store:store)
        let visible = try await invoke("run_list")
        XCTAssertEqual(visible["total"] as? Int,1)
        await reject("run_create",["objective":"denied"])
        XCTAssertTrue(try ledger.load(local.id).jobs.isEmpty)
        var disabled = bot
        disabled.enabled = false
        try store.upsert(disabled)
        await reject("run_list",[:])
    }

    func testNoDispatchAfterDenialChangesOrPendingGate() async throws {
        let task = BotJob(title:"A",spec:"Test first")
        var draft = BotRun(botID:bot.id,objective:"Run")
        try draft.add(task)
        let run = try ledger.create(draft).id
        let args = ["run_id":run]
        let job = ["run_id":run,"task_id":task.id]
        await reject("run_execute",args,review:{ _ in nil })
        await reject("run_execute",args,review:{ _ in
            do { try self.ledger.update(run) { try $0.add(BotJob(title:"Changed",spec:"Not approved")) } }
            catch { XCTFail(error.localizedDescription) }
            return "ok"
        })
        XCTAssertTrue(try ledger.load(run).dispatches.isEmpty)
        func update(_ action:String,_ reason:String = "") -> Object {
            ["run_id":run,"task_id":task.id,"action":action,"reason":reason]
        }
        _ = try await invoke("task_update",update("hold","Waiting"))
        XCTAssertEqual(try ledger.load(run).jobs[0].status,.blocked)
        _ = try await invoke("task_update",update("resume"))
        await reject("task_update",update("hold","gate:fake"))
        _ = try BotGates.create(botID:bot.id,runID:run,jobID:task.id,question:"Confirm?",store:store)
        await reject("task_update",update("resume"))
        await reject("task_update",update("cancel"))
        let details = try await invoke("task_show",job)
        XCTAssertEqual(details["status"] as? String,"blocked")
        XCTAssertTrue((details["hold"] as? String)?.hasPrefix("gate:") == true)
    }

    func testRetryRequiresReviewAndNeverReplaysInterruptedDispatch() async throws {
        let task = BotJob(title:"job",spec:"spec")
        var draft = BotRun(botID:bot.id,objective:"jobs")
        try draft.add(task)
        let dispatch = try draft.dispatch(jobID:task.id,workerID:"w")
        try draft.finish(dispatchID:dispatch.id,workerID:"w",success:false,result:"failed")
        let run = try ledger.create(draft).id
        let args = ["run_id":run,"task_id":task.id]
        await reject("task_retry",args,review:{ _ in nil })
        XCTAssertEqual(try ledger.load(run).jobs[0].status,.failed)
        _ = try await invoke("task_retry",args,review:{ _ in "yes" })
        XCTAssertEqual(try ledger.load(run).ready.count,1)
        XCTAssertEqual(try ledger.load(run).dispatches.count,1)
        try ledger.update(run) {
            try $0.dispatch(jobID:task.id,workerID:"new")
            _ = $0.recoverInterrupted()
        }
        await reject("task_retry",args)
        XCTAssertEqual(try ledger.load(run).jobs[0].status,.failed)
    }
}
