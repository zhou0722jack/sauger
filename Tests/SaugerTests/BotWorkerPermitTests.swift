import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private struct TransferOnInspect: SubagentGitCommitter {
    let store: BotStore
    let recipient: String

    func inspectRepository(root: URL) throws -> SubagentGitRepoStatus {
        let item = try XCTUnwrap(BotItems.all(store).first)
        try BotItems.assign(item,to:recipient,store:store)
        return .init(isGitRepository:true,state:"none",branch:"main",headOID:"base",hasConflicts:false)
    }

    func commitPaths(root: URL, paths: [String], message: String, author: GitAuthor) throws -> SubagentGitCommitOutcome {
        XCTFail("revoked authorization must not commit")
        return .noChanges
    }
    func verifyCommitReachable(root: URL, sha: String) throws -> Bool { false }
}

private actor ReviewBoundaryRelay: Transport {
    enum Mode { case wait, fallback, retry }
    let mode: Mode
    let store: BotStore
    var count = 0
    init(_ mode: Mode, store: BotStore) { self.mode = mode; self.store = store }
    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        count += 1
        let card = try XCTUnwrap(BotItems.all(store).first)
        switch mode {
        case .wait:
            if count == 1 {
                let args: Object = ["item_id":card.id,"revision":card.revision,"reason":"need result","wake":"user confirms"]
                return [["type":"function_call","call_id":"wait","name":"item_wait","arguments":try json(args)]]
            }
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? Object)
            XCTAssertEqual(body["tool_choice"] as? String,"none")
            return [["type":"message","role":"assistant","content":[["type":"output_text","text":"waiting"]]]]
        case .fallback:
            _ = try BotDelivery.pause(card,true,store:store)
            throw UnsupportedSummary()
        case .retry:
            throw URLError(.timedOut)
        }
    }
}

