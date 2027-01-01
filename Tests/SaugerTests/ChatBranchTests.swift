import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import SaugerCore

private struct SideQuestionRelay: Transport {
    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? Object)
        let tools = try XCTUnwrap(body["tools"] as? [Object]).compactMap { $0["name"] as? String }
        XCTAssertTrue(tools.contains("read_file"))
        XCTAssertTrue(Set(tools).isSubset(of:LocalTools.workerTools))
        let input = try XCTUnwrap(body["input"] as? [Object])
        XCTAssertEqual(input.suffix(2).compactMap { $0["content"] as? String },["main","why?"])
        return [["type":"message","role":"assistant","content":[["type":"output_text","text":"side answer"]]]]
    }
}

final class ChatBranchTests: XCTestCase {
    func testAllSevenCommandsParseAndRouteIncludingBusySideQuestion() throws {
        func route(_ text: String, busy: Bool = false, split: Bool = false) throws -> ChatSlashCommandRouter.Decision {
            guard case .command(let command) = ChatSlashCommandParser.parseSubmission(text) else {
                throw Failure("Missing command " + text)
            }
            return ChatSlashCommandRouter.evaluate(command,in:.init(conversationID:"chat",scopeID:"project",
                botID:nil,isSecondarySplit:split,isBusy:busy,isCompacting:false,hasActiveWorkspace:true,
                hasOutboxActive:busy,canCompact:true,hasEntries:true,hasHistory:true))
        }
        let expected: [String:ChatSlashCommandRouter.BuiltInAction] = [
            "/fork":.forkReply,"/new":.startNewChat,"/clear":.clearContext,"/compact":.compactContext,
            "/goal 做测试":.manageGoal,"/plan 做测试":.managePlan,"/btw 哪个测试":.sideQuestion
        ]
        XCTAssertEqual(expected.count,ChatSlashCommandID.allCases.count)
        for (text,action) in expected { XCTAssertEqual(try route(text),.runBuiltIn(action)) }
        XCTAssertEqual(try route("/BTW 为什么",busy:true),.runBuiltIn(.sideQuestion))
        XCTAssertEqual(try route("/fork",busy:true),.runBuiltIn(.forkReply))
        for invalid in [try route("/btw"),try route("/btw why",split:true),try route("/fork extra")] {
            guard case .outcome(.blocked) = invalid else { return XCTFail("invalid command accepted") }
        }
    }

    func testVisibleBoundariesExcludeStreamingAndToolReplies() {
        let rows = [Entry("你","one"), Entry("Sauger","checking"), Entry("read_file","output",kind:.tool),
                    Entry("Sauger","done"),Entry("上下文已清除","reset",kind:.message),
                    Entry("你","two"),Entry("Sauger","pending")]
        XCTAssertEqual(ChatBranch.replyIndices(rows,unfinished:true),[3])
        XCTAssertEqual(ChatBranch.replyIndices(rows,unfinished:false),[3,6])
        XCTAssertEqual(ChatBranch.visibleHistory(rows[...]).compactMap { $0["content"] as? String },["two","pending"])
    }

