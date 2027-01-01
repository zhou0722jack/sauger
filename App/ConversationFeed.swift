import SwiftUI
import UIKit

struct ConversationFeed: View {
    @EnvironmentObject private var app: Session

    var body: some View {
        ConversationFeedContent(history: app.chatHistory)
    }
}

private struct ConversationFeedContent: View {
    @EnvironmentObject private var app: Session
    @ObservedObject var history: ChatHistoryController
    private var entries: [Entry] { app.workerChat == nil ? app.entries : app.workerEntries }
    private var preview: Entry? { app.workerChat == nil ? app.activityPreview : nil }
    private var live: String { app.workerChat == nil ? app.live : "" }
    private var busy: Bool { app.workerChat?.isRunning ?? app.busy }
    @State private var blocks = [TimelineBlock]()
    @State private var pending = [PatchSummary]()
    @State private var following = true
    @State private var detail: Entry?
    @State private var rewind: ChatRewind?
    @State private var replyIDs = Set<UUID>()
    @State private var jumpSettleTask: Task<Void, Never>?

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment:.leading,spacing:15) {
                    if app.workerChat == nil && app.legacy {
                        Text("旧会话仅保留可见消息").font(.caption).foregroundStyle(muted)
                    }
                    ForEach(blocks) { block in
                        if block.commands {
                            ActivityGroup(block:block,previewID:preview?.id,
                                          thinkingSince:app.workerChat == nil ? app.thinkingSince : nil,inspect:{ detail = $0 })
                        } else {
                            message(block)
                        }
                    }
                    if !live.isEmpty {
                        ChatMarkdownView(source:live)
                    }
                    if app.workerChat == nil && (app.compacting || app.compactionFeedback.phase == .running) {
                        let runningFeedback = app.compactionFeedback.phase == .running
                            ? app.compactionFeedback
                            : ChatCompactionFeedback.running(
                                beforeTokens: app.estimatedTokens > 0 ? app.estimatedTokens : nil,
                                source: app.estimatedTokens > 0 ? .estimated : .unknown
                            )
                        ChatCompactionDivider(feedback: runningFeedback, fallbackText: "正在压缩上下文…")
                    } else if busy && preview == nil {
                        HStack(spacing:8) {
                            ProgressView().controlSize(.mini)
                            Text("正在处理…")
                        }.font(.system(size:12)).foregroundStyle(.secondary)
                    }
                    if !pending.isEmpty {
                        ChangedFilesCard(files:pending,snapshotID:nil)
                    }
                    Color.clear.frame(height:1).id("bottom")
                        .onAppear { following = true }.onDisappear { following = false }
                }
                .font(.system(size:14)).foregroundStyle(Color(white:0.12))
                .padding(.horizontal,15).padding(.top,7).padding(.bottom,1)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of:entries.last?.id,initial:true) { old,_ in
                let scroll = (following || old == nil || entries.last?.title == "你") && history.jumpTarget == nil
                app.syncChatHistoryContext()
                refreshReplies()
                refreshBlocks()
                pending = TimelineBlock.pendingFiles(entries)
                if scroll { Task { @MainActor in reader.scrollTo("bottom",anchor:.bottom) } }
            }
            .onChange(of:entries.count) { _,_ in
                app.syncChatHistoryContext()
                refreshBlocks()
            }
            .onChange(of:history.jumpTarget?.nonce) { _,_ in
                guard let target = history.jumpTarget else { return }
                let resolvedID = target.entryID ?? (entries.indices.contains(target.entryIndex) ? entries[target.entryIndex].id : nil)
                guard let resolvedID else { return }
                following = false
                jumpSettleTask?.cancel()
                reader.scrollTo(resolvedID, anchor: .center)
                // Second settle hop ensures accurate centering after LazyVStack materializes distant rows in long chats.
                let expectedNonce = target.nonce
                jumpSettleTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(90))
                    guard !Task.isCancelled, history.jumpTarget?.nonce == expectedNonce else { return }
                    withAnimation(.easeInOut(duration: 0.16)) {
                        reader.scrollTo(resolvedID, anchor: .center)
                    }
                }
            }
            .onChange(of:preview?.id) { _,_ in refreshBlocks() }
            .onChange(of:preview?.text) { _,_ in
                refreshBlocks()
                if following { reader.scrollTo("bottom",anchor:.bottom) }
            }
            .onChange(of:live) { _,_ in
                if following { reader.scrollTo("bottom",anchor:.bottom) }
            }
            .overlay(alignment:.bottom) {
                if !following && !blocks.isEmpty {
                    Button { withAnimation { reader.scrollTo("bottom",anchor:.bottom) } } label: {
                        Image(systemName:"arrow.down")
                            .frame(width:34,height:34)
                            .background(.white,in:Circle())
                            .shadow(color:.black.opacity(0.16),radius:4)
                            .frame(width:44,height:44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("回到底部")
                    .padding(.bottom,2)
                }
            }
        }
        .sheet(item:$detail) { item in ToolOutput(item:item) }
        .sheet(item:$rewind) { request in ChatRewindView(request:request).environmentObject(app) }
        .sheet(item:$history.quoteSelectionRequest) { request in
            ChatSnippetQuoteSheet(request: request) { range in
                history.addQuote(
                    from: request.entry,
                    at: request.entryIndex,
                    utf16Range: range,
                    expectedConversationID: request.conversationID,
                    expectedWorkerRouteID: request.workerRouteID
                )
            }
        }
        .onDisappear { jumpSettleTask?.cancel() }
        .onChange(of:busy) { _,_ in refreshReplies() }
        .onChange(of:app.outbox?.active?.id) { _,_ in refreshReplies() }
    }

    private func refreshReplies() {
        replyIDs = Set(app.branchReplyIndices.map { app.entries[$0].id })
    }

    private func refreshBlocks() {
        var entries = self.entries
        if let preview = preview { entries.append(preview) }
        blocks = TimelineBlock.group(entries)
    }

    private func activeAccentColor(_ kind: ChatFeedJumpTarget.Kind?) -> Color? {
        switch kind {
        case .searchMatch: return Color.orange
        case .quoteAnchor: return mint
        case nil: return nil
        }
    }

    private func highlightedPlainText(_ text: String, context: ChatHighlightPlan.MessageContext) -> Text {
        let spans = ChatHighlightPlan.plainTextSpans(in: text, context: context)
        guard !spans.isEmpty else { return Text(verbatim: text) }
        let pieces = ChatHighlightPlan.splitPieces(text: text, baseUTF16Offset: 0, spans: spans)
        var result = AttributedString()
        for piece in pieces {
            var segment = AttributedString(piece.text)
            if let emphasis = piece.emphasis {
                switch emphasis {
                case .searchMatch:
                    segment.backgroundColor = Color.yellow.opacity(0.38)
                case .activeSearchMatch:
                    segment.backgroundColor = Color.orange.opacity(0.52)
                case .quoteAnchor:
                    segment.backgroundColor = mint.opacity(0.24)
                }
            }
            result.append(segment)
        }
        return Text(result)
    }

    @ViewBuilder private func message(_ block:TimelineBlock) -> some View {
        let entry = block.first
        let entryIndex = block.entries.startIndex
        let highlight = history.highlightContext(for: entryIndex)
        let activeKind = history.activeTargetKind(for: entryIndex)
        let accent = activeAccentColor(activeKind)

        if entry.title == "你" {
            let sentQuotes = history.sentQuotes(for: entry, at: entryIndex)
            let split = sentQuotes.isEmpty ? nil : ChatQuoteComposer.splitRenderedUserMessage(entry.text, quotes: sentQuotes)
            // The selected hit may be beyond the card excerpt or in a repeated
            // snippet. Keep the saved UTF-16 offsets intact on the active row.
            let bodyText = highlight?.activeSearchRange == nil ? (split?.body ?? entry.text) : entry.text
            let bodyHighlight = highlight
            VStack(alignment:.leading,spacing:8) {
                let images = app.sentImages[entry.id] ?? []
                ForEach(images.indices,id:\.self) { index in
                    if let image = UIImage(data:images[index]) {
                        Image(uiImage:image).resizable().scaledToFit()
                            .frame(maxWidth:186,maxHeight:135,alignment:.leading)
                            .clipShape(RoundedRectangle(cornerRadius:12))
                    }
                }
                if !sentQuotes.isEmpty {
                    ChatSentQuotesView(quotes: sentQuotes, searchQuery: highlight?.searchQuery) { quote in
                        history.jumpToQuote(quote, in: entries)
                    }
                }
                if !bodyText.isEmpty {
                    if let bodyHighlight, !bodyHighlight.isEmpty {
                        highlightedPlainText(bodyText, context: bodyHighlight)
                            .lineSpacing(4).textSelection(.enabled)
                    } else {
                        Text(verbatim:bodyText).lineSpacing(4).textSelection(.enabled)
                    }
                }
                if app.supportsChatHistory && ChatBranch.isPrompt(entry) {
                    Button("回退并编辑",systemImage:"arrow.uturn.backward") {
                        do { rewind = try app.prepareRewind(entry) }
                        catch { app.slashCommandNotice = ChatSlashNotice(tone:.warning,text:error.localizedDescription) }
                    }.font(.caption).foregroundStyle(muted).disabled(busy)
                        .accessibilityIdentifier("chat-rewind")
                }
            }
                .padding(.vertical,10).padding(.horizontal,13)
                .background(surface,in:RoundedRectangle(cornerRadius:20,style:.continuous))
                .overlay(
                    RoundedRectangle(cornerRadius:20,style:.continuous)
                        .stroke(accent?.opacity(0.75) ?? .clear, lineWidth: accent == nil ? 0 : 1.6)
                )
                .frame(maxWidth:.infinity,alignment:.trailing).padding(.leading,36).padding(.top,9)
                .accessibilityIdentifier("chat-message-\(entryIndex)")
        } else if entry.title == "Sauger" {
            let isStreamingLast = entry.id == entries.last?.id && busy
            let canQuote = !isStreamingLast && !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            VStack(alignment:.leading,spacing:8) {
                ChatMarkdownView(source:entry.text, highlight: highlight)
                let canFork = app.supportsChatHistory && replyIDs.contains(entry.id)
                if canFork || canQuote || (block.finalReply && !isStreamingLast) {
                    MessageActions(
                        entry: entry,
                        entryIndex: entryIndex,
                        canFork: canFork,
                        canQuote: canQuote,
                        onSelectSnippet: { history.presentQuoteSheet(for: entry, at: entryIndex) },
                        onQuoteWhole: { _ = history.addWholeMessageQuote(from: entry, at: entryIndex) }
                    )
                }
            }
            .padding(accent == nil ? 0 : 8)
            .background(
                accent?.opacity(0.055) ?? .clear,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(accent?.opacity(0.55) ?? .clear, lineWidth: accent == nil ? 0 : 1.4)
            )
            .contextMenu {
                if canQuote {
                    Button("选段引用", systemImage: "text.quote") {
                        history.presentQuoteSheet(for: entry, at: entryIndex)
                    }
                    Button("引用整条回复", systemImage: "quote.bubble") {
                        _ = history.addWholeMessageQuote(from: entry, at: entryIndex)
                    }
                }
                Button("复制", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = entry.text
                }
            }
            .accessibilityIdentifier("chat-message-\(entryIndex)")
        } else if entry.title == PatchSummary.turnTitle {
            if !entry.files.isEmpty {
                ChangedFilesCard(files:entry.files,snapshotID:entry.text)
            }
        } else if entry.title == "上下文" {
            Button { detail = entry } label: {
                ChatCompactionDivider(
                    feedback: ChatCompactionFeedback.parseNote(entry.text)
                        ?? .completed(beforeTokens: nil, afterTokens: nil, source: .unknown),
                    fallbackText: entry.text
                )
                .padding(.vertical, accent == nil ? 0 : 4)
                .padding(.horizontal, accent == nil ? 0 : 6)
                .background(accent?.opacity(0.10) ?? .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
        } else {
            Button { detail = entry } label: {
                HStack(spacing:9) {
                    Image(systemName:entry.failed ? "exclamationmark.circle" : "chevron.right.square")
                    Text(verbatim:entry.title)
                    if let highlight, !highlight.isEmpty {
                        highlightedPlainText(highlight.isActivelyTargeted ? entry.text : String(entry.text.prefix(240)), context: highlight)
                            .lineLimit(highlight.isActivelyTargeted ? nil : (entry.title == "已停止" ? 4 : 1))
                    } else {
                        Text(verbatim:String(entry.text.prefix(240))).lineLimit(entry.title == "已停止" ? 4 : 1)
                    }
                    Spacer(minLength:2)
                    Image(systemName:"chevron.right").font(.caption2)
                }
                .foregroundStyle(entry.failed || entry.title == "已停止" ? Color.red : muted)
                .font(.system(size:12.5))
                .padding(.horizontal, accent == nil ? 0 : 8)
                .frame(maxWidth:.infinity,minHeight:44,alignment:.leading)
                .background(accent?.opacity(0.10) ?? .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }
}

private struct MessageActions: View {
    @EnvironmentObject private var app: Session
    let entry: Entry
    let entryIndex: Int
    let canFork: Bool
    let canQuote: Bool
    let onSelectSnippet: () -> Void
    let onQuoteWhole: () -> Void
    @State private var copied = false
    var body: some View {
        HStack(spacing:4) {
            Button {
                UIPasteboard.general.string = entry.text
                copied = true
            } label: {
                Image(systemName:copied ? "checkmark" : "square.on.square")
                    .frame(width:44,height:44)
                    .contentShape(Rectangle())
            }.accessibilityLabel("复制").task(id:copied) {
                guard copied else { return }
                do { try await Task.sleep(for:.seconds(1.5)); copied = false } catch {}
            }
            if canQuote {
                Button(action: onSelectSnippet) {
                    Image(systemName: "text.quote")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("选段引用")
                .accessibilityIdentifier("chat-quote-reply-\(entryIndex)")
            }
            Menu {
                if canQuote {
                    Button("选段引用", systemImage: "text.quote", action: onSelectSnippet)
                        .accessibilityIdentifier("chat-quote-snippet-menu")
                    Button("引用整条回复", systemImage: "quote.bubble", action: onQuoteWhole)
                        .accessibilityIdentifier("chat-quote-whole-menu")
                }
                if canFork {
                    Button("从此回复创建分支",systemImage:"arrow.triangle.branch") { app.forkReply(entry) }
                        .accessibilityIdentifier("chat-fork-reply")
                }
                ShareLink(item:entry.text) { Label("分享",systemImage:"square.and.arrow.up") }
                Button("复制",systemImage:"doc.on.doc") { UIPasteboard.general.string = entry.text }
            } label: {
                Image(systemName:"ellipsis")
                    .frame(width:44,height:44)
                    .contentShape(Rectangle())
            }
                .accessibilityLabel("更多消息操作")
        }.buttonStyle(.plain).font(.system(size:14,weight:.medium))
            .foregroundStyle(muted).padding(.leading,-12)
    }
}

private struct ActivityGroup: View {
    let block: TimelineBlock
    let previewID: UUID?
    let thinkingSince: Date?
    let inspect: (Entry) -> Void
    @State private var expanded = false

    var body: some View {
        let failed = block.failures
        let open = expanded
        VStack(alignment:.leading,spacing:5) {
            Button {
                withAnimation(.easeInOut(duration:0.14)) { expanded = !open }
            } label: {
                HStack(spacing:8) {
                    Image(systemName:failed > 0 ? "exclamationmark.circle" : block.toolCount == 0 && block.first.kind == .thinking ? "brain" : "terminal")
                        .foregroundStyle(failed > 0 ? .red : muted)
                    if block.entries.last?.id == previewID { ProgressView().controlSize(.mini) }
                    ViewThatFits(in:.horizontal) {
                        Text(summary).fixedSize()
                        Text(compactSummary).fixedSize(horizontal:false,vertical:true)
                    }.foregroundStyle(muted)
                    if failed > 0 { Text("·  失败 \(failed) 个").foregroundStyle(.red).fixedSize() }
                    Spacer()
                    Image(systemName:open ? "chevron.down" : "chevron.right").font(.system(size:10)).foregroundStyle(muted)
                }.frame(maxWidth:.infinity,minHeight:44,alignment:.leading).contentShape(Rectangle())
            }.accessibilityValue(open ? "已展开" : "已折叠").accessibilityIdentifier("command-group")
            if open {
                LazyVStack(alignment:.leading,spacing:0) {
                    ForEach(block.entries) { item in
                        if item.kind == .thinking {
                            VStack(alignment:.leading,spacing:6) {
                                HStack {
                                    Label(reasoningTitle(item),systemImage:"brain")
                                    if item.id == previewID, let thinkingSince {
                                        Text(thinkingSince,style:.timer).monospacedDigit()
                                    }
                                }.foregroundStyle(muted)
                                if item.text.isEmpty {
                                    Text(item.id == previewID ? "等待公开摘要…" : "服务未提供公开思考摘要。").foregroundStyle(muted).padding(.leading,20)
                                } else {
                                    ChatMarkdownView(source:item.text)
                                        .font(.system(size:13.5)).foregroundStyle(.primary).padding(.leading,20)
                                }
                            }
                            .padding(.vertical,7)
                            .frame(maxWidth:.infinity,alignment:.leading)
                        } else {
                            let skill = item.skillActivity
                            Button { inspect(item) } label: {
                                HStack(spacing:9) {
                                    Image(systemName:item.failed ? "exclamationmark.circle" : skill?.icon ?? (item.hasSplitCommandView ? "terminal" : item.files.isEmpty ? "wrench.and.screwdriver" : "pencil"))
                                        .font(.system(size:11.5)).foregroundStyle(item.failed ? .red : muted)
                                    if let skill {
                                        Text(verbatim:skill.label)
                                            .lineLimit(2).multilineTextAlignment(.leading)
                                            .foregroundStyle(Color(white:0.345))
                                            .padding(.vertical,5)
                                    } else {
                                        Text(verbatim:item.hasSplitCommandView ? item.commandLabel : item.title + " · " + String(item.text.prefix(180)))
                                            .lineLimit(1).foregroundStyle(Color(white:0.345))
                                    }
                                    Spacer(minLength:0)
                                    if item.failed { Text("失败").foregroundStyle(.red).fixedSize() }
                                    if item.hasSplitCommandView && item.id != previewID {
                                        Image(systemName:"sidebar.left").font(.system(size:10.5)).foregroundStyle(muted.opacity(0.7))
                                    }
                                }.frame(maxWidth:.infinity,minHeight:40,alignment:.leading)
                                    .contentShape(Rectangle())
                            }.disabled(item.id == previewID)
                        }
                    }
                }.padding(.leading,16)
                    .overlay(alignment:.leading) { Rectangle().fill(Color.black.opacity(0.075)).frame(width:1) }
                    .padding(.leading,7)
            }
        }.font(.system(size:12.5)).buttonStyle(.plain)
    }

    private func reasoningTitle(_ item:Entry) -> String {
        var labels = [item.id == previewID && thinkingSince != nil ? "思考中" : "思考摘要"]
        if let seconds = item.thinkingSeconds {
            labels.append(seconds < 1 ? "不足 1 秒" : "\(seconds) 秒")
        }
        if let tokens = item.reasoningTokens { labels.append("\(tokens) 个推理令牌") }
        if item.thinkingSeconds == nil && item.id != previewID { labels.append("未提供耗时") }
        return labels.joined(separator:" · ")
    }

    private var summary: String {
        if let active = block.entries.last(where: { $0.id == previewID }) {
            if let skill = active.skillActivity {
                return block.toolCount <= 1 ? skill.label : "\(skill.label) · 工具 \(block.toolCount) 次"
            }
            if active.isCommand {
                let cmd = String(active.commandLabel.prefix(48))
                return block.toolCount <= 1 ? "执行命令 · \(cmd)" : "执行命令 · \(cmd) · 工具 \(block.toolCount) 次"
            }
        }
        if block.entries.count == 1, let skill = block.first.skillActivity {
            return skill.label
        }
        var labels = [String]()
        if block.toolCount > 0 { labels.append("调用 \(block.toolCount) 次工具") }
        if block.commandCount > 0 { labels.append("命令 \(block.commandCount) 条") }
        if block.fileCount > 0 { labels.append("编辑 \(block.fileCount) 个文件") }
        let readSkillNames = namedSkillsRead
        if !readSkillNames.isEmpty {
            labels.append("技能：\(readSkillNames.joined(separator: "、"))")
        }
        let thinking = block.entries.filter { $0.kind == .thinking }
        if !thinking.isEmpty {
            if block.entries.count == 1 { return reasoningTitle(block.first) }
            labels.append(thinkingSince != nil && thinking.contains { $0.id == previewID } ? "思考中" : "思考")
        }
        return labels.isEmpty ? "活动 \(block.entries.count) 项" : labels.joined(separator:" · ")
    }

    private var namedSkillsRead: [String] {
        let skillTools: Set<String> = [DynamicToolsets.toolName, OrchestrationGuide.toolName, "read_skill", "list_skills", "read_agents"]
        var names = [String]()
        for item in block.entries where skillTools.contains(item.title) {
            if let detail = item.skillActivity?.detail, !detail.isEmpty, !names.contains(detail) {
                names.append(detail)
                if names.count >= 2 { break }
            }
        }
        return names
    }

    private var compactSummary: String {
        if let active = block.entries.last(where: { $0.id == previewID }),
           let skill = active.skillActivity {
            return skill.label
        }
        if block.entries.count == 1, let skill = block.first.skillActivity {
            return skill.label
        }
        guard block.toolCount > 0 else { return summary }
        var labels = ["工具 \(block.toolCount) 次"]
        if block.fileCount > 0 { labels.append("文件 \(block.fileCount) 个") }
        let readSkillNames = namedSkillsRead
        if !readSkillNames.isEmpty {
            labels.append("技能：\(readSkillNames.joined(separator: "、"))")
        }
        if block.entries.contains(where:{ $0.kind == .thinking }) { labels.append("思考") }
        return labels.joined(separator:" · ")
    }
}

private struct ToolOutput: View {
    let item: Entry
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Group {
                if item.hasSplitCommandView {
                    CommandSplitOutputView(item: item)
                } else {
                    standardDetailView
                }
            }
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement:.primaryAction) {
                    Button(item.hasSplitCommandView ? "复制输出" : "复制", systemImage:"doc.on.doc") {
                        UIPasteboard.general.string = item.text
                    }
                }
            }
        }
    }

    private var navigationTitle: String {
        if item.hasSplitCommandView {
            switch item.title {
            case "native_build": return "原生构建命令"
            case "write_stdin": return "终端输入与输出"
            default: return "命令执行详情"
            }
        }
        return item.skillActivity?.label ?? item.title
    }

    private var standardDetailView: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:14) {
                if let skill = item.skillActivity {
                    Label(skill.label,systemImage:skill.icon).font(.callout.weight(.medium))
                    Divider()
                }
                ForEach(item.files) { file in
                    Text(verbatim:file.path + (file.uncounted == true ? "" : "  +\(file.additions) −\(file.deletions)"))
                }
                Text(verbatim:item.text)
            }.frame(maxWidth:.infinity,alignment:.leading).font(.callout.monospaced())
                .textSelection(.enabled).padding()
        }
    }
}

