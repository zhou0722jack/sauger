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
                            CommandGroup(block:block,inspect:{ detail = $0 })
                        } else {
                            message(block)
                        }
                    }
                    if !app.live.isEmpty {
                        Text(verbatim:app.live).lineSpacing(5).textSelection(.enabled)
                    }
                    if app.busy {
                        HStack(spacing:8) {
                            if let start = app.thinkingSince {
                                Image(systemName:"brain")
                                Text("思考中")
                                Text(start,style:.timer).monospacedDigit()
                            } else if let command = app.runningCommand {
                                Image(systemName:"terminal")
                                Text(verbatim:command).lineLimit(1)
                            } else {
                                ProgressView().controlSize(.mini)
                                Text(app.compacting ? "正在压缩上下文…" : "正在处理…")
                            }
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
                blocks = TimelineBlock.group(app.entries)
                pending = TimelineBlock.pendingFiles(app.entries)
                if scroll { Task { @MainActor in reader.scrollTo("bottom",anchor:.bottom) } }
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
                Text(verbatim:entry.text).textSelection(.enabled).lineSpacing(5)
                    .frame(maxWidth:.infinity,alignment:.leading)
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

private struct CommandGroup: View {
    let block: TimelineBlock
    let inspect: (Entry) -> Void
    @State private var expanded = false

    var body: some View {
        let failed = block.failures
        let open = expanded
        VStack(alignment:.leading,spacing:5) {
            if let elapsed = block.elapsed, elapsed >= 1 {
                Text("已工作 " + Self.duration(elapsed)).font(.system(size:12.5))
                    .foregroundStyle(muted).padding(.bottom,3)
            }
            Button {
                withAnimation(.easeInOut(duration:0.14)) { expanded = !open }
            } label: {
                HStack(spacing:8) {
                    Image(systemName:failed > 0 ? "exclamationmark.circle" : block.commandCount == 0 && block.first.title == "思考摘要" ? "brain" : "terminal")
                        .foregroundStyle(failed > 0 ? .red : muted)
                    Text(summary).foregroundStyle(muted).lineLimit(1).truncationMode(.tail)
                    if failed > 0 { Text("·  失败 \(failed) 个").foregroundStyle(.red) }
                    Spacer()
                    Image(systemName:open ? "chevron.down" : "chevron.right").font(.system(size:10)).foregroundStyle(muted)
                }.frame(minHeight:24).contentShape(Rectangle())
            }.accessibilityValue(open ? "已展开" : "已折叠").accessibilityIdentifier("command-group")
            if open {
                LazyVStack(alignment:.leading,spacing:0) {
                    ForEach(block.entries) { item in
                        if item.title == "思考摘要" {
                            VStack(alignment:.leading,spacing:6) {
                                Label(reasoningTitle(item),systemImage:"brain")
                                    .foregroundStyle(muted)
                                Text((try? AttributedString(markdown:item.text,options:.init(interpretedSyntax:.inlineOnlyPreservingWhitespace))) ?? AttributedString(item.text))
                                    .font(.system(size:13.5)).lineSpacing(4)
                                    .foregroundStyle(.primary).textSelection(.enabled)
                                    .padding(.leading,20)
                            }
                            .padding(.vertical,7)
                            .frame(maxWidth:.infinity,alignment:.leading)
                        } else {
                            Button { inspect(item) } label: {
                                HStack(spacing:9) {
                                    Image(systemName:item.failed ? "exclamationmark.circle" : item.isCommand ? "terminal" : "pencil")
                                        .font(.system(size:11.5)).foregroundStyle(item.failed ? .red : muted)
                                    Text(verbatim:item.isCommand ? item.commandLabel : item.title + " · " + String(item.text.prefix(180)))
                                        .lineLimit(1).foregroundStyle(Color(white:0.345))
                                    Spacer(minLength:0)
                                    if item.failed { Text("失败").foregroundStyle(.red).fixedSize() }
                                }.frame(maxWidth:.infinity,minHeight:29,alignment:.leading)
                                    .contentShape(Rectangle())
                            }
                        }
                    }
                }.padding(.leading,16)
                    .overlay(alignment:.leading) { Rectangle().fill(Color.black.opacity(0.075)).frame(width:1) }
                    .padding(.leading,7)
            }
        }.font(.system(size:12.5)).buttonStyle(.plain)
    }

    private func reasoningTitle(_ item:Entry) -> String {
        guard let seconds = item.thinkingSeconds else { return "思考摘要" }
        return seconds < 1 ? "思考用时不足 1 秒" : "已思考 \(seconds) 秒"
    }

    private var summary: String {
        let count = block.commandCount
        let files = block.fileCount
        if files > 0 {
            return (count > 0 ? "已运行 \(count) 条命令并" : "") + "已编辑 \(files) 个文件"
        }
        if block.entries.count == 1 && block.first.command != nil { return block.first.commandLabel }
        if count == 0,block.first.title == "思考摘要" { return reasoningTitle(block.first) }
        if count == 0 { return block.first.isCommand ? "终端交互" : "文件操作" }
        return "已运行 \(count) 条命令"
    }

    private static func duration(_ elapsed:TimeInterval) -> String {
        let seconds = Int(elapsed)
        let h = seconds / 3600, m = seconds / 60 % 60
        return (h > 0 ? "\(h) 小时 " : "") + (m > 0 ? "\(m) 分 " : "") + "\(seconds % 60) 秒"
    }
}

private struct ToolOutput: View {
    let item: Entry
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:14) {
                    if let command = item.command {
                        Text(verbatim:"$ " + command).fontWeight(.medium)
                        Divider()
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
