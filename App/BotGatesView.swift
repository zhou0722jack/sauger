import SwiftUI

struct BotGatesView: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    @State private var records = [BotGate]()
    @State private var titles = [String:String]()
    @State private var issue = ""

    var body: some View {
        Form {
            if !issue.isEmpty { Text(issue).foregroundStyle(.orange) }
            gateSection("等待答复",pending:true)
            gateSection("已记录的决定",pending:false)
        }
        .navigationTitle("任务决策")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refresh() }
        .refreshable { refresh() }
    }

    private func gateSection(_ title:String,pending:Bool) -> some View {
        let items = records.filter { $0.pending == pending }
        return Section {
            if items.isEmpty { Text(pending ? "暂无待答问题" : "暂无历史决定").foregroundStyle(.secondary) }
            ForEach(items) { gate in
                NavigationLink {
                    GateAnswerView(bot:bot,session:session,gate:gate,title:titles[gate.jobID] ?? gate.jobID)
                } label: {
                    VStack(alignment:.leading,spacing:5) {
                        Text(titles[gate.jobID] ?? gate.jobID).font(.caption).foregroundStyle(.secondary)
                        Text(verbatim:gate.question).lineLimit(3)
                        if let value = gate.resolution {
                            Text(verbatim:(gate.canceled ? "已取消 · " : "已答复 · ") + value)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }.accessibilityIdentifier("bot-gate-" + gate.id)
            }
        } header: { Text("\(title) · \(items.count)") }
    }

    private func refresh() {
        do {
            records = try BotGates.list(botID:bot.id)
            var names = [String:String]()
            for run in try BotRuns().list(botID:bot.id) {
                for job in run.jobs { names[job.id] = job.title }
            }
            titles = names
            issue = ""
        } catch { issue = error.localizedDescription }
    }
}

struct BotGateCreateView: View {
    let bot: BotIdentity
    let runID: String
    let jobID: String
    var onSave: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var question = ""
    @State private var options = ""
    @State private var issue = ""

    var body: some View {
        Form {
            Section {
                TextField("需要确认什么？",text:$question,axis:.vertical)
                    .lineLimit(2...8).accessibilityIdentifier("bot-gate-question")
                TextField("可选答复，每行一个",text:$options,axis:.vertical).lineLimit(2...8)
            } footer: { Text("答复前暂停此任务和依赖它的任务。最多提供 8 个建议答复，也可以自由填写。") }
            if !issue.isEmpty { Text(issue).foregroundStyle(.orange) }
            Button("暂停任务并请求决策") {
                do {
                    try BotGates.create(botID:bot.id,runID:runID,jobID:jobID,question:question,
                                        options:options.split(whereSeparator:\.isNewline).map(String.init))
                    onSave()
                    dismiss()
                } catch { issue = error.localizedDescription }
            }.disabled(question.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("bot-gate-create")
        }.navigationTitle("添加决策").navigationBarTitleDisplayMode(.inline)
    }
}

private struct GateAnswerView: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    let gate: BotGate
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var answer = ""
    @State private var notify = false
    @State private var committed = false
    @State private var issue = ""

    private var gateTargetScope: (project: String, label: String)? {
        if let owner = try? BotRunBinding.owner(of: gate.runID) {
            let label = BotWorkspace.isStandaloneScopeID(owner.project) ? "Bot 独立工作空间" : owner.project
            return (owner.project, label)
        }
        if let run = try? BotRuns().load(gate.runID), let scope = run.scopeProject {
            let label = BotWorkspace.isStandaloneScopeID(scope) ? "Bot 独立工作空间" : scope
            return (scope, label)
        }
        let res = session.resolveBotWorkspace(for: bot.id)
        guard let scope = res.scopeProjectID else { return nil }
        return (scope, res.shortLocationBadge)
    }

    var body: some View {
        let targetScope = gateTargetScope
        Form {
            Section {
                Text(verbatim:gate.question).textSelection(.enabled)
                Text(gate.created,style:.date).font(.caption).foregroundStyle(.secondary)
            } header: { Text(title) }
            if let value = gate.resolution {
                Section(gate.canceled ? "已取消" : "已答复") { Text(verbatim:value).textSelection(.enabled) }
            } else if !committed {
                Section("答复") {
                    ForEach(gate.options,id:\.self) { option in
                        Button { answer = option } label: { Text(verbatim:option) }
                    }
                    TextField("输入决定",text:$answer,axis:.vertical).lineLimit(2...10)
                        .accessibilityIdentifier("bot-gate-answer")
                    if let targetScope, !session.endpoint.isEmpty {
                        Toggle("通知 Bot 在「\(targetScope.label)」中跟进",isOn:$notify)
                    }
                }
                Section {
                    Button("答复并解除等待") { submit(cancel:false) }
                        .disabled(answer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("bot-gate-resolve")
                    Button("取消此任务",role:.destructive) { submit(cancel:true) }
                } footer: {
                    Text("仅保留首次决定。答复后仍需满足其余前置条件。通知按原任务范围排入唤醒队列，不会跨目录执行。")
                }
            }
            if !issue.isEmpty { Text(issue).foregroundStyle(.orange) }
        }
        .navigationTitle("任务决策").navigationBarTitleDisplayMode(.inline)
    }

    private func submit(cancel:Bool) {
        guard !committed else { return }
        do {
            try BotGates.resolve(botID:bot.id,runID:gate.runID,gateID:gate.id,
                                 answer:cancel ? "用户取消此任务" : answer,cancel:cancel)
            committed = true
            if notify, !cancel, let targetScope = gateTargetScope, !session.endpoint.isEmpty {
                try BotWake().enqueue(botID:bot.id,key:"gate:" + gate.id,kind:"gate",
                    prompt:"任务组 \(gate.runID) 的决策 \(gate.id) 已获答复。请核对决策记录与前置条件，按既有授权跟进。",
                    project:targetScope.project,endpoint:session.endpoint)
            }
            dismiss()
        } catch {
            issue = (committed ? "已答复，但通知未能排队。" : "") + error.localizedDescription
        }
    }
}
