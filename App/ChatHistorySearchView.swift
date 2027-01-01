import SwiftUI
import UIKit

/// Inline in-chat saved-history search bar with match counter, next/previous stepping,
/// scope filtering, and a collapsible jump list for long conversations.
struct ChatHistorySearchBar: View {
    @EnvironmentObject private var app: Session
    @ObservedObject var history: ChatHistoryController
    let compact: Bool
    @FocusState private var searchFocused: Bool

    private var entries: [Entry] {
        app.activeChatEntries
    }

    private var trimmedQuery: String {
        ChatHistorySearchEngine.normalizedQuery(history.queryText)
    }

    var body: some View {
        if history.isSearchPresented {
            VStack(spacing: 0) {
                VStack(spacing: 6) {
                    HStack(spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(muted)
                            TextField("搜索当前聊天已保存历史", text: Binding(
                                get: { history.queryText },
                                set: { history.updateQuery($0, entries: entries) }
                            ))
                            .focused($searchFocused)
                            .font(.system(size: 14))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.search)
                            .onSubmit {
                                if !history.state.result.isEmpty {
                                    history.stepNext()
                                } else {
                                    history.updateQuery(history.queryText, entries: entries)
                                }
                            }
                            .accessibilityIdentifier("chat-history-search-input")

                            if history.isSearching {
                                ProgressView()
                                    .controlSize(.mini)
                            } else if !history.queryText.isEmpty {
                                Button {
                                    history.updateQuery("", entries: entries)
                                    searchFocused = true
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 14))
                                        .foregroundStyle(muted.opacity(0.75))
                                        .frame(width: 28, height: 32)
                                        .contentShape(Rectangle())
                                }
                                .accessibilityLabel("清除搜索词")
                                .accessibilityIdentifier("chat-history-search-clear")
                            }
                        }
                        .padding(.leading, 10)
                        .padding(.trailing, history.queryText.isEmpty ? 10 : 4)
                        .frame(height: 36)
                        .background(surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                        if !trimmedQuery.isEmpty {
                            Button {
                                withAnimation(.easeInOut(duration: 0.14)) {
                                    history.showingResultsList.toggle()
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Text(verbatim: history.state.activeMatchPositionText)
                                        .font(.system(size: 12, weight: .semibold))
                                        .monospacedDigit()
                                    if !history.state.result.isEmpty {
                                        Image(systemName: history.showingResultsList ? "chevron.up" : "list.bullet")
                                            .font(.system(size: 10, weight: .semibold))
                                    }
                                }
                                .foregroundStyle(history.state.result.isEmpty ? muted : Color(white: 0.15))
                                .padding(.horizontal, 8)
                                .frame(minHeight: 36)
                                .background(
                                    history.showingResultsList ? Color.black.opacity(0.08) : surface,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                            }
                            .disabled(history.state.result.isEmpty)
                            .accessibilityLabel(history.showingResultsList ? "收起搜索结果列表" : "展开搜索结果列表")
                            .accessibilityIdentifier("chat-history-search-count")
                        }

                        Button {
                            searchFocused = false
                            history.stepPrevious()
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 13.5, weight: .semibold))
                                .frame(width: compact ? 32 : 36, height: 36)
                                .contentShape(Rectangle())
                        }
                        .disabled(history.state.result.isEmpty)
                        .opacity(history.state.result.isEmpty ? 0.35 : 1)
                        .accessibilityLabel("上一处匹配")
                        .accessibilityIdentifier("chat-history-search-prev")

                        Button {
                            searchFocused = false
                            history.stepNext()
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 13.5, weight: .semibold))
                                .frame(width: compact ? 32 : 36, height: 36)
                                .contentShape(Rectangle())
                        }
                        .disabled(history.state.result.isEmpty)
                        .opacity(history.state.result.isEmpty ? 0.35 : 1)
                        .accessibilityLabel("下一处匹配")
                        .accessibilityIdentifier("chat-history-search-next")

                        Button {
                            searchFocused = false
                            history.closeSearch()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13.5, weight: .semibold))
                                .frame(width: compact ? 32 : 36, height: 36)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("关闭历史搜索")
                        .accessibilityIdentifier("chat-history-search-close")
                    }

                    HStack(spacing: 6) {
                        ForEach(ChatHistorySearchEngine.Scope.allCases) { scope in
                            let selected = history.state.scope == scope
                            Button {
                                history.updateScope(scope, entries: entries)
                            } label: {
                                Text(scope.title)
                                    .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? Color.white : muted)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(
                                        selected ? Color(white: 0.14) : surface,
                                        in: Capsule()
                                    )
                            }
                            .accessibilityIdentifier("chat-history-scope-\(scope.rawValue)")
                        }
                        Spacer(minLength: 4)
                        if !trimmedQuery.isEmpty {
                            if history.state.result.isEmpty && !history.isSearching {
                                Text("未找到匹配历史")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(muted)
                                    .lineLimit(1)
                            } else if history.state.result.truncated {
                                Text("匹配较多，已显示前 \(history.state.result.totalMatches) 处")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color.orange)
                                    .lineLimit(1)
                            } else if history.state.result.matchedMessageCount > 0 {
                                Text("共 \(history.state.result.matchedMessageCount) 条消息")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(muted)
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                        } else if entries.isEmpty {
                            Text("当前聊天暂无已保存历史")
                                .font(.system(size: 11.5))
                                .foregroundStyle(muted)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.horizontal, compact ? 8 : 14)
                .padding(.vertical, 7)
                .background(Color.white)

                if history.showingResultsList && !history.state.result.isEmpty {
                    Divider()
                    resultsList
                }
                Divider()
            }
            .buttonStyle(.plain)
            .onAppear {
                searchFocused = true
            }
            .onChange(of: history.searchFocusNonce) { _, _ in
                searchFocused = true
            }
            .accessibilityIdentifier("chat-history-search-bar")
        }
    }

    private var resultsList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(history.state.result.matches.enumerated()), id: \.element.id) { index, match in
                    let isSelected = history.state.activeMatchIndex == index
                    Button {
                        searchFocused = false
                        history.selectMatch(at: index, collapseList: true)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(verbatim: "#\(match.entryIndex + 1) · \(match.role.displayLabel)")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(match.role == .assistant ? mint : Color(white: 0.25))
                                if match.occurrenceInEntry > 0 {
                                    Text(verbatim: "第 \(match.occurrenceInEntry + 1) 处")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(muted)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(surface, in: Capsule())
                                }
                                Spacer(minLength: 4)
                                Text(verbatim: "\(index + 1)")
                                    .font(.system(size: 11))
                                    .foregroundStyle(muted)
                                    .monospacedDigit()
                            }
                            previewText(match.preview)
                                .font(.system(size: 12.5))
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, compact ? 10 : 14)
                        .padding(.vertical, 8)
                        .background(isSelected ? Color.orange.opacity(0.12) : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("chat-history-result-\(index)")
                    if index < history.state.result.matches.count - 1 {
                        Divider().padding(.leading, compact ? 10 : 14)
                    }
                }
            }
        }
        .frame(maxHeight: compact ? 180 : 240)
        .background(Color.white)
        .accessibilityIdentifier("chat-history-results-list")
    }

    private func previewText(_ preview: ChatHistorySearchEngine.Preview) -> Text {
        var attributed = AttributedString()
        if preview.truncatedLeading {
            var ellipsis = AttributedString("…")
            ellipsis.foregroundColor = muted
            attributed.append(ellipsis)
        }
        if !preview.prefix.isEmpty {
            var prefix = AttributedString(preview.prefix)
            prefix.foregroundColor = Color(white: 0.30)
            attributed.append(prefix)
        }
        var hit = AttributedString(preview.match)
        hit.foregroundColor = Color(white: 0.08)
        hit.backgroundColor = Color.orange.opacity(0.32)
        hit.inlinePresentationIntent = .stronglyEmphasized
        attributed.append(hit)
        if !preview.suffix.isEmpty {
            var suffix = AttributedString(preview.suffix)
            suffix.foregroundColor = Color(white: 0.30)
            attributed.append(suffix)
        }
        if preview.truncatedTrailing {
            var ellipsis = AttributedString("…")
            ellipsis.foregroundColor = muted
            attributed.append(ellipsis)
        }
        return Text(attributed)
    }
}

