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
            gateSection("稍后处理",pending:true,deferred:true)
            gateSection("已记录的决定",pending:false)
        }
        .navigationTitle("任务决策")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refresh() }
        .refreshable { refresh() }
    }

    private func gateSection(_ title:String,pending:Bool,deferred:Bool = false) -> some View {
        let items = records.filter { $0.pending == pending && (!pending || ($0.deferredAt != nil) == deferred) }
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
    @State private var mode = BotGate.Mode.free
    @State private var recommendation = ""
    private var choices: [String] {
        options.split(whereSeparator:\.isNewline).map { $0.trimmingCharacters(in:.whitespaces) }.filter { !$0.isEmpty }
    }
    @State private var issue = ""

    var body: some View {
        Form {
            Section {
                TextField("需要确认什么？",text:$question,axis:.vertical)
                    .lineLimit(2...8).accessibilityIdentifier("bot-gate-question")
                Picker("答复方式",selection:$mode) {
                    ForEach(BotGate.Mode.allCases,id:\.self) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented)
                TextField("可选答复，每行一个",text:$options,axis:.vertical).lineLimit(2...8)
                    .onChange(of:options) { _,_ in if !choices.contains(recommendation) { recommendation = "" } }
                Picker("推荐项",selection:$recommendation) {
                    Text("无").tag("")
                    ForEach(choices.indices,id:\.self) { i in Text(verbatim:choices[i]).tag(choices[i]) }
                }
            } footer: { Text("此任务及其依赖分支等待答复。最多 8 项，推荐项不会自动提交。") }
            if !issue.isEmpty { Text(issue).foregroundStyle(.orange) }
            Button("暂停任务并请求决策") {
                do {
                    try BotGates.create(botID:bot.id,runID:runID,jobID:jobID,question:question,
                                        options:choices,mode:mode,recommended:recommendation.isEmpty ? nil : recommendation)
                    onSave()
                    dismiss()
                } catch { issue = error.localizedDescription }
            }.disabled(question.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("bot-gate-create")
        }.navigationTitle("添加决策").navigationBarTitleDisplayMode(.inline)
    }
}

struct GateAnswerView: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    let gate: BotGate
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var answer = ""
    @State private var notify = false
    @State private var committed = false
    @State private var issue = ""
    private var linkedCard: BotItem? {
        try? BotItems.all(.shared).first { $0.runID == gate.runID }
    }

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
                Text(verbatim:"/answer \(gate.id) ").font(.caption.monospaced()).textSelection(.enabled)
                Text(gate.created,style:.date).font(.caption).foregroundStyle(.secondary)
            } header: { Text(title) }
            if let value = gate.resolution {
                Section(gate.canceled ? "已取消" : "已答复") { Text(verbatim:value).textSelection(.enabled) }
            } else if !committed {
                Section("答复") {
                    BotDecisionChoices(gate:gate,answer:$answer)
                    if linkedCard != nil {
                        Text("答复会回到原待办。已授权任务可在原聊天开启自动复核后续办。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if let targetScope, !session.endpoint.isEmpty {
                        Toggle("通知 Bot 在「\(targetScope.label)」中跟进",isOn:$notify)
                    }
                }
                Section {
                    Button("答复并解除等待") { submit(cancel:false) }
                        .disabled(answer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("bot-gate-resolve")
                    Button("稍后处理") {
                        do { try BotGates.deferAnswer(gate,botID:bot.id); dismiss() }
                        catch { issue = error.localizedDescription }
                    }.accessibilityIdentifier("bot-gate-later")
                    Button("取消此任务",role:.destructive) { submit(cancel:true) }
                } footer: {
                    Text("仅保留首次决定。答复后仍需满足其余前置条件，不会跨目录执行。")
                }
            }
            Section("记录与来源") {
                if let date = gate.deferredAt { LabeledContent("稍后处理",value:date.formatted()) }
                if let date = gate.resolved { LabeledContent("处理时间",value:date.formatted()) }
                if let card = linkedCard {
                    NavigationLink("查看待办历史") { BotItemDetail(session:session,item:card) }
                }
                if let chat = (try? BotRunBinding.owner(of:gate.runID))?.conversation ?? linkedCard?.chatID {
                    Button("回到相关聊天") {
                        do { try session.openBot(bot,chatID:chat) } catch { issue = error.localizedDescription }
                    }.disabled(session.busy)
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
            if notify, !cancel, linkedCard == nil, let targetScope = gateTargetScope, !session.endpoint.isEmpty {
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
