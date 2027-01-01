import Foundation
import SwiftUI

/// Per-Session controller managing saved-history search, match navigation,
/// staged reply snippet quotes, and sent-message quote anchors.
/// Each `Session` (primary chat and secondary split pane) owns its own instance,
/// keeping main and split panes 100% isolated.
@MainActor
final class ChatHistoryController: ObservableObject {
    struct QuoteSelectionRequest: Identifiable {
        let id = UUID()
        let conversationID: String
        let workerRouteID: String?
        let entryIndex: Int
        let entry: Entry
        let initialSearchRange: NSRange?
    }

    @Published private(set) var state = ChatHistorySearchState()
    @Published var queryText: String = ""
    @Published var showingResultsList: Bool = false
    @Published private(set) var isSearching: Bool = false
    @Published private(set) var stagedQuotes: [ChatQuoteReference] = []
    @Published private(set) var sentQuotesByEntryIndex: [Int: [ChatQuoteReference]] = [:]
    @Published private(set) var composerFocusNonce: Int = 0
    @Published private(set) var searchFocusNonce: Int = 0
    @Published var quoteSelectionRequest: QuoteSelectionRequest?

    private let persistence: ChatQuotePersistence
    private var matchesByEntryIndex: [Int: [ChatHistorySearchEngine.Match]] = [:]
    private var searchTask: Task<Void, Never>?
    private var searchGeneration: UInt64 = 0
    private var pendingSearchJump = false
    private var lastEntriesCount: Int = 0
    private var lastEntryID: UUID?

    init(persistence: ChatQuotePersistence = .shared) {
        self.persistence = persistence
    }

    var isSearchPresented: Bool { state.isPresented }
    var hasStagedQuotes: Bool { !stagedQuotes.isEmpty }
    var jumpTarget: ChatFeedJumpTarget? { state.jumpTarget }
    var activeQuoteHighlight: ChatFeedJumpTarget? { state.activeQuoteHighlight }

    func syncContext(conversationID: String?, workerRouteID: String?, entries: [Entry]) {
        let switched = state.syncContext(
            conversationID: conversationID,
            workerRouteID: workerRouteID,
            entries: entries
        )
        if switched {
            cancelPendingSearch()
            queryText = ""
            showingResultsList = false
            quoteSelectionRequest = nil
            matchesByEntryIndex = [:]
            lastEntriesCount = entries.count
            lastEntryID = entries.last?.id
            if let conversationID {
                stagedQuotes = persistence.stagedQuotes(
                    conversationID: conversationID,
                    workerRouteID: workerRouteID
                )
                sentQuotesByEntryIndex = persistence.reconcileSentBindings(
                    for: entries,
                    conversationID: conversationID,
                    workerRouteID: workerRouteID
                )
            } else {
                stagedQuotes = []
                sentQuotesByEntryIndex = [:]
            }
            return
        }

        let entriesChanged = lastEntriesCount != entries.count || lastEntryID != entries.last?.id
        lastEntriesCount = entries.count
        lastEntryID = entries.last?.id

        guard entriesChanged else { return }
        if state.isPresented, !ChatHistorySearchEngine.normalizedQuery(queryText).isEmpty {
            let pendingJump = isSearching && pendingSearchJump
            runSearch(query:queryText, scope:state.scope, entries:entries,
                      preferredMatchID:state.activeMatch?.id, emitJump:pendingJump)
        }
        if let conversationID {
            let reconciled = persistence.reconcileSentBindings(
                for: entries,
                conversationID: conversationID,
                workerRouteID: workerRouteID
            )
            if reconciled != sentQuotesByEntryIndex {
                sentQuotesByEntryIndex = reconciled
            }
        }
    }

    func openSearch(entries: [Entry]) {
        state.open()
        searchFocusNonce += 1
        if !ChatHistorySearchEngine.normalizedQuery(queryText).isEmpty {
            runSearch(query: queryText, scope: state.scope, entries: entries, preferredMatchID: state.activeMatch?.id, emitJump: true)
        }
    }

    func closeSearch() {
        cancelPendingSearch()
        queryText = ""
        showingResultsList = false
        matchesByEntryIndex = [:]
        state.close()
    }

