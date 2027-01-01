import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import SaugerCore

private actor QueueAuditRelay: Transport {
    let command: String
    let poll: Bool
    let callID: String
    let secondCommand: String?
    var requests = 0

    init(_ command: String = "", poll: Bool = false, callID: String = "fresh", secondCommand: String? = nil) {
        self.command = command
        self.poll = poll
        self.callID = callID
        self.secondCommand = secondCommand
    }

    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        requests += 1
        if requests == 1, !command.isEmpty {
            let args: Object = ["cmd":command, "tty":poll, "yield_time_ms":5000, "workdir":"."]
            var calls: [Object] = [["type":"function_call","name":"exec_command","call_id":callID,"arguments":try json(args)]]
            if let secondCommand {
                calls.append(["type":"function_call","name":"exec_command","call_id":"second",
                              "arguments":try json(["cmd":secondCommand])])
            }
            return calls
        }
        if requests == 2, poll {
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? Object)
            let output = try XCTUnwrap((body["input"] as? [Object])?.last?["output"] as? String)
            XCTAssertTrue(output.hasPrefix("session_id="))
            let sid = try XCTUnwrap(Int(output.dropFirst("session_id=".count).prefix(while:\.isNumber)))
            let args: Object = ["session_id":sid,"chars":"hello\n","yield_time_ms":3000]
            return [["type":"function_call","name":"write_stdin","call_id":"poll","arguments":try json(args)]]
        }
        return [["type":"message","role":"assistant","content":[["type":"output_text","text":"done"]]]]
    }
}

