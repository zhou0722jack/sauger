import Foundation
import XCTest
@testable import SaugerCore

final class MergedChatTabTitleTests: XCTestCase {
    private func quoted(_ body: String, quote: String = "上一条引用") throws -> String {
        let anchor = try XCTUnwrap(ChatQuoteAnchorResolver.makeAnchor(
            from: Entry("Sauger", quote), at: 0, utf16Range: NSRange(location: 0, length: quote.utf16.count),
            conversationID: "c"))
        return ChatQuoteComposer.composePrompt(quotes: [ChatQuoteReference(anchor: anchor)], draft: body)
    }

    private func decorated(_ body: String) throws -> String {
        try ChatSlashSkillSelection.composePrompt(text: body, selectedSkillIDs: ["browser", "worktrees"],
                                                  authorizedWorkflowIDs: ["builtin:browser"])
    }

    func testExtraMergedTitle() throws {
        var box = ChatOutbox(scope: "A", conversation: "c")
        let first = try box.enqueue(text: "请看", files: [])
        let second = try box.enqueue(text: quoted("后半段"), files: [], userText: "后半段")
        let merged = try box.merge([first.id, second.id])
        XCTAssertEqual(merged.prompt, "请看\n\n> 上一条引用\n\n后半段")
        XCTAssertEqual(merged.tabPreview, "请看 后半段")
    }

    private func reload(_ box: ChatOutbox) throws -> ChatOutbox {
        try JSONDecoder().decode(ChatOutbox.self, from: JSONEncoder().encode(box))
    }

