import Foundation
import XCTest
@testable import SaugerCore

final class WorkspaceChatTabTests: XCTestCase {
    func testModelLabelsAndFirstTenGraphemes() {
        XCTAssertEqual(ChatTabTitle.placeholder(model: "openai/gpt-6"), "Codex Chat")
        XCTAssertEqual(ChatTabTitle.placeholder(model: "claude-opus"), "Claude Chat")
        XCTAssertEqual(ChatTabTitle.placeholder(model: "google/gemini"), "Gemini Chat")
        XCTAssertEqual(ChatTabTitle.placeholder(model: "qwen"), "Qwen Chat")
        XCTAssertEqual(ChatTabTitle(firstMessage: "  修复 UI  ")?.text, "修复 UI")
        XCTAssertEqual(ChatTabTitle(firstMessage: "👩🏽‍💻一二三四五六七八九")?.fades, false)
        let long = ChatTabTitle(firstMessage: "👩🏽‍💻一二三四五六七八九十")
        XCTAssertEqual(long?.text, "👩🏽‍💻一二三四五六七八九")
        XCTAssertEqual(long?.fades, true)
    }

    func testComposedMessageExcludesSkillPreambleQuotesAndFileNames() {
        let item = ChatOutbox.Item(id: UUID(), text: "[已选内置技能：内部说明]\n> 引用\n>\n> 旧消息\n\n实际正文",
                                   skills: ["project", "format"], attachments: [])
        let first = ChatTabTitle(firstMessage: item.prompt + "\n📎 secret.ext")
        XCTAssertEqual(first?.text, "实际正文")
        XCTAssertEqual(first?.fades, false)
        XCTAssertNil(ChatTabTitle(firstMessage: "$skill\n[已选内置技能：说明]\n📎 secret.ext"))
        XCTAssertNil(ChatTabTitle(firstMessage: "> 引用\n\n" + ChatQuoteComposer.defaultQuoteOnlyInstruction))
        XCTAssertNil(ChatTabTitle(firstMessage: "请分析所附文件。\n📎 secret.ext"))
        XCTAssertEqual(ChatTabTitle(firstMessage: "费用 $200")?.text, "费用 $200")
        XCTAssertEqual(ChatTabTitle(firstMessage: "第一行\n第二行")?.text, "第一行 第二行")
    }

    func testLegacyLiteralFirstLinesSurviveWithoutMetadata() {
        for literal in ["$100", "$PATH", "> 复现异常", "📎 请看这里", "价格是 $100", "各位好"] {
            XCTAssertEqual(ChatTabTitle(firstMessage: literal)?.text, literal)
        }
        XCTAssertEqual(ChatTabTitle(firstMessage: "$build\n> 引用\n\n$PATH\n📎 a.txt")?.text, "$PATH")
        XCTAssertEqual(ChatTabTitle(firstMessage: "> 复现异常\n后续")?.text, "> 复现异常 后续")
    }

    func testSplitAssignmentsFocusAndStableOrderAcrossTurns() {
        var tabs = WorkspaceChatTabs()
        let scope = "main"
        tabs.update(.init(scope: scope, ids: ["b", "a"], primary: "a", secondary: nil))
        XCTAssertEqual(tabs.visible(in: .primary, scope: scope), ["a", "b"])
        tabs.update(.init(scope: scope, ids: ["r", "a", "b"], primary: "a", secondary: "r"))
        XCTAssertEqual(tabs.focused, .secondary)
        tabs.update(.init(scope: scope, ids: ["s", "r", "a", "b"], primary: "a", secondary: "s"))
        XCTAssertEqual(tabs.visible(in: .primary, scope: scope), ["a", "b"])
        XCTAssertEqual(tabs.visible(in: .secondary, scope: scope), ["r", "s"])
        tabs.focus(.primary)
        tabs.update(.init(scope: scope, ids: ["a", "b", "s", "r"], primary: "a", secondary: "s"))
        XCTAssertEqual(tabs.focused, .primary)
        tabs.update(.init(scope: scope, ids: ["a", "b", "s", "r"], primary: "a", secondary: "r"))
        XCTAssertEqual(tabs.focused, .secondary)
        XCTAssertEqual(tabs.neighbor(of: "r", in: .secondary, scope: scope, excluding: []), "s")
        XCTAssertNil(tabs.neighbor(of: "r", in: .secondary, scope: scope, excluding: ["s"]))
        tabs.hide("r", scope: scope)
        tabs.update(.init(scope: scope, ids: ["r", "s", "a", "b"], primary: "a", secondary: "s"))
        XCTAssertEqual(tabs.visible(in: .secondary, scope: scope), ["s"])
        tabs.hide("a", scope: scope)
        tabs.update(.init(scope: scope, ids: ["a", "r", "b", "s"], primary: "b", secondary: "s"))
        XCTAssertEqual(tabs.visible(in: .primary, scope: scope), ["b"])
        XCTAssertEqual(tabs.focused, .primary)
        XCTAssertEqual(tabs.visible(in: .secondary, scope: scope), ["s"])
        tabs.update(.init(scope: scope, ids: ["a", "r", "b", "s"], primary: "b", secondary: nil))
        XCTAssertEqual(tabs.visible(in: .primary, scope: scope), ["b", "s"])
        XCTAssertEqual(tabs.visible(in: .secondary, scope: scope), [])
    }

