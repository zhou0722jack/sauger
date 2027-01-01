import SwiftUI

struct ChatRewindView: View {
    @EnvironmentObject private var app: Session
    @Environment(\.dismiss) private var dismiss
    let request: ChatRewind
    @State private var restore = false
    @State private var loading = true
    @State private var preview: TurnUndo?
    @State private var conflicts = Set<String>()
    @State private var warning = ""
    @State private var failure = ""

    private var canRestore: Bool {
        preview?.snapshot.changes.isEmpty == false && conflicts.isEmpty && app.rewindFilesAllowed
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("回到这条消息之前") {
                    Text(verbatim:request.draft).lineLimit(5)
                    Text("将移除本会话从这里开始的 \(request.removedCount) 条记录，重置目标和计划内容，并将原消息放回输入框。不会自动发送。")
                    if request.legacy { Text("旧记录只能从可见消息重建上下文。").foregroundStyle(.secondary) }
                }
                Section {
                    Toggle("同时恢复工作区文件",isOn:$restore).disabled(!canRestore)
                        .accessibilityIdentifier("chat-rewind-files")
                    if loading { ProgressView("正在核对快照…") }
                    else if !warning.isEmpty { Text(warning).foregroundStyle(.secondary) }
                    else if !app.rewindFilesAllowed {
                        Text("只读会话或其他任务运行期间只能回退会话。").foregroundStyle(.secondary)
                    }
                    if !conflicts.isEmpty {
                        Text("下列文件有冲突，所有文件都将保留。").foregroundStyle(.red)
                    }
                } footer: {
                    Text("默认只回退会话。恢复文件会撤销所列改动，包括删除新增文件。Git 暂存区及提交保持不变。")
                }
                if let changes = preview?.snapshot.changes, !changes.isEmpty {
                    Section("文件恢复范围 · \(changes.count)") {
                        ForEach(changes,id:\.path) { change in
                            HStack {
                                Text(verbatim:change.path).font(.footnote.monospaced())
                                Spacer()
                                if conflicts.contains(change.path) {
                                    Text("已变化").foregroundStyle(.red)
                                } else {
                                    Text(change.before == nil ? "删除" : change.after == nil ? "还原删除" : "还原修改")
                                }
                            }
                        }
                    }
                }
                if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
                Button(restore ? "确认回退并恢复文件" : "仅回退会话",role:.destructive) {
                    do {
                        try app.rewind(request,files:restore ? preview : nil)
                        dismiss()
                    } catch {
                        failure = error.localizedDescription
                        restore = false
                    }
                }.disabled(restore && !canRestore).accessibilityIdentifier("chat-rewind-confirm")
            }
            .navigationTitle("回退并编辑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } } }
            .task {
                defer { loading = false }
                guard let root = app.folder else { warning = "项目不可用。"; return }
                do {
                    let input = request
                    let result = try await Task.detached(priority:.userInitiated) {
                        let plan = try input.previewFiles(root:root)
                        return (plan, try plan?.conflicts() ?? Set<String>())
                    }.value
                    guard !Task.isCancelled else { return }
                    (preview, conflicts) = result
                    if preview?.snapshot.changes.isEmpty != false { warning = "没有可恢复的文件变更。" }
                } catch { warning = error.localizedDescription }
            }
        }
    }
}
