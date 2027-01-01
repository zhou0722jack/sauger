import Foundation
import XCTest
@testable import SaugerCore

final class ChatHistorySearchAndQuoteTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sauger-chat-history-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: - 1. Saved-History Search, Scope Filtering & Navigation

    func testSavedHistorySearchFiltersScopeExcludesToolsAndSnapshotsAndStepsWithWrapAround() {
        let snapshotUUID = "AABBCCDD-1122-3344-5566-778899AABBCC"
        let entries: [Entry] = [
            Entry("你", "请检查 SQLite 恢复逻辑。"),
            Entry("read_file", "SQLite raw tool dump should not match", kind: .tool),
            Entry("思考摘要", "分析 sqlite 锁超时", kind: .thinking),
            Entry("Sauger", "已检查 sqlite 连接池，并在 Restore 阶段启用了事务。"),
            Entry(PatchSummary.turnTitle, snapshotUUID, files: [PatchSummary(path: "Journal.swift", additions: 5, deletions: 1)]),
            Entry("已停止", "上次 SQLite 同步中断，已恢复最近上下文。"),
            Entry("Sauger", "另外 sqlite busy_timeout 也已设置为 2500ms。")
        ]

        // Default `.allMessages` searches saved visible messages, excluding `.tool`, `.thinking`, and snapshot UUIDs.
        let all = ChatHistorySearchEngine.search(query: "sqlite", in: entries, scope: .allMessages)
        XCTAssertEqual(all.totalMatches, 4)
        XCTAssertEqual(all.matchedMessageCount, 4)
        XCTAssertEqual(all.matches.map(\.entryIndex), [0, 3, 5, 6])
        XCTAssertFalse(all.truncated)

        // Snapshot UUID in `PatchSummary.turnTitle` must never be matched as chat text.
        let snapSearch = ChatHistorySearchEngine.search(query: snapshotUUID, in: entries)
        XCTAssertTrue(snapSearch.isEmpty)

        // Whitespace-only query yields empty result cleanly.
        XCTAssertTrue(ChatHistorySearchEngine.search(query: "   \n\t ", in: entries).isEmpty)

        // Assistant-only and user-only scopes.
        let repliesOnly = ChatHistorySearchEngine.search(query: "SQLite", in: entries, scope: .assistantOnly)
        XCTAssertEqual(repliesOnly.matches.map(\.entryIndex), [3, 6])

        let userOnly = ChatHistorySearchEngine.search(query: "SQLite", in: entries, scope: .userOnly)
        XCTAssertEqual(userOnly.matches.map(\.entryIndex), [0])

        // State machine stepping & wrap-around.
        var state = ChatHistorySearchState()
        _ = state.syncContext(conversationID: "chat-1", workerRouteID: nil, entries: entries)
        state.open()
        state.query = "sqlite"
        state.applySearchResult(all)
        XCTAssertEqual(state.activeMatchIndex, 0)
        XCTAssertEqual(state.activeMatchPositionText, "1 / 4")
        XCTAssertEqual(state.jumpTarget?.entryIndex, 0)

        // Step backwards wraps to the last match (#6).
        let prev = state.step(.previous)
        XCTAssertEqual(prev?.entryIndex, 6)
        XCTAssertEqual(state.activeMatchIndex, 3)
        XCTAssertEqual(state.activeMatchPositionText, "4 / 4")

        // Step forwards wraps back to the first match (#0).
        let next = state.step(.next)
        XCTAssertEqual(next?.entryIndex, 0)
        XCTAssertEqual(state.activeMatchIndex, 0)
    }

    // MARK: - 2. Long Chat Search, Bounded Cap & Distant Jump Targets

    func testLongChatSearchSupportsHundredsOfMessagesBoundedTruncationAndDistantJumps() {
        var entries = [Entry]()
        entries.reserveCapacity(900)
        for turn in 0..<300 {
            entries.append(Entry("你", "第 \(turn) 轮需求：请优化模块 \(turn) 的缓存与超时策略。"))
            entries.append(Entry("exec_command", "echo noisy tool log token-alpha \(turn)", kind: .tool))
            let special = (turn == 2 || turn == 150 || turn == 297) ? " [TARGET-ANCHOR-\(turn)]" : ""
            entries.append(Entry(
                "Sauger",
                "已完成第 \(turn) 轮分析：保留原消息定位并检查长聊天性能。重复关键词 common-hit 出现于本轮\(special)。"
            ))
        }

        // Targeted search across 900 entries (600 visible messages + 300 tool entries).
        let targeted = ChatHistorySearchEngine.search(query: "TARGET-ANCHOR", in: entries)
        XCTAssertEqual(targeted.totalMatches, 3)
        XCTAssertEqual(targeted.matches.map(\.entryIndex), [2 * 3 + 2, 150 * 3 + 2, 297 * 3 + 2])
        XCTAssertFalse(targeted.truncated)

        // Verify O(1) entry lookup dictionary covers only matched indices.
        let grouped = targeted.matchesByEntryIndex()
        XCTAssertEqual(Set(grouped.keys), [8, 452, 893])

        // Distant jump to the earliest and latest messages in the 900-entry chat.
        var state = ChatHistorySearchState()
        _ = state.syncContext(conversationID: "long-chat", workerRouteID: nil, entries: entries)
        state.open()
        state.query = "TARGET-ANCHOR"
        state.applySearchResult(targeted)
        XCTAssertEqual(state.jumpTarget?.entryIndex, 8)
        _ = state.selectMatch(at: 2)
        XCTAssertEqual(state.jumpTarget?.entryIndex, 893)

        // Anchor quoting a snippet near the beginning of a 900-entry chat still resolves exactly.
        let earlyEntry = entries[8]
        let ns = earlyEntry.text as NSString
        let range = ns.range(of: "[TARGET-ANCHOR-2]")
        let anchor = ChatQuoteAnchorResolver.makeAnchor(
            from: earlyEntry,
            at: 8,
            utf16Range: range,
            conversationID: "long-chat"
        )
        XCTAssertNotNil(anchor)
        if let anchor {
            let quote = ChatQuoteReference(anchor: anchor)
            let resolution = state.jumpToQuote(quote, in: entries)
            XCTAssertEqual(resolution, .exact(entryIndex: 8, entryID: earlyEntry.id, utf16Location: range.location, utf16Length: range.length))
            XCTAssertEqual(state.activeQuoteHighlight?.entryIndex, 8)
        }

        // Bounded truncation for very broad query on long chat reports `+` honestly.
        let capped = ChatHistorySearchEngine.search(query: "common-hit", in: entries, maxMatches: 50)
        XCTAssertEqual(capped.totalMatches, 50)
        XCTAssertTrue(capped.truncated)
        state.query = "common-hit"
        state.applySearchResult(capped)
        XCTAssertEqual(state.activeMatchPositionText, "1 / 50+")
    }

    // MARK: - 3. Duplicate Snippets (Same Message & Cross Message)

    func testDuplicateSnippetsInSameAndDifferentMessagesKeepDistinctAnchorsAndHighlights() throws {
        let repeated = "return fallback()"
        let replyText = """
        ### 处理策略

        第一处调用：`\(repeated)` 用于快速回退。

        第二处调用：`\(repeated)` 用于离线兜底。

        ```swift
        // 第三处出现在代码块中
        \(repeated)
        ```
        """
        let entries: [Entry] = [
            Entry("你", "哪里调用了 \(repeated)？"),
            Entry("Sauger", replyText),
            Entry("你", "还有别处吗？"),
            Entry("Sauger", "另一条消息也有完全相同的片段：\(repeated)")
        ]

        // 1. Search finds all 5 occurrences across 3 messages with distinct entryIndex + occurrenceInEntry.
        let searchResult = ChatHistorySearchEngine.search(query: repeated, in: entries)
        XCTAssertEqual(searchResult.totalMatches, 5)
        XCTAssertEqual(searchResult.matchedMessageCount, 3)
        let replyMatches = searchResult.matches.filter { $0.entryIndex == 1 }
        XCTAssertEqual(replyMatches.count, 3)
        XCTAssertEqual(replyMatches.map(\.occurrenceInEntry), [0, 1, 2])
        XCTAssertEqual(Set(replyMatches.map(\.utf16Location)).count, 3)

        // 2. Build anchors for occurrence #1 (2nd in entry 1) and occurrence #0 in entry 3 (same snippet text!).
        let anchorOcc0 = try XCTUnwrap(ChatQuoteAnchorResolver.makeAnchor(
            from: entries[1],
            at: 1,
            utf16Range: replyMatches[0].utf16Range,
            conversationID: "dup-chat"
        ))
        let anchorOcc1 = try XCTUnwrap(ChatQuoteAnchorResolver.makeAnchor(
            from: entries[1],
            at: 1,
            utf16Range: replyMatches[1].utf16Range,
            conversationID: "dup-chat"
        ))
        let anchorOtherMsg = try XCTUnwrap(ChatQuoteAnchorResolver.makeAnchor(
            from: entries[3],
            at: 3,
            utf16Range: try XCTUnwrap(searchResult.matches.last?.utf16Range),
            conversationID: "dup-chat"
        ))

        XCTAssertEqual(anchorOcc0.snippet, repeated)
        XCTAssertEqual(anchorOcc1.snippet, repeated)
        XCTAssertEqual(anchorOtherMsg.snippet, repeated)
        XCTAssertEqual(anchorOcc0.occurrenceIndex, 0)
        XCTAssertEqual(anchorOcc1.occurrenceIndex, 1)
        XCTAssertEqual(anchorOtherMsg.occurrenceIndex, 0)
        XCTAssertNotEqual(anchorOcc0.positionKey, anchorOcc1.positionKey)
        XCTAssertNotEqual(anchorOcc0.positionKey, anchorOtherMsg.positionKey)

        let quote0 = ChatQuoteReference(anchor: anchorOcc0)
        let quote1 = ChatQuoteReference(anchor: anchorOcc1)
        let quoteOther = ChatQuoteReference(anchor: anchorOtherMsg)
        XCTAssertEqual(quote0.locationLabel, "Sauger · 第 2 条")
        XCTAssertEqual(quote1.locationLabel, "Sauger · 第 2 条 · 第 2 处")
        XCTAssertEqual(quoteOther.locationLabel, "Sauger · 第 4 条")

        // 3. Composer deduplicates the EXACT same anchor, while allowing identical text at distinct offsets/messages!
        let step1 = ChatQuoteComposer.appendQuote(quote0, to: [])
        XCTAssertTrue(step1.added)
        let dupSameAnchor = ChatQuoteComposer.appendQuote(ChatQuoteReference(anchor: anchorOcc0), to: step1.quotes)
        XCTAssertFalse(dupSameAnchor.added)
        XCTAssertEqual(dupSameAnchor.quotes.count, 1)

        let step2 = ChatQuoteComposer.appendQuote(quote1, to: step1.quotes)
        XCTAssertTrue(step2.added)
        let step3 = ChatQuoteComposer.appendQuote(quoteOther, to: step2.quotes)
        XCTAssertTrue(step3.added)
        XCTAssertEqual(step3.quotes.count, 3)

        // 4. Markdown highlight plan isolates the EXACT active occurrence (paragraph #2, NOT paragraph #1 or code block).
        let mdHighlights = ChatHighlightPlan.markdownBlockHighlights(
            for: replyText,
            context: ChatHighlightPlan.MessageContext(
                searchQuery: repeated,
                activeSearchRange: replyMatches[1].utf16Range,
                activeQuoteRange: nil
            )
        )
        // Blocks: 0=heading, 1=paragraph1, 2=paragraph2, 3=code
        XCTAssertNil(mdHighlights[1]?.activeSearchOccurrenceInBlock)
        XCTAssertEqual(mdHighlights[2]?.activeSearchOccurrenceInBlock, 0)
        XCTAssertNil(mdHighlights[3]?.activeSearchOccurrenceInBlock)

        // Quote jump to occurrence #1 highlights ONLY block 2 (not block 1 or 3).
        let quoteHighlights = ChatHighlightPlan.markdownBlockHighlights(
            for: replyText,
            context: ChatHighlightPlan.MessageContext(
                searchQuery: nil,
                activeSearchRange: nil,
                activeQuoteRange: anchorOcc1.utf16Range
            )
        )
        XCTAssertNil(quoteHighlights[1])
        XCTAssertEqual(quoteHighlights[2]?.activeQuoteNeedle, repeated)
        XCTAssertEqual(quoteHighlights[2]?.activeQuoteOccurrenceInBlock, 0)
        XCTAssertNil(quoteHighlights[3])

        // 5. Same-block duplicate occurrences in plain text & Markdown highlight ONLY the targeted occurrence.
        let sameParagraph = "重复词 alpha 第一次，以及 alpha 第二次。"
        let nsSame = sameParagraph as NSString
        let firstAlpha = nsSame.range(of: "alpha")
        let secondAlpha = nsSame.range(of: "alpha", range: NSRange(location: NSMaxRange(firstAlpha), length: nsSame.length - NSMaxRange(firstAlpha)))

        let plainSpans = ChatHighlightPlan.plainTextSpans(
            in: sameParagraph,
            context: ChatHighlightPlan.MessageContext(
                searchQuery: "alpha",
                activeSearchRange: secondAlpha,
                activeQuoteRange: nil
            )
        )
        XCTAssertEqual(plainSpans.count, 2)
        XCTAssertEqual(plainSpans[0].emphasis, .searchMatch)
        XCTAssertEqual(plainSpans[1].emphasis, .activeSearchMatch)
        XCTAssertEqual(plainSpans[1].utf16Range, secondAlpha)

        let mdSameBlock = ChatHighlightPlan.markdownBlockHighlights(
            for: sameParagraph,
            context: ChatHighlightPlan.MessageContext(
                searchQuery: nil,
                activeSearchRange: nil,
                activeQuoteRange: secondAlpha
            )
        )
        let block0Plan = try XCTUnwrap(mdSameBlock[0])
        XCTAssertEqual(block0Plan.activeQuoteOccurrenceInBlock, 1)
        let block0Spans = ChatHighlightPlan.blockTextSpans(in: sameParagraph, plan: block0Plan)
        XCTAssertEqual(block0Spans.count, 1)
        XCTAssertEqual(block0Spans[0].utf16Range, secondAlpha)
        XCTAssertEqual(block0Spans[0].emphasis, .quoteAnchor)
    }

    func testDuplicateParagraphSegmentsAndTableCellsPreserveExactLocations() throws {
        let duplicatedParagraphs = """
        完全相同的段落内容。

        中间隔开的一段。

        完全相同的段落内容。
        """
        let segments = ChatQuoteSegment.selectableSegments(in: duplicatedParagraphs)
        XCTAssertEqual(segments.count, 3)
        XCTAssertEqual(segments[0].occurrenceIndex, 0)
        XCTAssertEqual(segments[2].occurrenceIndex, 1)
        XCTAssertNotEqual(segments[0].utf16Location, segments[2].utf16Location)

        // Markdown table with duplicate cells highlights only the targeted active cell.
        let tableMarkdown = """
        | 项 | 状态 |
        | --- | --- |
        | A | PASS |
        | B | PASS |
        """
        let ns = tableMarkdown as NSString
        let firstPass = ns.range(of: "PASS")
        let secondPass = ns.range(of: "PASS", range: NSRange(location: NSMaxRange(firstPass), length: ns.length - NSMaxRange(firstPass)))
        let blockPlans = ChatHighlightPlan.markdownBlockHighlights(
            for: tableMarkdown,
            context: ChatHighlightPlan.MessageContext(searchQuery: "PASS", activeSearchRange: secondPass, activeQuoteRange: nil)
        )
        let tablePlan = try XCTUnwrap(blockPlans[0])
        let blocks = ChatMarkdown.blocks(tableMarkdown)
        guard case .table(let rows) = blocks[0] else {
            return XCTFail("Expected table block")
        }
        let cellPlans = ChatHighlightPlan.tableCellHighlights(rows: rows, plan: tablePlan)
        XCTAssertNil(cellPlans[1][1].activeSearchOccurrenceInBlock)
        XCTAssertEqual(cellPlans[2][1].activeSearchOccurrenceInBlock, 0)
    }

    // MARK: - 4. Chat Switching, Split Pane Isolation & UUID Regeneration

    func testSwitchingChatsAndSplitPaneStayIsolatedAndPreserveAnchorsAcrossReload() throws {
        let store = ChatQuotePersistence(directory: tempDir)

        let chatAEntriesInitial = [
            Entry("你", "检查分屏 A 的配置"),
            Entry("Sauger", "分屏 A 结论：启用独立控制器即可隔离状态。")
        ]
        let chatBEntries = [
            Entry("你", "检查分屏 B 的缓存"),
            Entry("Sauger", "分屏 B 结论：使用原子写盘避免损坏。")
        ]

        // Primary pane works on chat A, Split pane works concurrently on chat B.
        var primaryState = ChatHistorySearchState()
        var splitState = ChatHistorySearchState()
        _ = primaryState.syncContext(conversationID: "chat-A", workerRouteID: nil, entries: chatAEntriesInitial)
        _ = splitState.syncContext(conversationID: "chat-B", workerRouteID: nil, entries: chatBEntries)

        primaryState.open()
        primaryState.query = "隔离"
        primaryState.applySearchResult(ChatHistorySearchEngine.search(query: "隔离", in: chatAEntriesInitial))
        XCTAssertEqual(primaryState.result.totalMatches, 1)

        splitState.open()
        splitState.query = "原子"
        splitState.applySearchResult(ChatHistorySearchEngine.search(query: "原子", in: chatBEntries))
        XCTAssertEqual(splitState.result.totalMatches, 1)

        // Quote a snippet in chat A and persist it.
        let nsA = chatAEntriesInitial[1].text as NSString
        let rangeA = nsA.range(of: "启用独立控制器即可隔离状态")
        let anchorA = try XCTUnwrap(ChatQuoteAnchorResolver.makeAnchor(
            from: chatAEntriesInitial[1],
            at: 1,
            utf16Range: rangeA,
            conversationID: "chat-A"
        ))
        let quoteA = ChatQuoteReference(anchor: anchorA)
        store.saveStagedQuotes([quoteA], conversationID: "chat-A")

        // Switch primary pane from chat-A to chat-B: search resets immediately, split pane unaffected!
        let switchedToB = primaryState.syncContext(conversationID: "chat-B", workerRouteID: nil, entries: chatBEntries)
        XCTAssertTrue(switchedToB)
        XCTAssertFalse(primaryState.isPresented)
        XCTAssertEqual(primaryState.query, "")
        XCTAssertTrue(primaryState.result.isEmpty)
        XCTAssertNil(primaryState.jumpTarget)

        // Split pane remains untouched on chat-B with its search open!
        XCTAssertTrue(splitState.isPresented)
        XCTAssertEqual(splitState.query, "原子")
        XCTAssertEqual(splitState.result.totalMatches, 1)

        // Cross-conversation anchor resolution fails closed.
        XCTAssertEqual(primaryState.jumpToQuote(quoteA, in: chatBEntries), .wrongConversation)
        XCTAssertNotNil(primaryState.notice)

        // Simulate switching back to chat-A after SQLite reload (fresh Entry.id UUIDs!).
        let reloadedStore = ChatQuotePersistence(directory: tempDir)
        let chatAEntriesReloaded = [
            Entry("你", "检查分屏 A 的配置"),
            Entry("Sauger", "分屏 A 结论：启用独立控制器即可隔离状态。")
        ]
        XCTAssertNotEqual(chatAEntriesReloaded[1].id, chatAEntriesInitial[1].id)

        _ = primaryState.syncContext(conversationID: "chat-A", workerRouteID: nil, entries: chatAEntriesReloaded)
        let restoredQuotes = reloadedStore.stagedQuotes(conversationID: "chat-A")
        XCTAssertEqual(restoredQuotes.count, 1)

        // Jumping to restored quote resolves cleanly to the freshly allocated Entry.id!
        let resolved = primaryState.jumpToQuote(restoredQuotes[0], in: chatAEntriesReloaded)
        XCTAssertEqual(
            resolved,
            .exact(entryIndex: 1, entryID: chatAEntriesReloaded[1].id, utf16Location: rangeA.location, utf16Length: rangeA.length)
        )
        XCTAssertEqual(primaryState.activeQuoteHighlight?.entryID, chatAEntriesReloaded[1].id)

        // Worker route fencing: worker quote cannot resolve in parent chat.
        let workerAnchor = try XCTUnwrap(ChatQuoteAnchorResolver.makeAnchor(
            from: chatAEntriesReloaded[1],
            at: 1,
            utf16Range: rangeA,
            conversationID: "chat-A",
            workerRouteID: "worker-sub-1"
        ))
        XCTAssertEqual(
            ChatQuoteAnchorResolver.resolve(workerAnchor, in: chatAEntriesReloaded, conversationID: "chat-A", workerRouteID: nil),
            .wrongConversation
        )
        XCTAssertEqual(
            ChatQuoteAnchorResolver.resolve(workerAnchor, in: chatAEntriesReloaded, conversationID: "chat-A", workerRouteID: "worker-sub-1"),
            .exact(entryIndex: 1, entryID: chatAEntriesReloaded[1].id, utf16Location: rangeA.location, utf16Length: rangeA.length)
        )
    }

    // MARK: - 5. Prompt Composition, Sent-Quote Binding, Rewind, Fork & Clear

    func testPromptCompositionSentBindingRewindForkAndClearLifecycle() throws {
        let store = ChatQuotePersistence(directory: tempDir)
        var entries: [Entry] = [
            Entry("你", "第一问"),
            Entry("Sauger", "第一答：采用 **增量索引** 与原子落盘。"),
            Entry("你", "第二问"),
            Entry("Sauger", "第二答：完成后验证回退与分支。")
        ]

        let ns1 = entries[1].text as NSString
        let range1 = ns1.range(of: "采用 **增量索引** 与原子落盘")
        let anchor1 = try XCTUnwrap(ChatQuoteAnchorResolver.makeAnchor(
            from: entries[1],
            at: 1,
            utf16Range: range1,
            conversationID: "chat-main"
        ))
        let quote1 = ChatQuoteReference(anchor: anchor1)

        // Quote-only composition uses clear default instruction.
        let quoteOnlyPrompt = ChatQuoteComposer.composePrompt(quotes: [quote1], draft: "   ")
        XCTAssertTrue(quoteOnlyPrompt.hasPrefix("> 采用 **增量索引** 与原子落盘\n\n"))
        XCTAssertTrue(quoteOnlyPrompt.contains(ChatQuoteComposer.defaultQuoteOnlyInstruction))

        // Quote + user follow-up text composes cleanly and splits back for rendering without duplication.
        let composed = ChatQuoteComposer.composePrompt(quotes: [quote1], draft: "这里具体怎么实现原子落盘？")
        XCTAssertEqual(composed, "> 采用 **增量索引** 与原子落盘\n\n这里具体怎么实现原子落盘？")

        let split = try XCTUnwrap(ChatQuoteComposer.splitRenderedUserMessage(composed, quotes: [quote1]))
        XCTAssertEqual(split.quotes, [quote1])
        XCTAssertEqual(split.body, "这里具体怎么实现原子落盘？")

        // Pending binding survives queued delivery and attaches to the appended `"你"` entry at index 4.
        store.recordPendingSentQuotes([quote1], composedPrompt: composed, conversationID: "chat-main")
        entries.append(Entry("你", composed))
        let bound = store.reconcileSentBindings(for: entries, conversationID: "chat-main")
        XCTAssertEqual(bound[4], [quote1])

        // Persistence round-trip preserves sent bindings.
        let reloaded = ChatQuotePersistence(directory: tempDir)
        XCTAssertEqual(reloaded.sentQuotes(for: entries[4], at: 4, conversationID: "chat-main"), [quote1])

        // Forking at index 5 (after reply) re-anchors valid sent quotes to the new conversation ID.
        entries.append(Entry("Sauger", "用临时文件写入后原子替换。"))
        reloaded.copyForFork(from: "chat-main", to: "chat-fork", throughEntryIndex: 5)
        let forkedQuotes = reloaded.sentQuotes(for: entries[4], at: 4, conversationID: "chat-fork")
        XCTAssertEqual(forkedQuotes.count, 1)
        XCTAssertEqual(forkedQuotes[0].anchor.conversationID, "chat-fork")
        XCTAssertEqual(
            ChatQuoteAnchorResolver.resolve(forkedQuotes[0].anchor, in: entries, conversationID: "chat-fork"),
            .exact(entryIndex: 1, entryID: entries[1].id, utf16Location: range1.location, utf16Length: range1.length)
        )

        // Rewinding chat-main back to index 1 removes entries >= 1 and invalidates anchors pointing to removed/rewritten rows!
        reloaded.pruneAfterRewind(conversationID: "chat-main", keptCount: 1)
        let rewoundEntries = [
            entries[0],
            Entry("Sauger", "完全不同的改写回复内容")
        ]
        let staleResolution = ChatQuoteAnchorResolver.resolve(quote1.anchor, in: rewoundEntries, conversationID: "chat-main")
        if case .missing = staleResolution {
            // Expected fail-closed behavior!
        } else {
            XCTFail("Expected .missing when entry content changed after rewind, got \(staleResolution)")
        }

        // Clearing fork removes all quote metadata for that conversation without affecting others.
        reloaded.clearConversation("chat-fork")
        XCTAssertTrue(reloaded.sentQuotes(for: entries[4], at: 4, conversationID: "chat-fork").isEmpty)
    }

    // MARK: - 6. Unicode Safety, Multi-Block Quotes & Inline Markdown Run Splitting

    func testUnicodeEmojiWhitespaceTrimmingAndMultiBlockMarkdownHighlights() throws {
        let richReply = """
        ## 概览 🚀

        支持 **中英文** 与 `Emoji 👨‍👩‍👧‍👦` 的精确引用，点击 [report.md](sauger-share://file?path=report.md) 可分享。

        ```swift
        let emoji = "🚀"
        ```
        """
        let ns = richReply as NSString
        // Deliberately include leading/trailing spaces around an emoji-bearing phrase.
        let rawSel = ns.range(of: " **中英文** 与 `Emoji 👨‍👩‍👧‍👦` ")
        let anchor = try XCTUnwrap(ChatQuoteAnchorResolver.makeAnchor(
            from: Entry("Sauger", richReply),
            at: 0,
            utf16Range: rawSel,
            conversationID: "unicode-chat"
        ))
        XCTAssertEqual(anchor.snippet, "**中英文** 与 `Emoji 👨‍👩‍👧‍👦`")
        let resolvedRange = try XCTUnwrap(Range(anchor.utf16Range, in: richReply))
        XCTAssertEqual(String(richReply[resolvedRange]), anchor.snippet)

        // Highlight spanning inline bold + plain + inline code runs splits cleanly across Markdown runs.
        let blockPlans = ChatHighlightPlan.markdownBlockHighlights(
            for: richReply,
            context: ChatHighlightPlan.MessageContext(searchQuery: nil, activeSearchRange: nil, activeQuoteRange: anchor.utf16Range)
        )
        let paraPlan = try XCTUnwrap(blockPlans[1])
        let runs = ChatMarkdown.inline("支持 **中英文** 与 `Emoji 👨‍👩‍👧‍👦` 的精确引用，点击 [report.md](sauger-share://file?path=report.md) 可分享。")
        let plain = runs.map(\.text).joined()
        let spans = ChatHighlightPlan.blockTextSpans(in: plain, plan: paraPlan)
        XCTAssertEqual(spans.count, 1)
        XCTAssertEqual(spans[0].emphasis, .quoteAnchor)

        var reconstructed = ""
        var highlighted = ""
        var cursor = 0
        for run in runs {
            for piece in ChatHighlightPlan.splitPieces(text: run.text, baseUTF16Offset: cursor, spans: spans) {
                reconstructed += piece.text
                if piece.emphasis == .quoteAnchor { highlighted += piece.text }
            }
            cursor += (run.text as NSString).length
        }
        XCTAssertEqual(reconstructed, plain)
        XCTAssertEqual(highlighted, "中英文 与 Emoji 👨‍👩‍👧‍👦")

        // Multi-block quote spanning heading + paragraph + code block highlights all 3 blocks!
        let multiRange = NSRange(location: 0, length: ns.length)
        let multiPlans = ChatHighlightPlan.markdownBlockHighlights(
            for: richReply,
            context: ChatHighlightPlan.MessageContext(searchQuery: nil, activeSearchRange: nil, activeQuoteRange: multiRange)
        )
        XCTAssertNotNil(multiPlans[0])
        XCTAssertNotNil(multiPlans[1])
        XCTAssertNotNil(multiPlans[2])
    }

    private func quote(_ text: String, at index: Int, chat: String = "chat") throws -> ChatQuoteReference {
        ChatQuoteReference(anchor:try XCTUnwrap(ChatQuoteAnchorResolver.makeWholeMessageAnchor(
            from:Entry("Sauger",text), at:index, conversationID:chat)))
    }

    func testPendingQuoteBindingsUseWholePromptAndRejectEarlierIdenticalPrefix() throws {
        let q = try quote("same", at:0)
        let body = ChatQuoteComposer.composePrompt(quotes:[q], draft:"new")
        for (i, wrapper) in ["插话已送达 · ", "$skill\n", "", "插话已送达 · $a $b\n[已选内置技能：示例]\n"].enumerated() {
            let store = ChatQuotePersistence(directory:tempDir.appendingPathComponent(String(i)))
            store.recordPendingSentQuotes([q], composedPrompt:body, conversationID:"chat")
            var entries = [Entry("Sauger","same"), Entry("你","> same\n\nold")]
            XCTAssertTrue(store.reconcileSentBindings(for:entries, conversationID:"chat").isEmpty)
            entries.append(Entry("你",wrapper + body + (i == 3 ? "\n📎 file.txt" : "")))
            XCTAssertEqual(store.reconcileSentBindings(for:entries, conversationID:"chat"), [2:[q]])
            let split = try XCTUnwrap(ChatQuoteComposer.splitRenderedUserMessage(entries[2].text, quotes:[q]))
            XCTAssertEqual(split.body,wrapper + "new" + (i == 3 ? "\n📎 file.txt" : ""))
        }
    }

    func testEditDeleteAndMergeRetainOnlyActualQuoteBlocksInQueueOrder() throws {
        let store = ChatQuotePersistence(directory:tempDir)
        var box = ChatOutbox(scope:"project",conversation:"chat")
        let refs = try ["same","other","same","remove","deleted"].enumerated().map { try quote($1,at:$0) }
        let queued = try refs.enumerated().map { i, q in
            let text = ChatQuoteComposer.composePrompt(quotes:[q], draft:"ask \(i)")
            let item = try box.enqueue(text:text,files:[])
            store.recordQueuedQuotes([q], itemID:item.id, composedPrompt:item.prompt, conversationID:"chat")
            return item
        }
        try box.edit(queued[1].id,text:"> other\n\nedited")
        try box.edit(queued[3].id,text:"remove\n\n> remove more")
        try box.remove(queued[4].id)
        try box.move(queued[2].id,to:queued[0].id)
        store.reconcileQueuedQuotes(with:box)
        for item in queued.suffix(2) {
            XCTAssertTrue(store.queuedQuotes(itemID:item.id, conversationID:"chat").isEmpty)
        }
        let sources = box.waiting.prefix(3).map(\.id)
        let merged = try box.merge(Set(sources))
        store.mergeQueuedQuotes(sourceIDs:sources, mergedID:merged.id, mergedText:merged.text, conversationID:"chat")
        let reopened = ChatQuotePersistence(directory:tempDir)
        for id in sources { XCTAssertTrue(reopened.queuedQuotes(itemID:id,conversationID:"chat").isEmpty) }
        let retained = reopened.queuedQuotes(itemID:merged.id,conversationID:"chat")
        XCTAssertEqual(retained,[refs[2],refs[0],refs[1]])
        XCTAssertEqual(ChatQuoteComposer.splitRenderedUserMessage(merged.prompt, quotes:retained)?.body,
                       "ask 2\n\nask 0\n\nedited")
        // Delete the first of two identical blocks. The second reply's own
        // follow-up identifies which position must survive.
        try box.edit(merged.id,text:"> same\n\nask 0\n\nedited")
        reopened.reconcileQueuedQuotes(with:box)
        XCTAssertEqual(reopened.queuedQuotes(itemID:merged.id,conversationID:"chat"),[refs[0]])
    }

    // MARK: - Real SQLite Journal Integration

    #if canImport(SQLite3)
    func testWorkflowDirectCommitConsumesOnlySubmittedQuotesAndRetainsOriginalGoalOrPlan() throws {
        let db = try Journal(directory:tempDir)
        let store = ChatQuotePersistence(directory:tempDir)
        for command in [ChatSlashCommandID.goal, .plan] {
            let id = try db.create(scope:"p")
            var box = try db.loadOutbox(scope:"p",id:id)
            let ref = try quote("开始执行", at:0, chat:id)
            let later = try quote("下一条", at:1, chat:id)
            try db.write(Entry("Sauger",ref.anchor.snippet),id:id)
            try db.write(Entry("Sauger",later.anchor.snippet),id:id)
            store.saveStagedQuotes([ref],conversationID:id)
            let argument = "评估风险"
            let quoted = ChatQuoteComposer.composePrompt(quotes:[ref],draft:argument)
            let item = try box.enqueue(text:quoted,files:[],skills:["docs"])
            try box.start(item.id)
            if command == .goal { box.goal = ChatGoal(itemID:item.id,objective:argument) }
            else { box.plan = ChatPlan(subject:argument) }
            XCTAssertEqual(item.prompt,"$docs\n> 开始执行\n\n评估风险")
            if command == .goal { store.saveStagedQuotes([ref,later],conversationID:id) }
            try db.begin(item.prompt,id:id,outbox:box.nextRevision())
            let entries = try db.inspectDetached(scope:"p",id:id).entries
            store.bindSentQuotes([ref],entry:entries[2],at:2,conversationID:id)
            let after = ChatQuotePersistence(directory:tempDir)
            XCTAssertEqual(after.stagedQuotes(conversationID:id), command == .goal ? [later] : [])
            XCTAssertEqual(after.reconcileSentBindings(for:entries,conversationID:id),[2:[ref]])
            let saved = try db.loadOutbox(scope:"p",id:id)
            XCTAssertEqual(saved.activeGoal?.objective ?? saved.plan?.subject,argument)
            XCTAssertEqual(saved.plan?.active == true,command == .plan)
        }
    }

    func testReorderedIdenticalQueuedPromptsBindOnlyToAcknowledgedRowsAfterRestart() throws {
        let db = try Journal(directory:tempDir)
        let id = try db.create(scope:"p")
        let store = ChatQuotePersistence(directory:tempDir)
        var box = try db.loadOutbox(scope:"p",id:id)
        var queued = [ChatOutbox.Item]()
        var quotes = [ChatQuoteReference]()
        for i in 0..<3 {
            try db.write(Entry("Sauger","same"), id:id)
            let q = try quote("same",at:i,chat:id)
            let item = try box.enqueue(text:ChatQuoteComposer.composePrompt(quotes:[q],draft:"new"),files:[],skills:["skill"])
            store.recordQueuedQuotes([q],itemID:item.id,composedPrompt:item.prompt,conversationID:id)
            queued.append(item)
            quotes.append(q)
        }
        try db.write(Entry("你",queued[0].prompt),id:id)
        try db.saveOutbox(box.nextRevision(),draft:"")
        box = try db.loadOutbox(scope:"p",id:id)
        try box.start(queued[1].id)
        box = box.nextRevision()
        try db.begin(queued[1].prompt,id:id,outbox:box)
        let reopened = ChatQuotePersistence(directory:tempDir)
        let first = try db.inspectDetached(scope:"p",id:id).entries
        XCTAssertTrue(reopened.reconcileSentBindings(for:first,conversationID:id).isEmpty)
        reopened.bindQueuedQuotes(itemID:queued[1].id,entry:first[4],at:4,conversationID:id)
        try box.steer(queued[2].id)
        try box.steer(queued[0].id)
        let batch = try box.claimSteering()
        let receipts = batch.map { Entry("你","插话已送达 · " + $0.prompt) }
        try box.acknowledge(batch.map(\.id))
        try db.checkpoint([],id:id,finished:false,outbox:box.nextRevision(),receipts:receipts)
        for (i,item) in batch.enumerated() {
            reopened.bindQueuedQuotes(itemID:item.id,entry:receipts[i],at:first.count+i,conversationID:id)
            XCTAssertTrue(reopened.bindQueuedQuotes(itemID:item.id,entry:receipts[i],at:3,conversationID:id).isEmpty)
        }
        let entries = try db.inspectDetached(scope:"p",id:id).entries
        let restored = ChatQuotePersistence(directory:tempDir)
        XCTAssertEqual(restored.reconcileSentBindings(for:entries,conversationID:id),
                       [4:[quotes[1]],5:[quotes[2]],6:[quotes[0]]])
        XCTAssertTrue(restored.reconcileSentBindings(for:entries,conversationID:id,workerRouteID:"other").isEmpty)
    }

    func testJournalRoundTripSearchSwitchAndQuoteResolution() throws {
        let db = try Journal(directory: tempDir)
        let scope = "project-demo"
        let chatA = try db.create(scope: scope)
        let chatB = try db.create(scope: scope)

        for i in 0..<40 {
            try db.begin("第 \(i) 轮提问", id: chatA)
            let answer = i == 7 ? "关键答复：保留原消息定位，重复词 hit 与 hit 都能区分。" : "常规答复 \(i)"
            try db.write(Entry("Sauger", answer), id: chatA)
            try db.checkpoint([["role": "user", "content": "第 \(i) 轮提问"], ["role": "assistant", "content": answer]], id: chatA, finished: true)
        }
        try db.begin("B 聊天提问", id: chatB)
        try db.write(Entry("Sauger", "B 聊天答复"), id: chatB)
        try db.checkpoint([["role": "user", "content": "B 聊天提问"], ["role": "assistant", "content": "B 聊天答复"]], id: chatB, finished: true)

        let stateA1 = try db.restore(scope: scope, id: chatA)
        let hits = ChatHistorySearchEngine.search(query: "hit", in: stateA1.entries)
        XCTAssertEqual(hits.totalMatches, 2)
        let secondHit = hits.matches[1]
        XCTAssertEqual(secondHit.occurrenceInEntry, 1)

        let anchor = try XCTUnwrap(ChatQuoteAnchorResolver.makeAnchor(
            from: stateA1.entries[secondHit.entryIndex],
            at: secondHit.entryIndex,
            utf16Range: secondHit.utf16Range,
            conversationID: chatA
        ))

        // Switch to chat B and then back to chat A (entries get brand-new UUIDs on restore).
        let stateB = try db.restore(scope: scope, id: chatB)
        XCTAssertEqual(
            ChatQuoteAnchorResolver.resolve(anchor, in: stateB.entries, conversationID: chatB),
            .wrongConversation
        )

        let stateA2 = try db.restore(scope: scope, id: chatA)
        XCTAssertNotEqual(stateA2.entries[secondHit.entryIndex].id, stateA1.entries[secondHit.entryIndex].id)
        XCTAssertEqual(
            ChatQuoteAnchorResolver.resolve(anchor, in: stateA2.entries, conversationID: chatA),
            .exact(
                entryIndex: secondHit.entryIndex,
                entryID: stateA2.entries[secondHit.entryIndex].id,
                utf16Location: secondHit.utf16Location,
                utf16Length: secondHit.utf16Length
            )
        )
    }
    #endif
}