/// Compact dismissible banner shown when a user jumps to a quoted source message
/// or when a quote anchor notice needs feedback (e.g. original message was rewound).
struct ChatQuoteJumpBanner: View {
    @ObservedObject var history: ChatHistoryController
    let compact: Bool

    var body: some View {
        if let notice = history.state.notice {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.orange)
                Text(verbatim: notice)
                    .font(.system(size: 12))
                    .foregroundStyle(Color(white: 0.18))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    history.dismissNotice()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(muted)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("关闭引用提示")
            }
            .buttonStyle(.plain)
            .padding(.leading, 10)
            .padding(.trailing, 4)
            .padding(.vertical, 4)
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.horizontal, compact ? 8 : 14)
            .padding(.vertical, 4)
            .accessibilityIdentifier("chat-quote-notice-banner")
        } else if let highlight = history.activeQuoteHighlight {
            HStack(spacing: 8) {
                Image(systemName: "text.quote")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(mint)
                Text(verbatim: highlight.label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(white: 0.18))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    history.clearQuoteHighlight()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(muted)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("清除定位高亮")
            }
            .buttonStyle(.plain)
            .padding(.leading, 10)
            .padding(.trailing, 4)
            .padding(.vertical, 4)
            .background(mint.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.horizontal, compact ? 8 : 14)
            .padding(.vertical, 4)
            .accessibilityIdentifier("chat-quote-jump-banner")
        }
    }
}