    func testScopeSwitchDeletionAndReopenFromHistory() {
        var tabs = WorkspaceChatTabs()
        tabs.update(.init(scope: "tree1", ids: ["a", "b"], primary: "a", secondary: nil))
        tabs.hide("b", scope: "tree1")
        XCTAssertEqual(tabs.visible(in: .primary, scope: "tree2"), [])
        tabs.update(.init(scope: "tree2", ids: ["b", "c"], primary: "c", secondary: nil))
        XCTAssertEqual(tabs.visible(in: .primary, scope: "tree2"), ["c", "b"])
        tabs.update(.init(scope: "tree1", ids: ["a", "b"], primary: "a", secondary: nil))
        XCTAssertEqual(tabs.visible(in: .primary, scope: "tree1"), ["a"])
        tabs.update(.init(scope: "tree1", ids: ["a", "b"], primary: "b", secondary: nil))
        XCTAssertEqual(tabs.visible(in: .primary, scope: "tree1"), ["b", "a"])
        tabs.update(.init(scope: "tree1", ids: ["b"], primary: "b", secondary: nil))
        XCTAssertEqual(tabs.visible(in: .primary, scope: "tree1"), ["b"])
    }

    func testClosingLastRightTabAndOpeningAnotherSplitDoesNotResurrectIt() {
        var tabs = WorkspaceChatTabs()
        tabs.update(.init(scope: "a", ids: ["r", "l"], primary: "l", secondary: "r"))
        tabs.hide("r", scope: "a")
        tabs.update(.init(scope: "a", ids: ["r", "l"], primary: "l", secondary: nil))
        XCTAssertEqual(tabs.visible(in: .primary, scope: "a"), ["l"])
        tabs.update(.init(scope: "a", ids: ["s", "r", "l"], primary: "l", secondary: "s"))
        XCTAssertEqual(tabs.visible(in: .secondary, scope: "a"), ["s"])
        tabs.update(.init(scope: "a", ids: ["s", "r", "l"], primary: "r", secondary: "s"))
        XCTAssertEqual(tabs.visible(in: .primary, scope: "a"), ["l", "r"])
        XCTAssertEqual(tabs.visible(in: .secondary, scope: "a"), ["s"])
    }

    func testDragUsesTotalTranslationAndPreservesReleasedRatioOnResize() {
        let ratio = ChatSplitLayout.ratio(width: 1001, initial: 0.5, translation: 100)
        XCTAssertEqual(ratio, 0.6, accuracy: 0.0001)
        XCTAssertEqual(ChatSplitLayout.ratio(width: 1201, initial: ratio, translation: 0), ratio)
        XCTAssertEqual(ChatSplitLayout.ratio(width: 1001, initial: ratio, translation: -200), 0.4, accuracy: 0.0001)
        XCTAssertEqual(ChatSplitLayout.ratio(width: 1001, initial: ratio, translation: -900), 0.28)
        for width in [320.0, 390, 560] {
            let left = ChatSplitLayout.ratio(width: width, initial: ratio, translation: -900)
            let right = ChatSplitLayout.ratio(width: width, initial: ratio, translation: 900)
            XCTAssertGreaterThanOrEqual(left, 0.42)
            XCTAssertLessThan(left, right)
            XCTAssertEqual(left + right, 1, accuracy: 0.0001)
        }
        XCTAssertEqual(ChatSplitLayout.ratio(width: .nan, initial: ratio, translation: 0), 0.5)
    }

