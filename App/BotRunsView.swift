import SwiftUI

@MainActor
struct BotRunsView: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    @State private var runs = [BotRun]()
    @State private var objective = ""
    @State private var creating = false
    @State private var issue = ""

    var body: some View {
        List {
            if !issue.isEmpty { Text(issue).foregroundStyle(.red) }
            Section {
                Button("创建任务组",systemImage:"plus.circle") {
                    objective = ""
                    creating = true
                }.disabled(session.busy).accessibilityIdentifier("bot-run-new")
                ForEach(runs) { run in
                    NavigationLink {
                        RunDetailPage(bot:bot,session:session,run:run)
                    } label: {
                        VStack(alignment:.leading,spacing:6) {
                            Text(verbatim:run.objective).font(.headline).lineLimit(2)
                            RunSummary(run:run)
                            Text(run.updated,style:.relative).font(.caption).foregroundStyle(.secondary)
                        }.padding(.vertical,4)
                    }.accessibilityIdentifier("bot-run-" + run.id)
                }
            } header: { Text(bot.name) } footer: {
                Text("先创建任务组，再添加任务并勾选前置任务。彼此独立的任务可同时运行，前置任务全部成功后才会执行下一步。")
            }
            NavigationLink("任务决策") { BotGatesView(bot:bot,session:session) }
            NavigationLink("重试与清理") { BotRetriesView(bot:bot,session:session) }
        }
        .navigationTitle("任务编排").navigationBarTitleDisplayMode(.inline)
        .onAppear { refresh() }
        .refreshable { refresh() }
        .onChange(of:session.busy) { _,busy in if !busy { refresh() } }
        .alert("创建任务组",isPresented:$creating) {
            TextField("总体目标",text:$objective)
            Button("取消",role:.cancel) {}
            Button("创建") {
                do {
                    let scope = session.botWorkspaceScopeID(for: bot.id)
                    _ = try BotRuns().create(botID:bot.id,objective:objective,scopeProject:scope)
                    refresh()
                } catch { issue = error.localizedDescription }
            }.disabled(objective.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || session.busy)
        }
    }

    private func refresh() {
        do {
            runs = try BotRuns().list(botID:bot.id)
            issue = ""
        } catch { issue = error.localizedDescription }
    }
}

private struct RunSummary: View {
    let run: BotRun
    var body: some View {
        let done = run.jobs.filter { $0.status == .completed }.count
        let waiting = run.jobs.filter { $0.status == .blocked }.count
        let failed = run.jobs.filter { $0.status == .failed }.count
        if run.jobs.isEmpty {
            Text("尚未添加任务").font(.caption).foregroundStyle(.secondary)
        } else {
            ProgressView(value:Double(done),total:Double(run.jobs.count))
            HStack {
                Text("完成 \(done)/\(run.jobs.count)")
                Text("就绪 \(run.ready.count)")
                if waiting > 0 { Text("阻塞 \(waiting)").foregroundStyle(.orange) }
                if failed > 0 { Text("失败 \(failed)").foregroundStyle(.red) }
            }.font(.caption).foregroundStyle(.secondary)
        }
    }
}