/// Composer strip displaying staged reply quotes with one-tap jump back to the
/// original message and individual remove buttons.
struct ChatQuoteComposerStrip: View {
    @EnvironmentObject private var app: Session
    @ObservedObject var history: ChatHistoryController
    let compact: Bool

    var body: some View {
        if !history.stagedQuotes.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(history.stagedQuotes) { quote in
                    HStack(spacing: 6) {
                        Button {
                            history.jumpToQuote(quote, in: app.activeChatEntries)
                        } label: {
                            HStack(spacing: 8) {
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(mint)
                                    .frame(width: 3)
                                    .padding(.vertical, 2)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 5) {
                                        Image(systemName: "text.quote")
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundStyle(mint)
                                        Text(verbatim: "引用 · \(quote.locationLabel)")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(mint)
                                            .lineLimit(1)
                                        Spacer(minLength: 4)
                                        Label("定位", systemImage: "arrow.up.backward.circle")
                                            .font(.system(size: 10.5, weight: .medium))
                                            .foregroundStyle(muted)
                                            .labelStyle(.titleAndIcon)
                                    }
                                    Text(verbatim: quote.excerpt)
                                        .font(.system(size: 12))
                                        .foregroundStyle(Color(white: 0.22))
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.vertical, 6)
                            .padding(.leading, 8)
                            .padding(.trailing, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("定位引用原消息，\(quote.locationLabel)")
                        .accessibilityIdentifier("staged-quote-jump-\(quote.anchor.entryIndex)")

                        Button {
                            history.removeStagedQuote(quote.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(muted.opacity(0.75))
                                .frame(width: 34, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("移除引用")
                        .accessibilityIdentifier("staged-quote-remove-\(quote.anchor.entryIndex)")
                    }
                    .background(surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(mint.opacity(0.22), lineWidth: 0.8)
                    )
                }
            }
            .padding(.horizontal, compact ? 6 : 8)
            .padding(.top, 4)
            .accessibilityIdentifier("chat-quote-composer-strip")
        }
    }
}

/// Interactive quote cards rendered inside a sent `"你"` message bubble, allowing
/// the user to jump right back to the original message & highlighted snippet later.
struct ChatSentQuotesView: View {
    let quotes: [ChatQuoteReference]
    var searchQuery: String? = nil
    let onJump: (ChatQuoteReference) -> Void

    private func excerptText(_ excerpt: String) -> Text {
        guard let query = searchQuery, !ChatHistorySearchEngine.normalizedQuery(query).isEmpty else {
            return Text(verbatim: excerpt)
        }
        let spans = ChatHighlightPlan.plainTextSpans(
            in: excerpt,
            context: ChatHighlightPlan.MessageContext(searchQuery: query, activeSearchRange: nil, activeQuoteRange: nil)
        )
        guard !spans.isEmpty else { return Text(verbatim: excerpt) }
        var result = AttributedString()
        for piece in ChatHighlightPlan.splitPieces(text: excerpt, baseUTF16Offset: 0, spans: spans) {
            var segment = AttributedString(piece.text)
            if piece.emphasis != nil {
                segment.backgroundColor = Color.yellow.opacity(0.42)
            }
            result.append(segment)
        }
        return Text(result)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(quotes) { quote in
                Button {
                    onJump(quote)
                } label: {
                    HStack(alignment: .top, spacing: 7) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(mint)
                            .frame(width: 3)
                            .padding(.vertical, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                Text(verbatim: "引用 · \(quote.locationLabel)")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(mint)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Image(systemName: "arrow.up.backward.circle")
                                    .font(.system(size: 11))
                                    .foregroundStyle(muted)
                            }
                            excerptText(quote.excerpt)
                                .font(.system(size: 12))
                                .foregroundStyle(Color(white: 0.30))
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.82), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(mint.opacity(0.20), lineWidth: 0.8)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("跳转至引用原消息，\(quote.locationLabel)")
                .accessibilityIdentifier("sent-quote-jump-\(quote.anchor.entryIndex)")
            }
        }
    }
}

/// Native iOS/iPadOS snippet quote picker supporting BOTH:
/// 1) Freeform native `UITextView` selection with iOS blue drag handles + custom `"加入引用"` edit-menu action
/// 2) One-tap segment quick selection (paragraphs, headings, list items, code blocks, tables)
/// Both modes preserve exact UTF-16 ranges and duplicate occurrence indices in `entry.text`.
struct ChatSnippetQuoteSheet: View {
    private enum SelectionMode: String, CaseIterable, Identifiable {
        case freeform = "自由选段"
        case segments = "按段快选"
        var id: String { rawValue }
    }

