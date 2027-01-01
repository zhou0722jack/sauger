import Foundation
import XCTest
@testable import SaugerCore

extension BotAutomationTests {
    func testAuditPauseResumeMissedPeriods() async throws {
        let row = try await create(["frequency":"daily","hour":9,"zone":"UTC"])
        let id = try XCTUnwrap(row["schedule_id"] as? String)
        try await invoke("schedule_control",["schedule_id":id,"revision":1,"operation":"pause"])
        let later = now.addingTimeInterval(86400 * 3)
        XCTAssertEqual(try tick(later),0)
        XCTAssertNil(try schedules.list(botID:bot.id).first?.nextFire)
        _ = try await BotAutomationTools.run("schedule_control",["schedule_id":id,"revision":2,"operation":"resume"],runtime:runtime,parent:tools,now:later)
        // A repeated resume must not reset the cursor between resume and tick.
        _ = try await BotAutomationTools.run("schedule_control",["schedule_id":id,"revision":3,"operation":"resume"],runtime:runtime,parent:tools,now:later)
        XCTAssertEqual(try tick(later),1)
        XCTAssertEqual(try tick(later),0)
        let first = try XCTUnwrap(ISO8601DateFormatter().date(from:"2026-03-08T09:00:00Z"))
        let next = try XCTUnwrap(ISO8601DateFormatter().date(from:"2026-03-11T09:00:00Z"))
        XCTAssertEqual(try wake.list(botID:bot.id).map(\.dueAt),[first])
        XCTAssertEqual(try schedules.list(botID:bot.id).first?.nextFire,next)
        XCTAssertEqual(try tick(next.addingTimeInterval(-1)),0)
        XCTAssertEqual(try tick(next),1)
        XCTAssertEqual(try tick(next),0)
        XCTAssertEqual(try wake.list(botID:bot.id).map(\.dueAt),[next,first])
    }

    func testResumeAfterDSTChangeAndEditWhilePaused() async throws {
        _ = try await create(["frequency":"daily","hour":9,"zone":"America/New_York"])
        var item = try XCTUnwrap(schedules.list(botID:bot.id).first)
        item.enabled = false
        item = try schedules.save(item,now:now)
        let later = now.addingTimeInterval(86400 * 3)
        // Changing the rule must not replay the previous 09:00 occurrence.
        item.hour = 10
        item = try schedules.save(item,now:later)
        item.enabled = true
        item = try schedules.save(item,now:later)
        XCTAssertEqual(try tick(later),0)
        let first = try XCTUnwrap(ISO8601DateFormatter().date(from:"2026-03-10T14:00:00Z"))
        XCTAssertEqual(item.nextFire,first)
        item.enabled = false
        item = try schedules.save(item,now:later)
        item.enabled = true
        _ = try schedules.save(item,now:first)
        XCTAssertEqual(try tick(first),1)
        XCTAssertEqual(try tick(first),0)
        XCTAssertEqual(try schedules.list(botID:bot.id).first?.nextFire,first.addingTimeInterval(86400))
    }

    func testAuditPauseDuringRepairApproval() async throws {
        try BotGates.save(.init(mode:.review),botID:bot.id,store:store)
        let model = runtime.agent
        let rt = try BotRuntime(bot:bot,agent:model,root:root,store:store,documentsDirectory:base,conversation:"home",expectedRootFingerprint:BotWorkspace.directoryFingerprint(root),enforceBinding:true)
        let db = store
        var parent = LocalTools(workspace:tools.workspace,shell:tools.shell,review:{ item in
            if item.title.contains("文件变更"), let card = try? BotItems.all(db).first { _ = try? BotDelivery.pause(card,true,store:db) }
            return ""
        },emit:{_ in},fullAccess:{true},validateTarget:{try rt.validate()})
        parent.features = try TurnTools(agent:model,tools:parent,autonomous:false,botRuntime:rt,memoryDirectory:base) { "" }
        let initial = try BotDelivery.record(rt.deliveryOrigin!,title:"original",key:"a",store:store)
        _ = try await parent.run("item_start",["item_id":initial.id,"revision":initial.revision])
        let recovery = try XCTUnwrap(BotBuildRecovery(agent:model,tools:parent,prompt:"fix build"))
        let file = root.appendingPathComponent("main.swift")
        try "let number: Int = \"bad0\"\n".write(to:file,atomically:true,encoding:.utf8)
        let job = try XCTUnwrap(BotBuildRecovery.Invocation("exec_command",["cmd":"swiftc -typecheck main.swift"]))
        _ = try await recovery.recover(job,initial:"exit_code=1\nmain.swift: error: wrong type",tools:parent) { XCTFail("reran"); return "exit_code=0" }
        XCTAssertEqual(try BotItems.find(initial.id,store:db)?.paused,true)
        XCTAssertTrue(try parent.workspace.read("main.swift").contains("bad0"))
        XCTAssertTrue(recovery.stopped?.contains("暂停") == true)
    }