    func toggleSearch(entries: [Entry]) {
        if state.isPresented {
            closeSearch()
        } else {
            openSearch(entries: entries)
        }
    }

    func updateQuery(_ newValue: String, entries: [Entry]) {
        queryText = newValue
        state.query = newValue
        let normalized = ChatHistorySearchEngine.normalizedQuery(newValue)
        if normalized.isEmpty {
            cancelPendingSearch()
            showingResultsList = false
            matchesByEntryIndex = [:]
            state.applySearchResult(.empty(query: "", scope: state.scope, scannedEntryCount: entries.count), emitJump: false)
            return
        }
        runSearch(query: newValue, scope: state.scope, entries: entries, preferredMatchID: nil, emitJump: true)
    }

    func updateScope(_ scope: ChatHistorySearchEngine.Scope, entries: [Entry]) {
        guard state.scope != scope else { return }
        state.scope = scope
        let normalized = ChatHistorySearchEngine.normalizedQuery(queryText)
        if normalized.isEmpty {
            matchesByEntryIndex = [:]
            state.applySearchResult(.empty(query: "", scope: scope, scannedEntryCount: entries.count), emitJump: false)
            return
        }
        runSearch(query: queryText, scope: scope, entries: entries, preferredMatchID: state.activeMatch?.id, emitJump: true)
    }

    func stepNext() {
        _ = state.step(.next)
    }

    func stepPrevious() {
        _ = state.step(.previous)
    }

    func selectMatch(at index: Int, collapseList: Bool = true) {
        _ = state.selectMatch(at: index)
        if collapseList {
            showingResultsList = false
        }
    }

    func presentQuoteSheet(for entry: Entry, at entryIndex: Int) {
        guard let conversationID = state.conversationID, entryIndex >= 0 else { return }
        let initialRange: NSRange?
        if let active = state.activeMatch, active.entryIndex == entryIndex {
            initialRange = active.utf16Range
        } else if let first = matchesByEntryIndex[entryIndex]?.first {
            initialRange = first.utf16Range
        } else {
            initialRange = nil
        }
        quoteSelectionRequest = QuoteSelectionRequest(
            conversationID: conversationID,
            workerRouteID: state.workerRouteID,
            entryIndex: entryIndex,
            entry: entry,
            initialSearchRange: initialRange
        )
    }

    @discardableResult
    func addQuote(
        from entry: Entry,
        at entryIndex: Int,
        utf16Range: NSRange,
        expectedConversationID: String? = nil,
        expectedWorkerRouteID: String? = nil
    ) -> Bool {
        guard let conversationID = state.conversationID else {
            state.notice = "当前会话不可用，未能添加引用。"
            return false
        }
        if let expectedConversationID, expectedConversationID != conversationID {
            state.notice = "会话已切换，未将旧会话的选段加入当前输入框。"
            return false
        }
        if expectedConversationID != nil && expectedWorkerRouteID != state.workerRouteID {
            state.notice = "子代理视图已切换，未添加过期选段。"
            return false
        }
        guard let anchor = ChatQuoteAnchorResolver.makeAnchor(
            from: entry,
            at: entryIndex,
            utf16Range: utf16Range,
            conversationID: conversationID,
            workerRouteID: state.workerRouteID
        ) else {
            state.notice = "请先选择非空的文字片段再加入引用。"
            return false
        }
        let quote = ChatQuoteReference(anchor: anchor)
        let outcome = ChatQuoteComposer.appendQuote(quote, to: stagedQuotes)
        stagedQuotes = outcome.quotes
        state.notice = outcome.notice
        if outcome.added {
            persistence.saveStagedQuotes(stagedQuotes, conversationID: conversationID, workerRouteID: state.workerRouteID)
            composerFocusNonce += 1
        }
        return outcome.added
    }

    @discardableResult
    func addWholeMessageQuote(from entry: Entry, at entryIndex: Int) -> Bool {
        let total = (entry.text as NSString).length
        guard total > 0 else { return false }
        return addQuote(
            from: entry,
            at: entryIndex,
            utf16Range: NSRange(location: 0, length: total),
            expectedConversationID: state.conversationID,
            expectedWorkerRouteID: state.workerRouteID
        )
    }