    let request: ChatHistoryController.QuoteSelectionRequest
    let onConfirm: (NSRange) -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var mode: SelectionMode = .freeform
    @State private var selectedRange: NSRange
    @State private var programmaticVersion: Int = 0
    @State private var segments: [ChatQuoteSegment] = []
    @State private var localNotice: String?

    init(
        request: ChatHistoryController.QuoteSelectionRequest,
        onConfirm: @escaping (NSRange) -> Bool
    ) {
        self.request = request
        self.onConfirm = onConfirm
        let initial = request.initialSearchRange ?? NSRange(location: 0, length: 0)
        _selectedRange = State(initialValue: initial)
    }

    private var previewAnchor: ChatMessageAnchor? {
        guard selectedRange.length > 0 else { return nil }
        return ChatQuoteAnchorResolver.makeAnchor(
            from: request.entry,
            at: request.entryIndex,
            utf16Range: selectedRange,
            conversationID: request.conversationID,
            workerRouteID: request.workerRouteID
        )
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Label(
                            "\(ChatMessageAnchor.Role.from(title: request.entry.title).displayLabel) · 第 \(request.entryIndex + 1) 条",
                            systemImage: "text.quote"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(mint)
                        Spacer()
                        Picker("选择方式", selection: $mode) {
                            ForEach(SelectionMode.allCases) { option in
                                Text(option.rawValue).tag(option)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 196)
                    }

                    HStack(spacing: 8) {
                        if let searchRange = request.initialSearchRange, searchRange.length > 0 {
                            Button {
                                applyProgrammaticSelection(searchRange)
                            } label: {
                                Label("选定匹配片段", systemImage: "magnifyingglass")
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Color.orange.opacity(0.14), in: Capsule())
                                    .foregroundStyle(Color(white: 0.16))
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("quote-select-search-hit")
                        }
                        Button {
                            let full = NSRange(location: 0, length: (request.entry.text as NSString).length)
                            applyProgrammaticSelection(full)
                        } label: {
                            Text("全选回复")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(surface, in: Capsule())
                                .foregroundStyle(Color(white: 0.18))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("quote-select-all")

                        if selectedRange.length > 0 {
                            Button {
                                applyProgrammaticSelection(NSRange(location: 0, length: 0))
                            } label: {
                                Text("清除选区")
                                    .font(.caption)
                                    .foregroundStyle(muted)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 5)
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.white)

                Divider()

                if mode == .freeform {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("长按拖动蓝色手柄选中任意片段，或在弹出菜单中直接点“加入引用”。")
                            .font(.caption)
                            .foregroundStyle(muted)
                            .padding(.horizontal, 16)
                            .padding(.top, 8)
                            .padding(.bottom, 4)
                        SelectableQuoteTextView(
                            text: request.entry.text,
                            highlightRange: request.initialSearchRange,
                            selectedRange: $selectedRange,
                            programmaticVersion: programmaticVersion,
                            onQuickQuote: { range in
                                confirmAndDismiss(range: range)
                            }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(segments) { segment in
                                let isSelected = NSEqualRanges(selectedRange, segment.utf16Range)
                                Button {
                                    applyProgrammaticSelection(segment.utf16Range)
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(segment.kindLabel)
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(isSelected ? Color.white : mint)
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 2)
                                                .background(isSelected ? mint : mint.opacity(0.10), in: Capsule())
                                            if segment.occurrenceIndex > 0 {
                                                Text("第 \(segment.occurrenceIndex + 1) 处重复段")
                                                    .font(.caption2)
                                                    .foregroundStyle(muted)
                                            }
                                            Spacer()
                                            if isSelected {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.caption)
                                                    .foregroundStyle(mint)
                                            }
                                        }
                                        Text(verbatim: segment.text)
                                            .font(segment.kind == .codeBlock ? .system(size: 12.5, design: .monospaced) : .system(size: 13.5))
                                            .foregroundStyle(Color(white: 0.14))
                                            .lineLimit(5)
                                            .multilineTextAlignment(.leading)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .padding(11)
                                    .background(
                                        isSelected ? mint.opacity(0.08) : surface,
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .stroke(isSelected ? mint.opacity(0.55) : Color.black.opacity(0.05), lineWidth: isSelected ? 1.2 : 0.8)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("quote-segment-\(segment.id)")
                            }
                        }
                        .padding(14)
                    }
                }

                Divider()
                footerBar
            }
            .background(Color.white)
            .navigationTitle("选段引用")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear {
                segments = ChatQuoteSegment.selectableSegments(in: request.entry.text)
                if request.initialSearchRange != nil {
                    programmaticVersion += 1
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .accessibilityIdentifier("chat-snippet-quote-sheet")
    }

    private var footerBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let localNotice {
                Text(verbatim: localNotice)
                    .font(.caption)
                    .foregroundStyle(Color.orange)
            }
            if let anchor = previewAnchor {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("已选片段")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(mint)
                        Text(verbatim: "UTF-16 \(anchor.utf16Location)–\(anchor.utf16Location + anchor.utf16Length)")
                            .font(.caption2)
                            .foregroundStyle(muted)
                            .monospacedDigit()
                        if anchor.occurrenceIndex > 0 {
                            Text(verbatim: "· 第 \(anchor.occurrenceIndex + 1) 处")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(mint)
                        }
                        Spacer()
                    }
                    Text(verbatim: ChatQuoteReference(anchor: anchor).excerpt)
                        .font(.caption)
                        .foregroundStyle(Color(white: 0.22))
                        .lineLimit(2)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                Text("请先在上方选中一段文字，或切换到“按段快选”点选段落。")
                    .font(.caption)
                    .foregroundStyle(muted)
            }

            Button {
                confirmAndDismiss(range: selectedRange)
            } label: {
                Label("加入输入框作为引用", systemImage: "text.quote")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(white: 0.10))
            .foregroundStyle(.white)
            .disabled(previewAnchor == nil)
            .accessibilityIdentifier("confirm-add-quote")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.white)
    }

