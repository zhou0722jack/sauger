import SwiftUI

@MainActor
struct TurnUndoView: View {
    @ObservedObject var session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var plan: TurnUndo?
    @State private var blocked = Set<String>()
    @State private var message = ""
    @State private var loading = false
    @State private var applying = false
    @State private var confirm = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("工作空间", value: session.activeWorkspaceTitle)
                    LabeledContent("会话", value: session.currentTitle)
                    if let plan {
                        LabeledContent("快照时间", value: plan.snapshot.created.formatted(date: .abbreviated, time: .shortened))
                    }
                } footer: {
                    Text("仅恢复此会话最近一次有文件改动的工作区快照。该轮期间其他来源的改动也可能包含在内。Git 分支、暂存区、提交、空目录和对话记录保持不变。")
                }
                if !message.isEmpty { Text(message).foregroundStyle(.orange).textSelection(.enabled) }
                if loading {
                    ProgressView("正在核对项目文件…")
                } else if let plan {
                    if !blocked.isEmpty {
                        Label("有 \(blocked.count) 个文件在该轮结束后发生变化或无法读取。为保护后续编辑，已暂停整轮撤销。", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    Section("撤销将影响 \(plan.snapshot.changes.count) 个文件") {
                        ForEach(plan.snapshot.changes, id: \.path) { edit in
                            HStack {
                                Text(edit.path).font(.callout.monospaced()).textSelection(.enabled)
                                Spacer()
                                if blocked.contains(edit.path) {
                                    Text("冲突").foregroundStyle(.orange)
                                } else if edit.before == nil {
                                    Text("移除新增").foregroundStyle(.red)
                                } else {
                                    Text(edit.after == nil ? "找回删除" : "还原修改").foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } else if message.isEmpty {
                    ContentUnavailableView("暂无可撤销的改动", systemImage: "arrow.uturn.backward",
                                           description: Text("当前会话尚无可恢复的文件快照。"))
                }
            }
            .navigationTitle("撤销 AI 修改")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.disabled(applying).accessibilityIdentifier("turn-undo-close")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("刷新", systemImage: "arrow.clockwise") { Task { await load() } }
                        .disabled(loading || session.busy)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let plan {
                    Button(role: .destructive) { confirm = true } label: {
                        Label(applying ? "正在还原…" : "撤销本轮文件修改", systemImage: "arrow.uturn.backward")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(session.busy || loading || !blocked.isEmpty || !isCurrent(plan))
                    .accessibilityIdentifier("turn-undo-apply")
                    .padding().background(.regularMaterial)
                    .alert("确认撤销这轮文件修改？", isPresented: $confirm) {
                        Button("取消", role: .cancel) {}
                        Button("确认撤销", role: .destructive) { apply(plan) }
                    } message: {
                        Text("将按清单恢复 \(plan.snapshot.changes.count) 个文件，包含删除本轮新增文件。操作成功后会移除此快照。")
                    }
                }
            }
        }
        .interactiveDismissDisabled(applying)
        .task { await load() }
    }

    private func isCurrent(_ plan: TurnUndo) -> Bool {
        session.activeWorkspaceRoot == plan.root && session.currentID == plan.conversation
    }

    private func load() async {
        guard !loading, !session.busy else { return }
        loading = true
        defer { loading = false }
        plan = nil
        message = ""
        blocked = []
        guard let root = session.activeWorkspaceRoot, let id = session.currentID else {
            message = "请先选择可用工作空间与会话。"
            return
        }
        let mode = session.activeWorkspaceMode
        do {
            let (preview, conflicts) = try await Task.detached(priority: .userInitiated) {
                let item = try TurnUndo.latest(root: root, conversation: id, mode: mode)
                return (item, try item?.conflicts() ?? Set<String>())
            }.value
            guard !Task.isCancelled, session.activeWorkspaceRoot == root, session.currentID == id else { return }
            plan = preview
            blocked = conflicts
        } catch { message = error.localizedDescription }
    }

    private func apply(_ preview: TurnUndo) {
        guard !session.busy, isCurrent(preview), !loading, blocked.isEmpty else { return }
        applying = true
        session.task = Task {
            defer { session.task = nil; applying = false }
            do {
                let operation = Task.detached(priority: .userInitiated) { try preview.apply() }
                try await withTaskCancellationHandler {
                    try await operation.value
                } onCancel: { operation.cancel() }
                if isCurrent(preview) {
                    session.noteUndo()
                    session.changes = (try? await RepositoryReport.read(preview.root, includeDiff: true)) ?? ""
                }
                dismiss()
            } catch {
                message = error is CancellationError ? "已停止撤销。" : error.localizedDescription
                plan = nil
                message += " 请刷新后重新核对。"
            }
        }
    }
}
