import SwiftUI

@MainActor
final class DiffReviewPanel: ObservableObject {
    private var store: DiffReviewStore?
    private var chat: String?
    private var endpoint = ""
    @Published private(set) var review = DiffReview()
    @Published var issue: String?
    @Published var model = ""
    @Published var choices = [String]()
    var ready: Bool { store != nil }

    func open(_ app: Session, root: URL?) {
        guard let root, root == app.activeBoundProjectURL else {
            issue = "工作树已变化，无法读取批注"
            return
        }
        do {
            let data = try DiffReviewStore(root: root)
            review = try data.load()
            store = data
            chat = app.currentID
            endpoint = app.chatEndpoint
            model = app.activeModel
            choices = Array(Set(app.catalogModelChoices(forChat:true).map(\.id) + [model])).filter { !$0.isEmpty }.sorted()
        } catch { issue = error.localizedDescription }
    }

    func change(_ edit: (inout DiffReview) throws -> Void) throws {
        guard let store else { throw Failure("无法读取批注") }
        review = try store.save(review, change: edit)
    }

    func send(_ app: Session) throws {
        guard let store, let chat, app.chatEndpoint == endpoint else { throw Failure("会话已变化，请重新打开差异") }
        try store.verify(review)
        try app.sendDiffReview(review, model: model, chat: chat, root: store.root)
        do { try change { $0.recordSubmission(model: model) } }
        catch { app.error = "返修已发起，但未能记录发送状态。\(error.localizedDescription)" }
    }
}

struct DiffCommentDraft: Identifiable {
    let id = UUID()
    let file: SideBySideDiff.File?
    let side: DiffReview.Side
    let row: Int
    let original: DiffReview.Note?

    init(file: SideBySideDiff.File, side: DiffReview.Side, row: Int) {
        self.file = file
        self.side = side
        self.row = row
        original = nil
    }

    init(_ note: DiffReview.Note) {
        file = nil
        side = note.anchor.side
        row = 0
        original = note
    }
}

struct DiffCommentEditor: View {
    @ObservedObject var panel: DiffReviewPanel
    let draft: DiffCommentDraft
    @State private var count = 1
    @State private var text = ""
    @State private var issue = ""
    @Environment(\.dismiss) private var dismiss

    private var anchor: DiffReview.Anchor? {
        if let note = draft.original { return note.anchor }
        guard let file = draft.file else { return nil }
        return try? DiffReview.Anchor(file: file, side: draft.side, row: draft.row, count: count)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let anchor {
                    Section {
                        Text(verbatim: anchor.location).font(.subheadline.bold())
                        if let file = draft.file {
                            let lines = draft.side.selection(in: file, from: draft.row)
                            Picker("批注至", selection: $count) {
                                ForEach(lines.indices, id: \.self) { i in
                                    Text("第 \(lines[i].number) 行").tag(i + 1)
                                }
                            }
                            .disabled(lines.count < 2)
                            .accessibilityIdentifier("git-comment-end")
                        }
                        Text(verbatim: anchor.lines.joined(separator: "\n"))
                            .font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                Section("修改要求") {
                    TextField("描述需要修改的地方", text: $text, axis: .vertical)
                        .lineLimit(3...12).accessibilityIdentifier("git-comment-text")
                    if !issue.isEmpty { Text(verbatim: issue).foregroundStyle(.red) }
                }
            }
            .navigationTitle(draft.original == nil ? "添加批注" : "跟进批注")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        guard let anchor else { return }
                        do {
                            try panel.change { try $0.save(text, at: anchor, editing: draft.original?.id) }
                            dismiss()
                        } catch { issue = error.localizedDescription }
                    }.disabled(anchor == nil || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { text = draft.original?.text ?? "" }
        }
    }
}

struct DiffReviewList: View {
    @ObservedObject var panel: DiffReviewPanel
    let diff: SideBySideDiff
    let jump: (Int, Int) -> Void
    let sent: () -> Void
    @EnvironmentObject private var app: Session
    @Environment(\.dismiss) private var dismiss
    @State private var edit: DiffCommentDraft?
    @State private var issue: String?
    @State private var confirm = false

    var body: some View {
        NavigationStack {
            List {
                let pending = panel.review.pending
                let planningNotice = DiffReview.planningNotice(for: app.outbox)
                Section {
                    Picker("本次模型", selection: $panel.model) {
                        if panel.model.isEmpty { Text("请选择").tag("") }
                        ForEach(panel.choices, id: \.self) { Text(verbatim: $0).tag($0) }
                    }
                    Button("发送 \(pending.count) 条待解决批注返修", systemImage: "paperplane") { confirm = true }
                        .disabled(planningNotice != nil || pending.isEmpty || app.busy || panel.model.isEmpty ||
                                  app.currentBot != nil || app.workerChat != nil)
                        .accessibilityIdentifier("git-review-send")
                } footer: {
                    if app.currentBot != nil || app.workerChat != nil {
                        Text("请在本工作树的普通聊天中发起返修。")
                    } else if let planningNotice {
                        Text(verbatim: planningNotice)
                    } else {
                        Text("发送后保留批注。检查最新差异后，请逐条标记解决。")
                    }
                }
                Section("待解决 · \(pending.count)") {
                    if pending.isEmpty {
                        Text("点按差异中的彩色行号添加批注。").foregroundStyle(.secondary)
                    }
                    ForEach(pending) { note in row(note) }
                }
                let resolved = panel.review.notes.filter(\.resolved)
                if !resolved.isEmpty {
                    Section("已解决 · \(resolved.count)") {
                        ForEach(resolved) { note in row(note) }
                    }
                }
            }
            .navigationTitle("代码批注").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .sheet(item: $edit) { DiffCommentEditor(panel: panel, draft: $0) }
            .confirmationDialog("将全部待解决批注、位置和原始选段发送至当前会话的 \(panel.model)？",
                                isPresented: $confirm, titleVisibility: .visible) {
                Button("确认发送") {
                    do {
                        try panel.send(app)
                        sent()
                        dismiss()
                    } catch { issue = error.localizedDescription }
                }
            }
            .alert("未能完成操作", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
                Button("知道了") { issue = nil }
            } message: { Text(verbatim: issue ?? "") }
        }
    }

    private func row(_ note: DiffReview.Note) -> some View {
        let file = diff.files.first(where: note.anchor.matches)
        let position = file.flatMap { note.anchor.position(in: $0) }
        return VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: note.anchor.location).font(.caption.weight(.semibold))
            Text(verbatim: note.text).textSelection(.enabled)
            DisclosureGroup("原始选段") {
                Text(verbatim: note.anchor.lines.joined(separator: "\n"))
                    .font(.caption.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.font(.footnote)
            if position?.current != true {
                Text("原位置已变化或不在当前差异内").font(.caption).foregroundStyle(.orange)
            }
            if let model = note.lastModel {
                Text("上次发起返修 · \(model)").font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 16) {
                if let file, let position {
                    Button(position.current ? "定位" : "查看附近") { jump(file.id, position.row); dismiss() }
                }
                Button("跟进") { edit = DiffCommentDraft(note) }
                Spacer(minLength: 0)
                Button(note.resolved ? "重新打开" : "标记解决") {
                    do { try panel.change { $0.toggle(note.id) } }
                    catch { issue = error.localizedDescription }
                }
            }.font(.subheadline).buttonStyle(.borderless)
        }.padding(.vertical, 5)
    }
}
