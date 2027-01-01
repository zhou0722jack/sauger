import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private actor HandoffRelay: Transport {
    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let body = try XCTUnwrap(request.httpBody)
        let text = String(decoding:body,as:UTF8.self)
        XCTAssertTrue(text.contains("criterion-A"))
        XCTAssertTrue(text.contains("approved-report-content"))
        XCTAssertTrue(text.contains("prior result"))
        XCTAssertFalse(text.contains("private-notes"))
        XCTAssertFalse(text.contains("hidden-value"))
        let requestObject = try XCTUnwrap(JSONSerialization.jsonObject(with:body) as? Object)
        let names = Set((requestObject["tools"] as? [Object] ?? []).compactMap { $0["name"] as? String })
        XCTAssertTrue(names.isSubset(of:LocalTools.workerTools),"\(names)")
        let input = try XCTUnwrap(requestObject["input"] as? [Object])
        if input.last?["call_id"] as? String != "inspect-target" {
            XCTAssertTrue(names.contains("read_file"))
            return [["type":"function_call","name":"read_file","call_id":"inspect-target",
                     "arguments":try json(["path":"handoff.txt"])]]
        }
        XCTAssertTrue((input.last?["output"] as? String)?.contains("target-artifact") == true)
        return [["type":"message","role":"assistant","content":[["type":"output_text","text":"checked-A"]]]]
    }
}

