import SwiftUI

struct GitHubActionsView: View {
    let repository: String
    @State private var workflows = [GitHubActions.Workflow]()
    @State private var runs = [GitHubActions.Run]()
    @State private var filter: Int?
    @State private var page = 1
    @State private var loading = false
    @State private var error: String?
    @State private var notice: String?
    @State private var dispatch: GitHubActions.Workflow?

    var body: some View {
        List {
            Section {
                Picker("工作流", selection: $filter) {
                    Text("全部").tag(Int?.none)
                    ForEach(workflows) { item in
                        Text(item.name).tag(Optional(item.id))
                    }
                }
                if let current = workflows.first(where: { $0.id == filter }) {
                    Text(current.path).font(.caption.monospaced()).foregroundStyle(.secondary)
                    Button("手动运行", systemImage: "play.fill") { dispatch = current }
                        .disabled(current.state != "active")
                }
            } header: {
                Text(repository)
            } footer: {
                Text("选择工作流可手动运行。仅支持已启用 workflow_dispatch 的工作流。")
            }
            .disabled(loading)
            if let notice { Text(notice).foregroundStyle(.secondary) }
            if let error { Text(error).foregroundStyle(.orange) }
            Section("运行记录") {
                if loading { ProgressView() }
                if runs.isEmpty && !loading && error == nil { Text("此页暂无运行记录") }
                ForEach(runs) { run in
                    NavigationLink {
                        ActionRunDetail(repository: repository, run: run)
                    } label: { ActionRunRow(run: run) }
                }
                if page > 1 || runs.count == GitHubActions.pageSize {
                    HStack {
                        Button("上一页") { page -= 1 }.disabled(page == 1)
                        Spacer()
                        Text("第 \(page) 页").foregroundStyle(.secondary)
                        Spacer()
                        Button("下一页") { page += 1 }.disabled(runs.count < GitHubActions.pageSize)
                    }.buttonStyle(.borderless).disabled(loading)
                }
            }
        }
        .navigationTitle("GitHub Actions")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("刷新", systemImage: "arrow.clockwise") { Task { await reload() } }.disabled(loading)
        }
        .task { await reload() }
        .refreshable { await reload() }
        .onChange(of: filter) {
            if page != 1 { page = 1 } else { Task { await reload() } }
        }
        .onChange(of: page) { Task { await reload() } }
        .sheet(item: $dispatch) { workflow in
            ActionDispatch(repository: repository, workflow: workflow) {
                notice = "已提交运行请求。若暂未出现新记录，请稍后刷新。"
                if page != 1 { page = 1 } else { Task { await reload() } }
            }
        }
    }

    @MainActor private func reload() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        error = nil
        runs = []
        do {
            let api = try GitHubActions(repository: repository, token: GitHubAccount.token())
            workflows = try await api.workflows()
            if !workflows.contains(where: { $0.id == filter }) { filter = nil }
            runs = try await api.runs(workflow: filter, page: page)
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

private struct ActionDispatch: View {
    let repository: String
    let workflow: GitHubActions.Workflow
    let submitted: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var ref = ""
    @State private var inputs = ""
    @State private var sending = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(repository)
                    Text(workflow.path).font(.caption.monospaced())
                    TextField("分支或标签", text: $ref)
                    TextField("输入参数（可选 JSON）", text: $inputs, axis: .vertical)
                        .lineLimit(2...10).font(.body.monospaced())
                } footer: {
                    Text("无输入参数时请留空。参数可能出现在日志中，请勿填写密钥。运行可能消耗 GitHub Actions 额度。")
                }
                .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(sending)
                if let error { Text(error).foregroundStyle(.orange) }
                if sending { ProgressView() }
            }
            .navigationTitle(workflow.name).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.disabled(sending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确认运行") { Task { await submit() } }
                        .disabled(sending || ref.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }.interactiveDismissDisabled(sending)
    }

    @MainActor private func submit() async {
        guard !sending else { return }
        sending = true
        error = nil
        do {
            let api = try GitHubActions(repository: repository, token: GitHubAccount.token())
            try await api.dispatch(workflow: workflow.id, ref: ref, inputs: inputs)
            submitted()
            dismiss()
        } catch {
            sending = false
            self.error = error.localizedDescription
        }
    }
}

private struct ActionRunRow: View {
    let run: GitHubActions.Run
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("\(run.name ?? "工作流") #\(run.runNumber)").font(.headline)
            if let title = run.displayTitle { Text(title).lineLimit(2) }
            Text("\(run.headBranch ?? run.event) · \(run.headSha.prefix(7))")
                .font(.caption.monospaced()).foregroundStyle(.secondary)
            HStack {
                ActionStatus(value: run.conclusion ?? run.status)
                Spacer()
                if let date = try? Date(run.createdAt, strategy: .iso8601) {
                    Text(date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                }
            }.font(.caption)
        }
    }
}

