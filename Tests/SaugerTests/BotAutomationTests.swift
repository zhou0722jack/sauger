import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private actor LocalFixRelay: Transport {
    private var attempts = 0
    let fixed: Bool
    init(fixed:Bool = true) { self.fixed = fixed }
    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? Object)
        let names = (body["tools"] as? [Object] ?? []).compactMap { $0["name"] as? String }
        let input = try XCTUnwrap(body["input"] as? [Object])
        func call(_ name:String,_ args:Object) throws -> [Object] {
            [["type":"function_call","call_id":UUID().uuidString,"name":name,"arguments":try json(args)]]
        }
        if !names.contains("propose_local_fix") {
            if let result = input.last?["output"] as? String {
                XCTAssertTrue(result.hasPrefix("exit_code=0"),result)
                XCTAssertTrue(result.contains("error:"))
                return [["type":"message","role":"assistant","content":[["type":"output_text","text":"verified"]]]]
            }
            return try call("exec_command",["cmd":"swiftc -typecheck main.swift"])
        }
        XCTAssertFalse(names.contains("exec_command") || names.contains("apply_patch"))
        XCTAssertTrue((input.first?["content"] as? String)?.contains("error:") == true)
        if input.count == 1 { return try call("read_file",["path":"main.swift"]) }
        let old = "let number: Int = \"bad\(attempts)\""
        XCTAssertTrue((input.last?["output"] as? String)?.contains(old) == true)
        attempts += 1
        let new = fixed ? "let number: Int = 42" : "let number: Int = \"bad\(attempts)\""
        let patch = "*** Begin Patch\n*** Update File: main.swift\n@@\n-\(old)\n+\(new)\n*** End Patch"
        return try call("propose_local_fix",["cause":"main.swift expects an Int","patch":patch])
    }
}