final class BotItemContinuationTests: XCTestCase {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let source = BotIdentity(name:"Source")
    let target = BotIdentity(name:"Target")
    let endpoint = "https://example.invalid/v1/responses"
    var store: BotStore { BotStore(directory:base) }
    var ledger: BotRuns { BotRuns(store:store) }
    var queue: BotWake { BotWake(store:store) }
    var scope: String { BotWorkspace.standaloneScopeID(botID:target.id) }
    var origin: BotDelivery.Origin {
        .init(botID:source.id,chat:"original",project:BotWorkspace.standaloneScopeID(botID:source.id),
              endpoint:endpoint,model:"model",fingerprint:nil)
    }
    var root: URL { base.appendingPathComponent("workspace") }
    var workspace: Workspace { get throws { try Workspace(root,mode:.botIsolated) } }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try store.upsert(source)
        try store.upsert(target)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at:base) }

    func card() throws -> BotItem { try XCTUnwrap(BotItems.all(store).first) }

    func makeRun() throws -> BotRun {
        var run = BotRun(botID:source.id,objective:"Review",scopeProject:origin.project)
        let first = BotJob(title:"A",spec:"inspect")
        try run.add(first)
        try run.add(BotJob(title:"B",spec:"report",dependencies:[first.id]))
        try ledger.create(run)
        try BotRunBinding.bindCreated(runID:run.id,botID:source.id,conversation:origin.chat,
                                      project:origin.project,endpoint:endpoint,store:store)
        try BotDelivery.start(run,origin:origin,store:store)
        return run
    }

    func draft(_ name: String, _ text: String, as kind: BotItemAttachment.Kind) throws -> BotItemAttachment.Draft {
        try .init(ChatAttachment(name:name,data:Data(text.utf8),kind:.text),as:kind)
    }

    func createTransfer() throws -> BotItem {
        var item = try BotDelivery.record(origin,title:"Review",key:"review",store:store)
        item = try BotItems.mutate(item.id,revision:item.revision,store:store) { card in
            card.delivery?.goals.append(.init(name:"A",criterion:"criterion-A",steps:"inspect",required:.test))
            card.delivery?.authorized = true
            try card.setStatus(.working,note:"progress")
        }
        let report = try draft("report.txt","approved-report-content",as:.report)
        let log = try draft("build.log","line one\nAuthorization: Basic hidden-value\n{\"apiKey\":\"hidden-value\"}",as:.file)
        item = try BotItems.comment(item,text:"prior result",attachments:[report,log],shareOnHandoff:true,store:store)
        let image = try ChatAttachment(name:"screen.jpg",data:Data([0xff,0xd8,0xff]),kind:.image)
        item = try BotItems.comment(item,text:"",attachments:[.init(image,as:.screenshot),
            draft("notes.txt","private-notes",as:.file)],store:store)
        return try BotItems.assign(item,to:target.id,store:store)
    }

    func claim() throws -> BotWake.Event? { try queue.claim(botID:target.id,project:scope,endpoint:endpoint) }
    func enable() throws { try queue.setAutomatic(true,botID:target.id,project:scope,endpoint:endpoint) }

    func testHandoffOriginalCardWithLocalAndOptedInAttachments() async throws {
        let item = try createTransfer()
        let refs = item.events.flatMap { $0.attachments ?? [] }
        XCTAssertEqual(refs.map(\.kind),[.report,.log,.screenshot,.file])
        let body = try String(decoding:refs[1].load(itemID:item.id,store:store).data,as:UTF8.self)
        XCTAssertTrue(body.contains("line one"))
        XCTAssertFalse(body.contains("hidden-value"))
        XCTAssertThrowsError(try refs[0].load(itemID:UUID().uuidString,store:store))
        XCTAssertThrowsError(try draft(".env","secret",as:.file))
        XCTAssertTrue(item.matches("report.txt"))
        XCTAssertEqual(item.delivery?.authorized,false)
        XCTAssertNil(try BotDelivery.claim(origin:origin,workspace:workspace,enabled:true,store:store))
        XCTAssertNil(try claim())
        try enable()
        let event = try XCTUnwrap(claim())
        let review = try BotItemHandoff.Review(event:event,bot:target,workspace:workspace,automatic:true,store:store)
        let agent = Agent(connection:try Connection(endpoint,model:"model",key:"mock"),relay:HandoffRelay())
        try Data("target-artifact".utf8).write(to:root.appendingPathComponent("handoff.txt"))
        let result = try await agent.reviewHandoff(review,guidance:"",validateHost:{})
        XCTAssertEqual(result,"checked-A")
        try review.finish(chat:"new-chat",reply:result)
        XCTAssertThrowsError(try review.finish(chat:"duplicate",reply:"ignored"))
        try queue.finish(event,success:true,result:"done")
        try BotDelivery.recover(store:store)
        XCTAssertEqual(try card().linkedChatID,"new-chat")
        XCTAssertEqual(try card().chatID,"original")
        XCTAssertEqual(try card().events.filter { $0.text.contains("checked-A") }.count,1)
        XCTAssertEqual(try BotItems.all(store).count,1)
        XCTAssertNil(try claim())
    }

    func testConcurrentHandoffClaimsPauseRevocationAndUserAssignment() async throws {
        let item = try createTransfer()
        let paused = try BotDelivery.pause(item,true,store:store)
        try enable()
        try BotDelivery.recover(store:store)
        try BotDelivery.reconcile(store:store)
        XCTAssertEqual(try queue.list(botID:target.id).count,1)
        XCTAssertNil(try claim())
        let resumed = try BotDelivery.pause(paused,false,store:store)
        let root = base, id = target.id, project = scope, url = endpoint
        let events = try await withThrowingTaskGroup(of:BotWake.Event?.self) { group in
            for _ in 0..<8 {
                group.addTask { try BotWake(store:BotStore(directory:root)).claim(botID:id,project:project,endpoint:url) }
            }
            var events = [BotWake.Event]()
            for try await event in group { if let event { events.append(event) } }
            return events
        }
        XCTAssertEqual(events.count,1)
        let review = try BotItemHandoff.Review(event:XCTUnwrap(events.first),bot:target,workspace:workspace,automatic:true,store:store)
        XCTAssertEqual(try review.validate().id,item.id)
        try BotGates.save(.init(mode:.readOnly),botID:target.id,store:store)
        XCTAssertThrowsError(try review.validate())
        try BotGates.save(.init(),botID:target.id,store:store)
        try queue.setAutomatic(false,botID:target.id)
        XCTAssertThrowsError(try review.validate())
        try enable()
        let mine = try BotItems.assign(resumed,to:nil,store:store)
        XCTAssertEqual(mine.status,.needsYou)
        XCTAssertTrue(mine.assignedToMe)
        XCTAssertThrowsError(try review.finish(chat:"wrong",reply:"late"))
        XCTAssertEqual(try card(),mine)
    }

    func testLostQueueWriteRepairedAndUnknownWakeNotReplayed() throws {
        _ = try createTransfer()
        try store.remove("wake-v1")
        try BotDelivery.recover(store:store)
        try enable()
        let event = try XCTUnwrap(claim())
        let restarted = BotWake(store:store,process:"after-restart")
        XCTAssertEqual(try restarted.recoverInterrupted(),1)
        try BotDelivery.recover(store:store)
        XCTAssertNil(try claim())
        XCTAssertEqual(try queue.list(botID:target.id).map(\.status),[.interrupted])
        XCTAssertEqual(try card().status,.needsYou)
        let after = try card()
        try BotDelivery.reconcile(store:store)
        XCTAssertEqual(try card(),after)
        XCTAssertThrowsError(try queue.finish(event,success:true,result:"late"))
    }

    func testReassignmentAndCancellationRetireObsoleteEvents() throws {
        let item = try createTransfer()
        let back = try BotItems.assign(item,to:source.id,store:store)
        let again = try BotItems.assign(back,to:target.id,store:store)
        XCTAssertNotEqual(again.handoff?.key,item.handoff?.key)
        XCTAssertEqual(try queue.list(botID:source.id).map(\.status),[.cancelled])
        XCTAssertEqual(try queue.list(botID:target.id).map(\.status),[.pending,.cancelled])
        let next = try XCTUnwrap(queue.list(botID:target.id).first)
        try queue.cancel(id:next.id,botID:target.id)
        try queue.clearHistory(botID:target.id)
        try BotDelivery.reconcile(store:store)
        XCTAssertNil(try card().handoff)
        try enable()
        XCTAssertNil(try claim())
        XCTAssertTrue(try queue.list(botID:target.id).isEmpty)
    }

    func testRelayChangeAndUnapprovedTransferAreRejected() async throws {
        let item = try BotDelivery.record(origin,title:"Review",key:"review",store:store)
        let agent = Agent(connection:try Connection(endpoint,model:"model",key:"test"))
        let runtime = try BotRuntime(bot:source,agent:agent,root:root,store:store,documentsDirectory:base,
                                     conversation:origin.chat,workspaceMode:.botIsolated)
        let parent = try LocalTools(workspace:workspace,shell:Shell(root:root),review:{ _ in nil },emit:{ _ in },fullAccess:{ true })
        do {
            _ = try await BotItemTools.run("item_assign",["item_id":item.id,"revision":item.revision,"bot_id":target.id],
                                            runtime:runtime,parent:parent)
            XCTFail("full access must not implicitly approve sending the card to another model")
        } catch {}
        XCTAssertEqual(try card().botID,source.id)
        XCTAssertTrue(try queue.list(botID:target.id).isEmpty)
        try BotItems.assign(item,to:target.id,store:store)
        let other = "https://other.invalid"
        try queue.setAutomatic(true,botID:target.id,project:scope,endpoint:other)
        let event = try XCTUnwrap(queue.claim(botID:target.id,project:scope,endpoint:other))
        let review = try BotItemHandoff.Review(event:event,bot:target,workspace:workspace,automatic:true,store:store)
        XCTAssertThrowsError(try review.validate())
    }

    func testPausedActiveReviewRemainsFencedAfterResume() throws {
        _ = try makeRun()
        let active = try XCTUnwrap(BotDelivery.claim(origin:origin,workspace:workspace,enabled:true,store:store))
        let paused = try BotDelivery.pause(card(),true,store:store)
        try BotDelivery.recover(store:store)
        XCTAssertEqual(try card(),paused)
        XCTAssertThrowsError(try active.validate(store:store))
        _ = try BotDelivery.pause(paused,false,store:store)
        XCTAssertNil(try BotDelivery.claim(origin:origin,workspace:workspace,enabled:true,store:store))
        XCTAssertEqual(try card().status,.needsYou)
    }

    func testWrongProjectAndRelayCannotReadTransferredData() async throws {
        let restricted = BotDelivery.Origin(botID:source.id,chat:"a",project:"repo",endpoint:endpoint,model:"model",fingerprint:"fp")
        let item = try BotDelivery.record(restricted,title:"private",key:"s",store:store)
        try BotItems.assign(item,to:target.id,store:store)
        try enable()
        let review = try BotItemHandoff.Review(event:XCTUnwrap(claim()),bot:target,workspace:workspace,automatic:true,store:store)
        XCTAssertThrowsError(try review.validate())
        let runtime = try BotRuntime(bot:target,agent:Agent(connection:Connection(endpoint,model:"model",key:"test")),
            root:root,store:store,documentsDirectory:base,conversation:"new",workspaceMode:.botIsolated)
        let parent = try LocalTools(workspace:workspace,shell:Shell(root:root),review:{ _ in nil },emit:{ _ in })
        do {
            _ = try await BotItemTools.run("item_show",["item_id":item.id],runtime:runtime,parent:parent)
            XCTFail("different workspace")
        } catch {}
    }

    func testSharedProjectRequiresSameDirectoryIdentityThroughoutHandoff() throws {
        let projects = try ProjectStore(documents:base)
        let repo = projects.root.appendingPathComponent("Repo",isDirectory:true)
        try FileManager.default.createDirectory(at:repo,withIntermediateDirectories:true)
        let location = BotWorkspaceTarget(folderID:"Repo",projectID:"Repo",isMainWorktree:true,isRepository:false)
        let binding = try BotWorkspace.bind(botID:source.id,target:location,projectStore:projects,store:store)
        try BotWorkspace.bind(botID:target.id,target:location,projectStore:projects,store:store)
        let origin = BotDelivery.Origin(botID:source.id,chat:"home",project:"Repo",endpoint:endpoint,model:"model",
                                        fingerprint:binding.directoryFingerprint)
        let item = try BotDelivery.record(origin,title:"Shared",key:"shared",store:store)
        try BotItems.assign(item,to:target.id,store:store)
        try queue.setAutomatic(true,botID:target.id,project:"Repo",endpoint:endpoint)
        let event = try XCTUnwrap(queue.claim(botID:target.id,project:"Repo",endpoint:endpoint))
        let review = try BotItemHandoff.Review(event:event,bot:target,workspace:Workspace(repo),automatic:true,store:store)
        XCTAssertEqual(try review.validate().id,item.id)
        try FileManager.default.moveItem(at:repo,to:base.appendingPathComponent("old"))
        try FileManager.default.createDirectory(at:repo,withIntermediateDirectories:true)
        XCTAssertThrowsError(try review.validate())
        XCTAssertThrowsError(try review.finish(chat:"stale",reply:"wrong directory"))
    }

    func testGateModesRecommendationsDeferralAndFirstAnswerAcrossRestart() async throws {
        let run = try makeRun()
        let args: Object = ["run_id":run.id,"task_id":run.jobs[0].id,"question":"choose","mode":"multiple",
                            "options":"A\nB\nC","recommended":"B"]
        let result = try await BotGates.run("gate_create",args,bot:source,review:{ _ in nil },store:store)
        XCTAssertEqual(try object(result)["recommended"] as? String,"B")
        let gate = try XCTUnwrap(ledger.load(run.id).gates?.first)
        try BotGates.deferAnswer(gate,botID:source.id,store:store)
        try BotDelivery.recover(store:store)
        XCTAssertNotNil(try ledger.load(run.id).gates?.first?.deferredAt)
        XCTAssertNil(try BotDelivery.claim(origin:origin,workspace:workspace,enabled:true,store:store))
        for invalid in ["X","A\nA",""] {
            XCTAssertThrowsError(try BotGates.resolve(botID:source.id,runID:run.id,gateID:gate.id,answer:invalid,store:store))
        }
        for valid in ["C\nA","A\nC"] {
            XCTAssertEqual(try BotGates.resolve(botID:source.id,runID:run.id,gateID:gate.id,answer:valid,store:store).resolution,"A\nC")
        }
        XCTAssertThrowsError(try BotGates.create(botID:source.id,runID:run.id,jobID:run.jobs[0].id,question:"test",
                                                options:["a"],mode:.single,recommended:"x",store:store))
        let single = try BotGates.create(botID:source.id,runID:run.id,jobID:run.jobs[0].id,question:"test",
                                         options:["a","b"],mode:.single,store:store)
        XCTAssertThrowsError(try BotGates.resolve(botID:source.id,runID:run.id,gateID:single.id,answer:"a\nb",store:store))
        _ = try await BotGates.run("gate_resolve",["run_id":run.id,"gate_id":single.id,"resolution":"a"],bot:source,
                                   review:{ XCTAssertEqual($0.decision?.mode,.single); return "b" },store:store)
        XCTAssertEqual(try ledger.load(run.id).gates?.last?.resolution,"b")
        let free = try BotGates.create(botID:source.id,runID:run.id,jobID:run.jobs[0].id,question:"other",store:store)
        try BotGates.resolve(botID:source.id,runID:run.id,gateID:free.id,answer:"任意文本",store:store)
        XCTAssertEqual(try ledger.load(run.id).jobs.map(\.status),[.ready,.pending])
    }

    func testKnownCompletionRecoversOnceWithoutReplayingParent() throws {
        let run = try makeRun()
        let d = try ledger.update(run.id) { try $0.dispatch(jobID:run.jobs[0].id,workerID:"worker") }
        let workers = BotWorkers(botID:source.id,project:origin.project,endpoint:endpoint,store:store)
        let request = AgentPool.Request(id:d.workerID,taskName:"A",message:"inspect",model:nil,history:[],writable:false)
        let worker = try workers.begin(request,model:"model",originConversationID:origin.chat)
        try BotDelivery.attach(worker,origin:origin,store:store)
        try workers.finish(worker,history:[["role":"assistant","content":[["type":"output_text","text":"result"]]]])
        XCTAssertEqual(try ledger.load(run.id).dispatches.first?.status,.running)
        try BotDelivery.recover(store:store)
        let first = try card()
        try BotDelivery.recover(store:store)
        XCTAssertEqual(try card(),first)
        XCTAssertEqual(try ledger.load(run.id).jobs.map(\.status),[.completed,.ready])
        XCTAssertEqual(try ledger.load(run.id).dispatches.map(\.status),[.succeeded])
        let review = try XCTUnwrap(BotDelivery.claim(origin:origin,workspace:workspace,enabled:true,store:store))
        try BotDelivery.reconcile(store:store)
        XCTAssertEqual(try review.validate(store:store).delivery?.claim,review.id)
        XCTAssertNil(try BotDelivery.claim(origin:origin,workspace:workspace,enabled:true,store:store))
    }

    func testUnknownDispatchAndPausedWaitNeverReplay() throws {
        let run = try makeRun()
        try ledger.update(run.id) { _ = try $0.dispatch(jobID:run.jobs[0].id,workerID:"gone") }
        try BotDelivery.recover(store:store)
        XCTAssertEqual(try ledger.load(run.id).dispatches.map(\.status),[.interrupted])
        XCTAssertNil(try BotDelivery.claim(origin:origin,workspace:workspace,enabled:true,store:store))
        let waiting = try BotItems.mutate(card().id,revision:nil,store:store) { item in
            item.delivery?.wait = .init(reason:"input",wake:"file received")
            try item.setStatus(.waiting,note:"waiting")
        }
        let paused = try BotDelivery.pause(waiting,true,store:store)
        try BotDelivery.recover(store:store)
        XCTAssertEqual(try card(),paused)
        XCTAssertEqual(try card().delivery?.wait?.wake,"file received")
        let closed = try BotItems.setStatus(paused.id,status:.canceled,revision:paused.revision,store:store)
        try BotDelivery.recover(store:store)
        XCTAssertEqual(try card(),closed)
    }

    func testOldBotCannotDispatchAfterTransfer() async throws {
        let run = try makeRun()
        try BotItems.assign(card(),to:target.id,store:store)
        let state = try await BotDAG.execute(runID:run.id,store:store,approved:run) { _,_ in
            XCTFail("original bot was dispatched")
            return "ignored"
        }
        XCTAssertTrue(state.dispatches.isEmpty)
        XCTAssertThrowsError(try BotDelivery.start(state,origin:origin,store:store))
    }
}