    #if canImport(SQLite3)
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var root: URL { base.appendingPathComponent("project") }
    private var file: URL { root.appendingPathComponent("sample.txt") }
    private var db: Journal!
    private var chat: String!
    private let scope = "project"

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        db = try Journal(directory:base)
        chat = try db.create(scope:scope)
    }

    override func tearDownWithError() throws {
        db = nil
        try FileManager.default.removeItem(at:base)
    }

    private func state(_ id: String? = nil) throws -> ConversationState {
        try db.inspectDetached(scope:scope,id:id ?? chat)
    }

    private func turn(_ prompt: String, answer: String = "same", write: String? = nil) throws {
        var items = try state().history
        try db.begin(prompt,id:chat)
        let call = UUID().uuidString
        items += [["role":"user","content":prompt],
                  ["type":"function_call","name":"read_file","arguments":"{}","call_id":call],
                  ["type":"function_call_output","call_id":call,"output":"result " + prompt],
                  ["role":"assistant","content":answer]]
        try db.write(Entry("Sauger",answer),id:chat)
        try db.checkpoint(items,id:chat,finished:true)
        if let write {
            let snapshot = try TurnSnapshot.begin(root:root,conversation:chat,directory:base)
            try Data(write.utf8).write(to:file)
            let files = try snapshot.finish().map(PatchSummary.from)
            try db.write(Entry(PatchSummary.turnTitle,snapshot.id,files:files),id:chat)
        }
    }

    private func request(_ index: Int = 0) throws -> ChatRewind {
        try db.prepareRewind(scope:scope,id:chat,position:index,expected:state().entries,
                             revision:db.loadOutbox(scope:scope,id:chat).revision)
    }

    func testBusySplitAndFollowupLeaveParentPendingAndDraftUntouched() throws {
        try turn("prior")
        var box = ChatOutbox(scope:scope,conversation:chat)
        let active = try box.enqueue(text:"main",files:[])
        try box.start(active.id)
        try box.enqueue(text:"waiting",files:[])
        try db.begin("main",id:chat,outbox:box.nextRevision(),draft:"private draft")
        let side = try db.branch(scope:scope,id:chat,replyAt:nil,expected:[],title:"side")
        XCTAssertTrue(try db.loadOutbox(scope:scope,id:side).sideQuestion == true)
        XCTAssertThrowsError(try db.beginDetached(scope:scope,id:side,prompt:"takeover"))
        let copy = try state(side)
        XCTAssertEqual(copy.history.last?["content"] as? String,"main")
        XCTAssertFalse(try json(copy.history).contains("waiting"))
        XCTAssertTrue(copy.draft.isEmpty && copy.entries.isEmpty)
        XCTAssertNil(copy.recovery)
        var history = copy.history
        for question in ["ask","follow-up"] {
            try db.begin(question,id:side)
            try db.write(Entry("Sauger","side only"),id:side)
            history += [["role":"user","content":question],["role":"assistant","content":"side only"]]
            try db.checkpoint(history,id:side,finished:true)
        }
        XCTAssertTrue(try db.isPendingTurn(chat,prompt:"main"))
        XCTAssertEqual(try state().draft,"private draft")
        XCTAssertEqual(try db.loadOutbox(scope:scope,id:chat).waiting.map(\.text),["waiting"])
        XCTAssertFalse(try json(state().history).contains("side only"))
        XCTAssertEqual(try state(side).entries.count,4)
        try db.checkpoint(try state().history + [["role":"user","content":"main"]],id:chat,finished:false)
        let next = try db.branch(scope:scope,id:chat,replyAt:nil,expected:[],title:"second side")
        XCTAssertEqual(try state(next).history.count,5)
        XCTAssertTrue(try db.isPendingTurn(chat,prompt:"main"))
        try db.clear(side)
        XCTAssertTrue(try db.loadOutbox(scope:scope,id:side).sideQuestion == true)
    }

    func testSideTurnUsesModelContextAndReadOnlyToolsWhileMainRemainsPending() async throws {
        try db.begin("main",id:chat)
        let side = try db.branch(scope:scope,id:chat,replyAt:nil,expected:[],title:"side")
        var box = try db.loadOutbox(scope:scope,id:side)
        let item = try box.enqueue(text:"why?",files:[])
        try box.start(item.id)
        box = box.nextRevision()
        try db.begin(item.prompt,id:side,outbox:box)
        let agent = Agent(connection:try Connection("https://example.invalid",model:"demo",key:"demo"),
                          relay:SideQuestionRelay())
        let tools = LocalTools(workspace:try Workspace(root),shell:Shell(root:root,enabled:false),
                               review:{ _ in nil },emit:{ _ in },readOnly:box.sideQuestion == true)
        let answer = try await agent.turn(item.prompt,history:state(side).history,tools:tools)
        XCTAssertEqual(answer.reply,"side answer")
        try db.write(Entry("Sauger",answer.reply),id:side)
        try box.finish()
        try db.checkpoint(answer,id:side,finished:true,outbox:box.nextRevision())
        XCTAssertTrue(try db.isPendingTurn(chat,prompt:"main"))
        XCTAssertEqual(try state().entries.map(\.text),["main"])
        XCTAssertEqual(try state(side).entries.map(\.text),["why?","side answer"])
    }

    func testHistoricalForkAfterClearPreservesToolPairsAndNoLaterIdenticalReply() throws {
        try turn("first")
        let first = try state()
        try turn("second")
        let second = try state()
        try db.replaceIdleContext(scope:scope,id:chat,expected:second.history,with:[],draft:"",
                                  receipt:Entry("上下文已清除","reset",kind:.message))
        try turn("third")
        try db.saveDraft("keep",id:chat)
        db = try Journal(directory:base)
        let rows = try state().entries
        let fork = try db.branch(scope:scope,id:chat,replyAt:1,expected:rows,title:"fork")
        let copy = try state(fork)
        XCTAssertEqual(try json(copy.history),try json(first.history))
        try TaskRecovery.validate(copy.history)
        XCTAssertEqual(copy.entries.map(\.text),["first","same"])
        XCTAssertEqual(copy.draft,"")
        XCTAssertEqual(try state().draft,"keep")
        XCTAssertEqual(try db.restore(scope:scope).id,chat)
        XCTAssertEqual(try state().entries.count,7)
        XCTAssertThrowsError(try db.branch(scope:"other",id:chat,replyAt:1,expected:rows,title:"wrong"))
        XCTAssertThrowsError(try db.branch(scope:scope,id:chat,replyAt:2,expected:rows,title:"prompt"))
        let again = try db.branch(scope:scope,id:fork,replyAt:1,expected:copy.entries,title:"nested")
        XCTAssertEqual(try json(state(again).history),try json(first.history))
        let latest = try db.branch(scope:scope,id:chat,replyAt:6,expected:rows,title:"latest")
        XCTAssertEqual(try state(latest).history.count,4)
    }

    func testForkRejectsUnfinishedToolReplyAndPreservesPlanningRestrictions() throws {
        var box = ChatOutbox(scope:scope,conversation:chat)
        box.plan = ChatPlan()
        try db.saveOutbox(box.nextRevision(),draft:"")
        try turn("complete")
        try db.begin("active",id:chat)
        XCTAssertEqual(try db.completedReplies(id:chat,entries:Array(state().entries.dropLast()),unfinished:true),[1])
        try db.write(Entry("Sauger","tool comment"),id:chat)
        let rows = try state().entries
        XCTAssertEqual(try db.completedReplies(id:chat,entries:rows,unfinished:true),[1])
        XCTAssertThrowsError(try db.branch(scope:scope,id:chat,replyAt:3,expected:rows,title:"partial"))
        let fork = try db.branch(scope:scope,id:chat,replyAt:1,expected:rows,title:"done")
        XCTAssertTrue(try db.loadOutbox(scope:scope,id:fork).plan?.active == true)
        XCTAssertTrue(try db.isPendingTurn(chat,prompt:"active"))
    }

    func testRewindOnlyChatKeepsFilesRestoresDraftAndAllowsEditedResend() throws {
        try turn("first")
        let before = try state()
        try turn("edit me",write:"new file")
        try turn("later")
        let plan = try request(2)
        try db.rewind(plan)
        XCTAssertEqual(try Data(contentsOf:file),Data("new file".utf8))
        let restored = try state()
        XCTAssertEqual(restored.draft,"edit me")
        XCTAssertEqual(try json(restored.history),try json(before.history))
        XCTAssertEqual(restored.entries.count,2)
        XCTAssertThrowsError(try db.rewind(plan))
        try turn("edited")
        XCTAssertEqual(try state().entries.map(\.text),["first","same","edited","same"])
    }

    func testRestoreTwoTurnsAndRefusePostPreviewUserEditsAtomically() throws {
        try Data("original".utf8).write(to:file)
        try turn("one",write:"first")
        try turn("two",write:"second")
        let plan = try request()
        let undo = try XCTUnwrap(plan.previewFiles(root:root,directory:base))
        XCTAssertEqual(undo.snapshot.changes.count,1)
        XCTAssertEqual(undo.snapshot.changes.first?.before,Data("original".utf8))
        XCTAssertTrue(try undo.conflicts().isEmpty)
        try Data("user".utf8).write(to:file)
        XCTAssertEqual(try undo.conflicts(),["sample.txt"])
        XCTAssertThrowsError(try db.rewind(plan,files:undo))
        XCTAssertEqual(try state().entries.count,6)
        XCTAssertEqual(try Data(contentsOf:file),Data("user".utf8))
        try Data("second".utf8).write(to:file)
        XCTAssertThrowsError(try undo.apply { throw Failure("SQL commit failed") })
        XCTAssertEqual(try Data(contentsOf:file),Data("second".utf8))
        try db.rewind(plan,files:undo)
        XCTAssertEqual(try Data(contentsOf:file),Data("original".utf8))
        XCTAssertEqual(try state().draft,"one")
        XCTAssertNil(try TurnSnapshot.latest(root:root,conversation:chat,directory:base))
    }

    func testSnapshotGapAndOtherSessionOverlapNeverOfferRestore() throws {
        try turn("one",write:"first")
        try Data("other".utf8).write(to:file)
        try turn("two",write:"second")
        XCTAssertThrowsError(try request().previewFiles(root:root,directory:base))
        let peer = try TurnSnapshot.begin(root:root,conversation:"peer",directory:base)
        try turn("three",write:"third")
        try peer.finish()
        XCTAssertThrowsError(try request(6).previewFiles(root:root,directory:base))
        XCTAssertEqual(try Data(contentsOf:file),Data("third".utf8))
    }

    func testEditorSaveDuringCaptureAndPeerRewritingSameBytesAreProtected() throws {
        try Data("original".utf8).write(to:file)
        var editor = EditorDocuments(root:root)
        try editor.open("sample.txt")
        editor.edit("sample.txt",text:"user")
        let capture = try TurnSnapshot.begin(root:root,conversation:chat,directory:base)
        _ = try editor.write()
        try capture.finish()
        XCTAssertThrowsError(try TurnUndo.range(root:root,conversation:chat,ids:[capture.id],directory:base))
        try turn("one",write:"AI")
        let plan = try request()
        let preview = try XCTUnwrap(plan.previewFiles(root:root,directory:base))
        for text in ["peer","AI"] {
            let other = try TurnSnapshot.begin(root:root,conversation:"peer",directory:base)
            try Data(text.utf8).write(to:file)
            try other.finish()
        }
        XCTAssertTrue(try preview.conflicts().isEmpty)
        XCTAssertThrowsError(try db.rewind(plan,files:preview))
        XCTAssertEqual(try state().entries.count,3)
        XCTAssertEqual(try Data(contentsOf:file),Data("AI".utf8))
    }

    func testChangedContextAndWaitingQueueFenceRewind() throws {
        try turn("first")
        let plan = try request()
        try db.checkpoint([["role":"user","content":"changed"]],id:chat,finished:true)
        XCTAssertThrowsError(try db.rewind(plan))
        var box = try db.loadOutbox(scope:scope,id:chat)
        try box.enqueue(text:"queued",files:[])
        try db.saveOutbox(box.nextRevision(),draft:"")
        XCTAssertThrowsError(try request())
        XCTAssertEqual(try db.loadOutbox(scope:scope,id:chat).waiting.first?.text,"queued")
        XCTAssertEqual(try state().entries.count,2)
    }

    func testPeerBusyStaleDraftAndMissingSnapshotsBlockOnlyUnsafeActions() throws {
        try turn("one",write:"first")
        let plan = try request()
        let files = try XCTUnwrap(plan.previewFiles(root:root,directory:base))
        let peer = try db.createDetached(scope:scope,title:"peer",prompt:"running")
        XCTAssertThrowsError(try db.rewind(plan,files:files))
        XCTAssertTrue(try db.isPendingTurn(peer,prompt:"running"))
        try db.saveDraft("new",id:chat)
        XCTAssertThrowsError(try db.rewind(plan))
        try db.saveDraft("",id:chat)
        try TurnSnapshot.clear(conversation:chat,directory:base)
        XCTAssertThrowsError(try plan.previewFiles(root:root,directory:base))
        try db.rewind(plan)
        XCTAssertEqual(try Data(contentsOf:file),Data("first".utf8))
        XCTAssertTrue(try db.isPendingTurn(peer,prompt:"running"))
    }
    #endif
}
