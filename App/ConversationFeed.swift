import SwiftUI
import UIKit

struct ConversationFeed: View {
    @EnvironmentObject private var app: Session
    @State private var blocks = [TimelineBlock]()
    @State private var pending = [PatchSummary]()
    @State private var following = true
    @State private var detail: Entry?

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment:.leading,spacing:15) {
                    if app.legacy {
                        Text("旧会话仅保留可见消息").font(.caption).foregroundStyle(muted)
                    }
                    ForEach(blocks) { block in
                        if block.commands {
                            ActivityGroup(block:block,previewID:app.activityPreview?.id,
                                          thinkingSince:app.thinkingSince,inspect:{ detail = $0 })
                        } else {
                            message(block)
                        }
                    }
                    if !app.live.isEmpty {
                        ChatMarkdownView(source:app.live)
                    }
                    if app.busy && app.activityPreview == nil {
                        HStack(spacing:8) {
                            ProgressView().controlSize(.mini)
                            Text(app.compacting ? "正在压缩上下文…" : "正在处理…")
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
            .onChange(of:app.entries.last?.id,initial:true) { old,_ in
                let scroll = following || old == nil || app.entries.last?.title == "你"
                refreshBlocks()
                pending = TimelineBlock.pendingFiles(app.entries)
                if scroll { Task { @MainActor in reader.scrollTo("bottom",anchor:.bottom) } }
            }
            .onChange(of:app.activityPreview?.id) { _,_ in refreshBlocks() }
            .onChange(of:app.activityPreview?.text) { _,_ in
                refreshBlocks()
                if following { reader.scrollTo("bottom",anchor:.bottom) }
            }
            .onChange(of:app.live) { _,_ in
                if following { reader.scrollTo("bottom",anchor:.bottom) }
            }
            .overlay(alignment:.bottom) {
                if !following && !blocks.isEmpty {
                    Button { withAnimation { reader.scrollTo("bottom",anchor:.bottom) } } label: {
                        Image(systemName:"arrow.down").frame(width:34,height:34)
                            .background(.white,in:Circle()).shadow(color:.black.opacity(0.16),radius:4)
                    }.accessibilityLabel("回到底部").padding(.bottom,6)
                }
            }
        }
        .sheet(item:$detail) { item in ToolOutput(item:item) }
    }

    private func refreshBlocks() {
        var entries = app.entries
        if let preview = app.activityPreview { entries.append(preview) }
        blocks = TimelineBlock.group(entries)
    }

    @ViewBuilder private func message(_ block:TimelineBlock) -> some View {
        let entry = block.first
        if entry.title == "你" {
            VStack(alignment:.leading,spacing:8) {
                let images = app.sentImages[entry.id] ?? []
                ForEach(images.indices,id:\.self) { index in
                    if let image = UIImage(data:images[index]) {
                        Image(uiImage:image).resizable().scaledToFit()
                            .frame(maxWidth:186,maxHeight:135,alignment:.leading)
                            .clipShape(RoundedRectangle(cornerRadius:12))
                    }
                }
                Text(verbatim:entry.text).lineSpacing(4).textSelection(.enabled)
            }
                .padding(.vertical,10).padding(.horizontal,13)
                .background(surface,in:RoundedRectangle(cornerRadius:20,style:.continuous))
                .frame(maxWidth:.infinity,alignment:.trailing).padding(.leading,36).padding(.top,9)
        } else if entry.title == "Sauger" {
            VStack(alignment:.leading,spacing:8) {
                ChatMarkdownView(source:entry.text)
                if block.finalReply && !(entry.id == app.entries.last?.id && app.busy) {
                    MessageActions(entry:entry)
                }
            }
        } else if entry.title == PatchSummary.turnTitle {
            if !entry.files.isEmpty {
                ChangedFilesCard(files:entry.files,snapshotID:entry.text)
            }
        } else {
            Button { detail = entry } label: {
                HStack(spacing:9) {
                    Image(systemName:entry.failed ? "exclamationmark.circle" : "chevron.right.square")
                    Text(verbatim:entry.title)
                    Text(verbatim:String(entry.text.prefix(240))).lineLimit(entry.title == "已停止" ? 4 : 1)
                    Spacer(minLength:2)
                    Image(systemName:"chevron.right").font(.caption2)
                }.foregroundStyle(entry.failed || entry.title == "已停止" ? Color.red : muted)
                    .font(.system(size:12.5)).frame(minHeight:25).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }
}

private struct MessageActions: View {
    let entry: Entry
    @State private var copied = false
    var body: some View {
        HStack(spacing:0) {
            Button {
                UIPasteboard.general.string = entry.text
                copied = true
            } label: {
                Image(systemName:copied ? "checkmark" : "square.on.square")
                    .frame(width:30,height:32)
            }.accessibilityLabel("复制").task(id:copied) {
                guard copied else { return }
                do { try await Task.sleep(for:.seconds(1.5)); copied = false } catch {}
            }
            Menu {
                ShareLink(item:entry.text) { Label("分享",systemImage:"square.and.arrow.up") }
                Button("复制",systemImage:"doc.on.doc") { UIPasteboard.general.string = entry.text }
            } label: { Image(systemName:"ellipsis").frame(width:30,height:32) }
                .accessibilityLabel("更多消息操作")
        }.buttonStyle(.plain).font(.system(size:14,weight:.medium))
            .foregroundStyle(muted).padding(.leading,-8)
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
                }.frame(minHeight:32).contentShape(Rectangle())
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
                                    Image(systemName:item.failed ? "exclamationmark.circle" : skill?.icon ?? (item.isCommand ? "terminal" : item.files.isEmpty ? "wrench.and.screwdriver" : "pencil"))
                                        .font(.system(size:11.5)).foregroundStyle(item.failed ? .red : muted)
                                    if let skill {
                                        Text(verbatim:skill.label)
                                            .lineLimit(2).multilineTextAlignment(.leading)
                                            .foregroundStyle(Color(white:0.345))
                                            .padding(.vertical,5)
                                    } else {
                                        Text(verbatim:item.isCommand ? item.commandLabel : item.title + " · " + String(item.text.prefix(180)))
                                            .lineLimit(1).foregroundStyle(Color(white:0.345))
                                    }
                                    Spacer(minLength:0)
                                    if item.failed { Text("失败").foregroundStyle(.red).fixedSize() }
                                }.frame(maxWidth:.infinity,minHeight:29,alignment:.leading)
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
        var labels = [String]()
        if block.toolCount > 0 { labels.append("调用 \(block.toolCount) 次工具") }
        if block.commandCount > 0 { labels.append("命令 \(block.commandCount) 条") }
        if block.fileCount > 0 { labels.append("编辑 \(block.fileCount) 个文件") }
        let thinking = block.entries.filter { $0.kind == .thinking }
        if !thinking.isEmpty {
            if block.entries.count == 1 { return reasoningTitle(block.first) }
            labels.append(thinkingSince != nil && thinking.contains { $0.id == previewID } ? "思考中" : "思考")
        }
        return labels.isEmpty ? "活动 \(block.entries.count) 项" : labels.joined(separator:" · ")
    }

    private var compactSummary: String {
        guard block.toolCount > 0 else { return summary }
        var labels = ["工具 \(block.toolCount) 次"]
        if block.fileCount > 0 { labels.append("文件 \(block.fileCount) 个") }
        if block.entries.contains(where:{ $0.kind == .thinking }) { labels.append("思考") }
        return labels.joined(separator:" · ")
    }
}

private struct ToolOutput: View {
    let item: Entry
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:14) {
                    if let skill = item.skillActivity {
                        Label(skill.label,systemImage:skill.icon).font(.callout.weight(.medium))
                        Divider()
                    }
                    if let command = item.command {
                        Text(verbatim:"$ " + command).fontWeight(.medium)
                        Button("复制命令",systemImage:"doc.on.doc") { UIPasteboard.general.string = command }
                        Divider()
                    } else if item.title == "exec_command" {
                        Text("此记录未保存命令原文。").foregroundStyle(muted)
                        Divider()
                    }
                    ForEach(item.files) { file in
                        Text(verbatim:file.path + (file.uncounted == true ? "" : "  +\(file.additions) −\(file.deletions)"))
                    }
                    Text(verbatim:item.text)
                }.frame(maxWidth:.infinity,alignment:.leading).font(.callout.monospaced())
                    .textSelection(.enabled).padding()
            }.navigationTitle(item.title).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement:.cancellationAction) { Button("关闭") { dismiss() } }
                    ToolbarItem(placement:.primaryAction) {
                        Button("复制",systemImage:"doc.on.doc") { UIPasteboard.general.string = item.text }
                    }
                }
        }
    }
}
