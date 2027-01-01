import SwiftUI

struct ChangedFilesCard: View {
    let files: [PatchSummary]
    let snapshotID: String?
    @State private var expanded = true
    @State private var selected: PatchSummary?

    var body: some View {
        VStack(spacing:0) {
            Button {
                withAnimation(.easeInOut(duration:0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing:8) {
                    Text("\(files.count) 个已更改的文件").fontWeight(.medium)
                    Counts(added:files.reduce(0) { $0 + $1.additions },
                           deleted:files.reduce(0) { $0 + $1.deletions })
                    Spacer()
                    Image(systemName:expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size:10,weight:.medium)).foregroundStyle(muted)
                }.padding(.horizontal,12).frame(maxWidth:.infinity,minHeight:44,alignment:.leading).contentShape(Rectangle())
            }.accessibilityIdentifier("changed-files")
                .accessibilityValue(expanded ? "已展开" : "已折叠")
            if expanded {
                Divider().opacity(0.65)
                LazyVStack(spacing:0) {
                    ForEach(files) { file in
                        Button { selected = file } label: {
                            HStack(spacing:7) {
                                let path = file.path as NSString
                                Text(verbatim:path.lastPathComponent)
                                    .lineLimit(1).truncationMode(.middle).layoutPriority(1)
                                Text(verbatim:path.deletingLastPathComponent.isEmpty ? "./" : path.deletingLastPathComponent + "/")
                                    .foregroundStyle(muted).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength:2)
                                if file.uncounted == true || (file.additions == 0 && file.deletions == 0) {
                                    Text(file.kind ?? "修改").foregroundStyle(muted)
                                } else {
                                    Counts(added:file.additions,deleted:file.deletions)
                                }
                                Image(systemName:"chevron.right").font(.system(size:10)).foregroundStyle(muted)
                            }.padding(.horizontal,12).frame(maxWidth:.infinity,minHeight:44,alignment:.leading).contentShape(Rectangle())
                        }.accessibilityIdentifier("change-" + file.path)
                    }
                }.padding(.vertical,4)
            }
        }
        .font(.system(size:12.5)).buttonStyle(.plain)
        .background(.white,in:RoundedRectangle(cornerRadius:15,style:.continuous))
        .overlay(RoundedRectangle(cornerRadius:15,style:.continuous).stroke(Color.black.opacity(0.09),lineWidth:1))
        .sheet(item:$selected) { file in
            FileChangeDetails(file:file,snapshotID:snapshotID)
        }
    }
}

private struct Counts: View {
    let added: Int
    let deleted: Int
    var body: some View {
        HStack(spacing:5) {
            if added > 0 { Text("+\(added)").foregroundStyle(Color(red:0.36,green:0.52,blue:0.14)) }
            if deleted > 0 { Text("−\(deleted)").foregroundStyle(Color(red:0.78,green:0.20,blue:0.18)) }
        }.monospacedDigit().fixedSize()
    }
}

private struct FileChangeDetails: View {
    @EnvironmentObject private var app: Session
    @Environment(\.dismiss) private var dismiss
    let file: PatchSummary
    let snapshotID: String?
    @State private var lines: LineEdits?
    @State private var snapshotRoot: URL?
    @State private var annotate = false
    @State private var notice = ""

    var body: some View {
        NavigationStack {
            VStack(alignment:.leading,spacing:10) {
                HStack {
                    Text(verbatim:file.path).font(.callout).textSelection(.enabled)
                    Spacer()
                    Counts(added:file.additions,deleted:file.deletions)
                }.padding(.horizontal)
                Divider()
                if let lines {
                    if lines.removals.isEmpty && lines.insertions.isEmpty {
                        Text("没有可显示的行差异，可能仅修改了权限或换行。").foregroundStyle(muted).padding()
                    } else {
                        ScrollView {
                            LazyVStack(alignment:.leading,spacing:0) {
                                changedLines(lines.before,indices:lines.removals,removed:true)
                                changedLines(lines.after,indices:lines.insertions,removed:false)
                            }
                        }
                    }
                } else if !notice.isEmpty {
                    Text(notice).foregroundStyle(muted).padding()
                } else { ProgressView().frame(maxWidth:.infinity) }
                Spacer(minLength:0)
            }.navigationTitle(file.kind ?? "文件变更").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement:.cancellationAction) { Button("关闭") { dismiss() } }
                    ToolbarItem(placement:.topBarTrailing) {
                        if lines != nil, app.currentBot == nil, app.workerChat == nil {
                            Button("批注") { annotate = true }
                                .disabled(snapshotRoot != app.activeBoundProjectURL)
                                .accessibilityIdentifier("snapshot-review")
                        }
                    }
                    ToolbarItem(placement:.primaryAction) {
                        Button("查看 Git") { dismiss(); app.tab = 2; app.local("git") }
                            .disabled(app.busy || app.activeBoundProjectURL == nil)
                    }
                }
        }
        .sheet(isPresented: $annotate, onDismiss: { if app.busy { dismiss() } }) {
            if let lines, let snapshotID, let snapshotRoot {
                GitDiffView(report: "", root: snapshotRoot,
                            snapshot: SideBySideDiff(snapshotID: snapshotID, path: file.path, edits: lines))
            }
        }
        .task {
            guard let snapshotID, let root = app.activeWorkspaceRoot, let conversation = app.currentID else {
                notice = "这里显示已应用的补丁统计。完整行差异需要本轮快照完成。"
                return
            }
            let path = file.path
            do {
                let diff = try await Task.detached(priority:.userInitiated) {
                    let saved = try TurnSnapshot.fileChange(root:root,conversation:conversation,
                                                            snapshotID:snapshotID,path:path)
                    guard let saved else { throw Failure("此轮快照已撤销或过期，保留文件变更记录。") }
                    return LineEdits(saved)
                }.value
                guard !Task.isCancelled, app.activeWorkspaceRoot == root, app.currentID == conversation else { return }
                if let diff { snapshotRoot = root; lines = diff }
                else { notice = "文件为二进制或差异过大，无法显示逐行内容。" }
            } catch { notice = error.localizedDescription }
        }
    }

    private func changedLines(_ text:[String],indices:Set<Int>,removed:Bool) -> some View {
        ForEach(indices.sorted(),id:\.self) { index in
            HStack(alignment:.top,spacing:9) {
                Text("\(index+1)").frame(minWidth:34,alignment:.trailing).foregroundStyle(muted)
                Text(removed ? "−" : "+").foregroundStyle(removed ? Color.red : mint)
                Text(verbatim:text[index]).textSelection(.enabled)
            }.font(.system(.caption,design:.monospaced)).padding(.vertical,4).padding(.horizontal,6)
                .frame(maxWidth:.infinity,alignment:.leading)
                .background((removed ? Color.red : Color.green).opacity(0.09))
        }
    }
}
