import SwiftUI
import UIKit

struct ChatMarkdownView: View {
    let source: String
    var highlight: ChatHighlightPlan.MessageContext? = nil
    @State private var cache = ChatMarkdown.BlockCache()
    @State private var selection: Target?
    @EnvironmentObject private var session: Session
    @State private var pendingURL: URL?
    @StateObject private var shareAnchor = ChatShareAnchorProbe.Anchor()
    @State private var shareTask: Task<Void, Never>?
    @State private var shareError: String?

    private struct Target: Identifiable {
        let id = UUID()
        let raw: String
    }

    var body: some View {
        let blocks = cache.blocks(source)
        let blockHighlights = highlight.map { ChatHighlightPlan.markdownBlockHighlights(for: source, context: $0) } ?? [:]
        VStack(alignment:.leading,spacing:9) {
            ForEach(blocks.indices,id:\.self) { index in
                MarkdownBlock(item: blocks[index], highlight: blockHighlights[index], open: openLink)
                    .equatable()
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .background { ChatShareAnchorProbe(anchor: shareAnchor) }
        .sheet(item:$selection,onDismiss:{
            guard let url = pendingURL else { return }
            pendingURL = nil
            do { try session.openBrowser().navigate(url) }
            catch { session.error = error.localizedDescription }
        }) { target in
            ChatLinkPreview(raw:target.raw) { pendingURL = $0 }
        }
        .alert("无法分享文件", isPresented: Binding(
            get: { shareError != nil },
            set: { if !$0 { shareError = nil } }
        )) {
            Button("知道了") { shareError = nil }
        } message: {
            Text(shareError ?? "")
        }
        .onDisappear {
            cancelPendingShare()
        }
        .onChange(of: session.currentID) { _, _ in cancelPendingShare() }
        .onChange(of: session.currentBot?.id) { _, _ in cancelPendingShare() }
        .onChange(of: session.activeWorkspaceRoot) { _, _ in cancelPendingShare() }
        .onChange(of: session.workerChat?.id) { _, _ in cancelPendingShare() }
    }

    private func cancelPendingShare() {
        shareTask?.cancel()
        shareTask = nil
    }

    private func openLink(_ raw: String) {
        switch ChatMarkdown.destination(raw) {
        case .shareFile(let target):
            presentShare(target)
        case .blocked where raw.lowercased().hasPrefix("\(FileShareLink.scheme):"):
            shareError = "此文件分享链接无效，或路径超出当前已授权范围。"
        default:
            selection = Target(raw:raw)
        }
    }
}

/// Unchanged blocks keep their attributed text while the tail is streaming.
/// The action always resolves against the owning view's current Session.
private struct MarkdownBlock: View, Equatable {
    let item: ChatMarkdown.Block
    let highlight: ChatHighlightPlan.BlockHighlight?
    let open: (String) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item && lhs.highlight == rhs.highlight
    }

    private func highlightColor(for emphasis: ChatHighlightPlan.Emphasis) -> Color {
        switch emphasis {
        case .searchMatch: return Color.yellow.opacity(0.38)
        case .activeSearchMatch: return Color.orange.opacity(0.52)
        case .quoteAnchor: return mint.opacity(0.24)
        }
    }

    private func highlightedCodeText(_ text: String, plan: ChatHighlightPlan.BlockHighlight?) -> Text {
        guard let plan, plan.hasAnyHighlight else { return Text(verbatim: text) }
        let spans = ChatHighlightPlan.blockTextSpans(in: text, plan: plan)
        guard !spans.isEmpty else { return Text(verbatim: text) }
        let pieces = ChatHighlightPlan.splitPieces(text: text, baseUTF16Offset: 0, spans: spans)
        var result = AttributedString()
        for piece in pieces {
            var segment = AttributedString(piece.text)
            if let emphasis = piece.emphasis {
                segment.backgroundColor = highlightColor(for: emphasis)
            }
            result.append(segment)
        }
        return Text(result)
    }

    var body: some View {
        let blockHighlight = highlight
        switch item {
        case .paragraph(let text):
            inline(text, highlight: blockHighlight)
        case .heading(let level,let text):
            let size: CGFloat = level == 1 ? 21 : level == 2 ? 18 : 16
            inline(text, fontSize: size, highlight: blockHighlight).font(.system(size:size,weight:.semibold))
                .padding(.top,3)
        case .list(let marker,let text,let indent):
            HStack(alignment:.firstTextBaseline,spacing:7) {
                Text(verbatim:marker).foregroundStyle(muted).monospacedDigit()
                inline(text, highlight: blockHighlight)
            }.padding(.leading,CGFloat(indent)*5+3)
        case .code(let language,let text) where ChatVisual.format(language) != nil:
            if let format = ChatVisual.format(language) {
                ChatVisualView(format: format, source: text)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(
                                blockHighlight?.isActivelyTargeted == true
                                    ? (blockHighlight?.activeQuoteNeedle != nil || blockHighlight?.highlightWholeBlockAsQuote == true ? mint.opacity(0.75) : Color.orange.opacity(0.75))
                                    : (blockHighlight?.hasAnyHighlight == true ? Color.yellow.opacity(0.65) : .clear),
                                lineWidth: blockHighlight?.hasAnyHighlight == true ? 1.8 : 0
                            )
                    )
            }
        case .code(let language,let text):
            VStack(alignment:.leading,spacing:0) {
                HStack {
                    Text(verbatim:language.isEmpty ? "代码" : language).lineLimit(1)
                    Spacer()
                    Button {
                        UIPasteboard.general.string = text
                    } label: {
                        Label("复制",systemImage:"doc.on.doc")
                            .padding(.horizontal,8)
                            .frame(minHeight:40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).fixedSize().accessibilityLabel("复制代码")
                }.font(.caption).foregroundStyle(muted).padding(.leading,12).padding(.trailing,4).frame(minHeight:40)
                Divider()
                ScrollView(.horizontal) {
                    highlightedCodeText(text, plan: blockHighlight).font(.system(size:13,design:.monospaced))
                        .lineSpacing(4).textSelection(.enabled).fixedSize().padding(12)
                }
            }.background(surface,in:RoundedRectangle(cornerRadius:11))
        case .table(let rows):
            let cellPlans = blockHighlight.map { ChatHighlightPlan.tableCellHighlights(rows: rows, plan: $0) }
            ScrollView(.horizontal) {
                Grid(alignment:.topLeading,horizontalSpacing:0,verticalSpacing:0) {
                    ForEach(rows.indices,id:\.self) { row in
                        GridRow {
                            ForEach(rows[row].indices,id:\.self) { col in
                                let cellPlan: ChatHighlightPlan.BlockHighlight? = {
                                    guard let cellPlans, cellPlans.indices.contains(row), cellPlans[row].indices.contains(col) else { return nil }
                                    return cellPlans[row][col]
                                }()
                                inline(rows[row][col], highlight: cellPlan)
                                    .fontWeight(row == 0 ? .semibold : .regular)
                                    .frame(maxWidth:230,alignment:.leading)
                                    .padding(.vertical,8).padding(.horizontal,10)
                            }
                        }.background(row == 0 ? surface : .clear)
                        if row < rows.count-1 { Divider().gridCellUnsizedAxes(.horizontal) }
                    }
                }.overlay(RoundedRectangle(cornerRadius:8).stroke(Color.black.opacity(0.09)))
            }
        }
    }

    private func inline(_ source:String, fontSize: CGFloat = 14, highlight blockHighlight: ChatHighlightPlan.BlockHighlight? = nil) -> some View {
        let runs = ChatMarkdown.inline(source)
        let spans: [ChatHighlightPlan.RangeSpan]
        if let blockHighlight, blockHighlight.hasAnyHighlight {
            let plain = runs.map(\.text).joined()
            spans = ChatHighlightPlan.blockTextSpans(in: plain, plan: blockHighlight)
        } else {
            spans = []
        }
        var result = AttributedString()
        var utf16Cursor = 0
        for (index,run) in runs.enumerated() {
            if let raw = run.link, case .shareFile = ChatMarkdown.destination(raw) {
                let isLastRunOfLink = (index + 1 == runs.count) || (runs[index + 1].link != raw)
                let (labelText, trailing) = isLastRunOfLink
                    ? FileShareLink.splitTrailingPunctuation(run.text)
                    : (run.text, "")
                if !labelText.isEmpty {
                    for piece in ChatHighlightPlan.splitPieces(text: labelText, baseUTF16Offset: utf16Cursor, spans: spans) {
                        var value = AttributedString(piece.text)
                        if run.code {
                            value.font = Font.system(size:13,weight:.semibold,design:.monospaced)
                            value.backgroundColor = surface
                        } else {
                            value.font = Font.system(size:fontSize,weight:run.bold ? .bold : .semibold)
                        }
                        if let emphasis = piece.emphasis {
                            value.backgroundColor = highlightColor(for: emphasis)
                        }
                        value.foregroundColor = Color(white:0.12)
                        value.underlineStyle = Text.LineStyle.single
                        // Never hand the original destination to the system link detector.
                        value.link = URL(string:"sauger-chat://link/\(index)")
                        result.append(value)
                    }
                }
                if !trailing.isEmpty {
                    let trailingOffset = utf16Cursor + (labelText as NSString).length
                    for piece in ChatHighlightPlan.splitPieces(text: trailing, baseUTF16Offset: trailingOffset, spans: spans) {
                        var plain = AttributedString(piece.text)
                        if run.bold { plain.inlinePresentationIntent = .stronglyEmphasized }
                        if let emphasis = piece.emphasis {
                            plain.backgroundColor = highlightColor(for: emphasis)
                        }
                        result.append(plain)
                    }
                }
                utf16Cursor += (run.text as NSString).length
                continue
            }
            for piece in ChatHighlightPlan.splitPieces(text: run.text, baseUTF16Offset: utf16Cursor, spans: spans) {
                var value = AttributedString(piece.text)
                if run.bold { value.inlinePresentationIntent = .stronglyEmphasized }
                if run.code {
                    value.font = Font.system(size:13,weight:run.bold ? .bold : .regular,design:.monospaced)
                    value.backgroundColor = surface
                }
                if let emphasis = piece.emphasis {
                    value.backgroundColor = highlightColor(for: emphasis)
                }
                if run.link != nil {
                    // Never hand the original destination to the system link detector.
                    value.link = URL(string:"sauger-chat://link/\(index)")
                    value.foregroundColor = Color.blue
                }
                result.append(value)
            }
            utf16Cursor += (run.text as NSString).length
        }
        return Text(result).lineSpacing(5).textSelection(.enabled)
            .fixedSize(horizontal:false,vertical:true)
            .environment(\.openURL,OpenURLAction { url in
                guard url.scheme == "sauger-chat", let index = Int(url.lastPathComponent),
                      runs.indices.contains(index), let raw = runs[index].link else { return .discarded }
                open(raw)
                return .handled
            })
    }
}

private extension ChatMarkdownView {
    func presentShare(_ target: FileShareLink.Target) {
        guard shareTask == nil else { return }
        let context: Session.ShareWorkspaceContext
        do {
            context = try session.shareWorkspaceContext()
        } catch {
            shareError = error.localizedDescription
            return
        }
        let originStamp = context.stamp
        let workspaceRoot = context.workspace.root
        let workspaceMode = context.workspace.mode
        let currentSession = session
        shareTask = Task { @MainActor in
            defer { shareTask = nil }
            do {
                let snapshot = try await Task.detached(priority: .userInitiated) {
                    let workspace = try Workspace(workspaceRoot, mode: workspaceMode)
                    return try FileShareLink.createSnapshot(
                        for: target,
                        in: workspace,
                        activeScope: originStamp.scopeID
                    )
                }.value
                guard !Task.isCancelled else {
                    snapshot.cleanup()
                    return
                }
                let currentStamp = try? currentSession.shareWorkspaceContext().stamp
                do {
                    try FileShareLink.validateSessionUnchanged(origin: originStamp, current: currentStamp)
                } catch {
                    snapshot.cleanup()
                    return
                }
                ChatFileSharePresenter.present(
                    snapshot: snapshot,
                    anchorView: shareAnchor.view,
                    isStillValid: { [weak currentSession] in
                        guard let currentSession,
                              let live = try? currentSession.shareWorkspaceContext().stamp else { return false }
                        return (try? FileShareLink.validateSessionUnchanged(origin: originStamp, current: live)) != nil
                    }
                ) { error in
                    if let error, !error.isEmpty {
                        shareError = error
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                let currentStamp = try? currentSession.shareWorkspaceContext().stamp
                guard (try? FileShareLink.validateSessionUnchanged(origin: originStamp, current: currentStamp)) != nil else {
                    return
                }
                shareError = error.localizedDescription
            }
        }
    }
}

private struct ChatLinkPreview: View {
    let raw: String
    let openInApp: (URL) -> Void
    @EnvironmentObject private var app: Session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var content: String?
    @State private var notice: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:14) {
                    Text(verbatim:raw).font(.callout).foregroundStyle(muted).textSelection(.enabled)
                    Divider()
                    switch ChatMarkdown.destination(raw) {
                    case .project(let path):
                        if let content {
                            Text(verbatim:content).font(.callout.monospaced()).textSelection(.enabled)
                        } else if let notice {
                            Text(verbatim:notice).foregroundStyle(muted)
                        } else {
                            ProgressView().task {
                                do {
                                    let root = try app.previewProject()
                                    content = try await Task.detached(priority:.userInitiated) {
                                        try Workspace(root).read(path)
                                    }.value
                                } catch { notice = "无法预览该文件。" + error.localizedDescription }
                            }
                        }
                    case .web(let url):
                        Button("在内置浏览器中打开",systemImage:"globe") {
                            openInApp(url)
                            dismiss()
                        }
                        Button("使用系统浏览器",systemImage:"safari") { openURL(url) }
                    case .shareFile:
                        Text("请直接在聊天正文中点按文件名打开系统分享面板。").foregroundStyle(muted)
                    case .blocked:
                        Text("不支持此链接或路径超出项目范围。").foregroundStyle(muted)
                    }
                }.frame(maxWidth:.infinity,alignment:.leading).padding()
            }
            .navigationTitle("链接预览").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement:.primaryAction) {
                    Button(content == nil ? "复制链接" : "复制内容") { UIPasteboard.general.string = content ?? raw }
                }
            }
        }
    }
}