    func removeStagedQuote(_ id: UUID) {
        guard let conversationID = state.conversationID else { return }
        stagedQuotes.removeAll { $0.id == id }
        persistence.saveStagedQuotes(stagedQuotes, conversationID: conversationID, workerRouteID: state.workerRouteID)
    }

    func clearStagedQuotes() {
        stagedQuotes = []
        guard let conversationID = state.conversationID else { return }
        persistence.saveStagedQuotes([], conversationID: conversationID, workerRouteID: state.workerRouteID)
    }

    /// Called only after the outbox revision is durable, before automatic delivery.
    func didEnqueue(_ item: ChatOutbox.Item, conversationID: String) {
        guard !stagedQuotes.isEmpty, state.conversationID == conversationID, state.workerRouteID == nil else { return }
        persistence.recordQueuedQuotes(stagedQuotes, itemID:item.id, composedPrompt:item.prompt, conversationID:conversationID)
        stagedQuotes = []
        state.clearQuoteHighlight()
    }

    func didMerge(_ sources: [UUID], into item: ChatOutbox.Item, conversationID: String) {
        persistence.mergeQueuedQuotes(sourceIDs:sources, mergedID:item.id, mergedText:item.text, conversationID:conversationID)
    }

    func reconcileQueue(_ box: ChatOutbox) {
        persistence.reconcileQueuedQuotes(with:box)
    }

    /// Use the exact order of the entries committed by begin / checkpoint. A
    /// background turn can finish while the user is looking at a worker route.
    func didDeliver(_ id: UUID, entry: Entry, at index: Int, conversationID: String) {
        persistence.bindQueuedQuotes(itemID:id, entry:entry, at:index, conversationID:conversationID)
    }

    func didSendDirect(_ quotes: [ChatQuoteReference], entry: Entry, at index: Int,
                       conversationID: String, workerRouteID: String? = nil) {
        guard !quotes.isEmpty else { return }
        persistence.bindSentQuotes(quotes, entry:entry, at:index, conversationID:conversationID, workerRouteID:workerRouteID)
        if state.conversationID == conversationID && state.workerRouteID == workerRouteID {
            stagedQuotes = persistence.stagedQuotes(conversationID:conversationID, workerRouteID:workerRouteID)
            state.clearQuoteHighlight()
        }
    }

    func jumpToQuote(_ quote: ChatQuoteReference, in entries: [Entry]) {
        cancelPendingSearch()
        _ = state.jumpToQuote(quote, in: entries)
    }

    func clearQuoteHighlight() {
        state.clearQuoteHighlight()
    }

    func resumeFollowing() {
        pendingSearchJump = false
        state.resumeFollowing()
    }

    func dismissNotice() {
        state.notice = nil
    }

    func sentQuotes(for entry: Entry, at entryIndex: Int) -> [ChatQuoteReference] {
        guard entry.title == "你" else { return [] }
        if let cached = sentQuotesByEntryIndex[entryIndex], !cached.isEmpty {
            return cached
        }
        guard let conversationID = state.conversationID else { return [] }
        return persistence.sentQuotes(
            for: entry,
            at: entryIndex,
            conversationID: conversationID,
            workerRouteID: state.workerRouteID
        )
    }

    /// O(1) lookup returning the highlight context for a visible message row,
    /// or `nil` when the row has no active search match or quote jump highlight.
    func highlightContext(for entryIndex: Int) -> ChatHighlightPlan.MessageContext? {
        let searchQuery: String?
        if state.isPresented, matchesByEntryIndex[entryIndex] != nil {
            searchQuery = state.result.query
        } else {
            searchQuery = nil
        }
        let activeSearchRange: NSRange?
        if state.isPresented, let active = state.activeMatch, active.entryIndex == entryIndex {
            activeSearchRange = active.utf16Range
        } else {
            activeSearchRange = nil
        }
        let activeQuoteRange: NSRange?
        if let quoteJump = state.activeQuoteHighlight, quoteJump.entryIndex == entryIndex {
            activeQuoteRange = quoteJump.utf16Range
        } else {
            activeQuoteRange = nil
        }
        let ctx = ChatHighlightPlan.MessageContext(
            searchQuery: searchQuery,
            activeSearchRange: activeSearchRange,
            activeQuoteRange: activeQuoteRange
        )
        return ctx.isEmpty ? nil : ctx
    }

