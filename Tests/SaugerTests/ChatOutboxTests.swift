import Foundation
import XCTest
@testable import SaugerCore

final class ChatOutboxTests: XCTestCase {
    func testEditMoveMergeDeleteAndSteerExactlyOnce() throws {
        var queue = ChatOutbox(scope:"work",conversation:"a")
        let file = try ChatAttachment(name:"one",data:Data("first".utf8),kind:.text)
        let a = try queue.enqueue(text:"A",files:[],skills:["swift"])
        let b = try queue.enqueue(text:"B",files:[file],skills:["debug","swift"])
        let c = try queue.enqueue(text:"C",files:[])
        let d = try queue.enqueue(text:"D",files:[])
        try queue.move(b.id,to:a.id)
        try queue.edit(b.id,text:"B2")
        let merged = try queue.merge([a.id,b.id])
        XCTAssertEqual(merged.prompt,"$debug $swift\nB2\n\nA")
        XCTAssertEqual(try queue.resolve(merged.attachments).first?.data,file.data)
        XCTAssertEqual(queue.waiting.map(\.id),[merged.id,c.id,d.id])
        try queue.remove(d.id)
        try queue.start(c.id)
        XCTAssertThrowsError(try queue.start(merged.id))
        try queue.steer(merged.id)
        XCTAssertThrowsError(try queue.steer(merged.id))
        XCTAssertEqual(try queue.claimSteering(),[merged])
        XCTAssertThrowsError(try queue.claimSteering())
        XCTAssertThrowsError(try queue.acknowledge([b.id]))
        XCTAssertThrowsError(try queue.finish())
        try queue.acknowledge([merged.id])
        XCTAssertThrowsError(try queue.acknowledge([merged.id]))
        XCTAssertEqual(queue.delivered,[merged])
        try queue.finish()
        XCTAssertTrue(queue.nextRevision().files.isEmpty)
    }

    func testRejectedMergeAndSteerPreserveOriginals() throws {
        var queue = ChatOutbox(scope:"one",conversation:"a")
        let files = try (0..<5).map { try ChatAttachment(name:"\($0)",data:Data("note".utf8),kind:.text) }
        let a = try queue.enqueue(text:"a",files:Array(files.prefix(4)))
        let b = try queue.enqueue(text:"b",files:[files[4]])
        XCTAssertThrowsError(try queue.merge([a.id,b.id]))
        XCTAssertEqual(queue.waiting,[a,b])
        try queue.start(a.id)
        XCTAssertThrowsError(try queue.steer(b.id))
        XCTAssertEqual(queue.waiting,[b])
        XCTAssertTrue(queue.steering.isEmpty)
    }

    func testUncertainActionAndUnacknowledgedInputRequireReview() throws {
        var queue = ChatOutbox(scope:"one",conversation:"a")
        let a = try queue.enqueue(text:"change",files:[])
        try queue.start(a.id)
        let recovery = TaskRecovery(prompt:"change",reason:.failure,checkpoints:0)
        queue.record(.init(id:"1",name:"apply_patch"))
        XCTAssertThrowsError(try queue.resume(recovery,history:[],verified:false))
        let note = try queue.enqueue(text:"adjust",files:[],steer:true)
        _ = try queue.claimSteering()
        try queue.resume(recovery,history:[],verified:true)
        XCTAssertTrue(queue.active?.prompt.contains(note.prompt) == true)
        XCTAssertTrue(queue.submitting.isEmpty)
        queue.record(.init(id:"2",name:"read_file"))
        XCTAssertFalse(queue.requiresCheck)
        queue.record(.init(id:"3",name:"git_commit",failed:false))
        XCTAssertThrowsError(try queue.resume(recovery,history:[],verified:true))
        let saved: [Object] = [["type":"function_call","call_id":"3","name":"git_commit","arguments":"{}"],
                               ["type":"function_call_output","call_id":"3","output":"ok"]]
        try queue.resume(recovery,history:saved,verified:false)
        XCTAssertTrue(queue.active?.prompt.contains("git_commit") == true)
    }

