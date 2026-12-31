import SwiftUI
import UIKit

struct ChatMarkdownView: View {
    let source: String
    @State private var selection: Target?
    @EnvironmentObject private var session: Session
    @State private var pendingURL: URL?

    private struct Target: Identifiable {
        let id = UUID()
        let raw: String
    }

    var body: some View {
        let blocks = ChatMarkdown.blocks(source)
        VStack(alignment:.leading,spacing:9) {
            ForEach(blocks.indices,id:\.self) { index in
                block(blocks[index])
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .sheet(item:$selection,onDismiss:{
            guard let url = pendingURL else { return }
            pendingURL = nil
            do { try session.openBrowser().navigate(url) }
            catch { session.error = error.localizedDescription }
        }) { target in
            ChatLinkPreview(raw:target.raw) { pendingURL = $0 }
        }
    }

    @ViewBuilder private func block(_ item:ChatMarkdown.Block) -> some View {
        switch item {
        case .paragraph(let text):
            inline(text)
        case .heading(let level,let text):
            inline(text).font(.system(size:level == 1 ? 21 : level == 2 ? 18 : 16,weight:.semibold))
                .padding(.top,3)
        case .list(let marker,let text,let indent):
            HStack(alignment:.firstTextBaseline,spacing:7) {
                Text(verbatim:marker).foregroundStyle(muted).monospacedDigit()
                inline(text)
            }.padding(.leading,CGFloat(indent)*5+3)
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
                    Text(verbatim:text).font(.system(size:13,design:.monospaced))
                        .lineSpacing(4).textSelection(.enabled).fixedSize().padding(12)
                }
            }.background(surface,in:RoundedRectangle(cornerRadius:11))
        case .table(let rows):
            ScrollView(.horizontal) {
                Grid(alignment:.topLeading,horizontalSpacing:0,verticalSpacing:0) {
                    ForEach(rows.indices,id:\.self) { row in
                        GridRow {
                            ForEach(rows[row].indices,id:\.self) { col in
                                inline(rows[row][col])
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

    private func inline(_ source:String) -> some View {
        let runs = ChatMarkdown.inline(source)
        var result = AttributedString()
        for (index,run) in runs.enumerated() {
            var value = AttributedString(run.text)
            if run.bold { value.inlinePresentationIntent = .stronglyEmphasized }
            if run.code {
                value.font = Font.system(size:13,weight:run.bold ? .bold : .regular,design:.monospaced)
                value.backgroundColor = surface
            }
            if run.link != nil {
                // Never hand the original destination to the system link detector.
                value.link = URL(string:"sauger-chat://link/\(index)")
                value.foregroundColor = Color.blue
            }
            result.append(value)
        }
        return Text(result).lineSpacing(5).textSelection(.enabled)
            .fixedSize(horizontal:false,vertical:true)
            .environment(\.openURL,OpenURLAction { url in
                guard url.scheme == "sauger-chat", let index = Int(url.lastPathComponent),
                      runs.indices.contains(index), let raw = runs[index].link else { return .discarded }
                selection = Target(raw:raw)
                return .handled
            })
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
