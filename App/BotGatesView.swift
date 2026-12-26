import SwiftUI

struct BotGatesView: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    @State private var policy = BotPolicy()
    @State private var saved = BotPolicy()
    @State private var loaded = false
    @State private var records = [BotGate]()
    @State private var titles = [String:String]()
    @State private var issue = ""
    @State private var elevated = false

    var body: some View {
        Form {
            Section {
                Picker("本地权限", selection:$policy.mode) {
                    ForEach(BotPolicy.Mode.allCases,id:\.self) { mode in Text(mode.title).tag(mode) }
                }.accessibilityIdentifier("bot-policy-mode")
                Toggle("允许委托子代理",isOn:$policy.canDelegate)
                    .accessibilityIdentifier("bot-policy-delegate")
                Button("保存权限") {
                    if policy.autoApprove && !saved.autoApprove { elevated = true }
                    else { save() }
                }.disabled(!loaded || policy == saved || session.busy).accessibilityIdentifier("bot-policy-save")
            } header: { Text(bot.name) } footer: {
                Text("子代理受同一权限限制。只读模式不允许修改文件。允许完全访问后，仍需在会话中单独打开开关。远端写入和决策需确认。")
            }.disabled(!loaded || session.busy)
            if !issue.isEmpty { Text(issue).foregroundStyle(.orange) }
            gateSection("等待答复",pending:true)
            gateSection("已记录的决定",pending:false)
        }
        .navigationTitle("决策与权限")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refresh() }
        .refreshable { refresh() }
        .alert("允许会话开启完全访问？",isPresented:$elevated) {
            Button("取消",role:.cancel) {}
            Button("允许",role:.destructive) { save() }
        } message: { Text("会话开关打开时，Bot 可自动执行项目命令、改写文件和合并子任务。") }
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
            let value = try BotGates.policy(botID:bot.id)
            if !loaded || policy == saved { saved = value; policy = value }
            loaded = true
            records = try BotGates.list(botID:bot.id)
            var names = [String:String]()
            for run in try BotRuns().list(botID:bot.id) {
                for job in run.jobs { names[job.id] = job.title }
            }
            titles = names
            issue = ""
        } catch { issue = error.localizedDescription }
    }

    private func save() {
        guard !session.busy else { return }
        do {
            try BotStore.shared.transaction {
                guard try BotGates.policy(botID:bot.id) == saved else {
                    throw Failure("权限已变化，请重新打开页面后再试")
                }
                try BotGates.save(policy,botID:bot.id)
            }
            session.fullAccess = false
            saved = policy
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
    @State private var confirm = false
    @State private var cancel = false
    @State private var notify = false
    @State private var committed = false
    @State private var issue = ""

    var body: some View {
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
                    if let root = session.folder, !session.endpoint.isEmpty {
                        Toggle("通知 Bot 在「\(root.lastPathComponent)」中跟进",isOn:$notify)
                    }
                }
                Section {
                    Button("确认答复并解除等待") { cancel = false; confirm = true }
                        .disabled(answer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("bot-gate-resolve")
                    Button("取消此任务",role:.destructive) { cancel = true; confirm = true }
                } footer: {
                    Text("仅保留首次决定。答复后仍需满足其余前置条件。通知会排入唤醒队列，可能使用模型额度。")
                }
            }
            if !issue.isEmpty { Text(issue).foregroundStyle(.orange) }
        }
        .navigationTitle("任务决策").navigationBarTitleDisplayMode(.inline)
        .alert(cancel ? "确认取消此任务？" : "确认提交答复？",isPresented:$confirm) {
            Button("返回",role:.cancel) {}
            if cancel { Button("取消任务",role:.destructive) { submit() } }
            else { Button("提交") { submit() } }
        } message: { Text(cancel ? "下游任务将被阻塞。" : answer) }
    }

    private func submit() {
        guard !committed else { return }
        do {
            try BotGates.resolve(botID:bot.id,runID:gate.runID,gateID:gate.id,
                                 answer:cancel ? "用户取消此任务" : answer,cancel:cancel)
            committed = true
            if notify, !cancel, let root = session.folder, !session.endpoint.isEmpty {
                try BotWake().enqueue(botID:bot.id,key:"gate:" + gate.id,kind:"gate",
                    prompt:"任务组 \(gate.runID) 的决策 \(gate.id) 已获答复。请核对决策记录与前置条件，按既有授权跟进。",
                    project:root.lastPathComponent,endpoint:session.endpoint)
            }
            dismiss()
        } catch {
            issue = (committed ? "已答复，但通知未能排队。" : "") + error.localizedDescription
        }
    }
}