    #if canImport(SQLite3)
    private func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        addTeardownBlock { try FileManager.default.removeItem(at:dir) }
        return dir
    }

    func testRestartDuringTurnKeepsDraftFilesSkillsAndQueuesByConversation() throws {
        let dir = try directory()
        let main: String, split: String
        let file = try ChatAttachment(name:"plan.pdf",data:Data("%PDF-test".utf8),kind:.pdf,pages:2)
        let draft = try ChatAttachment(name:"draft",data:Data("work".utf8),kind:.text)
        do {
            let db = try Journal(directory:dir)
            main = try db.create(scope:"project")
            split = try db.createDetached(scope:"project",title:"split")
            var left = try db.loadOutbox(scope:"project",id:main)
            let a = try left.enqueue(text:"first",files:[file],skills:["plan"])
            try left.start(a.id)
            left = left.nextRevision()
            try db.begin(a.prompt,id:main,outbox:left)
            try left.enqueue(text:"second",files:[file],skills:["debug"])
            try left.enqueue(text:"third",files:[])
            try left.stage(files:[draft],skills:["test"])
            left.record(.init(id:"write",name:"exec_command"))
            try db.saveOutbox(left.nextRevision(),draft:"new text")
            var right = try db.loadOutbox(scope:"project",id:split)
            try right.enqueue(text:"other",files:[])
            try db.saveOutbox(right.nextRevision(),draft:"right")
        }
        let reopened = try Journal(directory:dir)
        let state = try reopened.restore(scope:"project",id:main)
        var left = try reopened.loadOutbox(scope:"project",id:main)
        XCTAssertEqual(state.draft,"new text")
        XCTAssertEqual(left.draftSkills,["test"])
        XCTAssertEqual(try left.resolve(left.draftFiles).first?.data,draft.data)
        XCTAssertEqual(left.waiting.map(\.prompt),["$debug\nsecond","third"])
        XCTAssertEqual(left.active?.prompt,"$plan\nfirst")
        XCTAssertEqual(left.files[file.id]?.estimate,8192)
        XCTAssertEqual(left.files[file.id]?.data,file.data)
        XCTAssertThrowsError(try left.start(left.waiting[0].id))
        let recovery = try XCTUnwrap(state.recovery)
        XCTAssertThrowsError(try left.resume(recovery,history:state.history,verified:false))
        try left.resume(recovery,history:state.history,verified:true)
        left = left.nextRevision()
        try reopened.begin(try XCTUnwrap(left.active?.prompt),id:main,outbox:left,draft:state.draft)
        try left.finish()
        left = left.nextRevision()
        try reopened.checkpoint([],id:main,finished:true,draft:state.draft,outbox:left)
        try left.start(left.waiting[0].id)
        XCTAssertEqual(left.active?.text,"second")
        XCTAssertEqual(left.waiting.first?.text,"third")
        XCTAssertThrowsError(try reopened.loadOutbox(scope:"other",id:main))
        XCTAssertEqual(try reopened.restore(scope:"project",id:split).draft,"right")
        XCTAssertEqual(try reopened.loadOutbox(scope:"project",id:split).waiting.map(\.text),["other"])
        try reopened.clear(main)
        XCTAssertTrue(try reopened.loadOutbox(scope:"project",id:main).files.isEmpty)
        XCTAssertTrue(try reopened.loadOutbox(scope:"project",id:main).waiting.isEmpty)
        try reopened.remove(split)
        XCTAssertThrowsError(try reopened.loadOutbox(scope:"project",id:split))
    }

    func testConcurrentWritersAndStaleCheckoutCannotOverwriteNewQueue() async throws {
        let dir = try directory()
        let db = try Journal(directory:dir)
        let id = try db.create(scope:"one")
        let stale = try db.loadOutbox(scope:"one",id:id)
        let count = try await withThrowingTaskGroup(of:Bool.self) { group in
            for i in 0..<4 {
                group.addTask {
                    let writer = try Journal(directory:dir)
                    var queue = stale
                    try queue.enqueue(text:"\(i)",files:[])
                    do { try writer.saveOutbox(queue.nextRevision(),draft:"\(i)"); return true }
                    catch { return false }
                }
            }
            var successful = 0
            for try await ok in group where ok { successful += 1 }
            return successful
        }
        XCTAssertEqual(count,1)
        XCTAssertThrowsError(try db.begin("stale",id:id,outbox:stale.nextRevision()))
        let state = try db.inspectDetached(scope:"one",id:id)
        XCTAssertFalse(state.interrupted)
        XCTAssertTrue(state.entries.isEmpty)
        let winner = try db.loadOutbox(scope:"one",id:id)
        XCTAssertEqual(winner.waiting.map(\.text),[state.draft])
    }

    func testFailedTurnRecoveryAndReceiptCheckpointAreAtomic() throws {
        let dir = try directory()
        let db = try Journal(directory:dir)
        let id = try db.create(scope:"work")
        var queue = try db.loadOutbox(scope:"work",id:id)
        let initial = try queue.enqueue(text:"first",files:[])
        try queue.start(initial.id)
        try queue.enqueue(text:"next",files:[])
        let steer = try queue.enqueue(text:"now",files:[],steer:true)
        _ = try queue.claimSteering()
        queue = queue.nextRevision()
        try db.begin(initial.prompt,id:id,outbox:queue)
        try queue.acknowledge([steer.id])
        let receipt = Entry("你","插话已送达")
        let next = queue.nextRevision()
        let inputs: [Object] = [["role":"user","content":"first"],["role":"user","content":"now"]]
        try db.checkpoint(inputs,id:id,finished:false,outbox:next,receipts:[receipt])
        XCTAssertThrowsError(try db.checkpoint(inputs,id:id,finished:false,outbox:next,receipts:[receipt]))
        _ = try db.interrupt(id:id,draft:"typed",reason:.failure)
        let restored = try db.restore(scope:"work",id:id)
        var box = try db.loadOutbox(scope:"work",id:id)
        XCTAssertEqual(restored.entries.filter { $0.text == receipt.text }.count,1)
        XCTAssertEqual(box.delivered,[steer])
        XCTAssertEqual(box.waiting.map(\.text),["next"])
        XCTAssertTrue(box.submitting.isEmpty)
        try box.resume(try XCTUnwrap(restored.recovery),history:restored.history,verified:false)
        XCTAssertFalse(box.active?.prompt.contains("now") == true)
    }
    #endif
}
