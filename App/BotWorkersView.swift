import SwiftUI

@MainActor
struct BotWorkersView: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    var onOpen: (() -> Void)? = nil
    @State private var workers = [BotWorker]()
    @State private var search = ""
    @State private var problem = ""
    @State private var removing: BotWorker?

    private var visible: [BotWorker] {
        let query = search.trimmingCharacters(in:.whitespacesAndNewlines)
        return query.isEmpty ? workers : workers.filter {
            [$0.taskName,$0.project,$0.model,$0.message].contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var body: some View {
        List {
            if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
            if workers.isEmpty && problem.isEmpty {
                ContentUnavailableView("暂无子代理会话",systemImage:"person.2",
                    description:Text("在 Bot 会话里开启自主协作。工作开始后，可以在这里查看每个子代理的任务和回复。"))
            } else if visible.isEmpty && problem.isEmpty {
                ContentUnavailableView.search(text:search)
            } else {
                Section {
                    ForEach(visible) { worker in
                        NavigationLink {
                            WorkerConversation(worker:worker,session:session,onOpen:onOpen)
                        } label: {
                            row(worker)
                        }
                        .accessibilityIdentifier("bot-worker-" + worker.id)
                        .swipeActions(allowsFullSwipe:false) {
                            if worker.status != .running && !session.busy {
                                Button("删除",role:.destructive) { removing = worker }
                            }
                        }
                    }
                } header: { Text(bot.name + " · \(visible.count) 个会话") }
                  footer: {
                    Text("每个子代理保留独立的上下文。跟进需打开原项目，使用原中转站。中断后仅恢复完整的历史记录，不自动重做文件操作。")
                }
            }
        }
        .accessibilityIdentifier("bot-workers-list")
        .navigationTitle("子代理会话").navigationBarTitleDisplayMode(.inline)
        .searchable(text:$search,prompt:"搜索子任务、项目或模型")
        .toolbar { Button("刷新",systemImage:"arrow.clockwise") { refresh() } }
        .onAppear { refresh() }
        .onChange(of:session.busy) { _,_ in refresh() }
        .onChange(of:session.agentStates) { _,_ in refresh() }
        .alert("删除子代理会话？",isPresented:Binding(get:{ removing != nil },set:{ if !$0 { removing = nil } }),
               presenting:removing) { item in
            Button("取消",role:.cancel) {}
            Button("删除",role:.destructive) { remove(item) }
        } message: { item in
            Text("将删除 \(item.taskName) 的独立历史，项目文件和主会话保持不变。")
        }
    }

    private func row(_ worker: BotWorker) -> some View {
        VStack(alignment:.leading,spacing:5) {
            HStack {
                Text(verbatim:worker.taskName).font(.headline).lineLimit(1)
                Spacer()
                Text(worker.status.title).font(.caption)
                    .foregroundStyle(worker.status == .failed ? Color.red : .secondary)
            }
            Text(verbatim:worker.message).lineLimit(2).font(.subheadline)
            HStack {
                Text(verbatim:worker.project + " · " + worker.model).lineLimit(1)
                Spacer()
                Text(worker.updated,style:.relative)
            }.foregroundStyle(.secondary).font(.caption)
        }.padding(.vertical,4)
    }

    private func refresh() {
        do {
            let owner = BotWorkers(botID:bot.id,project:session.folder?.lastPathComponent ?? "",
                                   endpoint:session.endpoint)
            workers = try owner.list(allScopes:true)
            problem = ""
        } catch { problem = error.localizedDescription }
    }

    private func remove(_ worker:BotWorker) {
        guard !session.busy,worker.botID == bot.id else { return }
        do {
            try BotWorkers(botID:bot.id,project:worker.project,endpoint:worker.endpoint).remove(worker)
            refresh()
        } catch { problem = error.localizedDescription }
    }
}

@MainActor
private struct WorkerConversation: View {
    let worker: BotWorker
    @ObservedObject var session: Session
    let onOpen: (() -> Void)?
    @State private var latest: BotWorker?
    @State private var transcript = [BotWorker.Line]()
    @State private var draft = ""
    @State private var problem = ""
    @State private var confirm = false

    private var record: BotWorker { latest ?? worker }
    private var matching: Bool {
        session.endpoint == record.endpoint && session.folder?.lastPathComponent == record.project
    }

    var body: some View {
        List {
            Section {
                LabeledContent("项目",value:record.project)
                LabeledContent("模型",value:record.model)
                LabeledContent("执行权限",value:record.writable ? "独立副本改码" : "只读分析")
                LabeledContent("状态",value:record.status.title)
            } footer: {
                Text(verbatim:record.endpoint)
            }
            if !transcript.isEmpty {
                Section("已保存 \(record.turns) 轮") {
                    ForEach(transcript) { line in
                        if line.isTool {
                            DisclosureGroup(line.title) {
                                Text(verbatim:line.body).font(.caption.monospaced()).textSelection(.enabled)
                            }
                        } else {
                            VStack(alignment:.leading,spacing:5) {
                                Text(verbatim:line.title).font(.caption).foregroundStyle(.secondary)
                                Text(verbatim:line.body).textSelection(.enabled)
                            }
                        }
                    }
                }
            }
            if record.status != .completed {
                Section(record.status.title) {
                    Text(verbatim:record.message).textSelection(.enabled)
                    if let issue = record.issue { Text(verbatim:issue).foregroundStyle(.orange) }
                }
            }
            if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
        }
        .navigationTitle(record.taskName).navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("刷新",systemImage:"arrow.clockwise") { refresh() } }
        .onAppear { refresh() }
        .onChange(of:session.busy) { _,_ in refresh() }
        .onChange(of:session.agentStates) { _,_ in refresh() }
        .safeAreaInset(edge:.bottom) { composer }
        .alert("继续此子任务？",isPresented:$confirm) {
            Button("取消",role:.cancel) {}
            Button("发送") { send() }
        } message: {
            Text("将把已保存的上下文和跟进内容发送给 \(record.model)，可能产生额外费用。请先检查先前操作是否已生效。")
        }
    }

    private var composer: some View {
        VStack(alignment:.leading,spacing:8) {
            if !matching {
                Text("仅供查看，请切换到原项目和中转站后再继续。").font(.footnote)
            } else if session.busy || record.status == .running {
                Text("当前有任务运行中，请完成后再跟进。").font(.footnote)
            } else {
                HStack(alignment:.bottom) {
                    TextField("给子代理发送后续任务",text:$draft,axis:.vertical)
                        .lineLimit(1...5).textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("bot-worker-message")
                    Button("跟进") { confirm = true }
                        .disabled(latest == nil || draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("bot-worker-follow")
                }
            }
        }.frame(maxWidth:.infinity,alignment:.leading).padding().background(.regularMaterial)
    }

    private func refresh() {
        do {
            let owner = BotWorkers(botID:worker.botID,project:worker.project,endpoint:worker.endpoint)
            guard let item = try owner.list().first(where:{$0.id == worker.id}) else {
                throw Failure("子代理会话已移除")
            }
            transcript = try item.transcript()
            latest = item
            problem = ""
        } catch {
            latest = nil
            transcript = []
            problem = error.localizedDescription
        }
    }

    private func send() {
        guard matching, !session.busy, let latest else { return }
        do {
            guard try BotStore.shared.bots().contains(where:{$0.id == latest.botID && $0.enabled})
            else { throw Failure("请先启用此 Bot") }
            try session.followWorker(latest,message:draft)
            draft = ""
            onOpen?()
        } catch { problem = error.localizedDescription }
    }
}