    private func approvedRepair(on title:String, change:@escaping (BotItem,BotStore) throws -> Void)
        async throws -> (BotItem,BotBuildRecovery) {
        try BotGates.save(.init(mode:.review),botID:bot.id,store:store)
        let model = runtime.agent
        let rt = try BotRuntime(bot:bot,agent:model,root:root,store:store,documentsDirectory:base,conversation:"home",
                                expectedRootFingerprint:BotWorkspace.directoryFingerprint(root),enforceBinding:true)
        let db = store
        let card = try BotDelivery.record(origin,title:"Repair",key:"repair",store:db)
        var invoked = false
        var parent = LocalTools(workspace:tools.workspace,shell:tools.shell,review:{ item in
            if item.title.contains(title) {
                invoked = true
                do { try change(XCTUnwrap(BotItems.find(card.id,store:db)),db) }
                catch { XCTFail(error.localizedDescription) }
            }
            return ""
        },emit:{_ in},fullAccess:{true},validateTarget:{try rt.validate()})
        parent.features = try TurnTools(agent:model,tools:parent,autonomous:false,botRuntime:rt,memoryDirectory:base) { "" }
        _ = try await parent.run("item_start",["item_id":card.id,"revision":card.revision])
        let recovery = try XCTUnwrap(BotBuildRecovery(agent:model,tools:parent,prompt:"fix build"))
        try "let number: Int = \"bad0\"\n".write(to:root.appendingPathComponent("main.swift"),atomically:true,encoding:.utf8)
        _ = try await recovery.observe("exec_command",args:["cmd":"swiftc -typecheck main.swift"],
                                       result:"exit_code=1\nmain.swift: error: wrong type",tools:parent)
        XCTAssertTrue(invoked)
        XCTAssertNotNil(recovery.stopped)
        let records = try BotBuildRecord.list(origin,store:db)
        XCTAssertEqual(records.map(\.retry),[0])
        XCTAssertTrue(records.first?.reason.contains("已停止") == true)
        return try (XCTUnwrap(BotItems.find(card.id,store:db)),recovery)
    }

    func testRevokeDuringPatchApproval() async throws {
        let (card,_) = try await approvedRepair(on:"文件变更") { card,db in
            try BotItems.setStatus(card.id,status:.planned,revision:card.revision,store:db)
        }
        XCTAssertEqual(card.delivery?.authorized,false)
        XCTAssertTrue(try tools.workspace.read("main.swift").contains("bad0"))
        XCTAssertFalse(card.events.contains { $0.kind == .comment })
    }

    func testReassignDuringPatchApproval() async throws {
        let recipient = BotIdentity(name:"Recipient")
        try store.upsert(recipient)
        let (card,_) = try await approvedRepair(on:"文件变更") { card,db in
            _ = try BotItems.assign(card,to:recipient.id,store:db)
        }
        XCTAssertEqual(card.botID,recipient.id)
        XCTAssertTrue(try tools.workspace.read("main.swift").contains("bad0"))
        XCTAssertFalse(card.events.contains { $0.kind == .comment })
    }

    func testReauthorizationCannotReusePendingApproval() async throws {
        let (card,_) = try await approvedRepair(on:"文件变更") { card,db in
            try BotItems.mutate(card.id,revision:card.revision,store:db) {
                $0.delivery?.generation = UUID()
                try $0.record(.edit,"重新授权")
            }
        }
        XCTAssertEqual(card.delivery?.authorized,true)
        XCTAssertTrue(try tools.workspace.read("main.swift").contains("bad0"))
    }

    func testPauseWhileApprovingRetest() async throws {
        let (card,recovery) = try await approvedRepair(on:"运行命令") { card,db in
            _ = try BotDelivery.pause(card,true,store:db)
        }
        XCTAssertEqual(card.paused,true)
        XCTAssertTrue(try tools.workspace.read("main.swift").contains("42"))
        XCTAssertTrue(recovery.stopped?.contains("暂停") == true)
    }