    func testExtremeDragsAndResizePreserveBothComposerRows() {
        for width in [320.0, 360, 375, 390, 430, 768, 1024, 320, 360] {
            let available = width - ChatSplitLayout.divider
            for start in [0.24, 0.5, 0.76] {
                for drag in [-1200.0, 0, 1200] {
                    let ratio = ChatSplitLayout.ratio(width: width, initial: start, translation: drag)
                    let left = available * ratio
                    for pane in [left, available - left] {
                        for busy in [true, false] {
                            let layout = ComposerLayout(width: pane, busy: busy)
                            let content = pane - 2 * layout.inset - 8
                            let actions = 138.0 + (busy && !layout.separateActions ? 88 : 0)
                            XCTAssertGreaterThanOrEqual(content, actions + (layout.separateModels ? 0 : 146))
                            if layout.separateModels { XCTAssertGreaterThanOrEqual(content - 8, 128) }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(ChatSplitLayout.ratio(width: 300, initial: 0.8, translation: -1200), 0.5)
    }

    #if canImport(SQLite3)
    func testLiteralTitleSurvivesQueueReloadSkillsQuotesAttachmentsAndCompletion() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try Journal(directory: directory)
        let file = try ChatAttachment(name: "report.txt", data: Data("test".utf8), kind: .text)
        for literal in ["$100", "$PATH", "> 复现异常", "📎 请看这里", "$run\n第二行", "> 复现\n\n异常",
                        "实际正文\n📎 手写", "手写的第一条消息很长很长"] {
            for decorated in [false, true] {
                let id = try db.create(scope: "A")
                var box = try db.loadOutbox(scope: "A", id: id)
                let prefix = decorated ? "[已选内置技能：测试]\n> 引用\n\n" : ""
                let files = decorated ? [file] : []
                let item = try box.enqueue(text: prefix + literal, files: files, skills: decorated ? ["project"] : [],
                                           userText: decorated ? literal : nil)
                try db.saveOutbox(box.nextRevision(), draft: "")
                box = try db.loadOutbox(scope: "A", id: id)
                try box.start(item.id)
                let visible = ChatAttachment.display(item.prompt, files)
                try db.begin(visible, id: id, outbox: box.nextRevision())
                box = try db.loadOutbox(scope: "A", id: id)
                try box.finish()
                try db.checkpoint([], id: id, finished: true, outbox: box.nextRevision())
                let reopened = try Journal(directory: directory)
                let title = try XCTUnwrap(reopened.chatTabTitle(scope: "A", id: id))
                let expected = literal.split(separator: "\n").joined(separator: " ")
                XCTAssertEqual(title.text, String(expected.prefix(10)))
                XCTAssertEqual(title.fades, expected.count > 10)
                XCTAssertEqual(try reopened.inspectDetached(scope: "A", id: id).entries.first?.text, visible)
            }
        }
    }

    func testIndexedTitleKeepsPendingTurnAndDraftIndependentOfSplitTabs() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try Journal(directory: directory)
        let scope = "worktree1"
        let left = try db.create(scope: scope)
        try db.saveDraft("左侧草稿", id: left)
        let first = try db.createDetached(scope: scope, title: "分屏会话")
        let second = try db.createDetached(scope: scope)
        try db.saveDraft("右侧草稿", id: first)
        try db.write(Entry("Sauger", "内部信息"), id: second)
        XCTAssertNil(try db.chatTabTitle(scope: scope, id: second))
        let prompt = "$project\n[已选内置技能：测试]\n用户正文"
        try db.begin(prompt, id: second)
        try db.rename(second, title: "手动重命名")
        XCTAssertNil(try db.chatTabTitle(scope: "worktree2", id: second))
        XCTAssertEqual(try db.chatTabTitle(scope: scope, id: second)?.text, "用户正文")
        XCTAssertTrue(try db.isPendingTurn(second, prompt: prompt))
        XCTAssertEqual(try db.inspectDetached(scope: scope, id: first).draft, "右侧草稿")
        XCTAssertEqual(try db.restore(scope: scope).id, left)
        XCTAssertEqual(try db.restore(scope: scope).draft, "左侧草稿")
        try db.write(Entry("你", "第二条用户消息"), id: second)
        XCTAssertEqual(try db.chatTabTitle(scope: scope, id: second)?.text, "用户正文")
        try db.clear(second)
        XCTAssertNil(try db.chatTabTitle(scope: scope, id: second))
        XCTAssertEqual(try db.list(scope: scope).count, 3)
    }
    #endif
}