private struct ActionStatus: View {
    let value: String
    var body: some View {
        switch value {
        case "success": Label("成功", systemImage: "checkmark.circle").foregroundStyle(.green)
        case "failure": Label("失败", systemImage: "xmark.circle").foregroundStyle(.red)
        case "in_progress": Label("运行中", systemImage: "play.circle").foregroundStyle(.blue)
        case "queued": Label("排队中", systemImage: "clock").foregroundStyle(.orange)
        case "cancelled": Label("已取消", systemImage: "nosign").foregroundStyle(.secondary)
        case "skipped": Label("已跳过", systemImage: "arrow.right.circle").foregroundStyle(.secondary)
        default: Text(value).foregroundStyle(.secondary)
        }
    }
}

private struct ActionRunDetail: View {
    let repository: String
    @State var run: GitHubActions.Run
    @State private var jobs = [GitHubActions.Job]()
    @State private var artifacts = [GitHubActions.Artifact]()
    @State private var loading = false
    @State private var error: String?
    @State private var notice: String?
    @State private var confirmCancel = false
    private var completed: Bool { run.status == "completed" }

    var body: some View {
        List {
            Section {
                ActionRunRow(run: run)
                if let url = URL(string: "https://github.com/\(repository)/actions/runs/\(run.id)") {
                    Link("在 GitHub 查看", destination: url)
                }
                if completed {
                    Button("重新运行") {
                        trigger(.rerun)
                    }
                    .disabled(loading)
                    .accessibilityIdentifier("action-run-rerun")
                } else {
                    Button("取消运行", role: .destructive) { confirmCancel = true }
                        .disabled(loading)
                        .accessibilityIdentifier("action-run-cancel")
                        .confirmationDialog("取消运行 #\(run.runNumber)？", isPresented: $confirmCancel, titleVisibility: .visible) {
                            Button("取消运行", role: .destructive) {
                                trigger(.cancel)
                            }
                        } message: { Text("\(repository) · \(run.name ?? "工作流")") }
                }
            } footer: {
                if completed {
                    Text("重新运行将在 \(repository) 再次触发 #\(run.runNumber)（\(run.name ?? "工作流")），可能消耗 GitHub Actions 额度。")
                } else {
                    Text("取消运行会中止远端正在进行的 #\(run.runNumber) 任务。")
                }
            }
            if loading { ProgressView() }
            if let notice { Text(notice).foregroundStyle(.secondary) }
            if let error { Text(error).foregroundStyle(.orange) }
            Section("构建产物") {
                if artifacts.isEmpty && !loading { Text("暂无可下载的产物").foregroundStyle(.secondary) }
                ForEach(artifacts) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        if item.expired {
                            Text("\(item.name) · 已过期").foregroundStyle(.secondary)
                        } else {
                            Text(item.name).font(.headline)
                            ActionArtifactButton(repository: repository, id: item.id, name: item.name, digest: item.digest)
                        }
                        Text(ByteCountFormatter.string(fromByteCount: Int64(item.sizeInBytes), countStyle: .file))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            ForEach(jobs) { job in
                Section {
                    ActionStatus(value: job.conclusion ?? job.status)
                    ForEach(job.steps ?? [], id: \.number) { step in
                        HStack {
                            Text(step.name)
                            Spacer()
                            ActionStatus(value: step.conclusion ?? step.status)
                        }.font(.caption)
                    }
                    ActionLogButton(repository: repository, jobID: job.id)
                } header: { Text(job.name) }
            }
        }
        .navigationTitle("运行 #\(run.runNumber)").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("刷新", systemImage: "arrow.clockwise") { Task { await reload() } }.disabled(loading)
        }
        .task { await reload() }
        .refreshable { await reload() }
    }

    @MainActor private func trigger(_ operation: GitHubActions.Operation) {
        guard !loading else { return }
        loading = true
        Task { await reload(operation, alreadyLocked: true) }
    }

    @MainActor private func reload(_ operation: GitHubActions.Operation? = nil, alreadyLocked: Bool = false) async {
        if !alreadyLocked {
            guard !loading else { return }
            loading = true
        }
        defer { loading = false }
        error = nil
        notice = nil
        do {
            let api = try GitHubActions(repository: repository, token: GitHubAccount.token())
            if let operation {
                try await api.perform(operation, run: run.id)
                notice = "请求已提交，状态更新可能稍有延迟。"
            }
            run = try await api.run(run.id)
            jobs = try await api.jobs(run.id)
            artifacts = try await api.artifacts(run.id)
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}