final class ChatRecoveryAuditTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        addTeardownBlock { try FileManager.default.removeItem(at:root) }
        return root
    }

    private func tools(_ root: URL) throws -> LocalTools {
        LocalTools(workspace:try Workspace(root),shell:Shell(root:root),review:{ _ in nil },emit:{ _ in },fullAccess:{true})
    }

    private func agent(_ relay: QueueAuditRelay) throws -> Agent {
        Agent(connection:try Connection("https://example.org",model:"test",key:"demo"),relay:relay)
    }

    func testOperationDefaultsAndDistinctTargets() throws {
        func operation(_ arguments: Object, _ name: String = "exec_command") throws -> Data {
            try XCTUnwrap(ChatOutbox.Tool.identity(["name":name,"arguments":try json(arguments)]))
        }
        let cmd = "echo marker >> result"
        let original = try operation(["cmd":cmd])
        XCTAssertEqual(original,try operation(["cmd":cmd,"workdir":".","tty":false,"max_output_tokens":2,"yield_time_ms":0]))
        XCTAssertNotEqual(original,try operation(["cmd":cmd,"tty":true]))
        XCTAssertNotEqual(original,try operation(["cmd":cmd,"workdir":"other"]))
        XCTAssertNotEqual(original,try operation(["cmd":cmd + "2"]))
        let dispatch: Object = ["workflow_id":7,"branch":"main"]
        XCTAssertEqual(try operation(dispatch,"actions_dispatch"),
                       try operation(dispatch.merging(["inputs":"{}"]) { $1 },"actions_dispatch"))
    }

    func testLateImportCannotCrossDraftOrConversation() throws {
        let a = ChatAttachment.ImportTarget(scope:"project",conversation:"a",draftID:UUID())
        let photo = try ChatAttachment(name:"image.jpg",data:Data([0xff,0xd8,0xff,1]),kind:.image)
        let note = try ChatAttachment(name:"new.txt",data:Data("B".utf8),kind:.text)
        XCTAssertEqual(try a.append([photo],to:[],current:a).first?.id,photo.id)
        for target in [ChatAttachment.ImportTarget(scope:"project",conversation:"a",draftID:UUID()),
                       .init(scope:"project",conversation:"b",draftID:a.draftID),
                       .init(scope:"other",conversation:"a",draftID:a.draftID)] {
            var draft = [note]
            XCTAssertThrowsError(draft = try a.append([photo],to:draft,current:target))
            XCTAssertEqual(draft.map(\.id),[note.id])
        }
    }

    @MainActor
    func testActualAgentWaitsForExitInsteadOfCompletingAtSessionID() async throws {
        try await checkExitReceipts("lite read -r line; echo \"$line\"")
    }

    #if SAUGER_ARM64
    @MainActor
    func testDebianAgentReceiptsRequireInputAndFinalGuestExit() async throws {
        try await checkExitReceipts(#"linux read -r line && test "$line" = hello && test "$(uname -m)" = aarch64 || exit 99"#)
    }
    #endif

    @MainActor
    private func checkExitReceipts(_ script: String) async throws {
        for code in [0,17] {
            let root = try directory()
            let command = "\(script); exit \(code)"
            var box = ChatOutbox(scope:"project",conversation:"one")
            let item = try box.enqueue(text:"go",files:[])
            try box.start(item.id)
            let control = ChatTurnControl(take:{ _ in [] },received:{ _,_ in XCTFail() },
                before:{ box.record($0); return true },checkpoint:{ tool,_ in
                    let receipt = try XCTUnwrap(tool)
                    box.record(receipt)
                    if receipt.name == "exec_command" {
                        XCTAssertNotNil(receipt.sessionID)
                        XCTAssertTrue(box.requiresCheck)
                        XCTAssertFalse(box.completedCalls.contains(receipt.id))
                        XCTAssertThrowsError(try box.finish())
                    }
                })
            _ = try await agent(QueueAuditRelay(command,poll:true)).turn("go",tools:tools(root),control:control)
            XCTAssertEqual(box.receipts?["fresh"]?.exitCode,code)
            XCTAssertEqual(box.receipts?["fresh"]?.finalCallID,"poll")
            XCTAssertTrue(box.receipts?["fresh"]?.output?.hasPrefix("session_id=") == true)
            XCTAssertTrue(box.receipts?["poll"]?.output?.hasPrefix("exit_code=\(code)") == true)
            XCTAssertEqual(box.completedCalls.contains("fresh"),code == 0)
            XCTAssertEqual(box.requiresCheck,code != 0)
            XCTAssertTrue(box.runningCommands?.isEmpty == true)
            let guardrail = ChatTurnControl(take:{ _ in [] },received:{ _,_ in },before:{ _ in true },
                checkpoint:{ _,_ in },completedCalls:box.completedCalls,receipts:box.receipts ?? [:])
            let same: Object = ["name":"exec_command","arguments":try json(["cmd":command,"tty":true])]
            XCTAssertEqual(guardrail.wouldReplay(same,history:[]),code == 0)
        }
    }

    #if canImport(SQLite3)
    @MainActor
    func testStopAfterShellWritePreservesReceiptQueueAndDraftAndPreventsReplay() async throws {
        for cancelBeforeEncoding in [true, false] {
            let root = try directory()
            let db = try Journal(directory:root)
            let id = try db.create(scope:"project")
            var box = try db.loadOutbox(scope:"project",id:id)
            let item = try box.enqueue(text:"write once",files:[])
            try box.start(item.id)
            box = box.nextRevision()
            try db.begin(item.prompt,id:id,outbox:box)
            let command = "echo marker >> result"
            let relay = QueueAuditRelay(command,secondCommand:cancelBeforeEncoding ? nil : "echo unexpected >> result")
            var turn: Task<Void,Error>!
            let control = ChatTurnControl(take:{ _ in [] },received:{ _,_ in XCTFail() },before:{ tool in
                box.record(tool)
                box = box.nextRevision()
                try db.saveOutbox(box,draft:"first")
                return true
            }, checkpoint:{ tool, history in
                let receipt = try XCTUnwrap(tool)
                XCTAssertEqual(receipt.exitCode,0)
                let original = box
                // The parent cannot resume on MainActor until the checkpoint
                // suspends. Edit the real queue and request Stop in that gap.
                if cancelBeforeEncoding { turn.cancel() }
                Task { @MainActor in
                    do {
                        try box.enqueue(text:"next",files:[])
                        box = box.nextRevision()
                        try db.saveOutbox(box,draft:"edited during encoding")
                    } catch { XCTFail("\(error)") }
                    turn.cancel()
                }
                try await db.checkpointReturnedTool(receipt,history:history,startedIn:original,current:{
                    XCTAssertTrue(Task.isCancelled)
                    XCTAssertEqual(box.revision,original.revision + 1)
                    return box
                },publish:{ box = $0 })
            })
            turn = Task { @MainActor in
                _ = try await self.agent(relay).turn(item.prompt,tools:self.tools(root),control:control)
            }
            do { try await turn.value; XCTFail("Stop must interrupt the turn") } catch is CancellationError {}
            let requests = await relay.requests
            XCTAssertEqual(requests,1)
            XCTAssertEqual(box.completedCalls,["fresh"])
            XCTAssertEqual(box.revision,4)
            let draft = try db.inspectDetached(scope:"project",id:id).draft
            XCTAssertEqual(draft,"edited during encoding")
            _ = try db.interrupt(id:id,draft:draft,reason:.cancelled)
            let restarted = try Journal(directory:root)
            let state = try restarted.restore(scope:"project",id:id)
            var saved = try restarted.loadOutbox(scope:"project",id:id)
            XCTAssertEqual(state.recovery?.reason,.cancelled)
            XCTAssertEqual(state.recovery?.checkpoints,1)
            XCTAssertEqual(state.draft,draft)
            XCTAssertEqual(saved.waiting.map(\.text),["next"])
            XCTAssertEqual(saved.revision,box.revision)
            XCTAssertEqual(saved.completedCalls,["fresh"])
            XCTAssertEqual(saved.receipts?["fresh"]?.exitCode,0)
            XCTAssertFalse(saved.requiresCheck)
            let confirmed = state.history.last { $0["call_id"] as? String == "fresh" }
            XCTAssertEqual(confirmed?["output"] as? String,saved.receipts?["fresh"]?.output)
            if !cancelBeforeEncoding {
                XCTAssertEqual(state.history.last?["call_id"] as? String,"second")
                XCTAssertTrue((state.history.last?["output"] as? String)?.hasPrefix("No confirmed output") == true)
            }
            try saved.resume(try XCTUnwrap(state.recovery),history:state.history,verified:false)
            let resumed = ChatTurnControl(take:{ _ in [] },received:{ _,_ in XCTFail() },
                before:{ _ in XCTFail("executed the same command twice"); return true },
                checkpoint:{ _,history in try TaskRecovery.validate(history) },
                completedCalls:saved.completedCalls,receipts:saved.receipts ?? [:])
            let result = try await agent(QueueAuditRelay(command,callID:"another-id"))
                .turn("resume",history:state.history,tools:tools(root),control:resumed)
            XCTAssertTrue(try json(result).contains("本次未重复执行"))
            XCTAssertEqual(try Workspace(root).read("result"),"marker\n")
        }
    }

    @MainActor
    func testReturnedToolRejectsForeignTurnChangedMarkerAndStaleDatabaseRevision() async throws {
        let root = try directory()
        let db = try Journal(directory:root)
        let id = try db.create(scope:"project")
        var box = try db.loadOutbox(scope:"project",id:id)
        let input = try box.enqueue(text:"first",files:[])
        try box.start(input.id)
        let call: Object = ["type":"function_call","call_id":"one","name":"read_file","arguments":"{}"]
        let marker = ChatOutbox.Tool.started(call)
        box.record(marker)
        box = box.nextRevision()
        try db.begin(input.prompt,id:id,outbox:box)
        let history = [call,["type":"function_call_output","call_id":"one","output":"ok"]]
        let receipt = marker.returned("ok",failed:false)
        var replaced = box
        replaced.active = nil
        let next = try replaced.enqueue(text:"second",files:[])
        try replaced.start(next.id)
        replaced.record(marker)
        var differentTool = box
        differentTool.record(.init(id:"another",name:"read_file"))
        for invalid in [replaced, differentTool, ChatOutbox(scope:"other",conversation:id), box] {
            if invalid.lastTool?.id == marker.id && invalid.active?.id == input.id {
                // Another writer advanced the row without publishing to this owner.
                try db.saveOutbox(box.nextRevision(),draft:"new")
            }
            do {
                try await db.checkpointReturnedTool(receipt,history:history,startedIn:box,
                                                    current:{ invalid },publish:{ _ in XCTFail("stale publish") })
                XCTFail("stale commit")
            } catch is Failure {}
        }
        let restarted = try Journal(directory:root)
        let state = try restarted.restore(scope:"project",id:id)
        XCTAssertEqual(state.recovery?.checkpoints,0)
        XCTAssertEqual(state.draft,"new")
        XCTAssertTrue(try restarted.loadOutbox(scope:"project",id:id).completedCalls.isEmpty)
    }

    func testSingleMergeAndPrioritizedSingleRetainPauseAfterRestart() throws {
        for mode in ["single","merge","priority","normal"] {
            let dir = try directory()
            let db = try Journal(directory:dir)
            let id = try db.create(scope:"work")
            var box = try db.loadOutbox(scope:"work",id:id)
            let first = try box.enqueue(text:"a",files:[])
            let second = try box.enqueue(text:"b",files:[])
            try box.enqueue(text:"c",files:[])
            let item = mode == "merge" ? try box.merge([first.id,second.id]) : first
            if mode == "priority" {
                try box.prioritizeSingle(item.id)
                try db.saveOutbox(box.nextRevision(),draft:"other")
                box = try Journal(directory:dir).loadOutbox(scope:"work",id:id)
            }
            try box.start(item.id,single:mode == "merge" || mode == "single")
            try db.begin(item.prompt,id:id,outbox:box.nextRevision())
            if mode != "priority" { _ = try db.interrupt(id:id,draft:"other",reason:.cancelled) }
            let restart = try Journal(directory:dir)
            let state = try restart.restore(scope:"work",id:id)
            var restored = try restart.loadOutbox(scope:"work",id:id)
            try restored.resume(try XCTUnwrap(state.recovery),history:state.history,verified:false)
            XCTAssertEqual(restored.pauseAfterActive,mode != "normal")
            XCTAssertEqual(restored.waiting.map(\.text),mode == "merge" ? ["c"] : ["b","c"])
            try restored.finish()
            XCTAssertNil(restored.pauseAfterActive)
        }
    }

    func testRunningAndWaitingCommandsSurviveRestartUntilMatchingPoll() throws {
        let dir = try directory()
        let db = try Journal(directory:dir)
        let id = try db.create(scope:"work")
        var box = try db.loadOutbox(scope:"work",id:id)
        let item = try box.enqueue(text:"go",files:[])
        try box.start(item.id)
        for sid in [7,8] {
            let call: Object = ["name":"exec_command","call_id":"c\(sid)","arguments":try json(["cmd":"run \(sid)"])]
            box.record(ChatOutbox.Tool.started(call).returned("session_id=\(sid)\n[waiting_for_input]",failed:false))
        }
        box.record(.init(id:"read",name:"read_file",failed:false,output:"ok"))
        try db.begin("go",id:id,outbox:box.nextRevision())
        let restart = try Journal(directory:dir)
        let state = try restart.restore(scope:"work",id:id)
        var resumed = try restart.loadOutbox(scope:"work",id:id)
        XCTAssertTrue(resumed.requiresCheck)
        XCTAssertThrowsError(try resumed.resume(try XCTUnwrap(state.recovery),history:[],verified:false))
        func poll(_ sid: Int, _ result: String) throws {
            let call: Object = ["name":"write_stdin","call_id":UUID().uuidString,"arguments":try json(["session_id":sid,"chars":""])]
            resumed.record(ChatOutbox.Tool.started(call).returned(result,failed:false))
        }
        try poll(7,"session_id=7\nrunning")
        try poll(9,"exit_code=0")
        XCTAssertFalse(resumed.completedCalls.contains("c7"))
        try poll(7,"exit_code=0\nok")
        XCTAssertTrue(resumed.completedCalls.contains("c7"))
        XCTAssertTrue(resumed.requiresCheck)
        try poll(8,"exit_code=-1\nstopped")
        XCTAssertFalse(resumed.completedCalls.contains("c8"))
        XCTAssertTrue(resumed.requiresCheck)
        XCTAssertEqual(resumed.receipts?["c8"]?.exitCode,-1)
    }

    @MainActor
    func testAgentCompactionReceiptAndRestartDoNotReplayWrite() async throws {
        let dir = try directory()
        let db = try Journal(directory:dir)
        let id = try db.create(scope:"work")
        var box = try db.loadOutbox(scope:"work",id:id)
        let item = try box.enqueue(text:"write once",files:[])
        try box.start(item.id)
        box = box.nextRevision()
        try db.begin(item.prompt,id:id,outbox:box)
        let command = "echo marker >> result"
        let old: Object = ["type":"function_call","name":"exec_command","call_id":"old","arguments":try json(["cmd":command])]
        let local = try tools(dir)
        let raw = try await local.run("exec_command",["cmd":command,"yield_time_ms":5000])
        let output = try XCTUnwrap(raw as? String)
        XCTAssertTrue(output.hasPrefix("exit_code=0"))
        let history: [Object] = [["role":"user","content":item.prompt],old,
            ["type":"function_call_output","call_id":"old","output":output]]
        box.record(ChatOutbox.Tool.started(old).returned(output,failed:false))
        let steer = try box.enqueue(text:"steer",files:[],steer:true)
        _ = try box.claimSteering()
        box = box.nextRevision()
        try db.checkpoint(history,id:id,finished:false,outbox:box)
        let compacted = try await agent(QueueAuditRelay()).compact(history + [["role":"user","content":steer.prompt]],manual:false)
        let packed = try XCTUnwrap(compacted?.items)
        XCTAssertFalse(packed.contains { $0["call_id"] as? String == "old" })
        try box.acknowledge([steer.id])
        try db.checkpoint(packed,id:id,finished:false,outbox:box.nextRevision(),receipts:[Entry("你",steer.prompt)])
        let restarted = try Journal(directory:dir)
        let state = try restarted.restore(scope:"work",id:id)
        var saved = try restarted.loadOutbox(scope:"work",id:id)
        XCTAssertEqual(saved.receipts?["old"]?.output,output)
        XCTAssertEqual(saved.delivered,[steer])
        try saved.resume(try XCTUnwrap(state.recovery),history:state.history,verified:false)
        // The next tool can replace lastTool before a second interruption.
        // Neither checkpoint retains the original command in model history.
        saved = saved.nextRevision()
        try restarted.begin(try XCTUnwrap(saved.active?.prompt),id:id,outbox:saved)
        let later: Object = ["type":"function_call","name":"curr_time","call_id":"later","arguments":"{}"]
        saved.record(ChatOutbox.Tool.started(later).returned("now",failed:false))
        let laterHistory = packed + [later,["type":"function_call_output","call_id":"later","output":"now"]]
        try restarted.checkpoint(laterHistory,id:id,finished:false,outbox:saved.nextRevision())
        let reopened = try Journal(directory:dir)
        let again = try reopened.restore(scope:"work",id:id)
        saved = try reopened.loadOutbox(scope:"work",id:id)
        try saved.resume(try XCTUnwrap(again.recovery),history:again.history,verified:false)
        let control = ChatTurnControl(take:{ _ in [] },received:{ _,_ in XCTFail() },
            before:{ _ in XCTFail("duplicate execution"); return false },checkpoint:{ _,_ in },
            completedCalls:saved.completedCalls,receipts:saved.receipts ?? [:])
        let result = try await agent(QueueAuditRelay(command)).turn("resume",history:again.history,tools:tools(dir),control:control)
        XCTAssertTrue(try json(result).contains("本次未重复执行"))
        XCTAssertEqual(try local.workspace.read("result"),"marker\n")
    }
    #endif
}
