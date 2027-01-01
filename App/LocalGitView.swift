import SwiftUI

private struct LocalGitSnapshot: Equatable {
    let state: String
    let branches: [String]
    let stashes: [String]
    let conflicts: [String]

    init(_ root: URL, author: GitAuthor) throws {
        func read(_ op: String) throws -> String {
            try GitOperations.run(root, op, "", author: author)
        }
        func lines(_ op: String) throws -> [String] {
            try read(op).split(separator: "\n").map(String.init)
        }
        state = try read("state").trimmingCharacters(in: .whitespacesAndNewlines)
        branches = try lines("branches")
        stashes = try lines("stash-list")
        conflicts = try lines("conflicts")
    }

    var current: String {
        branches.first(where: { $0.hasPrefix("* ") }).map { String($0.dropFirst(2)) } ?? "分离的 HEAD"
    }
}

private struct GitRequest: Identifiable {
    let id = UUID()
    let op: String
    let arg: String
    let title: String
    let detail: String
    let destructive: Bool
}

private struct ConflictFile: Identifiable {
    let id = UUID()
    let root: URL
    let path: String
}

@MainActor
struct LocalGitView: View {
    @ObservedObject var session: Session
    @State private var snapshot: LocalGitSnapshot?
    @State private var branchName = ""
    @State private var stashMessage = ""
    @State private var request: GitRequest?
    @State private var editor: ConflictFile?
    @State private var message = ""
    @State private var problem = ""
    @State private var running = false

    var body: some View {
        Form {
            if let root = session.folder {
                Section {
                    LabeledContent("项目", value: ProjectLayout.projectID(for: root))
                    BotDeliveryBacklinks(session:session,source:.project(ProjectLayout.projectID(for:root)))
                    if let snapshot {
                        LabeledContent("当前分支", value: snapshot.current)
                        if snapshot.current == "分离的 HEAD" {
                            Text("当前工作树处于分离 HEAD，提交暂不归属任何分支。可在下方创建新分支以长期保留提交。")
                                .font(.caption)
                                .foregroundStyle(muted)
                        }
                    }
                    if snapshot?.state == "other" {
                        Text("仓库有未完成的 Git 操作，请先在原工具中处理。").foregroundStyle(.orange)
                    }
                }
                if let snapshot {
                    conflictSection(snapshot, root: root)
                    if snapshot.state == "none" && snapshot.conflicts.isEmpty {
                        branchSection(snapshot)
                        stashSection(snapshot)
                    }
                }
            } else {
                Text("请先选择 Git 项目")
            }
        }
        .scrollContentBackground(.hidden).background(ink)
        .navigationTitle("本地 Git").navigationBarTitleDisplayMode(.inline)
        .autocorrectionDisabled().textInputAutocapitalization(.never)
        .disabled(session.busy || running)
        .interactiveDismissDisabled(running)
        .safeAreaInset(edge: .bottom) {
            if running {
                ProgressView("正在处理本地仓库…").padding()
                    .frame(maxWidth: .infinity).background(.regularMaterial)
            } else if !problem.isEmpty || !message.isEmpty {
                HStack(alignment: .top) {
                    Text(problem.isEmpty ? message : problem)
                        .foregroundStyle(problem.isEmpty ? mint : Color.orange)
                        .font(.callout).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("关闭提示", systemImage: "xmark") {
                        message = ""; problem = ""
                    }.labelStyle(.iconOnly)
                }.padding().background(.regularMaterial)
            }
        }
        .toolbar {
            Button("刷新", systemImage: "arrow.clockwise") { run() }
                .disabled(session.busy || running)
        }
        .onAppear { run() }
        .onChange(of: session.busy) { _, busy in
            if !busy && snapshot == nil && !running && problem.isEmpty { run() }
        }
        .alert(item: $request) { action in
            let confirm: Alert.Button = action.destructive
                ? .destructive(Text(action.title)) { run(action) }
                : .default(Text(action.title)) { run(action) }
            return Alert(title: Text(action.title), message: Text(action.detail),
                         primaryButton: confirm, secondaryButton: .cancel(Text("取消")))
        }
        .sheet(item: $editor) { file in
            ConflictEditor(file: file, session: session) {
                message = "已保存 \(file.path)，请检查后选择「标记为已解决」。"
            }
        }
    }