/// Side-by-side command inspector: left pane shows the executed command,
/// right pane shows the command output (both independently scrollable & copyable).
private struct CommandSplitOutputView: View {
    let item: Entry
    @State private var copiedCommand = false
    @State private var copiedOutput = false

    private var summary: CommandExecutionSummary { item.commandExecution }

    var body: some View {
        GeometryReader { geo in
            let totalWidth = max(geo.size.width, 280)
            let leftWidth = max(136, min(totalWidth * 0.40, 360))
            HStack(spacing: 0) {
                commandPane
                    .frame(width: leftWidth)
                    .frame(maxHeight: .infinity)
                    .background(Color(white: 0.965))

                Rectangle()
                    .fill(Color.black.opacity(0.10))
                    .frame(width: 1)
                    .frame(maxHeight: .infinity)

                outputPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.white)
            }
        }
    }

    private var statusBadgeColor: Color {
        if summary.isFailure { return .red }
        if summary.isRunningSession { return .orange }
        return .green
    }

    private var commandPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "terminal")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(muted)
                Text("执行命令")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let cmd = summary.commandText {
                    Button {
                        UIPasteboard.general.string = cmd
                        copiedCommand = true
                    } label: {
                        Image(systemName: copiedCommand ? "checkmark" : "doc.on.doc")
                            .font(.caption)
                            .foregroundStyle(copiedCommand ? .green : muted)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("复制命令")
                    .task(id: copiedCommand) {
                        guard copiedCommand else { return }
                        do { try await Task.sleep(for: .seconds(1.5)); copiedCommand = false } catch {}
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(white: 0.94))

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: summary.statusLabel)
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(statusBadgeColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(statusBadgeColor.opacity(0.12), in: Capsule())

                    if let cmd = summary.commandText {
                        Text(verbatim: "$ " + cmd)
                            .font(.footnote.monospaced())
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text("此记录未保存命令原文。")
                            .font(.footnote)
                            .foregroundStyle(muted)
                    }
                }
                .padding(12)
            }
        }
    }

    private var outputPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "doc.plaintext")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(muted)
                Text("输出结果")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    UIPasteboard.general.string = summary.outputText
                    copiedOutput = true
                } label: {
                    Image(systemName: copiedOutput ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(copiedOutput ? .green : muted)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("复制输出")
                .task(id: copiedOutput) {
                    guard copiedOutput else { return }
                    do { try await Task.sleep(for: .seconds(1.5)); copiedOutput = false } catch {}
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(white: 0.975))

            Divider()

            ScrollView {
                let text = summary.outputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "（无输出）"
                    : summary.outputText
                Text(verbatim: text)
                    .font(.footnote.monospaced())
                    .foregroundStyle(summary.outputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? muted : .primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        }
    }
}