    func activeTargetKind(for entryIndex: Int) -> ChatFeedJumpTarget.Kind? {
        if state.activeQuoteHighlight?.entryIndex == entryIndex {
            return .quoteAnchor
        }
        if state.isPresented, state.activeMatch?.entryIndex == entryIndex {
            return .searchMatch
        }
        return nil
    }

    func clearConversation(_ conversationID: String) {
        persistence.clearConversation(conversationID)
        if state.conversationID == conversationID {
            cancelPendingSearch()
            queryText = ""
            showingResultsList = false
            stagedQuotes = []
            sentQuotesByEntryIndex = [:]
            quoteSelectionRequest = nil
            matchesByEntryIndex = [:]
            state.close()
            state.clearQuoteHighlight()
        }
    }

    func pruneQuotesAfterRewind(conversationID: String, keptCount: Int) {
        persistence.pruneAfterRewind(conversationID: conversationID, keptCount: keptCount)
        if state.conversationID == conversationID, state.workerRouteID == nil {
            stagedQuotes = []
            if let highlight = state.activeQuoteHighlight, highlight.entryIndex >= keptCount {
                state.clearQuoteHighlight()
            }
        }
    }

    func copyQuotesForFork(from sourceConversationID: String, to targetConversationID: String, throughEntryIndex index: Int) {
        persistence.copyForFork(from: sourceConversationID, to: targetConversationID, throughEntryIndex: index)
    }

    private func cancelPendingSearch() {
        searchGeneration &+= 1
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
        pendingSearchJump = false
    }

    private func runSearch(
        query: String,
        scope: ChatHistorySearchEngine.Scope,
        entries: [Entry],
        preferredMatchID: String?,
        emitJump: Bool
    ) {
        cancelPendingSearch()
        let generation = searchGeneration
        let expectedConversationID = state.conversationID
        let expectedWorkerRouteID = state.workerRouteID

        // Fast synchronous path for normal chats (zero flicker).
        let isLongChat = entries.count > 80 || entries.reduce(0, { $0 + $1.text.utf16.count }) > 120_000
        if !isLongChat {
            let result = ChatHistorySearchEngine.search(query: query, in: entries, scope: scope)
            matchesByEntryIndex = result.matchesByEntryIndex()
            state.applySearchResult(result, preferredMatchID: preferredMatchID, emitJump: emitJump)
            return
        }

        // Long-chat debounced off-main-thread search with strict generation & chat fencing.
        isSearching = true
        pendingSearchJump = emitJump
        let snapshot = entries
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(110))
            guard !Task.isCancelled else { return }
            let computed = await Task.detached(priority: .userInitiated) {
                ChatHistorySearchEngine.search(query: query, in: snapshot, scope: scope)
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self,
                      self.searchGeneration == generation,
                      self.state.conversationID == expectedConversationID,
                      self.state.workerRouteID == expectedWorkerRouteID else {
                    return
                }
                self.isSearching = false
                self.matchesByEntryIndex = computed.matchesByEntryIndex()
                self.state.applySearchResult(computed, preferredMatchID: preferredMatchID, emitJump: self.pendingSearchJump)
                self.pendingSearchJump = false
            }
        }
    }
}

extension Session {
    var activeChatEntries: [Entry] {
        workerChat == nil ? entries : workerEntries
    }

    func syncChatHistoryContext() {
        chatHistory.syncContext(
            conversationID: currentID,
            workerRouteID: workerChat?.id,
            entries: activeChatEntries
        )
    }

    func openChatSearch() {
        syncChatHistoryContext()
        chatHistory.openSearch(entries: activeChatEntries)
    }

    func toggleChatSearch() {
        syncChatHistoryContext()
        chatHistory.toggleSearch(entries: activeChatEntries)
    }
}
