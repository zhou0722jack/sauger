import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private actor CommitPatchRelay: Transport {
    let patch: String
    private var sent = false
    init(patch: String) { self.patch = patch }

    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        if !sent {
            sent = true
            return [["type":"function_call","call_id":"edit","name":"apply_patch","arguments":try json(["patch":patch])]]
        }
        return [["type":"message","role":"assistant","content":[["type":"output_text","text":"written"]]]]
    }
}

final class BotDeliveryCommitTests: XCTestCase {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let bot = BotIdentity(name:"Delivery")
    private var root: URL { base.appendingPathComponent("Delivery") }
    private var store: BotStore { BotStore(directory:base) }
    private var runtime: BotRuntime!
    private var tools: LocalTools!
    private var workers: BotWorkers { runtime.workers }
    private let manual = String(repeating:"a",count:40)
    private let automatic = String(repeating:"b",count:40)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try store.upsert(bot)
        try configure(patch:"*** Begin Patch\n*** Add File: worker.txt\n+worker\n*** End Patch")
    }

    private func configure(patch: String) throws {
        let agent = Agent(connection:try Connection("https://delivery.invalid",model:"test",key:"test"),
                          relay:CommitPatchRelay(patch:patch))
        runtime = try BotRuntime(bot:bot,agent:agent,root:root,store:store,documentsDirectory:base,
            conversation:"original",originKind:.botTask,expectedRootFingerprint:BotWorkspace.directoryFingerprint(root),
            enforceBinding:true,userTurnID:UUID())
        tools = LocalTools(workspace:try Workspace(root),shell:Shell(root:root,enabled:false),
                           review:{ _ in "yes" },emit:{ _ in },fullAccess:{ true })
        tools.features = try TurnTools(agent:agent,tools:tools,autonomous:false,botRuntime:runtime,memoryDirectory:base) { "" }
    }

    override func tearDownWithError() throws {
        for worker in try workers.list() {
            if let ac = worker.autoCommit, let id = ac.replicaID, let identity = ac.replicaIdentity {
                try ParallelWorkspace.releaseRetainedReplica(id:id,expectedIdentity:identity)
            }
        }
        try FileManager.default.removeItem(at:base)
    }

    private func item() throws -> BotItem { try XCTUnwrap(BotItems.all(store).first) }

    @discardableResult
    private func tool(_ name: String, _ args: Object = [:]) async throws -> Object {
        var values = args
        if name != "item_create" {
            let card = try item()
            values["item_id"] = card.id
            if name != "item_show" { values["revision"] = card.revision }
        }
        let raw = try await tools.run(name,values)
        return try object(XCTUnwrap(raw as? String))
    }

    private func runWorker() async throws -> BotWorker {
        try await tool("item_create",["title":"Delivery","key":"one"])
        try await tool("item_start")
        _ = try await runtime.worker(.init(id:"agent",taskName:"proof",message:"write",model:nil,history:[],writable:true),
                                     parent:tools)
        let worker = try XCTUnwrap(workers.list().first)
        XCTAssertEqual(worker.status,.completed)
        XCTAssertEqual(worker.autoCommit?.repoDirectoryFingerprint,try BotWorkspace.directoryFingerprint(root))
        XCTAssertEqual(worker.autoCommit?.repoDirectoryFingerprint,worker.rootFingerprint)
        XCTAssertEqual(worker.autoCommit?.deliveryItemID,try item().id)
        XCTAssertTrue(ParallelWorkspace.retainedReplicaExists(id:try XCTUnwrap(worker.autoCommit?.replicaID)))
        return worker
    }

    func testUnmodifiedWorkerProvenanceAndLegacyFingerprintDoNotReplay() async throws {
        let worker = try await runWorker()
        let id = try XCTUnwrap(worker.autoCommit?.replicaID)
        let legacy = try XCTUnwrap(worker.autoCommit?.replicaIdentity)
        XCTAssertNotEqual(legacy,worker.rootFingerprint)
        XCTAssertEqual(worker.autoCommit?.state,.retained) // No repository.
        for state in [BotWorkerAutoCommit.State.scheduled,.processing] {
            try workers.updateAutoCommit(workerID:worker.id,expectedAttempt:worker.attempt) { record,_ in
                record.autoCommit?.repoDirectoryFingerprint = "123:456"
                record.autoCommit?.gitMetadataFingerprint = "unknown"
                record.autoCommit?.state = state
                record.autoCommit?.deadline = .distantPast
                record.autoCommit?.commitSHA = self.automatic
                return true
            }
            let manager = BotSubagentAutoCommitManager(store:store)
            XCTAssertTrue(manager.processDue(botID:bot.id,author:GitAuthor()).committed.isEmpty)
            XCTAssertEqual(try workers.list().first?.autoCommit?.state,.retained)
            XCTAssertTrue(ParallelWorkspace.retainedReplicaExists(id:id))
            XCTAssertFalse(try item().linksCommit(project:"Delivery",sha:automatic,store:store))
        }
    }

    func testReceiptScopeAttemptReplayAndManualHistory() async throws {
        let worker = try await runWorker()
        let card = try item()
        try BotItems.mutate(card.id,revision:card.revision,store:store) {
            $0.delivery?.commits = [manual,manual.uppercased()]
            try $0.record(.edit,"manual")
        }
        var copy = worker
        copy.autoCommit?.commitSHA = automatic
        let original = try item()
        XCTAssertEqual(original.commitSHAs(workers:[copy]),[manual])
        copy.autoCommit?.state = .committed
        XCTAssertEqual(original.commitSHAs(workers:[copy,copy]),[manual,automatic])
        var stale = copy
        stale.autoCommit?.attempt = "different"
        XCTAssertEqual(original.commitSHAs(workers:[stale]),[manual])
        stale = copy
        stale.autoCommit?.deliveryItemID = UUID().uuidString
        XCTAssertEqual(original.commitSHAs(workers:[stale]),[manual])
        var legacy = original
        legacy.delivery?.workerPermits = nil
        copy.autoCommit?.deliveryItemID = nil
        XCTAssertEqual(legacy.commitSHAs(workers:[copy]),[manual,automatic])
        legacy.delivery?.receipts = []
        XCTAssertEqual(legacy.commitSHAs(workers:[copy]),[manual])
        legacy.delivery?.workerIDs = []
        XCTAssertEqual(legacy.commitSHAs(workers:[copy]),[manual])
        try workers.updateAutoCommit(workerID:worker.id,expectedAttempt:worker.attempt) { record,_ in
            record.autoCommit?.commitSHA = automatic
            record.autoCommit?.state = .committed
            return true
        }
        let settled = try XCTUnwrap(workers.list().first)
        let receipt = try item()
        XCTAssertEqual(receipt.verifiedCommits?.count,1)
        XCTAssertTrue(receipt.linksCommit(project:"Delivery",sha:automatic.uppercased(),store:store))
        XCTAssertFalse(receipt.linksCommit(project:"Other",sha:automatic,store:store))
        XCTAssertFalse(receipt.linksCommit(project:"Delivery",sha:String(automatic.prefix(8)),store:store))
        try BotDeliveryCommit.record(settled,store:store)
        XCTAssertEqual(try item(),receipt)
        let result = try await tool("item_show")
        XCTAssertEqual(result["commits"] as? [String],[manual,automatic])
        let next = try workers.begin(settled.followUp(message:"next"),model:"test",
                                     originConversationID:"original",rootFingerprint:worker.rootFingerprint)
        XCTAssertNotEqual(next.attempt,worker.attempt)
        XCTAssertNil(BotDeliveryCommit(next,item:receipt))
        XCTAssertEqual(try item().commitSHAs(workers:[next]),[manual,automatic])
        _ = try BotDelivery.attach(next,origin:XCTUnwrap(runtime.deliveryOrigin),focus:card.id,store:store)
        try workers.fail(next,error:Failure("new attempt"))
        XCTAssertEqual(try item().commitSHAs(workers:workers.list()),[manual,automatic])
        try ParallelWorkspace.releaseRetainedReplica(id:XCTUnwrap(worker.autoCommit?.replicaID),
                                                    expectedIdentity:XCTUnwrap(worker.autoCommit?.replicaIdentity))
    }

    #if SAUGER_NATIVE_GIT && (os(Linux) || os(macOS))
    // Run through the actual worker and the default manager. No replacement
    // provenance, fingerprint closure, or pre-populated commit receipt.
    private func git(_ args: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath:"/usr/bin/git")
        process.currentDirectoryURL = root
        process.arguments = args
        process.environment = ["PATH":"/usr/bin:/bin","GIT_CONFIG_NOSYSTEM":"1","GIT_CONFIG_GLOBAL":"/dev/null",
                               "GIT_AUTHOR_NAME":"Test","GIT_AUTHOR_EMAIL":"a@example.invalid",
                               "GIT_COMMITTER_NAME":"Test","GIT_COMMITTER_EMAIL":"a@example.invalid"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure("isolated git command failed") }
        return String(decoding:output.fileHandleForReading.readDataToEndOfFile(),as:UTF8.self)
            .trimmingCharacters(in:.newlines)
    }

    private func initializeGit() throws -> String {
        _ = try git("init","-q","-b","main")
        try Data("initial\n".utf8).write(to:root.appendingPathComponent("manual.txt"))
        _ = try git("add","manual.txt")
        _ = try git("commit","-qm","manual")
        try Data("existing user edit\n".utf8).write(to:root.appendingPathComponent("manual.txt"))
        try Data("staged\n".utf8).write(to:root.appendingPathComponent("staged.txt"))
        _ = try git("add","staged.txt")
        try Data("untracked\n".utf8).write(to:root.appendingPathComponent("untracked.txt"))
        return try git("rev-parse","HEAD")
    }

    func testRealWorkerDueCommitAndRestartProjection() async throws {
        let baseSHA = try initializeGit()
        let status = try git("status","--porcelain")
        let worker = try await runWorker()
        let due = try XCTUnwrap(worker.autoCommit?.deadline)
        try await tool("item_link",["kind":"commit","value":baseSHA])
        let author = GitAuthor(name:"Test",email:"t@example.invalid")
        let early = BotSubagentAutoCommitManager(store:store,clock:{ due.addingTimeInterval(-1) })
        XCTAssertEqual(early.processDue(botID:bot.id,author:author).deferred,[worker.id])
        let manager = BotSubagentAutoCommitManager(store:store,clock:{ due })
        let result = manager.processDue(botID:bot.id,author:author)
        XCTAssertEqual(result.committed,[worker.id],"\(result.retained)")
        let sha = try git("rev-parse","HEAD")
        XCTAssertNotEqual(sha,baseSHA)
        XCTAssertEqual(try git("diff","--name-only",baseSHA,sha),"worker.txt")
        XCTAssertEqual(try git("status","--porcelain"),status)
        XCTAssertFalse(ParallelWorkspace.retainedReplicaExists(id:try XCTUnwrap(worker.autoCommit?.replicaID)))
        let reopened = try item()
        XCTAssertTrue(reopened.linksCommit(project:"Delivery",sha:sha,store:store))
        XCTAssertTrue(reopened.linksCommit(project:"Delivery",sha:baseSHA,store:store))
        XCTAssertEqual(reopened.verifiedCommits?.first?.attempt,worker.attempt)
        let restart = BotSubagentAutoCommitManager(store:store,clock:{ due.addingTimeInterval(60) })
        XCTAssertTrue(restart.processDue(botID:bot.id,author:author).committed.isEmpty)
        try await tool("item_link",["kind":"commit","value":sha])
        XCTAssertEqual(try item(),reopened)
        let shown = try await tool("item_show")
        XCTAssertEqual(shown["commits"] as? [String],[baseSHA,sha])
        XCTAssertEqual(try git("rev-parse","HEAD"),sha)
    }

    func testSamePathAlreadyDirtyBeforeMergeIsRetained() async throws {
        let head = try initializeGit()
        try configure(patch:"*** Begin Patch\n*** Update File: manual.txt\n@@\n existing user edit\n+worker\n*** End Patch")
        let worker = try await runWorker()
        XCTAssertEqual(try tools.workspace.read("manual.txt"),"existing user edit\nworker\n")
        XCTAssertEqual(worker.autoCommit?.state,.retained)
        XCTAssertEqual(try git("rev-parse","HEAD"),head)
        XCTAssertNil(try item().verifiedCommits)
    }

    func testUserStagedDuringCountdownIsNotOverwritten() async throws {
        let head = try initializeGit()
        let worker = try await runWorker()
        let due = try XCTUnwrap(worker.autoCommit?.deadline)
        let output = root.appendingPathComponent("worker.txt")
        try Data("staged user version\n".utf8).write(to:output)
        _ = try git("add","worker.txt")
        try Data("worker\n".utf8).write(to:output)
        let manager = BotSubagentAutoCommitManager(store:store,clock:{ due })
        XCTAssertNotNil(manager.processDue(botID:bot.id,author:GitAuthor()).retained[worker.id])
        XCTAssertEqual(try git("show",":worker.txt"),"staged user version")
        XCTAssertEqual(try git("rev-parse","HEAD"),head)
        XCTAssertTrue(ParallelWorkspace.retainedReplicaExists(id:try XCTUnwrap(worker.autoCommit?.replicaID)))
    }

    func testIgnoredTargetCannotBypassPathOwnershipCheck() async throws {
        let head = try initializeGit()
        try Data("worker.txt\n".utf8).write(to:root.appendingPathComponent(".git/info/exclude"))
        let worker = try await runWorker()
        let due = try XCTUnwrap(worker.autoCommit?.deadline)
        let manager = BotSubagentAutoCommitManager(store:store,clock:{ due })
        XCTAssertNotNil(manager.processDue(botID:bot.id,author:GitAuthor()).retained[worker.id])
        XCTAssertEqual(try git("rev-parse","HEAD"),head)
        XCTAssertTrue(ParallelWorkspace.retainedReplicaExists(id:try XCTUnwrap(worker.autoCommit?.replicaID)))
    }
    #endif
}