final class BotWorkerPermitTests: XCTestCase {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let sender = BotIdentity(name:"Sender")
    private let target = BotIdentity(name:"Recipient")
    private var root: URL { base.appendingPathComponent("project") }
    private var store: BotStore { BotStore(directory:base) }
    private var ledger: BotRuns { BotRuns(store:store) }
    private var origin: BotDelivery.Origin {
        .init(botID:sender.id,chat:"home",project:"project",endpoint:"https://example.invalid/v1/responses",
              model:"demo",fingerprint:try? BotWorkspace.directoryFingerprint(root))
    }
    private var workers: BotWorkers {
        BotWorkers(botID:sender.id,project:origin.project,endpoint:origin.endpoint,store:store)
    }
    private var history: [Object] {
        [["role":"assistant","content":[["type":"output_text","text":"stale outcome"]]]]
    }
    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try store.upsert(sender)
        try store.upsert(target)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at:base) }
    private func card() throws -> BotItem { try XCTUnwrap(BotItems.all(store).first) }

    private func startRun() throws -> BotRun {
        var run = BotRun(botID:sender.id,objective:"audit",scopeProject:origin.project)
        try run.add(BotJob(title:"test",spec:"test"))
        try ledger.create(run)
        try BotRunBinding.bindCreated(runID:run.id,botID:sender.id,conversation:origin.chat,
                                      project:origin.project,endpoint:origin.endpoint,store:store)
        try BotDelivery.start(run,origin:origin,store:store)
        return run
    }

    private func attach(_ run: BotRun? = nil) throws -> (BotWorker,BotWorkerPermit) {
        if let run { _ = try ledger.update(run.id) { try $0.dispatch(jobID:run.jobs[0].id,workerID:"worker") } }
        let request = AgentPool.Request(id:"worker",taskName:"one",message:"inspect",model:nil,history:[],writable:true)
        let worker = try workers.begin(request,model:"demo",originConversationID:origin.chat,rootFingerprint:origin.fingerprint)
        let permit = try BotDelivery.attach(worker,origin:origin,store:store)
        return (worker,permit)
    }

    func testColdStartDoesNotAdoptSuccessAfterTransfer() throws {
        let run = try startRun()
        let (worker,_) = try attach(run)
        try workers.finish(worker,history:history)
        try BotItems.assign(card(),to:target.id,store:store)
        try BotDelivery.recover(store:store)
        XCTAssertEqual(try ledger.load(run.id).dispatches.map(\.status),[.interrupted])
        XCTAssertFalse(try card().events.contains { $0.text.contains("stale outcome") })
        XCTAssertEqual(try card().botID,target.id)
    }

    func testTransferBetweenWorkerAndDispatchSettlement() async throws {
        let run = try startRun()
        let token = try XCTUnwrap(card().delivery?.generation)
        let db = store, workers = workers, origin = origin, recipient = target.id, history = history
        let saved = try await BotDAG.execute(runID:run.id,store:db,approved:run,generation:token) { job,dispatch in
            let request = AgentPool.Request(id:dispatch.workerID,taskName:job.title,message:"x",model:nil,history:[],writable:true)
            let worker = try workers.begin(request,model:origin.model,originConversationID:origin.chat,rootFingerprint:origin.fingerprint)
            try BotDelivery.attach(worker,origin:origin,store:db)
            try workers.finish(worker,history:history)
            try BotItems.assign(XCTUnwrap(BotItems.all(db).first),to:recipient,store:db)
            return "stale outcome"
        }
        XCTAssertEqual(saved.dispatches.map(\.status),[.interrupted])
        XCTAssertFalse(try card().events.contains { $0.text.contains("stale outcome") })
    }

    func testPauseResumeDoesNotReviveInFlightWorker() throws {
        let (worker,permit) = try attach()
        let paused = try BotDelivery.pause(card(),true,store:store)
        _ = try BotDelivery.pause(paused,false,store:store)
        XCTAssertThrowsError(try permit.validate(store:store))
        XCTAssertThrowsError(try workers.finish(worker,history:history))
        XCTAssertEqual(try workers.list().first?.status,.interrupted)
        XCTAssertFalse(try card().events.contains { $0.text.contains("stale outcome") })
    }

    func testTransferDuringGitInspectionStopsAutoCommit() throws {
        let (worker,_) = try attach()
        try Data("kept".utf8).write(to:root.appendingPathComponent("output.txt"))
        let provenance = try ParallelWorkspace.AutoCommitProvenance(replicaID:UUID(),replicaIdentity:"fake",
            repoRootPath:root.path,repoDirectoryFingerprint:BotWorkspace.directoryFingerprint(root),
            gitMetadataFingerprint:"git",baselineBranch:"main",baselineHeadOID:"base",touchedPaths:["output.txt"],
            expectedAfterDigests:["output.txt":NativeZip.digest(Data("kept".utf8))])
        let scheduled = BotWorkerAutoCommit.scheduled(attempt:worker.attempt,provenance:provenance,completedAt:.distantPast)
        try workers.finish(worker,history:history,autoCommit:scheduled)
        let manager = BotSubagentAutoCommitManager(store:store,committer:TransferOnInspect(store:store,recipient:target.id),
                                                   gitFingerprinter:{ _ in "git" })
        let report = manager.processDue(botID:sender.id,author:GitAuthor(name:"author",email:"a@example.invalid"))
        XCTAssertEqual(try card().botID,target.id)
        XCTAssertTrue(report.committed.isEmpty)
        XCTAssertNotNil(report.retained[worker.id])
        XCTAssertEqual(try workers.list().first?.autoCommit?.state,.retained)
    }

    func testReusedWorkerCannotReattachOrSettleOldAttempt() throws {
        let (first,firstPermit) = try attach()
        try workers.finish(first,history:history)
        let completed = try XCTUnwrap(workers.list().first)
        let second = try workers.begin(completed.followUp(message:"next"),model:"demo",
                                       originConversationID:origin.chat,rootFingerprint:origin.fingerprint)
        let current = try BotDelivery.attach(second,origin:origin,store:store)
        XCTAssertThrowsError(try BotDelivery.attach(first,origin:origin,store:store))
        XCTAssertThrowsError(try firstPermit.validate(store:store))
        XCTAssertThrowsError(try workers.finish(first,history:history))
        try current.validate(store:store)
        try workers.finish(second,history:history)
        XCTAssertEqual(try workers.list().first?.turns,2)
    }

    private func runReview(_ mode: ReviewBoundaryRelay.Mode) async throws {
        _ = try startRun()
        let workspace = try Workspace(root)
        let claim = try XCTUnwrap(BotDelivery.claim(origin:origin,workspace:workspace,enabled:true,store:store))
        let script = ReviewBoundaryRelay(mode,store:store)
        let db = store
        let transport: Transport = mode == .retry ? RetryingTransport(script,sleep:{ _ in
            let card = try XCTUnwrap(BotItems.all(db).first)
            _ = try BotDelivery.pause(card,true,store:db)
        }) : script
        let agent = Agent(connection:try Connection(origin.endpoint,model:"demo",key:"mock"),relay:transport)
        let runtime = try BotRuntime(bot:sender,agent:agent,root:root,store:store,documentsDirectory:base,
            conversation:origin.chat,scopeProject:origin.project,expectedRootFingerprint:origin.fingerprint,followUp:claim)
        var tools = LocalTools(workspace:workspace,shell:Shell(root:root),review:{ _ in nil },emit:{ _ in })
        if mode == .wait {
            let reply = try await runtime.reviewDelivery(parent:tools,memoryDirectory:base)
            XCTAssertEqual(reply,"waiting")
            tools.features = try TurnTools(agent:agent,tools:tools,autonomous:false,botRuntime:runtime,memoryDirectory:base) { "" }
            do { _ = try await tools.run("list_files",["path":"."]); XCTFail("terminal review read") } catch {}
            try BotDelivery.finish(claim,text:reply,store:store)
            XCTAssertEqual(try card().status,.waiting)
            XCTAssertEqual(try card().delivery?.wait?.wake,"user confirms")
        } else {
            do { _ = try await runtime.reviewDelivery(parent:tools,memoryDirectory:base); XCTFail("paused") } catch {}
            XCTAssertTrue(try card().paused == true)
        }
        let count = await script.count
        XCTAssertEqual(count,mode == .wait ? 2 : 1)
    }
    func testWaitAllowsOnlyTextualClosingResponse() async throws { try await runReview(.wait) }
    func testPausedReviewBlocksSummaryFallback() async throws { try await runReview(.fallback) }
    func testPausedReviewBlocksTransportRetry() async throws { try await runReview(.retry) }
}
