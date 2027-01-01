import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private actor DeliveryRelay: Transport {
    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? Object)
        let input = try XCTUnwrap(body["input"] as? [Object])
        let prompt = input.last?["content"] as? String ?? ""
        if prompt.contains("produce-file") {
            let patch = "*** Begin Patch\n*** Add File: output.txt\n+Delivered\n*** End Patch"
            return [["type":"function_call","name":"apply_patch","call_id":"write","arguments":try json(["patch":patch])]]
        }
        if prompt.contains("verify-file") {
            XCTAssertTrue(prompt.contains("worker result"))
            return [["type":"function_call","name":"read_file","call_id":"verify","arguments":try json(["path":"output.txt"])]]
        }
        if input.last?["call_id"] as? String == "verify" {
            XCTAssertTrue((input.last?["output"] as? String)?.contains("Delivered") == true)
        }
        return [["type":"message","role":"assistant","content":[["type":"output_text","text":"worker result"]]]]
    }
}

/// Exercise the real Agent tool loop, not just the API used by the UI.
private actor DeliveryReviewRelay: Transport {
    private let item: BotItem
    private let run: BotRun
    private var step = 0
    private var revision = 0
    private let worker = DeliveryRelay()
    init(item: BotItem, run: BotRun) { self.item = item; self.run = run }

    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? Object)
        let names = Set((body["tools"] as? [Object] ?? []).compactMap { $0["name"] as? String })
        if !names.contains("item_show") { return try await worker.send(request,delta:delta) }
        XCTAssertTrue(names.isSubset(of:BotDelivery.Claim.allowed))
        let input = try XCTUnwrap(body["input"] as? [Object])
        let output = input.last?["output"] as? String ?? ""
        func call(_ name: String, _ args: Object) throws -> [Object] {
            [["type":"function_call","name":name,"call_id":"command-\(step)","arguments":try json(args)]]
        }
        defer { step += 1 }
        let task: Object = ["run_id":run.id,"task_id":run.jobs[0].id]
        switch step {
        case 0: return try call("task_show",task)
        case 1:
            XCTAssertTrue(output.contains("temporary failure"),output)
            return try call("task_retry",task)
        case 2: return try call("run_execute",["run_id":run.id])
        case 3:
            XCTAssertTrue(output.contains("worker result"),output)
            return try call("read_file",["path":"output.txt"])
        case 4:
            XCTAssertTrue(output.contains("Delivered"),output)
            return try call("item_show",["item_id":item.id])
        case 5:
            revision = try XCTUnwrap(object(output)["revision"] as? Int)
            return try call("item_check",["item_id":item.id,"revision":revision,
                "goal_id":try XCTUnwrap(item.delivery?.goals.first?.id),"level":"inspection","passed":true,
                "evidence":"read output.txt containing Delivered","file":"output.txt"])
        case 6:
            revision = try XCTUnwrap(object(output)["revision"] as? Int)
            return try call("item_complete",["item_id":item.id,"revision":revision])
        default:
            XCTAssertTrue(output.contains("done"),output)
            return [["type":"message","role":"assistant","content":[["type":"output_text","text":"verified"]]]]
        }
    }
}

