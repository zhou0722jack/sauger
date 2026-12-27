import SwiftUI

@MainActor
struct BotRetriesView: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    @State private var failed = [BotRetries.Plan]()
    @State private var finished = [BotRun]()
    @State private var workers = [BotWorker]()
    @State private var reviewing: BotRetries.Plan?
    @State private var removal: Removal?
    @State private var problem = ""
    @State private var notice = ""

    private var service: BotRetries { BotRetries(botID:bot.id) }
    private var resolution: BotWorkspaceResolution { session.resolveBotWorkspace(for: bot.id) }
    private var project: String { resolution.scopeProjectID ?? "" }

    private enum Removal: Identifiable {
        case run(BotRun), worker(BotWorker)
        var id: String {
            switch self {
            case .run(let run): return "run-" + run.id
            case .worker(let worker): return "worker-" + worker.id
            }
        }
        var detail: String {
            switch self {
            case .run(let run):
                return "「\(run.objective)」\n删除本机的 \(run.jobs.count) 项任务、\(run.dispatches.count) 次派发和关联的决策历史。"
            case .worker(let worker):
                return "「\(worker.taskName)」· \(worker.project)\n删除本机的该子代理会话与上下文，此后无法继续该会话。"
            }
        }
    }

    var body: some View {
        List {
            if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
            if !notice.isEmpty { Text(notice).foregroundStyle(.secondary) }
            Section {
                if failed.isEmpty { Text("没有待复核的失败任务。").foregroundStyle(.secondary) }
                ForEach(failed) { plan in
                    Button { reviewing = plan } label: {
                        VStack(alignment:.leading,spacing:5) {
                            Text(plan.job.title).foregroundStyle(.primary)
                            Text(plan.objective).font(.caption).lineLimit(2).foregroundStyle(.secondary)
                            HStack {
                                Text(plan.exhausted ? "已熔断" : plan.uncertain ? "结果未知，需核对" : "查看并重试")
                                Spacer()
                                Text("\(plan.dispatch.attempt) / \(BotRun.maxAttempts)").monospacedDigit()
                            }.font(.subheadline)
                        }
                    }.accessibilityIdentifier("bot-retry-" + plan.job.id)
                }
            } header: {
                Text("失败与中断 · \(failed.count)")
            } footer: {
                Text("每项任务含首次执行最多派发 \(BotRun.maxAttempts) 次。只有确认后才重新排队，启动前请检查已写入的文件和远端记录。")
            }
            Section {
                if finished.isEmpty { Text("没有可清理的任务组。").foregroundStyle(.secondary) }
                ForEach(finished) { run in
                    record(run.objective,detail:"\(run.jobs.count) 项任务",date:run.updated,action:.run(run))
                }
            } header: { Text("已结束的任务组") }
            Section {
                if workers.isEmpty { Text("没有可清理的子代理会话。").foregroundStyle(.secondary) }
                ForEach(workers) { worker in
                    record(worker.taskName,detail:worker.status.title,date:worker.updated,action:.worker(worker))
                }
            } header: {
                Text("已结束的子代理 · " + resolution.shortLocationBadge)
            } footer: {
                Text("仅列出当前 Bot 工作空间范围和中转站下已明确结束的会话。执行中、结果未知和待重试任务引用的会话会保留。清理不会撤销代码或远端操作。")
            }
        }
        .navigationTitle("重试与清理").navigationBarTitleDisplayMode(.inline)
        .onAppear { refresh() }
        .onChange(of:session.busy) { _, busy in if !busy { refresh() } }
        .onChange(of:session.scope) { _,_ in refresh() }
        .refreshable { refresh() }
        .sheet(item:$reviewing) { plan in
            RetryConfirmation(plan:plan, enabled:bot.enabled && !session.busy) { checked in
                guard !session.busy, try BotStore.shared.bots().contains(where:{ $0.id == bot.id && $0.enabled }) else {
                    throw Failure("Bot 未启用或有执行中的任务")
                }
                try service.requeue(plan,checkedInterrupted:checked)
                refresh("已重新排队，请到任务组核对后启动。")
            }
        }
        .alert(item:$removal) { selection in
            Alert(title:Text("永久删除本机记录？"), message:Text(selection.detail),
                  primaryButton:.destructive(Text("删除")) { remove(selection) },
                  secondaryButton:.cancel(Text("取消")))
        }
    }

    private func record(_ title: String, detail: String, date: Date, action: Removal) -> some View {
        HStack {
            VStack(alignment:.leading) {
                Text(title).lineLimit(2)
                Text(detail + " · " + date.formatted(date:.abbreviated,time:.shortened))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(role:.destructive) { removal = action } label: {
                Label("删除",systemImage:"trash").labelStyle(.iconOnly)
            }.buttonStyle(.borderless).disabled(session.busy)
                .accessibilityIdentifier("bot-clear-" + action.id)
        }
    }

    private func remove(_ choice: Removal) {
        guard !session.busy else { return }
        do {
            switch choice {
            case .run(let run): try service.removeRun(run)
            case .worker(let worker): try service.removeWorker(worker,project:project,endpoint:session.endpoint)
            }
            refresh("已删除本机记录。")
        } catch { problem = error.localizedDescription }
    }

    private func refresh(_ message: String = "") {
        notice = message
        problem = ""
        do {
            failed = try service.failures()
            finished = try service.finishedRuns()
            workers = try service.finishedWorkers(project:project,endpoint:session.endpoint)
        } catch {
            failed = []; finished = []; workers = []
            problem = error.localizedDescription
        }
    }
}

private struct RetryConfirmation: View {
    let plan: BotRetries.Plan
    let enabled: Bool
    let confirm: (Bool) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var checked = false
    @State private var message = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("上次执行") {
                    Text(plan.summary).textSelection(.enabled)
                    Text("派发编号 " + plan.id).font(.caption.monospaced()).textSelection(.enabled)
                }
                if !plan.exhausted {
                    if plan.uncertain {
                        Toggle("我已检查上次执行的实际结果，确认可以再次尝试",isOn:$checked)
                            .accessibilityIdentifier("bot-retry-checked")
                    }
                    Button("重新排队，暂不执行") {
                        do { try confirm(checked); dismiss() }
                        catch { message = error.localizedDescription }
                    }.disabled(!enabled || (plan.uncertain && !checked))
                        .accessibilityIdentifier("bot-retry-submit")
                }
                if !message.isEmpty { Text(message).foregroundStyle(.red) }
            }.navigationTitle("复核任务").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("关闭") { dismiss() } }
        }
    }
}
