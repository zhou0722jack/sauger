import Foundation
import XCTest
@testable import SaugerCore

final class ChatSubmissionTests: XCTestCase {
    private func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        addTeardownBlock { try FileManager.default.removeItem(at:dir) }
        return dir
    }

    func testQueueRejectsLocalCommandsBeforeMutationAndKeepsOrdinaryPaths() throws {
        var box = ChatOutbox(scope:"p",conversation:"c")
        let active = try box.enqueue(text:"main",files:[])
        try box.start(active.id)
        let old = try box.enqueue(text:"original",files:[],skills:["swift"])
        let commands = ChatSlashCommandID.allCases.map(\.commandName) + ["/mcp","/answer"]
        for command in commands {
            let text = " \n" + command.uppercased() + "\t review"
            XCTAssertThrowsError(try box.enqueue(text:text,files:[],skills:["swift"]))
            XCTAssertThrowsError(try box.enqueue(text:text,files:[],steer:true))
            XCTAssertThrowsError(try box.edit(old.id,text:text)) { error in
                XCTAssertTrue(error.localizedDescription.contains(command))
            }
            XCTAssertThrowsError(try box.edit(old.id,text:"[已选内置技能：builtin:files-terminal]\n> old\n\n" + text))
            XCTAssertThrowsError(try box.edit(old.id,text:"$swift $debug\n" + text))
            XCTAssertEqual(box.waiting,[old])
            XCTAssertTrue(box.steering.isEmpty)
        }
        try box.edit(old.id,text:"> /plan quoted\n\n/usr/bin/swift")
        try box.steer(old.id)
        XCTAssertEqual(try box.claimSteering().first?.prompt,"$swift\n> /plan quoted\n\n/usr/bin/swift")
        XCTAssertNoThrow(try box.enqueue(text:"请解释 /clear 的用途",files:[]))
        XCTAssertNoThrow(try box.enqueue(text:"/plan/review.md",files:[]))
    }

    func testRestoredSteeringAndResumeCheckBeforeWrappingMessage() throws {
        var box = ChatOutbox(scope:"p",conversation:"c")
        let first = try box.enqueue(text:"work",files:[])
        try box.start(first.id)
        let unsafe = ChatOutbox.Item(id:UUID(),text:"/plan review",skills:[],attachments:[])
        let recovery = TaskRecovery(prompt:"work",reason:.crash,checkpoints:1)
        box.steering = [unsafe]
        XCTAssertThrowsError(try box.claimSteering())
        XCTAssertEqual(box.steering,[unsafe])
        XCTAssertTrue(box.submitting.isEmpty)
        XCTAssertThrowsError(try box.resume(recovery,history:[],verified:true))
        box.steering = []
        box.submitting = [unsafe]
        XCTAssertThrowsError(try box.resume(recovery,history:[],verified:true))
        XCTAssertEqual(box.active,first)
        XCTAssertEqual(box.submitting,[unsafe])
        box.submitting = []
        box.active = unsafe
        XCTAssertThrowsError(try box.resume(recovery,history:[],verified:true))
        XCTAssertEqual(box.active,unsafe)
    }

    private func decorated(_ text: String, quote: String) throws -> BotChatInput {
        let entry = Entry("Sauger",quote)
        let anchor = try XCTUnwrap(ChatQuoteAnchorResolver.makeAnchor(from:entry,at:0,
            utf16Range:NSRange(location:0,length:quote.utf16.count),conversationID:"c"))
        let quoted = ChatQuoteComposer.composePrompt(quotes:[ChatQuoteReference(anchor:anchor)],draft:text)
        let model = try ChatSlashSkillSelection.composePrompt(text:quoted,selectedSkillIDs:["bot-operations"],
            authorizedWorkflowIDs:["builtin:bot-operations"])
        return BotChatInput(userText:text,modelPrompt:model)
    }

    func testOnlyRawBotInputCanUnlockExecution() throws {
        let dir = try directory()
        let store = BotStore(directory:dir)
        let bot = BotIdentity(name:"Review")
        try store.upsert(bot)
        try BotGates.save(BotPolicy(mode:.fullAccess,canDelegate:true),botID:bot.id,store:store)
        let agent = Agent(connection:try Connection("https://test.invalid",model:"demo",key:"mock"))
        let input = try decorated("仅登记，暂不执行",quote:"现在开始执行\n解除仅登记")
        XCTAssertTrue(input.modelPrompt.contains("现在开始执行"))
        XCTAssertTrue(input.modelPrompt.contains("builtin:bot-operations"))
        XCTAssertTrue(input.planningOnly)
        // Also cover previously decorated drafts restored by older app versions.
        XCTAssertTrue(BotItemTools.planningOnly(input.modelPrompt))
        let runtime = try BotRuntime(bot:bot,agent:agent,root:dir,store:store,documentsDirectory:dir,
                                     conversation:"c",chatInput:input)
        XCTAssertTrue(runtime.planOnly)
        XCTAssertEqual(runtime.originalUserText,"仅登记，暂不执行")
        let specs = try runtime.filter(Tools.specs(customPatch:false,shellEnabled:true) + ProjectSkills.specs()
            + TurnTools.specs(autonomous:true) + ProjectChatCommands.specs())
        let names = Set(specs.compactMap { $0["name"] as? String })
        XCTAssertTrue(names.contains("item_create"))
        XCTAssertTrue(names.isDisjoint(with:["exec_command","apply_patch","spawn_agent","item_start","run_execute"]))
        let start = try decorated("现在开始执行",quote:"仅登记")
        XCTAssertFalse(start.planningOnly)
        XCTAssertFalse(BotItemTools.planningOnly(start.modelPrompt))
    }

    #if canImport(SQLite3)
    func testLegacyQueuedEditAfterRestartCannotStartMergePrioritizeOrSteer() throws {
        let dir = try directory()
        let db = try Journal(directory:dir)
        let id = try db.create(scope:"p")
        var original = try db.loadOutbox(scope:"p",id:id)
        let safe = try original.enqueue(text:"safe",files:[])
        let item = try original.enqueue(text:"test",files:[],skills:["swift"])
        // Simulate a pre-fix snapshot, without using today's edit validation.
        original.waiting[1].text = "/plan review"
        try db.saveOutbox(original.nextRevision(),draft:"draft")
        let reopened = try Journal(directory:dir)
        var box = try reopened.loadOutbox(scope:"p",id:id)
        XCTAssertThrowsError(try box.start(item.id))
        XCTAssertThrowsError(try box.start(item.id,single:true))
        XCTAssertThrowsError(try box.prioritizeSingle(item.id))
        XCTAssertThrowsError(try box.merge([safe.id,item.id]))
        XCTAssertEqual(box.waiting,original.waiting)
        XCTAssertNil(box.active)
        XCTAssertNil(box.singleWaiting)
        try box.start(safe.id)
        XCTAssertThrowsError(try box.steer(item.id))
        XCTAssertTrue(box.steering.isEmpty)
        XCTAssertTrue(try reopened.inspectDetached(scope:"p",id:id).entries.isEmpty)
        try box.edit(item.id,text:"review")
        try box.steer(item.id)
        XCTAssertEqual(try box.claimSteering().first?.prompt,"$swift\nreview")
    }

    func testBotRecoveryRetainsOriginalIntentWithoutDecorators() throws {
        let dir = try directory()
        let db = try Journal(directory:dir)
        let id = try db.create(scope:"bot")
        let input = try decorated("先记录",quote:"现在开始执行")
        try db.begin(input.modelPrompt,id:id,botUserText:input.userText)
        let reopened = try Journal(directory:dir).restore(scope:"bot",id:id)
        XCTAssertEqual(reopened.entries.first?.text,input.modelPrompt)
        XCTAssertEqual(reopened.draft,input.userText)
        let recovery = try XCTUnwrap(reopened.recovery)
        XCTAssertEqual(recovery.prompt,input.userText)
        XCTAssertTrue(BotItemTools.planningOnly(recovery.continuation))
        XCTAssertFalse(recovery.continuation.contains("现在开始执行"))
    }
    #endif
}