@MainActor
struct RunDetailPage: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    @State var run: BotRun
    @State private var adding = false
    @State private var issue = ""

    var body: some View {
        List {
            Section {
                Text(verbatim:run.objective).font(.headline)
                if let scope = run.scopeProject {
                    LabeledContent("原任务范围", value: BotWorkspace.isStandaloneScopeID(scope) ? "Bot 独立工作空间" : scope)
                        .font(.caption)
                }
                RunSummary(run:run)
                if !issue.isEmpty { Text(issue).foregroundStyle(.red) }
                Button("添加任务",systemImage:"plus") { adding = true }
                    .disabled(session.busy).accessibilityIdentifier("bot-job-add")
                Button("运行任务组",systemImage:"play.fill") { startRun() }
                    .disabled(!bot.enabled || session.busy || run.ready.isEmpty ||
                              run.jobs.contains { $0.activeDispatchID != nil })
                    .accessibilityIdentifier("bot-run-start")
            } footer: {
                Text("启动后会回到会话。失败的任务会阻塞依赖它的任务，其他分支仍可继续。")
            }
            BotDeliveryBacklinks(session:session,source:.run(run.id))
            Section("任务 · \(run.jobs.count)") {
                ForEach(run.jobs) { job in
                    DisclosureGroup {
                        jobDetails(job)
                    } label: {
                        VStack(alignment:.leading,spacing:4) {
                            Text(verbatim:job.title).font(.body.weight(.medium))
                            Text(status(job)).font(.caption).foregroundStyle(.secondary)
                            if !job.dependencies.isEmpty {
                                let prior = run.jobs.filter { job.dependencies.contains($0.id) }
                                Text("依赖 " + prior.map(\.title).joined(separator:"、"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .accessibilityIdentifier("bot-job-" + job.id)
                }
            }
            if run.jobs.contains(where:{ $0.blockReason?.hasPrefix("gate:") == true }) {
                NavigationLink("处理待定决策") { BotGatesView(bot:bot,session:session) }
            }
            if run.jobs.contains(where:{ $0.status == .failed || $0.status == .dispatched }) {
                NavigationLink("检查失败与重试") { BotRetriesView(bot:bot,session:session) }
            }
        }
        .navigationTitle("任务组").navigationBarTitleDisplayMode(.inline)
        .onAppear { refresh() }
        .refreshable { refresh() }
        .onChange(of:session.busy) { _,busy in if !busy { refresh() } }
        .sheet(isPresented:$adding,onDismiss:refresh) { JobComposer(run:run) }
    }

    private func startRun() {
        do {
            guard try BotRuns().load(run.id) == run else {
                refresh()
                issue = "任务组有变化，已刷新。"
                return
            }
            session.startRun(run.id,bot:bot)
        } catch { issue = error.localizedDescription }
    }

    @ViewBuilder private func jobDetails(_ job: BotJob) -> some View {
        Text(verbatim:job.spec).textSelection(.enabled)
        if job.status == .ready || job.status == .pending {
            NavigationLink("添加决策") {
                BotGateCreateView(bot:bot,runID:run.id,jobID:job.id,onSave:refresh)
            }.disabled(session.busy)
        }
        ForEach(run.dispatches.filter { $0.jobID == job.id }.reversed()) { attempt in
            VStack(alignment:.leading,spacing:6) {
                Text("第 \(attempt.attempt) 次 · \(attempt.started.formatted())")
                    .font(.caption).foregroundStyle(.secondary)
                if let body = attempt.result {
                    Text(verbatim:body).font(.callout).textSelection(.enabled)
                } else { Text("执行中").font(.caption) }
            }
        }
    }

    private func status(_ job: BotJob) -> String {
        switch job.status {
        case .pending: return "等待前置任务"
        case .ready: return "就绪"
        case .dispatched: return "已派发"
        case .completed: return "已完成"
        case .cancelled: return "已取消"
        case .failed: return "失败"
        case .blocked:
            if let reason = job.blockReason { return reason.hasPrefix("gate:") ? "等待决策" : reason }
            return "前置任务受阻或未通过"
        }
    }

    private func refresh() {
        do {
            let latest = try BotRuns().load(run.id)
            guard latest.botID == bot.id else { throw Failure("此任务组不属于当前 Bot") }
            run = latest
            issue = ""
        } catch { issue = error.localizedDescription }
    }
}

@MainActor
private struct JobComposer: View {
    let run: BotRun
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var spec = ""
    @State private var dependencies = Set<String>()
    @State private var issue = ""
    var body: some View {
        NavigationStack {
            Form {
                Section("任务") {
                    TextField("任务名称",text:$title).accessibilityIdentifier("bot-job-title")
                    TextField("说明、范围和验收条件",text:$spec,axis:.vertical)
                        .lineLimit(3...10).accessibilityIdentifier("bot-job-spec")
                    if !issue.isEmpty { Text(issue).foregroundStyle(.red) }
                }
                Section {
                    ForEach(run.jobs) { job in
                        Toggle(isOn:Binding(get:{ dependencies.contains(job.id) },set:{ value in
                            if value { dependencies.insert(job.id) } else { dependencies.remove(job.id) }
                        })) {
                            Text(verbatim:job.title)
                        }.disabled(job.status == .cancelled)
                    }
                } header: { Text("前置任务") }
                  footer: { Text("不选前置任务时，可与其他已就绪任务并行执行。") }
            }
            .navigationTitle("添加任务").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) {
                    Button("添加") { create() }
                        .disabled(title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ||
                                  spec.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("bot-job-save")
                }
            }
        }
    }

    private func create() {
        do {
            let parents = run.jobs.map(\.id).filter(dependencies.contains)
            try BotRuns().update(run.id) { current in
                guard current.botID == run.botID else { throw Failure("此任务组已更换 Bot") }
                try current.add(BotJob(title:title,spec:spec,dependencies:parents))
            }
            dismiss()
        } catch { issue = error.localizedDescription }
    }
}
