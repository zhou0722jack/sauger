import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private final class WorkflowRelay: Transport {
    var requests = [Object]()
    var outputs: [[Object]]
    init(_ outputs: [[Object]]) { self.outputs = outputs }

    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        requests.append(try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? Object))
        guard !outputs.isEmpty else { throw Failure("多余模型请求") }
        return outputs.removeFirst()
    }

    func names(_ index: Int) -> Set<String> {
        Set((requests[index]["tools"] as? [Object] ?? []).compactMap { $0["name"] as? String })
    }
}

final class ChatWorkflowTests: XCTestCase {
    private func reply(_ text: String) -> [Object] {
        [["type":"message","role":"assistant","content":[["type":"output_text","text":text]]]]
    }

    private func agent(_ relay: WorkflowRelay) throws -> Agent {
        Agent(connection:try Connection("https://test.invalid",model:"test",key:"demo"),relay:relay)
    }

    private func root() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        addTeardownBlock { try FileManager.default.removeItem(at:dir) }
        return dir
    }

    private func tools(_ url: URL) throws -> LocalTools {
        LocalTools(workspace:try Workspace(url),shell:Shell(root:url),review:{ _ in "" },emit:{ _ in },
                   fullAccess:{ true },dynamicToolLoading:true)
    }

    private func control() -> ChatTurnControl {
        ChatTurnControl(take:{ _ in [] },received:{ _,_ in },before:{ _ in true },
                        checkpoint:{ _,items in try TaskRecovery.validate(items) })
    }

    func testPlanOnlyReadsEvenWhenRelayRequestsWriteAndLoaderThenExplicitStartCanEdit() async throws {
        let dir = try root()
        let file = dir.appendingPathComponent("note.txt")
        try "ORIGINAL\n".write(to:file,atomically:true,encoding:.utf8)
        let patch = "*** Begin Patch\n*** Update File: note.txt\n@@\n-ORIGINAL\n+EDITED\n*** End Patch"
        func call(_ name: String, _ args: Object, id: String) throws -> Object {
            ["type":"function_call","name":name,"call_id":id,"arguments":try json(args)]
        }
        let relay = try WorkflowRelay([
            [call("read_file",["path":"note.txt"],id:"a"),call("apply_patch",["patch":patch],id:"b"),
             call("load_toolset",["toolset":"subagents"],id:"c"),call("exec_command",["cmd":"touch changed"],id:"d")],
            reply("调研结果与计划：更新 note.txt，并读回验证。"),
            [call("apply_patch",["patch":patch],id:"e")],reply("完成")
        ])
        let local = try tools(dir)
        var planControl = control()
        planControl.planning = true
        let model = try agent(relay)
        let history = try await model.turn("修改 note.txt",tools:local,workers:3,control:planControl)
        XCTAssertEqual(try String(contentsOf:file,encoding:.utf8),"ORIGINAL\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath:dir.appendingPathComponent("changed").path))
        XCTAssertEqual(relay.requests.count,2)
        for i in 0..<2 {
            XCTAssertTrue(relay.names(i).isSubset(of:LocalTools.workerTools))
            XCTAssertTrue(relay.names(i).contains("read_file"))
            XCTAssertTrue((relay.requests[i]["instructions"] as? String)?.contains("只读规划") == true)
        }
        let outputs = history.compactMap { $0["output"] as? String }
        XCTAssertTrue(outputs.first?.contains("ORIGINAL") == true)
        XCTAssertEqual(outputs.filter { $0.hasPrefix("error:") }.count,3)
        var plan = ChatPlan()
        plan.record("修改哪一行？\n【待澄清】",prompt:"修改 note.txt")
        XCTAssertThrowsError(try plan.executionPrompt())
        plan.record(history.reply,prompt:"修改第一行")
        plan.active = false
        let restored = try JSONDecoder().decode(ChatPlan.self,from:JSONEncoder().encode(plan))
        XCTAssertFalse(restored.active)
        XCTAssertTrue(ChatPlan.requestsStart("按计划执行"))
        XCTAssertTrue(ChatPlan.requestsStart("请开始执行。"))
        XCTAssertFalse(ChatPlan.requestsStart("可以开始执行吗？"))
        XCTAssertFalse(ChatPlan.requestsStart("先不要开始执行"))
        _ = try await model.turn(restored.executionPrompt(),tools:local,control:control())
        XCTAssertTrue(relay.names(2).contains("apply_patch"))
        XCTAssertTrue(try json(relay.requests[2]["input"] as? [Object] ?? []).contains("调研结果与计划"))
        XCTAssertEqual(try String(contentsOf:file,encoding:.utf8),"EDITED\n")
    }

    func testLowerBudgetAndUnrepresentableTokenCountsDoNotMisstateUsage() throws {
        let server = try XCTUnwrap(TokenUsage(["input_tokens":Int.max,"output_tokens":10]))
        let snapshot = ChatContextUsageSnapshot.make(hasModelConfiguration:true,hasConversation:true,
            hasHistory:true,estimatedTokens:0,limitTokens:64_000,reportedLimit:128_000,
            autoCompactThreshold:80,lastUsage:server,canCompact:true,compaction:.idle)
        XCTAssertEqual(snapshot.limitSource,.localBudget)
        XCTAssertTrue(snapshot.isUnknown)
        XCTAssertNil(snapshot.remainingPercent)
        XCTAssertEqual(ChatCompactionFeedback.parseNote("上下文压缩 · 99999999999999999999M → 1k")?.source,.unknown)
    }

    func testGoalDoesNotTreatEarlyClaimsOrMissingEvidenceAsCompletion() {
        var goal = ChatGoal(itemID:UUID(),objective:"check")
        goal.consume("完成\n【目标达成】")
        XCTAssertTrue(goal.blocked)
        XCTAssertEqual(goal.stage,.outline)
        goal.consume("测试须通过\n【拆解完成】")
        XCTAssertEqual(goal.stage,.implement)
        goal.consume("请补充运行条件\n【受阻】")
        XCTAssertTrue(goal.blocked)
        XCTAssertTrue(goal.detail.contains("运行条件"))
        goal.consume("执行结果\n【进入复核】")
        goal.consume("【目标达成】")
        XCTAssertTrue(goal.blocked)
        XCTAssertEqual(goal.stage,.verify)
        for _ in 0..<2 {
            goal.consume("测试未通过\n【继续执行】")
            XCTAssertEqual(goal.stage,.implement)
            goal.consume("已修复\n【进入复核】")
        }
        goal.consume("仍未通过\n【继续执行】")
        XCTAssertTrue(goal.blocked)
        XCTAssertEqual(goal.stage,.verify)
    }

    #if canImport(SQLite3)
    func testPlanningSurvivesRelaunchUntilExplicitExitAndBlocksDetachedWrites() throws {
        let dir = try root()
        let db = try Journal(directory:dir)
        let id = try db.create(scope:"s")
        var box = try db.loadOutbox(scope:"s",id:id)
        box.plan = ChatPlan()
        let item = try box.enqueue(text:"设计新入口",files:[])
        try box.start(item.id)
        box = box.nextRevision()
        try db.begin(item.prompt,id:id,outbox:box)
        let response = reply("第一步先检查现有路由") + reply("第二步添加入口")
        box.recordWorkflowReply(response)
        try box.finish()
        try db.checkpoint(response,id:id,finished:true,outbox:box.nextRevision())
        let reopened = try Journal(directory:dir)
        var restored = try reopened.loadOutbox(scope:"s",id:id)
        XCTAssertTrue(restored.plan?.active == true)
        XCTAssertEqual(restored.plan?.subject,"设计新入口")
        XCTAssertEqual(restored.plan?.text,"第一步先检查现有路由\n第二步添加入口")
        XCTAssertThrowsError(try reopened.beginDetached(scope:"s",id:id,prompt:"更改项目"))
        restored.plan?.active = false
        try reopened.saveOutbox(restored.nextRevision(),draft:"")
        XCTAssertTrue(try db.loadOutbox(scope:"s",id:id).plan?.canStart == true)
        XCTAssertNoThrow(try db.beginDetached(scope:"s",id:id,prompt:"开始执行"))
        XCTAssertThrowsError(try db.replaceIdleContext(scope:"s",id:id,expected:response,with:[],draft:"",
                                                       receipt:Entry("上下文","已清除")))
    }

    @MainActor
    func testGoalInterruptReopenResumeAtCheckpointAndVerify() async throws {
        let dir = try root()
        let db = try Journal(directory:dir)
        let id = try db.create(scope:"s")
        var box = try db.loadOutbox(scope:"s",id:id)
        let request = try box.enqueue(text:"验证目录",files:[])
        try box.start(request.id)
        box.goal = ChatGoal(itemID:request.id,objective:request.prompt)
        box = box.nextRevision()
        try db.begin(request.prompt,id:id,outbox:box)
        let relay = WorkflowRelay([reply("验收标准：核对目录\n【拆解完成】"),reply("检查完成\n【进入复核】"),
                                   reply("已核对目录清单\n【目标达成】")])
        var first = control()
        first.goal = box.activeGoal
        first.advanceGoal = { next,items in
            box.goal = next
            box = box.nextRevision()
            try db.checkpoint(items,id:id,finished:false,outbox:box)
            throw CancellationError()
        }
        let model = try agent(relay)
        do {
            _ = try await model.turn(request.prompt,tools:tools(dir),control:first)
            XCTFail("暂停后不应继续执行")
        } catch is CancellationError {}
        XCTAssertEqual(relay.requests.count,1)
        XCTAssertTrue(relay.names(0).isSubset(of:LocalTools.workerTools))
        _ = try db.interrupt(id:id,draft:"",reason:.cancelled)
        let reopened = try Journal(directory:dir)
        let state = try reopened.restore(scope:"s",id:id)
        var restored = try reopened.loadOutbox(scope:"s",id:id)
        XCTAssertEqual(restored.activeGoal?.stage,.implement)
        XCTAssertTrue(restored.goal?.outline.contains("核对目录") == true)
        try restored.resume(XCTUnwrap(state.recovery),history:state.history,verified:false)
        let prompt = try XCTUnwrap(restored.active?.prompt)
        restored = restored.nextRevision()
        try reopened.begin(prompt,id:id,outbox:restored)
        var second = control()
        second.goal = restored.activeGoal
        second.advanceGoal = { next,items in
            restored.goal = next
            restored = restored.nextRevision()
            try reopened.checkpoint(items,id:id,finished:false,outbox:restored)
        }
        let all = try await model.turn(prompt,history:state.history,tools:tools(dir),control:second)
        XCTAssertTrue(relay.names(1).contains("apply_patch"))
        XCTAssertTrue(relay.names(2).isSubset(of:LocalTools.workerTools))
        restored.recordWorkflowReply(all)
        try restored.finish()
        try reopened.checkpoint(all,id:id,finished:true,outbox:restored.nextRevision())
        XCTAssertEqual(try reopened.loadOutbox(scope:"s",id:id).goal?.stage,.done)
        XCTAssertNil(try reopened.restore(scope:"s",id:id).recovery)
        XCTAssertEqual(relay.requests.count,3)
    }

    func testCompactClearAndNewOnlySendReplacementContextAndKeepTranscript() async throws {
        let dir = try root()
        let db = try Journal(directory:dir)
        let id = try db.create(scope:"s")
        let original = String(repeating:"原始材料",count:500)
        let history: [Object] = [["role":"user","content":original],["role":"user","content":"最近请求"]]
        try db.begin(original,id:id)
        try db.checkpoint(history,id:id,finished:true)
        let relay = WorkflowRelay([reply("保留接口 ABC"),reply("ok"),reply("ok")])
        let model = try agent(relay)
        let summary = try await model.compact(history,manual:true,focus:"保留接口")
        let packed = try XCTUnwrap(summary)
        XCTAssertTrue(try json(relay.requests[0]).contains("保留接口"))
        XCTAssertLessThan(packed.after,packed.before)
        try db.replaceIdleContext(scope:"s",id:id,expected:history,with:packed.items,draft:"草稿",receipt:Entry("上下文",packed.note))
        let reopened = try Journal(directory:dir)
        let compacted = try reopened.restore(scope:"s",id:id)
        XCTAssertEqual(compacted.draft,"草稿")
        _ = try await model.turn("下一轮",history:compacted.history,tools:tools(dir))
        XCTAssertTrue(try json(relay.requests[1]).contains("接口 ABC"))
        XCTAssertTrue(try json(relay.requests[1]).contains("最近请求"))
        XCTAssertFalse(try json(relay.requests[1]).contains("原始材料"))
        let receipt = Entry("上下文","已清除")
        XCTAssertThrowsError(try db.replaceIdleContext(scope:"s",id:id,expected:history,with:[],draft:"",receipt:receipt))
        XCTAssertThrowsError(try db.replaceIdleContext(scope:"wrong",id:id,expected:packed.items,with:[],draft:"",receipt:receipt))
        try db.replaceIdleContext(scope:"s",id:id,expected:packed.items,with:[],draft:"",receipt:receipt)
        let cleared = try reopened.restore(scope:"s",id:id)
        XCTAssertEqual(cleared.entries.map(\.text),[original,packed.note,"已清除"])
        XCTAssertTrue(cleared.history.isEmpty)
        _ = try await model.turn("新请求",history:cleared.history,tools:tools(dir))
        let sent = try json(relay.requests[2])
        XCTAssertTrue(sent.contains("新请求"))
        XCTAssertFalse(sent.contains("最近请求") || sent.contains("接口 ABC") || sent.contains("原始材料"))
        let fresh = try db.create(scope:"s")
        XCTAssertNotEqual(fresh,id)
        XCTAssertTrue(try db.restore(scope:"s",id:fresh).entries.isEmpty)
        XCTAssertEqual(try db.restore(scope:"s",id:id).entries.count,3)
    }
    #endif
}
