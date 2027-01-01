import XCTest
import Observation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

final class ChatRenderingTests: XCTestCase {
    private actor StreamRelay: Transport {
        private var first = true

        func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
            let parts = first ? ["开始","查看"] : ["已","完","成。"]
            parts.forEach(delta)
            var result: [Object] = [["type":"message","role":"assistant",
                                     "content":[["type":"output_text","text":parts.joined()]]]]
            if first {
                first = false
                result.append(["type":"function_call","call_id":"t1","name":"curr_time","arguments":"{}"])
            }
            return result
        }
    }

    func testAgentStreamPreservesReplyAndToolOrderInProjectAndBotWorkspaces() async throws {
        for mode in [Workspace.Mode.project, .botIsolated] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
            defer { try? FileManager.default.removeItem(at:dir) }
            let events = ChatActivityStream()
            let agent = Agent(connection:try Connection("https://example.org",model:"test",key:"demo"),relay:StreamRelay())
            let tools = LocalTools(workspace:try Workspace(dir,mode:mode),shell:Shell(root:dir,workspaceMode:mode),
                                   review:{ _ in nil },emit:events.yield)
            let control = ChatTurnControl(take:{ _ in [] },received:{ _,_ in XCTFail() },
                                          before:{ _ in true },checkpoint:{ _,history in try TaskRecovery.validate(history) })
            let history = try await agent.turn("时间",tools:tools,control:mode == .project ? control : nil)
            events.finish()
            try TaskRecovery.validate(history)
            var pending = "", order = [String]()
            for await event in events.stream {
                switch event {
                case .delta(let part): pending += part
                case .message(let text):
                    XCTAssertEqual(pending,text)
                    pending = ""
                    order.append(text)
                case .runningTool(let name,_): order.append("start " + name)
                case .tool(let name,_,let failed):
                    XCTAssertFalse(failed)
                    order.append("end " + name)
                case .checkpoint(let items): try TaskRecovery.validate(items)
                default: break
                }
            }
            XCTAssertTrue(pending.isEmpty)
            XCTAssertEqual(order,["开始查看","start curr_time","end curr_time","已完成。"])
        }
    }

    /// Advance the production coalescer without sleeping or depending on CI load.
    private final class Clock {
        private var callback: (@Sendable () -> Void)?
        func schedule(_ flush: @escaping @Sendable () -> Void) {
            XCTAssertNil(callback)
            callback = flush
        }
        func fire() {
            let next = callback
            callback = nil
            next?()
        }
    }

    func testFirstFragmentIdleTailAndToolBoundariesStayOrdered() async {
        let clock = Clock()
        let events = ChatActivityStream(schedule: clock.schedule)
        events.yield(.delta("首"))
        events.yield(.delta("段"))
        events.yield(.delta("🧑🏽‍💻"))
        clock.fire()
        events.yield(.delta("尾"))
        events.yield(.message("首段🧑🏽‍💻尾"))
        events.yield(.runningTool("read_file", "path"))
        events.yield(.tool("read_file","result",failed:false))
        events.yield(.delta("下一"))
        events.yield(.delta("段"))
        events.finish()
        clock.fire()
        events.yield(.delta("过期"))
        events.finish()
        var received = [String]()
        for await event in events.stream {
            switch event {
            case .delta(let text): received.append(text)
            case .message(let text): received.append("final=" + text)
            case .runningTool(let name,_): received.append(name)
            case .tool(_,let text,_): received.append(text)
            default: XCTFail("Unexpected event")
            }
        }
        XCTAssertEqual(received,["首","段🧑🏽‍💻","尾","final=首段🧑🏽‍💻尾","read_file","result","下一段"])
    }

    func testSameReplayWithAndWithoutCoalescing() async {
        // Simulate a 5 ms relay interval. Each tick spans 12 fragments.
        let parts = (0..<120).flatMap { i in ["- 第 \(i) 项", " **强调**", " 和", " [链接](a.md)", "\n\n"] }
        let clock = Clock()
        let events = ChatActivityStream(schedule: clock.schedule)
        var baseline = "", parsed = [ChatMarkdown.Block]()
        let start = Date()
        for part in parts {
            baseline += part
            parsed = ChatMarkdown.blocks(baseline)
        }
        let baselineTime = Date().timeIntervalSince(start)
        let batchedStart = Date()
        for (i, part) in parts.enumerated() {
            if i > 0 && i.isMultiple(of: 12) { clock.fire() }
            events.yield(.delta(part))
        }
        events.finish()
        let cache = ChatMarkdown.BlockCache()
        var reply = "", updates = 0, blocks = [ChatMarkdown.Block]()
        for await event in events.stream {
            guard case .delta(let fragment) = event else { return XCTFail() }
            reply += fragment
            blocks = cache.blocks(reply)
            updates += 1
        }
        let batchedTime = Date().timeIntervalSince(batchedStart)
        XCTAssertEqual(updates,51)
        XCTAssertEqual(reply,baseline)
        XCTAssertEqual(blocks,parsed)
        print("Markdown replay, \(parts.count) → \(updates) updates, \(baselineTime)s → \(batchedTime)s")
    }

    func testReturningToBottomReleasesQuoteAndSearchJumpsWithoutLosingHighlights() throws {
        var entries = [Entry("Sauger","文字"),Entry("你","问题")]
        var state = ChatHistorySearchState()
        _ = state.syncContext(conversationID:"chat",workerRouteID:nil,entries:entries)
        let anchor = try XCTUnwrap(ChatQuoteAnchorResolver.makeWholeMessageAnchor(from:entries[0],at:0,conversationID:"chat"))
        state.jumpToQuote(ChatQuoteReference(anchor:anchor),in:entries)
        let quoteTarget = try XCTUnwrap(state.jumpTarget)
        state.resumeFollowing()
        entries.append(Entry("Sauger","回复文字"))
        _ = state.syncContext(conversationID:"chat",workerRouteID:nil,entries:entries)
        XCTAssertNil(state.jumpTarget)
        XCTAssertEqual(state.activeQuoteHighlight,quoteTarget)

        state.open()
        state.query = "文字"
        state.applySearchResult(ChatHistorySearchEngine.search(query:state.query,in:entries))
        let searchTarget = try XCTUnwrap(state.jumpTarget)
        state.resumeFollowing()
        entries.append(Entry("Sauger","新回复"))
        state.applySearchResult(ChatHistorySearchEngine.search(query:state.query,in:entries),emitJump:false)
        XCTAssertNil(state.jumpTarget)
        XCTAssertEqual(state.activeMatch?.entryIndex,0)
        state.step(.next)
        XCTAssertEqual(state.jumpTarget?.entryIndex,2)
        XCTAssertNotEqual(state.jumpTarget?.nonce,searchTarget.nonce)
    }

    func testCRLFBeforeUnicodeMarksKeepsCommittedParagraphBoundary() {
        for mark in ["\u{0301}", "\u{FE0F}", "\u{200D}", "\u{20E3}"] {
            for newline in ["\r\n", "\n"] {
                let cache = ChatMarkdown.BlockCache()
                let prefix = "x" + newline + newline
                XCTAssertEqual(cache.blocks(prefix),[.paragraph("x")])
                let full = ChatMarkdown.blocks(prefix + mark)
                XCTAssertEqual(full,[.paragraph("x"),.paragraph(mark)])
                XCTAssertEqual(cache.blocks(prefix + mark),full)
                var text = ""
                for scalar in ("x" + newline + newline + mark + "x\r\r\n☕️\r\n\r\n" + mark).unicodeScalars {
                    text.unicodeScalars.append(scalar)
                    XCTAssertEqual(cache.blocks(text),ChatMarkdown.blocks(text))
                }
            }
        }
    }

    func testBlockCacheMatchesFullParseAtEachFragmentAndReplacement() {
        let cache = ChatMarkdown.BlockCache()
        let sources = [
            "第一段\r\n\r\n## 标题\n\n|a|b|\n|--|--|\n|1|2|\n\n~~~swift\nfoo\n\nbar\n~~~\n\n结尾",
            "~~~mermaid\nflowchart TD\n\nA-->B\n~~~\n\n**中文**\n\n尾段",
            "e\u{301}\n\n👩‍💻\n1. list\n\ntext\n \n\n\nend", "重置", ""
        ]
        for source in sources {
            var text = ""
            for scalar in source.unicodeScalars {
                text.unicodeScalars.append(scalar)
                XCTAssertEqual(cache.blocks(text),ChatMarkdown.blocks(text))
            }
            XCTAssertEqual(cache.blocks(source), ChatMarkdown.blocks(source))
        }
    }

    @available(macOS 14, *)
    func testDraftAndHiddenReasoningDoNotInvalidateLiveReply() {
        let state = ChatPresentation()
        final class Probe { var changes = 0 }
        let probe = Probe()
        withObservationTracking {
            _ = state.reply
        } onChange: {
            probe.changes += 1
        }
        for i in 0..<100 {
            state.draft += "字"
            state.summary = "公开摘要 \(i)"
        }
        XCTAssertEqual(state.draft.count,100)
        XCTAssertEqual(state.summary,"公开摘要 99")
        XCTAssertEqual(probe.changes,0)
        state.reply = "回复"
        XCTAssertEqual(probe.changes,1)
    }

    func testSummaryCountsAllToolsOnlyAndPreservesDetails() throws {
        var entries = [Entry("思考摘要","公开摘要"),Entry("网络重试","重试")]
        for name in ["read_skill","list_skills","read_file","list_files","exec_command",
                     "write_stdin","apply_patch","native_build","read_file"] {
            entries.append(Entry(name,"输出",command:"命令",kind:.tool,failure:name == "exec_command"))
        }
        let block = try XCTUnwrap(TimelineBlock.group(entries).first)
        XCTAssertEqual(block.commandSummary,"调用了 9 次命令")
        XCTAssertEqual(block.entries.map(\.id),entries.map(\.id))
        XCTAssertEqual(block.failures,1)
        XCTAssertEqual(TimelineBlock.group(Array(entries.prefix(3))).first?.commandSummary,"调用了 1 次命令")
        XCTAssertEqual(TimelineBlock.group(Array(entries.prefix(2))).first?.commandSummary,"调用了 0 次命令")
    }

    #if canImport(SQLite3)
    func testBotNewDraftSurvivesSnapshotAndPendingRestartWithoutReplacingRecoveryPrompt() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let db = try Journal(directory:dir)
        for change in [nil, "回复期间新输入", ""] as [String?] {
            let id = try db.create(scope:"bot")
            try db.begin("装饰过的请求",id:id,draft:"快照期间新输入",botUserText:"原始指令")
            if let change { try db.saveDraft(change,id:id,preservePendingBotPrompt:true) }
            let restart = try Journal(directory:dir)
            let state = try restart.restore(scope:"bot",id:id)
            XCTAssertEqual(state.recovery?.prompt,"原始指令")
            XCTAssertEqual(state.draft,change == "" ? "原始指令" : change ?? "快照期间新输入")
            try restart.saveDraft("",id:id,preservePendingBotPrompt:true)
            XCTAssertEqual(try restart.restore(scope:"bot",id:id).draft,"")
        }
    }

    @MainActor
    func testNineToolCheckpointsWithLongHistory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let db = try Journal(directory:dir)
        let base: [Object] = (0..<240).map { i in
            ["role":i.isMultiple(of:2) ? "user" : "assistant","content":String(repeating:"段落 \(i) ",count:80)]
        }
        var durations = [TimeInterval]()
        for prepareOffMain in [false, true] {
            let id = try db.create(scope:"test")
            var box = try db.loadOutbox(scope:"test",id:id)
            let item = try box.enqueue(text:"go",files:[])
            try box.start(item.id)
            box = box.nextRevision()
            try db.begin(item.prompt,id:id,outbox:box,draft:"草稿")
            var items = base
            var synchronousTime: TimeInterval = 0
            for i in 0..<9 {
                let call: Object = ["type":"function_call","call_id":"t\(i)","name":"read_file","arguments":"{}"]
                let tool = ChatOutbox.Tool.started(call)
                box.record(tool)
                box = box.nextRevision()
                try db.saveOutbox(box,draft:"草稿")
                items += [call,["type":"function_call_output","call_id":"t\(i)","output":"ok"]]
                let prepared = prepareOffMain ? try await Journal.prepareCheckpoint(items) : nil
                let start = Date()
                box.record(tool.returned("ok",failed:false))
                box = box.nextRevision()
                if let prepared { try db.checkpoint(prepared,id:id,finished:false,outbox:box) }
                else { try db.checkpoint(items,id:id,finished:false,outbox:box) }
                synchronousTime += Date().timeIntervalSince(start)
            }
            durations.append(synchronousTime)
            _ = try db.interrupt(id:id,draft:"草稿",reason:.cancelled)
            let restart = try Journal(directory:dir)
            let restored = try restart.restore(scope:"test",id:id)
            XCTAssertEqual(restored.recovery?.checkpoints,9)
            XCTAssertEqual(restored.recovery?.reason,.cancelled)
            XCTAssertEqual(restored.draft,"草稿")
            XCTAssertEqual(try json(restored.history),try json(items))
            XCTAssertEqual(try restart.loadOutbox(scope:"test",id:id).completedCalls.count,9)
        }
        print("Nine post-tool checkpoints, synchronous MainActor time \(durations[0])s → \(durations[1])s")
    }

    @MainActor
    func testPreparedCheckpointHonorsNewQueueRevisionAndDraftAcrossRestart() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let db = try Journal(directory:dir)
        let id = try db.create(scope:"test")
        var box = try db.loadOutbox(scope:"test",id:id)
        let first = try box.enqueue(text:"go",files:[])
        try box.start(first.id)
        box = box.nextRevision()
        try db.begin(first.prompt,id:id,outbox:box)
        let call: Object = ["type":"function_call","call_id":"id","name":"read_file","arguments":"{}"]
        let history: [Object] = [["role":"user","content":"go"],call,
            ["type":"function_call_output","call_id":"id","output":"ok"]]
        let stale = box.nextRevision()
        async let preparing = Journal.prepareCheckpoint(history)
        let queued = try box.enqueue(text:"排队内容",files:[])
        box = box.nextRevision()
        try db.saveOutbox(box,draft:"新的草稿")
        let ready = try await preparing
        XCTAssertThrowsError(try db.checkpoint(ready,id:id,finished:false,outbox:stale))
        box.record(ChatOutbox.Tool.started(call).returned("ok",failed:false))
        try db.checkpoint(ready,id:id,finished:false,outbox:box.nextRevision())
        do {
            _ = try await Journal.prepareCheckpoint([call])
            XCTFail("Incomplete tool pair must not be persisted")
        } catch is Failure {}
        let restart = try Journal(directory:dir)
        let restored = try restart.restore(scope:"test",id:id)
        let saved = try restart.loadOutbox(scope:"test",id:id)
        XCTAssertEqual(restored.draft,"新的草稿")
        XCTAssertEqual(restored.recovery?.checkpoints,1)
        XCTAssertEqual(try json(restored.history),try json(history))
        XCTAssertEqual(saved.waiting,[queued])
        XCTAssertEqual(saved.receipts?["id"]?.output,"ok")
    }
    #endif
}