final class BotAutomationTests: XCTestCase {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let bot = BotIdentity(name:"Automation")
    var store:BotStore { BotStore(directory:base) }
    var root:URL { base.appendingPathComponent("project") }
    var runtime:BotRuntime!
    var tools:LocalTools!
    var origin:BotDelivery.Origin { runtime.deliveryOrigin! }
    var schedules:BotSchedules { BotSchedules(store:store) }
    var wake:BotWake { BotWake(store:store) }
    let now = ISO8601DateFormatter().date(from:"2026-03-07T12:00:00Z")!

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try store.upsert(bot)
        let agent = Agent(connection:try Connection("https://example.invalid",model:"demo",key:"mock"),relay:LocalFixRelay())
        runtime = try BotRuntime(bot:bot,agent:agent,root:root,store:store,documentsDirectory:base,conversation:"home",
                                 expectedRootFingerprint:BotWorkspace.directoryFingerprint(root))
        tools = LocalTools(workspace:try Workspace(root),shell:Shell(root:root),review:{ _ in
            XCTFail("Authorized automation must not ask for consent"); return nil
        },emit:{_ in},fullAccess:{ true })
        tools.features = try TurnTools(agent:agent,tools:tools,autonomous:false,botRuntime:runtime,memoryDirectory:base) { "" }
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at:base) }

    @discardableResult
    func invoke(_ name:String,_ args:Object) async throws -> String {
        try await BotAutomationTools.run(name,args,runtime:runtime,parent:tools,now:now)
    }
    func create(_ fields:Object) async throws -> Object {
        let args:Object = ["key":"request","title":"提醒","prompt":"检查进度","action":"reminder"]
        return try await object(invoke("schedule_create",args.merging(fields) { _,b in b }))
    }
    func tick(_ at:Date) throws -> Int {
        try schedules.tick(botID:bot.id,now:at,workspace:tools.workspace,project:origin.project,endpoint:origin.endpoint)
    }

    func testBotPolicyCannotOverrideHostDenialForCardsAndSchedules() async throws {
        let denied = LocalTools(workspace:tools.workspace,shell:tools.shell,review:{ _ in "拒绝" },
                                emit:{ _ in },fullAccess:{ false },features:tools.features)
        let requests: [(String,Object)] = [
            ("item_create",["title":"Example","key":"card"]),
            ("schedule_create",["key":"wake","title":"Reminder","prompt":"Check","action":"reminder","after_seconds":600])
        ]
        for (name,args) in requests {
            do {
                _ = try await denied.run(name,args)
                XCTFail("Host denial ignored for \(name)")
            } catch { XCTAssertTrue(error.localizedDescription.contains("批准"),error.localizedDescription) }
        }
        XCTAssertTrue(try schedules.list(botID:bot.id).isEmpty)
        XCTAssertTrue(try BotItems.list(botID:bot.id,store:store).isEmpty)
    }

    func testRegisteredToolAndLocalTimeCatchup() async throws {
        let specs = try runtime.filter([])
        let names = Set(specs.compactMap { $0["name"] as? String })
        XCTAssertTrue(BotAutomationTools.names.isSubset(of:names))
        for name in BotAutomationTools.names { XCTAssertEqual(DynamicToolsets.toolset(forTool:name),.botOps) }
        let response = try await tools.run("schedule_list",[:])
        XCTAssertTrue((response as? String)?.contains("now_utc") == true)
        let row = try await create(["at":"2026-03-08 09:00","zone":"Asia/Hong_Kong"])
        XCTAssertEqual(row["next_utc"] as? String,"2026-03-08T01:00:00Z")
        XCTAssertThrowsError(try BotAutomation.parseDate("2026-03-08 02:30",zoneID:"America/New_York"))
        XCTAssertEqual(try BotAutomation.parseDate("2026-11-01 01:30",zoneID:"America/New_York"),
                       ISO8601DateFormatter().date(from:"2026-11-01T05:30:00Z"))
        let before = try schedules.list(botID:bot.id)
        let later = now.addingTimeInterval(7 * 86400)
        XCTAssertEqual(try schedules.tick(botID:bot.id,now:later,workspace:tools.workspace,project:"wrong",endpoint:origin.endpoint),0)
        XCTAssertEqual(try tick(later),1)
        XCTAssertEqual(try tick(later),0)
        try store.save(before,for:"schedules-" + bot.id)
        XCTAssertEqual(try tick(later),1)
        let events = try wake.list(botID:bot.id)
        XCTAssertEqual(events.count,1)
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(event.kind,BotAutomation.localKind)
        XCTAssertEqual(try BotAutomation.resolve(event,workspace:tools.workspace,store:store).automation?.origin.chat,"home")
        XCTAssertFalse(try wake.automatic(botID:bot.id))
        XCTAssertNil(try wake.claim(botID:bot.id,project:origin.project,endpoint:origin.endpoint,now:later))
        XCTAssertNotNil(try wake.claim(event,project:origin.project,endpoint:origin.endpoint,now:later))
    }

    func testUpdatePauseResumeCancelAndRetirePending() async throws {
        let row = try await create(["frequency":"daily","hour":9,"zone":"America/New_York","action":"task"])
        let again = try await create(["frequency":"daily"])
        XCTAssertEqual(row["schedule_id"] as? String,again["schedule_id"] as? String)
        let id = try XCTUnwrap(row["schedule_id"] as? String)
        let updated = try await invoke("schedule_update",["schedule_id":id,"revision":1,"hour":10])
        XCTAssertTrue(updated.contains("10:00"))
        try await invoke("schedule_control",["schedule_id":id,"revision":2,"operation":"pause"])
        let later = now.addingTimeInterval(86400 * 3)
        XCTAssertEqual(try tick(later),0)
        try await invoke("schedule_control",["schedule_id":id,"revision":3,"operation":"resume"])
        XCTAssertEqual(try tick(later),1)
        let item = try XCTUnwrap(schedules.list(botID:bot.id).first)
        XCTAssertEqual(item.nextFire,ISO8601DateFormatter().date(from:"2026-03-10T14:00:00Z"))
        let pending = try XCTUnwrap(wake.list(botID:bot.id).first)
        XCTAssertEqual(pending.kind,BotAutomation.taskKind)
        try await invoke("schedule_control",["schedule_id":id,"revision":item.revision,"operation":"cancel"])
        XCTAssertThrowsError(try BotAutomation.resolve(pending,workspace:tools.workspace,store:store))
        XCTAssertEqual(try wake.list(botID:bot.id).first?.status,.cancelled)
        XCTAssertTrue(try schedules.list(botID:bot.id).isEmpty)
    }

    func testMissedTransientItemStatusAndDuplicateEvents() async throws {
        let card = try BotDelivery.record(origin,title:"Deploy",key:"k",store:store)
        _ = try await create(["event":"item:working","item_id":card.id])
        let saved = try schedules.list(botID:bot.id)
        try BotItems.setStatus(card.id,status:.working,store:store)
        try BotItems.setStatus(card.id,status:.needsYou,store:store)
        XCTAssertEqual(try tick(Date()),1)
        try store.save(saved,for:"schedules-" + bot.id)
        XCTAssertEqual(try tick(Date().addingTimeInterval(100)),1)
        XCTAssertEqual(try wake.list(botID:bot.id).count,1)
        let event = try XCTUnwrap(wake.list(botID:bot.id).first)
        let route = try XCTUnwrap(BotAutomation.resolve(event,workspace:tools.workspace,store:store).automation)
        for _ in 0..<2 { try route.notifyItem(event:event,text:"ready",store:store) }
        XCTAssertEqual(try BotItems.find(card.id,store:store)?.events.filter { $0.wakeID == event.id }.count,1)
    }

    func testFileEventReleasesOnlyOriginalWait() async throws {
        let card = try BotDelivery.record(origin,title:"Build",key:"wait",store:store)
        try BotItems.mutate(card.id,revision:nil,store:store) {
            $0.delivery?.authorized = true
            $0.delivery?.wait = .init(reason:"missing",wake:"file")
            try $0.setStatus(.waiting,note:"wait")
        }
        _ = try await create(["event":"file:ready.txt","item_id":card.id])
        XCTAssertEqual(try tick(now),0)
        try "ok".write(to:root.appendingPathComponent("ready.txt"),atomically:true,encoding:.utf8)
        XCTAssertEqual(try tick(now),1)
        let event = try XCTUnwrap(wake.list(botID:bot.id).first)
        let route = try XCTUnwrap(BotAutomation.resolve(event,workspace:tools.workspace,store:store).automation)
        try route.notifyItem(event:event,text:"ready",store:store)
        let after = try XCTUnwrap(BotItems.find(card.id,store:store))
        XCTAssertNil(after.delivery?.wait)
        XCTAssertEqual(after.status,.working)
        XCTAssertEqual(after.delivery?.pendingReview,true)
        do { _ = try await create(["key":"bad","event":"file:../escape"]); XCTFail("escaped") } catch {}
    }

    func testCancelledItemAndReplacedWorkspaceCannotWake() async throws {
        let card = try BotDelivery.record(origin,title:"Stop",key:"stop",store:store)
        _ = try await create(["after_seconds":5,"item_id":card.id])
        let other = base.appendingPathComponent("other")
        try FileManager.default.createDirectory(at:other,withIntermediateDirectories:true)
        XCTAssertEqual(try schedules.tick(botID:bot.id,now:Date(),workspace:Workspace(other),
                                          project:origin.project,endpoint:origin.endpoint),0)
        try BotItems.setStatus(card.id,status:.canceled,store:store)
        XCTAssertEqual(try tick(Date()),0)
        XCTAssertTrue(try wake.list(botID:bot.id).isEmpty)
        let plan = try BotRuntime(bot:bot,agent:runtime.agent,root:root,store:store,documentsDirectory:base,
                                  conversation:"home",planOnly:true)
        for tool in ["schedule_create","schedule_control","patrol_decide","patrol_scan"] {
            XCTAssertFalse(plan.permits(tool))
        }
    }

    func testReadOnlyPatrolDedupPriorityAndChoices() async throws {
        let file = root.appendingPathComponent("main.swift")
        try "old".write(to:file,atomically:true,encoding:.utf8)
        let card = try BotDelivery.record(origin,title:"Pending",key:"pending",store:store)
        let patrol = BotPatrol(origin:origin,store:store)
        let initial = try BotDelivery.File("main.swift",in:tools.workspace)
        try patrol.scan(tools.workspace)
        XCTAssertTrue(initial.current(in:tools.workspace))
        let first = try patrol.suggestions()
        try "updated".write(to:file,atomically:true,encoding:.utf8)
        let updated = try BotDelivery.File("main.swift",in:tools.workspace)
        let record = BotBuildRecord(origin:origin,id:"build",at:Date(),command:"test-python",isTest:true,retry:2,
                                    exit:1,evidence:"failed test_main",reason:"limit")
        try record.save(store)
        try patrol.scan(tools.workspace)
        let rows = try patrol.suggestions()
        XCTAssertEqual(rows.first?.priority,0)
        XCTAssertTrue(rows.contains { $0.key == "changes" })
        XCTAssertEqual(rows.first(where:{ $0.existingItem == card.id })?.id,first.first(where:{ $0.existingItem == card.id })?.id)
        XCTAssertEqual(Set(rows.map(\.key)).count,rows.count)
        let failed = try XCTUnwrap(rows.first)
        try patrol.decide(failed.id,decision:"adopt")
        XCTAssertEqual(try BotItems.list(botID:bot.id,store:store).count,2)
        XCTAssertThrowsError(try patrol.decide(failed.id,decision:"adopt"))
        let pending = try XCTUnwrap(rows.first { $0.existingItem == card.id })
        try patrol.decide(pending.id,decision:"later",minutes:60,now:now)
        XCTAssertFalse(try patrol.suggestions(now:now).contains { $0.id == pending.id })
        XCTAssertTrue(try patrol.suggestions(now:now.addingTimeInterval(3601)).contains { $0.id == pending.id })
        try patrol.decide(pending.id,decision:"ignore")
        try patrol.scan(tools.workspace)
        XCTAssertFalse(try patrol.suggestions().contains { [pending.id,failed.id].contains($0.id) })
        XCTAssertEqual(try tools.workspace.list("."),["main.swift"])
        XCTAssertTrue(updated.current(in:tools.workspace))
        XCTAssertEqual(try tools.workspace.read("main.swift"),"updated")
        XCTAssertThrowsError(try patrol.scan(Workspace(root,mode:.botIsolated)))
        _ = try await create(["action":"patrol","frequency":"hourly"])
        XCTAssertEqual(try tick(now.addingTimeInterval(3601)),1)
        XCTAssertEqual(try wake.list(botID:bot.id).first?.kind,BotAutomation.localKind)
    }

    func testBuildRepairLimitAndDenial() async throws {
        let job = try XCTUnwrap(BotBuildRecovery.Invocation("native_build",["action":"package"]))
        XCTAssertNil(BotBuildRecovery.Invocation("actions_rerun",[:]))
        XCTAssertNil(BotBuildRecovery.Invocation("exec_command",["cmd":"make && git push"]))
        XCTAssertNil(BotBuildRecovery.Invocation("native_build",["action":"probe"]))
        let file = root.appendingPathComponent("main.swift")
        try "let number: Int = \"bad0\"\n".write(to:file,atomically:true,encoding:.utf8)
        let agent = Agent(connection:runtime.agent.connection,relay:LocalFixRelay(fixed:false))
        let recovery = try XCTUnwrap(BotBuildRecovery(agent:agent,tools:tools,prompt:"fix build"))
        let failure = "exit_code=1\nmain.swift:1: error: wrong type"
        var count = 0
        let summary = try await recovery.recover(job,initial:failure,tools:tools) {
            count += 1
            return failure
        }
        XCTAssertEqual(count,2)
        XCTAssertTrue(summary.contains("上限"))
        XCTAssertNotNil(recovery.stopped)
        XCTAssertEqual(try BotBuildRecord.list(origin,store:store).map(\.retry),[2,1,0])
        let denied = LocalTools(workspace:tools.workspace,shell:tools.shell,review:{ _ in nil },emit:{ _ in },features:tools.features)
        let blocked = try XCTUnwrap(BotBuildRecovery(agent:runtime.agent,tools:denied,prompt:"fix build"))
        try "let number: Int = \"bad0\"\n".write(to:file,atomically:true,encoding:.utf8)
        _ = try await blocked.recover(job,initial:failure,tools:denied) { XCTFail("unexpected rerun"); return failure }
        XCTAssertTrue(try tools.workspace.read("main.swift").contains("bad0"))
        XCTAssertTrue(blocked.stopped?.contains("拒绝") == true)
    }

    func testBuildPollingRedactionAndDiagnosisOnly() async throws {
        let recovery = try XCTUnwrap(BotBuildRecovery(agent:runtime.agent,tools:tools,prompt:"只运行测试，不要修改"))
        _ = try await recovery.observe("exec_command",args:["cmd":"test-python"],result:"session_id=17\nfailed example",tools:tools)
        XCTAssertTrue(try BotBuildRecord.list(origin,store:store).isEmpty)
        _ = try await recovery.observe("write_stdin",args:["session_id":17,"chars":""],
                                       result:"exit_code=1\nerror: token=sensitive_value",tools:tools)
        let record = try XCTUnwrap(BotBuildRecord.list(origin,store:store).first)
        XCTAssertEqual(record.retry,0)
        XCTAssertTrue(record.isTest)
        XCTAssertTrue(record.evidence.contains("failed example"))
        XCTAssertFalse(record.evidence.contains("sensitive_value"))
        XCTAssertTrue(record.reason.contains("只允许验证"))
        XCTAssertTrue(try tools.workspace.list(".").isEmpty)
    }

    #if os(Linux) || os(macOS)
    func testAgentRealLocalCompilerFailurePatchAndRetest() async throws {
        let file = root.appendingPathComponent("main.swift")
        try "let number: Int = \"bad0\"\n".write(to:file,atomically:true,encoding:.utf8)
        _ = try await create(["event":"build_passed"])
        let spec = try XCTUnwrap(Tools.specs(customPatch:false).first { $0["name"] as? String == "exec_command" })
        // Test host substitutes only the process backend for the iOS guest.
        tools.projectActions = ProjectActions(specs:[spec],guidance:"") { _,args,_ in
            XCTAssertEqual(args["cmd"] as? String,"swiftc -typecheck main.swift")
            let process = Process()
            process.executableURL = URL(fileURLWithPath:"/usr/bin/env")
            process.arguments = ["swiftc","-typecheck",file.path]
            let pipe = Pipe()
            process.standardError = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return "exit_code=\(process.terminationStatus)\n" + String(decoding:data,as:UTF8.self)
        }
        let history = try await runtime.agent.turn("修复本地编译错误并复测",tools:tools)
        XCTAssertEqual(history.reply,"verified")
        let rows = try BotBuildRecord.list(origin,store:store)
        XCTAssertEqual(rows.map(\.exit),[0,1])
        XCTAssertEqual(rows.first?.retry,1)
        XCTAssertTrue(rows.last?.evidence.contains("error:") == true)
        XCTAssertTrue(try tools.workspace.read("main.swift").contains("42"))
        XCTAssertEqual(try tick(Date()),1)
        XCTAssertEqual(try tick(Date()),0)
    }
    #endif

    #if canImport(SQLite3)
    func testOriginalConversationReceiptPreservesHistoryAndDraft() throws {
        let db = try Journal(directory:base)
        let home = try BotChats.open(db,botID:bot.id)
        let other = try BotChats.create(db,botID:bot.id,title:"Other")
        try db.saveDraft("draft",id:home.id)
        let message = Entry("提醒","check",kind:.message)
        XCTAssertTrue(try db.writeScheduled(message,botID:bot.id,chat:home.id,eventID:"event"))
        XCTAssertFalse(try db.writeScheduled(message,botID:bot.id,chat:home.id,eventID:"event"))
        XCTAssertThrowsError(try db.writeScheduled(message,botID:UUID().uuidString,chat:home.id,eventID:"foreign"))
        let state = try BotChats.open(db,botID:bot.id,chatID:home.id)
        XCTAssertEqual(state.draft,"draft")
        XCTAssertTrue(state.history.isEmpty)
        XCTAssertEqual(state.entries.filter { $0.text == "check" }.count,1)
        XCTAssertTrue(try BotChats.open(db,botID:bot.id,chatID:other).entries.isEmpty)
    }
    #endif
}
