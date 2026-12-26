import XCTest
@testable import SaugerCore

final class BotMailboxTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let alice = BotIdentity(name:"Alice")
    private let bob = BotIdentity(name:"Bob")
    private let eve = BotIdentity(name:"Eve")
    private var store: BotStore { BotStore(directory:folder) }

    override func setUpWithError() throws {
        for bot in [alice,bob,eve] { try store.upsert(bot) }
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at:folder)
    }

    private func send(_ kind: BotMail.Kind, key:String = "key") throws -> BotMail {
        try BotMailbox.send(from:alice.id,to:bob.id,kind:kind,subject:"test",body:"task body",key:key,store:store)
    }

    func testNotificationPersistsWithoutWakeOrDuplicate() throws {
        let note = try send(.status)
        XCTAssertEqual(try send(.status).id,note.id)
        XCTAssertThrowsError(try send(.question))
        XCTAssertEqual(try BotMailbox.inbox(botID:bob.id,store:store).map(\.id),[note.id])
        XCTAssertEqual(try BotMailbox.sent(botID:alice.id,store:store).map(\.id),[note.id])
        XCTAssertEqual(try BotMailbox.unreadCount(botID:bob.id,store:store),1)
        XCTAssertTrue(try BotWake(store:store).list(botID:bob.id).isEmpty)
        XCTAssertThrowsError(try BotMailbox.markRead(note.id,botID:eve.id,store:store))
        try BotMailbox.markRead(note.id,botID:bob.id,store:store)
        XCTAssertEqual(try BotMailbox.unreadCount(botID:bob.id,store:store),0)
        try BotMailbox.erase(botID:alice.id,store:store)
        XCTAssertTrue(try BotMailbox.inbox(botID:bob.id,store:store).isEmpty)
    }

    func testHandoffCreatesOneItemAndOneWake() throws {
        let message = try send(.handoff)
        XCTAssertEqual(try send(.handoff).id,message.id)
        let tasks = try BotItems.list(botID:bob.id,store:store)
        XCTAssertEqual(tasks.map(\.id),[message.id])
        XCTAssertEqual(tasks.first?.status,.planned)
        let events = try BotWake(store:store).list(botID:bob.id)
        XCTAssertEqual(events.count,1)
        XCTAssertEqual(events.first?.key,"mail:" + message.id)
        XCTAssertFalse(events[0].prompt.contains(message.body))
    }

    func testQuestionAndOneThreadedReply() throws {
        let question = try send(.question)
        XCTAssertThrowsError(try BotMailbox.reply(to:question.id,botID:eve.id,body:"no",key:"wrong",store:store))
        let reply = try BotMailbox.reply(to:question.id,botID:bob.id,body:"ok",key:"key",store:store)
        XCTAssertEqual(reply.threadID,question.id)
        XCTAssertEqual(reply.parentID,question.id)
        XCTAssertEqual(reply.to,alice.id)
        XCTAssertEqual(try BotMailbox.unreadCount(botID:bob.id,store:store),0)
        XCTAssertEqual(try BotMailbox.unreadCount(botID:alice.id,store:store),1)
        XCTAssertEqual(try BotMailbox.reply(to:question.id,botID:bob.id,body:"ok",key:"key",store:store).id,reply.id)
        XCTAssertThrowsError(try BotMailbox.reply(to:question.id,botID:bob.id,body:"again",key:"other",store:store))
        XCTAssertEqual(try BotWake(store:store).list(botID:alice.id).count,1)
    }

    func testApprovalsAndIdentityRecheck() async throws {
        let args: Object = ["to":bob.id,"kind":"status","key":"new","subject":"hello","body":"example"]
        do {
            _ = try await BotMailbox.run("bot_send",args,bot:alice,review:{ _ in nil },store:store)
            XCTFail("unapproved mail")
        } catch {}
        XCTAssertTrue(try BotMailbox.inbox(botID:bob.id,store:store).isEmpty)
        var spoof = args
        spoof["from"] = eve.id
        do {
            _ = try await BotMailbox.run("bot_send",spoof,bot:alice,review:{ _ in XCTFail("spoofed sender");return "" },store:store)
            XCTFail("spoofed mail")
        } catch {}
        let sent = try await BotMailbox.run("bot_send",args,bot:alice,review:{ _ in "" },store:store)
        let id = try XCTUnwrap(try object(sent)["message_id"] as? String)
        do {
            _ = try await BotMailbox.run("bot_read_mail",["message_id":id],bot:bob,review:{ _ in nil },store:store)
            XCTFail("unapproved read")
        } catch {}
        XCTAssertEqual(try BotMailbox.unreadCount(botID:bob.id,store:store),1)
        let message = try await BotMailbox.run("bot_read_mail",["message_id":id],bot:bob,review:{ _ in "" },store:store)
        XCTAssertTrue(message.contains("example"))
        XCTAssertEqual(try BotMailbox.unreadCount(botID:bob.id,store:store),0)
        do {
            _ = try await BotMailbox.run("bot_reply",["message_id":id,"body":"ack","key":"reply"],bot:bob,review:{ _ in
                var changed = self.alice
                changed.enabled = false
                try? self.store.upsert(changed)
                return ""
            },store:store)
            XCTFail("disabled recipient")
        } catch {}
        XCTAssertTrue(try BotMailbox.inbox(botID:alice.id,store:store).isEmpty)
    }
}