    #if canImport(SQLite3)
    func testRepeatedMergePreservesQueueOrderFilesSkillsAndLiteralBodies() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try Journal(directory: directory)
        let id = try db.create(scope: "A")
        var box = try db.loadOutbox(scope: "A", id: id)
        let file = try ChatAttachment(name: "a.txt", data: Data("a".utf8), kind: .text)
        let other = try ChatAttachment(name: "b.txt", data: Data("b".utf8), kind: .text)
        let a = try box.enqueue(text: "$100", files: [file], skills: ["one"])
        let b = try box.enqueue(text: decorated("> 手"), files: [other], skills: ["two", "one"], userText: "> 手")
        let c = try box.enqueue(text: quoted("📎 看"), files: [], userText: "📎 看")
        let bc = try box.merge([c.id, b.id])
        XCTAssertEqual(bc.tabPreview, "> 手 📎 看")
        try db.saveOutbox(box.nextRevision(), draft: "")
        box = try Journal(directory: directory).loadOutbox(scope: "A", id: id)
        let all = try box.merge([bc.id, a.id])
        XCTAssertEqual(all.text, [a.text, b.text, c.text].joined(separator: "\n\n"))
        XCTAssertEqual(all.prompt, "$one $two\n" + all.text)
        XCTAssertEqual(all.attachments, [file.id, other.id])
        XCTAssertEqual(try box.resolve(all.attachments).map(\.data), [file.data, other.data])
        XCTAssertEqual(all.skills, ["one", "two"])
        let title = try XCTUnwrap(ChatTabTitle(firstMessage: all.prompt, userPreview: all.tabPreview))
        XCTAssertEqual(title.text, String("$100 > 手 📎 看".prefix(10)))
        XCTAssertTrue(title.fades)
    }
    #endif

    func testEditBeforeAndAfterMergeUpdatesPreviewWithoutBypassingValidation() throws {
        var box = ChatOutbox(scope: "A", conversation: "c")
        let first = try box.enqueue(text: "原句", files: [])
        let second = try box.enqueue(text: decorated(quoted("旧")), files: [], userText: "旧")
        try box.edit(second.id, text: decorated(quoted("$PATH")))
        let merged = try box.merge([first.id, second.id])
        XCTAssertEqual(merged.tabPreview, "原句 $PATH")
        let edited = "新首句\n\n" + (try decorated(quoted("📎 请看")))
        try box.edit(merged.id, text: edited)
        box = try reload(box)
        XCTAssertEqual(box.waiting.first?.text, edited)
        XCTAssertEqual(box.waiting.first?.tabPreview, "新首句 📎 请看")
        XCTAssertThrowsError(try box.edit(merged.id, text: "/clear"))
        XCTAssertEqual(box.waiting.first?.text, edited)
        try box.edit(merged.id, text: "> 手写\n\n$100")
        XCTAssertEqual(box.waiting.first?.tabPreview, "> 手写 $100")
        let last = try box.enqueue(text: quoted("尾"), files: [], userText: "尾")
        let again = try box.merge([merged.id, last.id])
        XCTAssertEqual(again.tabPreview, "> 手写 $100 尾")
    }

    func testOldQueueWithoutOffsetsUsesOnlyGeneratedQueueWrappers() throws {
        var box = ChatOutbox(scope: "A", conversation: "c")
        let a = ChatOutbox.Item(id: UUID(), text: "$PATH", skills: ["one"], attachments: [])
        let b = ChatOutbox.Item(id: UUID(), text: try decorated(quoted("后半段")), skills: [], attachments: [])
        box.waiting = [a, b]
        box = try reload(box)
        let merged = try box.merge([a.id, b.id])
        XCTAssertEqual(merged.tabPreview, "$PATH 后半段")
        XCTAssertEqual(merged.prompt, "$one\n$PATH\n\n" + b.text)
        XCTAssertEqual(try reload(box).waiting.first?.tabPreview, "$PATH 后半段")
    }

    func testEmptyAutoPromptAndGraphemeBoundary() throws {
        for suffix in ["九", "九十"] {
            var box = ChatOutbox(scope: "A", conversation: "c")
            let blank = try box.enqueue(text: decorated(""), files: [], userText: "")
            let first = try box.enqueue(text: "👩🏽‍💻一二三四", files: [])
            let tail = "六七八" + suffix
            let second = try box.enqueue(text: quoted(tail), files: [], userText: tail)
            let merged = try box.merge([blank.id, first.id, second.id])
            let title = try XCTUnwrap(ChatTabTitle(firstMessage: merged.prompt, userPreview: merged.tabPreview))
            XCTAssertEqual(title.text, "👩🏽‍💻一二三四 六七八九")
            XCTAssertEqual(title.fades, suffix == "九十")
        }
    }

    #if canImport(SQLite3)
    func testMergedBuiltinFirstTitle() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try Journal(directory: directory)
        let id = try db.create(scope: "A")
        var box = try db.loadOutbox(scope: "A", id: id)
        let first = try box.enqueue(text: "请看", files: [])
        try db.saveOutbox(box.nextRevision(), draft: "")
        box = try db.loadOutbox(scope: "A", id: id)
        let skill = try decorated("后半段")
        XCTAssertTrue(skill.contains("builtin:browser"))
        XCTAssertFalse(skill.contains("builtin:worktrees"))
        let second = try box.enqueue(text: skill, files: [], userText: "后半段")
        try db.saveOutbox(box.nextRevision(), draft: "")
        box = try db.loadOutbox(scope: "A", id: id)
        let merged = try box.merge([first.id, second.id])
        try db.saveOutbox(box.nextRevision(), draft: "")
        box = try Journal(directory: directory).loadOutbox(scope: "A", id: id)
        try box.start(merged.id)
        let prompt = try XCTUnwrap(box.active?.prompt)
        XCTAssertEqual(prompt, "请看\n\n" + skill)
        try db.begin(prompt, id: id, outbox: box.nextRevision())
        let reopened = try Journal(directory: directory)
        XCTAssertEqual(try reopened.inspectDetached(scope: "A", id: id).entries.first?.text, prompt)
        let title = try XCTUnwrap(reopened.chatTabTitle(scope: "A", id: id))
        XCTAssertEqual(title.text, "请看 后半段")
        XCTAssertFalse(title.fades)
    }
    #endif
}