final class BotDeliveryTests: XCTestCase {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var root: URL { base.appendingPathComponent("project") }
    private var store: BotStore { BotStore(directory:base) }
    private let bot = BotIdentity(name:"Delivery")
    private let other = BotIdentity(name:"Review")
    private var runtime: BotRuntime!
    private var parent: LocalTools!
    private var origin: BotDelivery.Origin { runtime.deliveryOrigin! }
    private var ledger: BotRuns { BotRuns(store:store) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try store.upsert(bot)
        try store.upsert(other)
        let agent = Agent(connection:try Connection("https://example.invalid",model:"demo",key:"mock"),relay:DeliveryRelay())
        runtime = try BotRuntime(bot:bot,agent:agent,root:root,store:store,documentsDirectory:base,conversation:"home")
        parent = LocalTools(workspace:try Workspace(root),shell:Shell(root:root),review:{ _ in "yes" },emit:{_ in})
        parent.features = try TurnTools(agent:agent,tools:parent,autonomous:false,botRuntime:runtime,memoryDirectory:base) { "" }
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at:base) }

    @discardableResult
    private func tool(_ name: String, _ args: Object, on card: BotItem? = nil) async throws -> Object {
        var values = args
        if let card {
            values["item_id"] = card.id
            values["revision"] = card.revision
        }
        let response = try await parent.run(name,values)
        return try object(XCTUnwrap(response as? String))
    }

    private func card() throws -> BotItem { try XCTUnwrap(BotItems.list(botID:bot.id,store:store).first) }
    private func create() async throws {
        try await tool("item_create",["title":"Deliver","key":"stable"])
    }

    private func bind(_ run: BotRun) throws {
        try ledger.create(run)
        try BotRunBinding.bindCreated(runID:run.id,botID:bot.id,conversation:origin.chat,
                                       project:origin.project,endpoint:origin.endpoint,store:store)
    }

    private func verify(level: String = "test", file: String? = nil) async throws {
        if try card().delivery?.goals.isEmpty == true {
            try await tool("item_goal",["name":"Result","criterion":"passes","steps":"inspect","level":"test"],on:card())
        }
        var values: Object = ["goal_id":try XCTUnwrap(card().delivery?.goals.first?.id),"level":level,
                              "evidence":"test report for output","passed":true]
        if let file { values["file"] = file }
        try await tool("item_check",values,on:card())
    }

    private func claim(_ enabled: Bool = true) throws -> BotDelivery.Claim? {
        try BotDelivery.claim(origin:origin,workspace:parent.workspace,enabled:enabled,store:store)
    }

    func testChatCardReplayStaleEditHandoffAndPlanningFence() async throws {
        let names = try runtime.filter([]).compactMap { $0["name"] as? String }
        XCTAssertTrue(BotItemTools.names.isSubset(of:Set(names)))
        XCTAssertTrue(BotItemTools.names.isSubset(of:DynamicToolsetID.botOps.toolNames))
        let planning = try BotRuntime(bot:bot,agent:runtime.agent,root:root,store:store,documentsDirectory:base,
            conversation:"home",planOnly:BotItemTools.planningOnly("先记录，暂不执行"))
        XCTAssertTrue(planning.permits("item_create"))
        for name in ["item_start","run_execute","spawn_agent","exec_command","apply_patch","item_complete"] {
            XCTAssertFalse(planning.permits(name))
        }
        try await create()
        let first = try card()
        try await tool("item_update",["title":"Renamed"],on:first)
        try await create()
        XCTAssertEqual(try card().title,"Renamed")
        XCTAssertEqual(try card().status,.planned)
        XCTAssertNil(try claim())
        do { try await tool("item_comment",["text":"stale"],on:first); XCTFail("stale revision") } catch {}
        try await tool("item_comment",["text":"review"],on:card())
        let list = try await tool("item_list",["query":"review"])
        XCTAssertEqual(list["total"] as? Int,1)
        try await tool("item_assign",["bot_id":other.id],on:card())
        XCTAssertEqual(try BotItems.list(botID:other.id,store:store).first?.id,first.id)
        do { try await create(); XCTFail("reassigned card must not be duplicated") } catch {}
        XCTAssertEqual(try BotItems.all(store).count,1)
    }

    func testConcurrentRecordAcrossReopenedStores() async throws {
        let origin = origin
        let base = base
        let ids = try await withThrowingTaskGroup(of:String.self) { group in
            for _ in 0..<12 {
                group.addTask { try BotDelivery.record(origin,title:"Deliver",key:"stable",store:BotStore(directory:base)).id }
            }
            var ids = Set<String>()
            for try await id in group { ids.insert(id) }
            return ids
        }
        XCTAssertEqual(ids.count,1)
        XCTAssertEqual(try BotItems.all(store).count,1)
    }

    func testIndependentEvidenceLevelsWaitAndInvalidatedFile() async throws {
        try await create()
        try await tool("item_start",[:],on:card())
        try await verify(level:"build")
        XCTAssertTrue(try BotDelivery.gaps(card(),workspace:parent.workspace,store:store).contains { $0.contains("编译") })
        try await tool("item_goal",["name":"Handset","criterion":"opens","steps":"launch app","level":"device"],on:card())
        let device = try XCTUnwrap(card().delivery?.goals.last?.id)
        try await tool("item_check",["goal_id":device,"level":"simulation","passed":true,"evidence":"preview"],on:card())
        XCTAssertEqual(try BotDelivery.gaps(card(),workspace:parent.workspace,store:store).count,2)
        try await tool("item_check",["goal_id":device,"level":"device","passed":true,"evidence":"manual"],on:card())
        let file = root.appendingPathComponent("proof.txt")
        try Data("log".utf8).write(to:file)
        try await verify(file:"proof.txt")
        try await tool("item_link",["kind":"file","value":"proof.txt"],on:card())
        try await tool("item_wait",["reason":"verify","wake":"after sample arrives"],on:card())
        XCTAssertNil(try claim())
        XCTAssertThrowsError(try BotDelivery.complete(card(),workspace:parent.workspace,store:store))
        try await tool("item_start",[:],on:card())
        try FileManager.default.removeItem(at:file)
        XCTAssertThrowsError(try BotDelivery.complete(card(),workspace:parent.workspace,store:store))
        try Data("new file".utf8).write(to:file)
        try await verify(file:"proof.txt")
        try await tool("item_link",["kind":"file","value":"proof.txt"],on:card())
        let latest = try card()
        XCTAssertThrowsError(try BotItems.setStatus(latest.id,status:.done,revision:latest.revision,store:store))
        XCTAssertEqual(try BotItems.setStatus(latest.id,status:.done,revision:latest.revision,
                                              workspace:parent.workspace,store:store).status,.done)
    }

    func testPartialDecisionsIndependentExecutionAndAuthoritativeGateFence() async throws {
        var run = BotRun(botID:bot.id,objective:"Release",scopeProject:origin.project)
        let a = BotJob(title:"A",spec:"choose a"), b = BotJob(title:"B",spec:"choose b")
        let independent = BotJob(title:"Independent",spec:"preflight")
        for job in [a,b,independent] { try run.add(job) }
        try bind(run)
        let gate = try BotGates.create(botID:bot.id,runID:run.id,jobID:a.id,question:"question A",store:store)
        let second = try BotGates.create(botID:bot.id,runID:run.id,jobID:b.id,question:"question B",store:store)
        XCTAssertEqual(try card().status,.needsYou)
        let id = try card().id
        try await verify()
        try await tool("run_execute",["run_id":run.id])
        XCTAssertEqual(try ledger.load(run.id).jobs.map(\.status),[.blocked,.blocked,.completed])
        try await tool("gate_resolve",["run_id":run.id,"gate_id":gate.id,"resolution":"suggestion"])
        XCTAssertEqual(try ledger.load(run.id).gates?.first?.resolution,"yes")
        XCTAssertEqual(try card().delivery?.gates,[second.id])
        let next = try XCTUnwrap(claim())
        XCTAssertNil(try claim())
        try next.authorize("run_execute",args:["run_id":run.id],store:store)
        XCTAssertThrowsError(try next.authorize("item_show",args:["item_id":"other"],store:store))
        let follow = try BotRuntime(bot:bot,agent:runtime.agent,root:root,store:store,documentsDirectory:base,
                                    conversation:"home",followUp:next)
        XCTAssertFalse(follow.permits("apply_patch"))
        _ = try await follow.execute(run.id,parent:parent)
        try BotDelivery.finish(next,text:"B pending",store:store)
        XCTAssertEqual(try ledger.load(run.id).jobs.map(\.status),[.completed,.blocked,.completed])
        XCTAssertEqual(try card().status,.needsYou)
        XCTAssertThrowsError(try BotDelivery.complete(card(),workspace:parent.workspace,store:store))
        // Reproduce a stale projection with all jobs completed but no answer in the run.
        try ledger.update(run.id) { state in
            try state.unblock(jobID:b.id)
            let d = try state.dispatch(jobID:b.id,workerID:"late")
            try state.finish(dispatchID:d.id,workerID:d.workerID,success:true,result:"ok")
        }
        try BotItems.mutate(id,revision:nil,store:store) { item in
            item.delivery?.gates = []
            try item.record(.edit,"simulate stale cache")
        }
        XCTAssertEqual(try BotDelivery.gaps(card(),workspace:parent.workspace,store:store),["待答决策 · question B"])
        XCTAssertThrowsError(try BotDelivery.complete(card(),workspace:parent.workspace,store:store))
        XCTAssertThrowsError(try BotItems.setStatus(id,status:.done,revision:card().revision,workspace:parent.workspace,store:store))
        XCTAssertEqual(try BotItems.all(store).count,1)
    }

    func testBoundRunMergeAndReviewReceipts() async throws {
        var run = BotRun(botID:bot.id,objective:"Deliver",scopeProject:origin.project)
        let source = BotJob(title:"source",spec:"produce-file")
        try run.add(source)
        try run.add(BotJob(title:"check",spec:"verify-file",dependencies:[source.id]))
        try bind(run)
        try await create()
        let id = try card().id
        try await tool("run_execute",["run_id":run.id])
        XCTAssertEqual(try card().id,id)
        XCTAssertEqual(try card().delivery?.workerIDs.count,2)
        XCTAssertEqual(try parent.workspace.read("output.txt"),"Delivered\n")
        XCTAssertEqual(try ledger.load(run.id).jobs.map(\.status),[.completed,.completed])
        let before = try card()
        try BotDelivery.recover(store:store)
        XCTAssertEqual(try card(),before)
        let review = try XCTUnwrap(claim())
        XCTAssertTrue(review.prompt.contains("worker result"))
        XCTAssertNil(try claim())
        try await verify(file:"output.txt")
        try await tool("item_complete",[:],on:card())
        try BotDelivery.finish(review,text:"late",store:store)
        XCTAssertEqual(try card().status,.done)
        XCTAssertNil(try claim())
    }

    func testWorkerFencingStopAndColdStart() async throws {
        try await create()
        try await tool("item_start",[:],on:card())
        try await verify()
        let request = AgentPool.Request(id:"w",taskName:"work",message:"inspect",model:nil,history:[],writable:false)
        let worker = try runtime.workers.begin(request,model:origin.model,originConversationID:origin.chat)
        try BotDelivery.attach(worker,origin:origin,store:store)
        XCTAssertNil(try claim())
        XCTAssertThrowsError(try BotDelivery.complete(card(),workspace:parent.workspace,store:store))
        try runtime.workers.finish(worker,history:[["role":"assistant","content":[["type":"output_text","text":"report"]]]])
        let settled = try card()
        try BotDelivery.notify(XCTUnwrap(runtime.workers.list().first),store:store)
        XCTAssertEqual(try card(),settled)
        XCTAssertNil(try claim(false))
        XCTAssertEqual(try card().status,.needsYou)
        let queued = try XCTUnwrap(claim())
        try BotDelivery.recover(store:store)
        XCTAssertThrowsError(try queued.validate(store:store))
        XCTAssertNil(try claim())
        try await tool("item_start",[:],on:card())
        try BotDelivery.stop(botID:bot.id,chat:origin.chat,store:store)
        XCTAssertNil(try claim())
        try await tool("item_cancel",["reason":"stop"],on:card())
        try BotDelivery.recover(store:store)
        XCTAssertEqual(try card().status,.canceled)
        XCTAssertNil(try claim())
    }

    func testOrphanAndNoRepeatAfterReview() async throws {
        try BotItems.create(BotItem(botID:bot.id,title:"Orphan",status:.working),store:store)
        try BotDelivery.audit(botID:bot.id,store:store)
        XCTAssertEqual(try card().status,.needsYou)
        let before = try card()
        try BotDelivery.audit(botID:bot.id,store:store)
        XCTAssertEqual(try card(),before)
        try await create()
        try await tool("item_start",[:],on:card())
        let review = try XCTUnwrap(claim())
        try BotDelivery.finish(review,text:"no evidence",store:store)
        XCTAssertNil(try claim())
    }

    func testModelReviewReadsFailureRequeuesExecutesDependenciesAndVerifiesArtifact() async throws {
        var run = BotRun(botID:bot.id,objective:"Deliver",scopeProject:origin.project)
        let first = BotJob(title:"Write",spec:"produce-file")
        try run.add(first)
        try run.add(BotJob(title:"Verify",spec:"verify-file",dependencies:[first.id]))
        try bind(run)
        try BotDelivery.start(run,origin:origin,store:store)
        try await tool("item_goal",["name":"Result","criterion":"Delivered","steps":"read file","level":"inspection"],on:card())
        try ledger.update(run.id) { state in
            let d = try state.dispatch(jobID:first.id,workerID:"failed")
            try state.finish(dispatchID:d.id,workerID:d.workerID,success:false,result:"temporary failure")
        }
        try BotDelivery.sync(run.id,store:store)
        let next = try XCTUnwrap(claim())
        let agent = Agent(connection:runtime.agent.connection,relay:DeliveryReviewRelay(item:try card(),run:run))
        let follow = try BotRuntime(bot:bot,agent:agent,root:root,store:store,documentsDirectory:base,
                                    conversation:"home",followUp:next)
        let tools: LocalTools = try XCTUnwrap(parent)
        let reply: String = try await follow.reviewDelivery(parent:tools,memoryDirectory:base)
        XCTAssertEqual(reply,"verified")
        try BotDelivery.finish(next,text:reply,store:store)
        XCTAssertEqual(try ledger.load(run.id).dispatches.map(\.status),[.failed,.succeeded,.succeeded])
        XCTAssertEqual(try card().status,.done)
        XCTAssertNil(try claim())
    }

    func testDecisionUsesUserAnswerWithoutSkillHeaderOrQuote() async throws {
        var run = BotRun(botID:bot.id,objective:"Deliver",scopeProject:origin.project)
        let job = BotJob(title:"A",spec:"choice")
        try run.add(job)
        try bind(run)
        try await create()
        let gate = try BotGates.create(botID:bot.id,runID:run.id,jobID:job.id,question:"choice",options:["Yes","No"],store:store)
        let quoted = "> /answer \(gate.id) No\n\n"
        let reference = BotChatInput(userText:"请解释选项",modelPrompt:quoted + "请解释选项")
        XCTAssertNil(try reference.recordDecision(in:runtime))
        XCTAssertNil(try BotChatInput(userText:"",modelPrompt:quoted).recordDecision(in:runtime))
        let answer = "/answer \(gate.id) Yes"
        let prompt = try ChatSlashSkillSelection.composePrompt(text:quoted + answer,selectedSkillIDs:["bot-operations"],
            authorizedWorkflowIDs:["builtin:bot-operations"])
        let input = BotChatInput(userText:answer,modelPrompt:prompt)
        XCTAssertEqual(try input.recordDecision(in:runtime)?.resolution,"Yes")
        XCTAssertTrue(try card().delivery?.gates.isEmpty == true)
        XCTAssertTrue(try ledger.load(run.id).dispatches.isEmpty)
    }

    func testOriginalChatChoiceIsScopedAndDoesNotPromoteAPlan() async throws {
        var run = BotRun(botID:bot.id,objective:"Deliver",scopeProject:origin.project)
        let a = BotJob(title:"A",spec:"choice"), b = BotJob(title:"B",spec:"other choice")
        try run.add(a)
        try run.add(b)
        try bind(run)
        try await create()
        let first = try BotGates.create(botID:bot.id,runID:run.id,jobID:a.id,question:"first",options:["Yes","No"],store:store)
        let second = try BotGates.create(botID:bot.id,runID:run.id,jobID:b.id,question:"second",options:["Yes","No"],store:store)
        let foreign = try BotRuntime(bot:bot,agent:runtime.agent,root:root,store:store,documentsDirectory:base,conversation:"other")
        XCTAssertNil(try foreign.answerDecision("/answer \(first.id) Yes"))
        XCTAssertNil(try runtime.answerDecision("Yes"))
        XCTAssertEqual(try runtime.answerDecision("/answer \(first.id) custom")?.resolution,"custom")
        XCTAssertEqual(try card().delivery?.gates,[second.id])
        XCTAssertEqual(try runtime.answerDecision("No")?.resolution,"No")
        XCTAssertEqual(try card().status,.planned)
        XCTAssertEqual(try BotItems.all(store).count,1)
        XCTAssertNil(try claim())
        XCTAssertTrue(try ledger.load(run.id).dispatches.isEmpty)
    }

    func testStandaloneWorkerGetsReturnAddressWithoutStartingExistingPlan() async throws {
        try await create()
        let request = AgentPool.Request(id:"standalone",taskName:"Deliver",message:"inspect",model:nil,history:[],writable:false)
        _ = try await runtime.worker(request,parent:parent)
        let cards = try BotItems.list(botID:bot.id,store:store)
        XCTAssertEqual(cards.count,2)
        XCTAssertEqual(cards.last?.status,.planned)
        XCTAssertEqual(cards.first?.delivery?.workerIDs,["standalone"])
        XCTAssertTrue(try XCTUnwrap(claim()).prompt.contains("worker result"))
    }
}