    func testApprovalDoesNotBypassLastCommitCheck() async throws {
        let card = try BotDelivery.record(origin,title:"Repair",key:"repair",store:store)
        _ = try await tools.run("item_start",["item_id":card.id,"revision":card.revision])
        let db = store
        var checked = false
        tools.validateWorkerMerge = {
            checked = true
            let current = try XCTUnwrap(BotItems.find(card.id,store:db))
            _ = try BotDelivery.pause(current,true,store:db)
        }
        try "let number: Int = \"bad0\"\n".write(to:root.appendingPathComponent("main.swift"),atomically:true,encoding:.utf8)
        let recovery = try XCTUnwrap(BotBuildRecovery(agent:runtime.agent,tools:tools,prompt:"fix build"))
        let job = try XCTUnwrap(BotBuildRecovery.Invocation("native_build",["action":"compile"]))
        _ = try await recovery.recover(job,initial:"exit_code=1\nmain.swift: error: wrong type",tools:tools) {
            XCTFail("unauthorized rerun")
            return "exit_code=0"
        }
        XCTAssertTrue(checked)
        XCTAssertTrue(try tools.workspace.read("main.swift").contains("bad0"))
        XCTAssertTrue(recovery.stopped?.contains("暂停") == true)
        // Only the repair's copy is constrained by the card.
        try await tools.validateAccess()
    }

    func testWorkerRepairRejectsExpiredAttempt() async throws {
        let card = try BotDelivery.record(origin,title:"Repair",key:"repair",store:store)
        _ = try await tools.run("item_start",["item_id":card.id,"revision":card.revision])
        let workers = runtime.workers
        let request = AgentPool.Request(id:"repair-worker",taskName:"repair",message:"fix",model:nil,history:[],writable:true)
        let worker = try workers.begin(request,model:origin.model,originConversationID:origin.chat,rootFingerprint:origin.fingerprint)
        let permit = try BotDelivery.attach(worker,origin:origin,focus:card.id,store:store)
        var prompted = false
        var child = LocalTools(workspace:tools.workspace,shell:tools.shell,review:{ _ in
            prompted = true
            do { try workers.fail(worker,error:Failure("interrupted")) }
            catch { XCTFail(error.localizedDescription) }
            return ""
        },emit:{_ in},isolated:true)
        child.buildOwner = BotBuildRecovery.Scope(runtime,workerID:worker.id)
        try "let number: Int = \"bad0\"\n".write(to:root.appendingPathComponent("main.swift"),atomically:true,encoding:.utf8)
        let recovery = try XCTUnwrap(BotBuildRecovery(agent:runtime.agent,tools:child,prompt:"fix build"))
        let job = try XCTUnwrap(BotBuildRecovery.Invocation("exec_command",["cmd":"swiftc -typecheck main.swift"]))
        _ = try await recovery.recover(job,initial:"exit_code=1\nmain.swift: error: wrong type",tools:child) {
            XCTFail("expired attempt reran")
            return "exit_code=0"
        }
        XCTAssertTrue(prompted)
        XCTAssertThrowsError(try permit.validate(store:store))
        XCTAssertNotNil(recovery.stopped)
        XCTAssertTrue(try child.workspace.read("main.swift").contains("bad0"))
    }

    func testLateRetestResultCannotSettleTransferredItem() async throws {
        let recipient = BotIdentity(name:"Reviewer")
        try store.upsert(recipient)
        let initial = try BotDelivery.record(origin,title:"Repair",key:"repair",store:store)
        _ = try await tools.run("item_start",["item_id":initial.id,"revision":initial.revision])
        let db = store
        let spec = try XCTUnwrap(Tools.specs(customPatch:false).first { $0["name"] as? String == "exec_command" })
        tools.projectActions = ProjectActions(specs:[spec],guidance:"") { _,_,_ in
            let current = try XCTUnwrap(BotItems.find(initial.id,store:db))
            _ = try BotItems.assign(current,to:recipient.id,store:db)
            return "exit_code=0\nlate-success"
        }
        try "let number: Int = \"bad0\"\n".write(to:root.appendingPathComponent("main.swift"),atomically:true,encoding:.utf8)
        let recovery = try XCTUnwrap(BotBuildRecovery(agent:runtime.agent,tools:tools,prompt:"fix build"))
        let result = try await recovery.observe("exec_command",args:["cmd":"swiftc -typecheck main.swift"],
                                                result:"exit_code=1\nmain.swift: error: wrong type",tools:tools)
        let output = try XCTUnwrap(result as? String)
        XCTAssertTrue(output.hasPrefix("exit_code=1"))
        XCTAssertFalse(output.contains("late-success"))
        XCTAssertEqual(try BotBuildRecord.list(origin,store:db).map(\.exit),[1])
        let card = try XCTUnwrap(BotItems.find(initial.id,store:db))
        XCTAssertEqual(card.botID,recipient.id)
        XCTAssertFalse(card.events.contains { $0.kind == .comment })
    }
}
