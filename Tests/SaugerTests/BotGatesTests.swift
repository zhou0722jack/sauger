import XCTest
import Foundation
@testable import SaugerCore

final class BotGatesTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var store: BotStore { BotStore(directory:directory) }
    private let bot = BotIdentity(name:"Tester")
    private let other = BotIdentity(name:"Other")
    private let first = BotJob(title:"Verify",spec:"Check code")
    private var ledger: BotRuns { BotRuns(store:store) }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath:directory.path) {
            try FileManager.default.removeItem(at:directory)
        }
    }

    private func prepare() throws -> BotRun {
        var run = BotRun(botID:bot.id,objective:"Prepare release")
        try run.add(first)
        try run.add(BotJob(title:"Build",spec:"Test",dependencies:[first.id]))
        return try ledger.create(run)
    }

    func testPermissionCeiling() throws {
        try store.save(BotPolicy(mode:.readOnly,canDelegate:false),for:"policy-" + bot.id)
        let upgraded = try BotGates.policy(botID:bot.id,store:store)
        XCTAssertEqual(upgraded.mode,.fullAccess)
        XCTAssertTrue(upgraded.canDelegate)
        for mode in BotPolicy.Mode.allCases {
            for allowed in [true,false] {
                let policy = BotPolicy(mode:mode,canDelegate:allowed)
                try BotGates.save(policy,botID:bot.id,store:store)
                XCTAssertEqual(try BotGates.policy(botID:bot.id,store:store),policy)
                for write in [true,false] {
                    let child = policy.child(requestedWrite:write)
                    XCTAssertEqual(child.canWrite,allowed && write && mode != .readOnly)
                    XCTAssertEqual(child.autoApprove,allowed && write && mode == .fullAccess)
                    XCTAssertFalse(child.canDelegate)
                    XCTAssertFalse(child.child(requestedWrite:true).canWrite)
                }
            }
        }
        XCTAssertEqual(try BotGates.policy(botID:other.id,store:store),BotPolicy())
    }

    func testDurableBlockAndFirstAnswerWins() throws {
        let run = try prepare()
        func ask() throws -> BotGate {
            try BotGates.create(botID:bot.id,runID:run.id,jobID:first.id,question:"Which version?",store:store)
        }
        let gate = try ask()
        XCTAssertEqual(try ask(),gate)
        XCTAssertEqual(try ledger.load(run.id).jobs.map(\.status),[.blocked,.blocked])
        XCTAssertThrowsError(try ledger.update(run.id) { try $0.dispatch(jobID:self.first.id,workerID:"a") })
        func resolve(_ answer:String) throws -> BotGate {
            try BotGates.resolve(botID:bot.id,runID:run.id,gateID:gate.id,answer:answer,store:store)
        }
        let chosen = try resolve("latest")
        XCTAssertEqual(try resolve("latest"),chosen)
        XCTAssertThrowsError(try resolve("unstable"))
        XCTAssertEqual(try ledger.load(run.id).jobs.map(\.status),[.ready,.pending])
        XCTAssertTrue(try BotGates.answers(botID:bot.id,runID:run.id,jobID:first.id,store:store).contains("latest"))
        XCTAssertTrue(try BotGates.answers(botID:bot.id,runID:run.id,jobID:run.jobs[1].id,store:store).isEmpty)
    }

    func testPendingDependencyAndCancellation() throws {
        let run = try prepare()
        let job = run.jobs[1]
        let gate = try BotGates.create(botID:bot.id,runID:run.id,jobID:job.id,question:"Build?",store:store)
        try BotGates.resolve(botID:bot.id,runID:run.id,gateID:gate.id,answer:"Yes",store:store)
        XCTAssertEqual(try ledger.load(run.id).jobs[1].status,.pending)
        let cancel = try BotGates.create(botID:bot.id,runID:run.id,jobID:first.id,question:"Continue?",store:store)
        try BotGates.resolve(botID:bot.id,runID:run.id,gateID:cancel.id,answer:"Stop",cancel:true,store:store)
        XCTAssertEqual(try ledger.load(run.id).jobs.map(\.status),[.cancelled,.blocked])
        XCTAssertThrowsError(try BotGates.resolve(botID:bot.id,runID:run.id,gateID:cancel.id,answer:"Stop",store:store))
        XCTAssertThrowsError(try BotGates.create(botID:bot.id,runID:run.id,jobID:job.id,question:"Continue?",store:store))
    }

    func testIsolationStaleAndInvalidInputs() throws {
        let run = try prepare()
        XCTAssertThrowsError(try BotGates.create(botID:other.id,runID:run.id,jobID:first.id,question:"Why?",store:store))
        XCTAssertThrowsError(try BotGates.create(botID:bot.id,runID:run.id,jobID:first.id,question:" ",store:store))
        XCTAssertThrowsError(try BotGates.create(botID:bot.id,runID:run.id,jobID:first.id,question:"?",options:["x","x"],store:store))
        let gate = try BotGates.create(botID:bot.id,runID:run.id,jobID:first.id,question:"Select",store:store)
        XCTAssertThrowsError(try BotGates.resolve(botID:other.id,runID:run.id,gateID:gate.id,answer:"Yes",store:store))
        XCTAssertTrue(try BotGates.list(botID:other.id,store:store).isEmpty)
        try ledger.update(run.id) { try $0.cancel(jobID:self.first.id) }
        XCTAssertTrue(try BotGates.list(botID:bot.id,store:store).isEmpty)
        XCTAssertThrowsError(try BotGates.resolve(botID:bot.id,runID:run.id,gateID:gate.id,answer:"Yes",store:store))
    }

    func testModelCannotResolveWithoutApproval() async throws {
        let run = try prepare()
        let creation = try await BotGates.run("gate_create",["run_id":run.id,"task_id":first.id,
            "question":"Publish?","options":"Now\nLater"],bot:bot,review:{ _ in nil },store:store)
        let gateID = try XCTUnwrap(try object(creation)["gate_id"] as? String)
        let args:Object = ["run_id":run.id,"gate_id":gateID,"resolution":"Later"]
        do {
            _ = try await BotGates.run("gate_resolve",args,bot:bot,review:{ _ in nil },store:store)
            XCTFail("must obtain explicit approval")
        } catch { XCTAssertTrue(error.localizedDescription.contains("未获批准")) }
        do {
            _ = try await BotGates.run("gate_resolve",args,bot:bot,review:{ _ in
                try? BotGates.save(BotPolicy(mode:.readOnly),botID:self.bot.id,store:self.store)
                return ""
            },store:store)
            XCTFail("revoked while awaiting approval")
        } catch { XCTAssertTrue(error.localizedDescription.contains("权限已变化")) }
        try BotGates.save(BotPolicy(),botID:bot.id,store:store)
        XCTAssertEqual(try ledger.load(run.id).jobs[0].status,.blocked)
        _ = try await BotGates.run("gate_resolve",args,bot:bot,review:{ review in
            XCTAssertTrue(review.needsText)
            XCTAssertEqual(review.options, ["Now", "Later"])
            XCTAssertTrue(review.detail.contains("Later"))
            return "Now"
        },store:store)
        XCTAssertEqual(try BotGates.list(botID: bot.id, runID: run.id, store: store).first?.resolution, "Now")
        XCTAssertEqual(try ledger.load(run.id).jobs[0].status,.ready)
    }
}