    private func applyProgrammaticSelection(_ range: NSRange) {
        localNotice = nil
        selectedRange = range
        programmaticVersion += 1
    }

    private func confirmAndDismiss(range: NSRange) {
        guard range.length > 0 else {
            localNotice = "请先选择非空文本片段。"
            return
        }
        if onConfirm(range) {
            dismiss()
        } else {
            localNotice = "该选段已在引用列表中，或超出单条消息引用上限。"
        }
    }
}

/// Read-only `UITextView` offering genuine native iOS text selection handles
/// and a custom `"加入引用"` action inside the system edit menu.
struct SelectableQuoteTextView: UIViewRepresentable {
    let text: String
    let highlightRange: NSRange?
    @Binding var selectedRange: NSRange
    let programmaticVersion: Int
    let onQuickQuote: (NSRange) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = true
        view.dataDetectorTypes = []
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: 10, left: 12, bottom: 16, right: 12)
        view.delegate = context.coordinator
        applyAttributedText(to: view)
        if selectedRange.length > 0 {
            applySelection(selectedRange, to: view)
        }
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.lastText != text || context.coordinator.lastHighlight != highlightRange {
            context.coordinator.lastText = text
            context.coordinator.lastHighlight = highlightRange
            applyAttributedText(to: uiView)
        }
        if context.coordinator.lastProgrammaticVersion != programmaticVersion {
            context.coordinator.lastProgrammaticVersion = programmaticVersion
            applySelection(selectedRange, to: uiView)
        }
    }

    private func applyAttributedText(to view: UITextView) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4.5
        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 14.5),
            .foregroundColor: UIColor(white: 0.12, alpha: 1.0),
            .paragraphStyle: paragraph
        ]
        let attributed = NSMutableAttributedString(string: text, attributes: baseAttributes)
        if let highlightRange,
           highlightRange.location >= 0,
           highlightRange.length > 0,
           highlightRange.location + highlightRange.length <= attributed.length {
            attributed.addAttribute(
                .backgroundColor,
                value: UIColor.systemOrange.withAlphaComponent(0.28),
                range: highlightRange
            )
        }
        view.attributedText = attributed
    }

    private func applySelection(_ range: NSRange, to view: UITextView) {
        let total = (view.text as NSString?)?.length ?? 0
        let safeLoc = max(0, min(range.location, total))
        let safeLen = max(0, min(range.length, total - safeLoc))
        let safe = NSRange(location: safeLoc, length: safeLen)
        view.selectedRange = safe
        if safe.length > 0 {
            view.scrollRangeToVisible(safe)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: SelectableQuoteTextView
        var lastText: String = ""
        var lastHighlight: NSRange?
        var lastProgrammaticVersion: Int = 0

        init(parent: SelectableQuoteTextView) {
            self.parent = parent
            self.lastText = parent.text
            self.lastHighlight = parent.highlightRange
            self.lastProgrammaticVersion = parent.programmaticVersion
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            let current = textView.selectedRange
            guard !NSEqualRanges(parent.selectedRange, current) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if !NSEqualRanges(self.parent.selectedRange, current) {
                    self.parent.selectedRange = current
                }
            }
        }

        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard range.length > 0 else { return nil }
            let quoteAction = UIAction(
                title: "加入引用",
                image: UIImage(systemName: "text.quote")
            ) { [weak self] _ in
                self?.parent.onQuickQuote(range)
            }
            return UIMenu(children: [quoteAction] + suggestedActions)
        }
    }
}