    private func branchSection(_ data: LocalGitSnapshot) -> some View {
        Section {
            HStack {
                TextField("新分支名称", text: $branchName)
                Button("创建") {
                    let name = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { return }
                    execute("create", name, "创建分支")
                }.buttonStyle(.borderless).disabled(branchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            ForEach(data.branches, id: \.self) { line in
                if line.hasPrefix("  ") {
                    let full = String(line.dropFirst(2))
                    let remote = full.hasPrefix("remotes/")
                    let name = remote ? String(full.dropFirst("remotes/".count)) : full
                    let target = remote ? "refs/" + full : "refs/heads/" + name
                    Menu {
                        if remote {
                            Button("创建跟踪分支并切换") {
                                execute("track", name, "跟踪远端分支")
                            }
                        } else {
                            Button("切换到该分支") {
                                execute("switch", name, "切换分支")
                            }
                        }
                        Button("合并到当前分支") {
                            execute("merge", target, "合并分支")
                        }
                        Button("将当前分支变基到这里") {
                            ask("rebase", target, "开始变基", "将 \(data.current) 的提交重放到 \(full) 上。此操作会重写提交历史。", destructive: true)
                        }
                        if !remote {
                            Button("删除已合并的分支", role: .destructive) {
                                ask("delete", name, "删除本地分支", "删除 \(name)，远端分支不受影响。", destructive: true)
                            }
                        }
                    } label: {
                        row(name, symbol: remote ? "icloud" : "arrow.triangle.branch")
                    }
                }
            }
        } header: { Text("分支") } footer: {
            Text("创建分支基于当前提交并保留当前分支；点分支可直接切换或合并，变基与删除本地分支仍需二次确认。远端分支来自上次获取的记录。")
        }
    }

    private func stashSection(_ data: LocalGitSnapshot) -> some View {
        Section {
            TextField("暂存说明（可选）", text: $stashMessage)
            Button("保存工作区到 Stash") {
                execute("stash-save", stashMessage, "保存工作区")
            }
            ForEach(data.stashes, id: \.self) { line in
                if let end = line.firstIndex(of: "}"), line.hasPrefix("stash@{"),
                   let index = Int(line[..<end].dropFirst("stash@{".count)) {
                    Menu {
                        Button("应用并保留记录") {
                            execute("stash-apply", String(index), "应用到当前工作区")
                        }
                        Button("应用并移除记录") {
                            ask("stash-pop", String(index), "成功应用后移除记录", line, destructive: true)
                        }
                        Button("删除记录", role: .destructive) {
                            ask("stash-drop", String(index), "永久删除暂存记录", line, destructive: true)
                        }
                    } label: { row(line, symbol: "archivebox") }
                }
            }
        } header: { Text("工作区暂存 · \(data.stashes.count)") } footer: {
            Text("保存工作区会记录已暂存、未暂存与未跟踪文件并清理工作区；移除或删除暂存记录仍需二次确认。创建暂存、合并提交和变基前，请在设置中保存本地 Git 姓名和邮箱。")
        }
    }

    @ViewBuilder
    private func conflictSection(_ data: LocalGitSnapshot, root: URL) -> some View {
        let rebasing = data.state == "rebase"
        if !data.conflicts.isEmpty {
            Section {
                ForEach(data.conflicts, id: \.self) { path in
                    Menu {
                        Button("编辑冲突文本") { editor = ConflictFile(root: root, path: path) }
                        Button("标记为已解决") {
                            execute("resolve-working", path, "使用工作区文件")
                        }
                        Button(rebasing ? "采用变基基底（ours）" : "采用当前版本（ours）") {
                            ask("resolve-ours", path, "采用 ours", "覆盖 \(path) 的工作区内容并标记为已解决。", destructive: true)
                        }
                        Button(rebasing ? "采用重放提交（theirs）" : "采用传入版本（theirs）") {
                            ask("resolve-theirs", path, "采用 theirs", "覆盖 \(path) 的工作区内容并标记为已解决。", destructive: true)
                        }
                        Button("删除并解决", role: .destructive) {
                            ask("resolve-delete", path, "删除文件并解决冲突", path, destructive: true)
                        }
                    } label: { row(path, symbol: "exclamationmark.triangle") }
                }
            } header: { Text("未解决的冲突 · \(data.conflicts.count)") } footer: {
                Text("点文件可手动编辑并直接标记为已解决；覆盖（ours/theirs）或删除文件仍需二次确认。")
            }
        }
        if rebasing || data.state == "merge" {
            let title = rebasing ? "变基" : "合并"
            Section("\(title)进行中") {
                Button("继续\(title)") {
                    execute(data.state + "-continue", "", "继续\(title)")
                }.disabled(!data.conflicts.isEmpty)
                Button("中止\(title)", role: .destructive) {
                    ask(data.state + "-abort", "", "中止\(title)", "还原到开始\(title)前的状态。已编辑的冲突内容可能丢失。", destructive: true)
                }
            }
        }
    }

    private func row(_ title: String, symbol: String) -> some View {
        HStack {
            Label(title, systemImage: symbol).multilineTextAlignment(.leading)
            Spacer()
            Image(systemName: "ellipsis.circle")
        }.contentShape(Rectangle())
    }

    private func execute(_ op: String, _ arg: String, _ title: String) {
        run(GitRequest(op: op, arg: arg, title: title, detail: "", destructive: false))
    }

    private func ask(_ op: String, _ arg: String, _ title: String, _ detail: String, destructive: Bool = false) {
        request = GitRequest(op: op, arg: arg, title: title, detail: detail, destructive: destructive)
    }

    private func run(_ action: GitRequest? = nil) {
        guard let root = session.folder, !session.busy, !running else { return }
        let author = session.author
        let expected = snapshot
        running = true
        message = ""
        problem = ""
        session.task = Task {
            defer { running = false; session.task = nil }
            if let action {
                do {
                    let output = try await Task.detached(priority: .userInitiated) {
                        try GitOperations.withLock {
                            // A stash number can refer to another entry after a concurrent save or drop.
                            guard try LocalGitSnapshot(root, author: author) == expected else {
                                throw Failure("仓库状态已变化，请核对最新列表后重试。")
                            }
                            return try GitOperations.run(root, action.op, action.arg, author: author)
                        }
                    }.value
                    message = output.isEmpty ? "\(action.title)完成" : output
                    if action.op == "create" { branchName = "" }
                    if action.op == "stash-save" { stashMessage = "" }
                } catch { problem = error.localizedDescription }
                // Merge and stash can leave conflicts even when the action failed.
                if session.folder == root {
                    session.changes = (try? await RepositoryReport.read(root, includeDiff: true)) ?? ""
                }
            }
            do {
                snapshot = try await Task.detached(priority: .userInitiated) {
                    try GitOperations.withLock { try LocalGitSnapshot(root, author: author) }
                }.value
            } catch {
                snapshot = nil
                problem = [problem, error.localizedDescription].filter { !$0.isEmpty }.joined(separator: "\n")
            }
        }
    }
}

@MainActor
private struct ConflictEditor: View {
    let file: ConflictFile
    @ObservedObject var session: Session
    let didSave: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var original: String?
    @State private var text = ""
    @State private var problem = ""
    @State private var discard = false

    private var changed: Bool { original.map { !$0.utf8.elementsEqual(text.utf8) } ?? false }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading) {
                Text(file.path).font(.footnote).foregroundStyle(.secondary)
                if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
                if original != nil {
                    TextEditor(text: $text)
                        .font(.body.monospaced()).autocorrectionDisabled().textInputAutocapitalization(.never)
                    Text("仅保存工作区文本，仍需手动标记为已解决。").font(.footnote)
                }
                Spacer(minLength: 0)
            }
            .padding().navigationTitle("编辑冲突").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { if changed { discard = true } else { dismiss() } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }.disabled(!changed || session.busy)
                }
            }
            .alert("放弃未保存的编辑？", isPresented: $discard) {
                Button("放弃", role: .destructive) { dismiss() }
                Button("继续编辑", role: .cancel) {}
            }
            .task {
                do {
                    text = try Workspace(file.root).read(file.path)
                    original = text
                } catch { problem = error.localizedDescription }
            }
        }.interactiveDismissDisabled(changed)
    }

    private func save() {
        guard let original, session.folder == file.root, !session.busy else { return }
        guard text.utf8.count <= 1_048_576, !text.contains("\0") else {
            problem = "仅支持 1 MiB 以内的 UTF-8 文本。"
            return
        }
        do {
            try GitOperations.withLock {
                let paths = try GitOperations.run(file.root, "conflicts", "", author: session.author)
                guard paths.split(separator: "\n").contains(where: { $0.utf8.elementsEqual(file.path.utf8) })
                else { throw Failure("该文件的冲突状态已变化，请刷新列表。") }
                try Workspace(file.root).commit([.init(path: file.path, before: original, after: text)])
            }
            didSave()
            dismiss()
            session.local("git")
        } catch { problem = error.localizedDescription }
    }
}
