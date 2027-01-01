import SwiftUI

extension Session {
    func deliveryWorkspace(_ item: BotItem) -> Workspace? {
        guard let origin = item.delivery?.origin else { return nil }
        let resolution = resolveBotWorkspace(for:origin.botID)
        guard origin.project == resolution.scopeProjectID, let root = resolution.executionRoot,
              origin.fingerprint == nil || (try? BotWorkspace.directoryFingerprint(root)) == origin.fingerprint else { return nil }
        return try? Workspace(root,mode:resolution.workspaceMode)
    }
}

@MainActor
struct BotDeliveryBacklinks: View {
    enum Source: Equatable {
        case chat(String,String), run(String), worker(String,String)
        case project(String), commit(String,String), file(String,String), goal(String)

        func matches(_ item: BotItem) -> Bool {
            let data = item.delivery
            switch self {
            case .chat(let bot,let id):
                return (item.creatorID == bot && item.chatID == id) || (item.botID == bot && item.linkedChatID == id)
                    || (data?.origin?.botID == bot && data?.origin?.chat == id)
            case .run(let id): return item.runID == id
            case .worker(let bot,let id): return data?.origin?.botID == bot && data?.workerIDs.contains(id) == true
            case .project(let project): return data?.origin?.project == project
            case .commit(let project,let sha):
                return item.linksCommit(project:project,sha:sha)
            case .file(let project,let path):
                return data?.origin?.project == project && (data?.files.contains { $0.path == path } == true ||
                    data?.goals.contains { $0.checks.contains { $0.file?.path == path } } == true)
            case .goal(let id): return data?.goals.contains { $0.id == id } == true
            }
        }
    }

    @ObservedObject var session: Session
    let source: Source
    @State private var cards: [BotItem]?

    private func load() -> [BotItem] {
        (try? BotItems.all(.shared).filter(source.matches)) ?? []
    }

    var body: some View {
        ForEach(cards ?? load()) { card in
            NavigationLink {
                BotItemDetail(session:session,item:card)
            } label: {
                Label("待办 · \(card.title) · \(card.status.title)",systemImage:"checklist").lineLimit(2)
            }
        }
        .onAppear { cards = load() }
    }
}

@MainActor
struct BotDeliverySections: View {
    @ObservedObject var session: Session
    @Binding var item: BotItem
    @State private var run: BotRun?
    @State private var workers = [BotWorker]()
    @State private var assessment: BotDelivery.Assessment?
    @State private var reviewID = UUID()
    private var gaps: [String] { assessment?.gaps ?? [] }
    @State private var problem = ""
    @State private var reason = ""
    @State private var wake = ""
    private var data: BotDelivery { item.delivery ?? BotDelivery() }
    private var workspace: Workspace? { session.deliveryWorkspace(item) }
    private var project: String { data.origin?.project ?? "" }

    var body: some View {
        Group {
            if !problem.isEmpty { Text(verbatim:problem).foregroundStyle(.orange) }
            if let run, let bot = session.bots.first(where:{ $0.id == run.botID }) {
                Section("任务组与决定") {
                    NavigationLink(run.objective) { RunDetailPage(bot:bot,session:session,run:run) }
                    ForEach(run.gates ?? []) { gate in
                        let title = run.jobs.first { $0.id == gate.jobID }?.title ?? gate.jobID
                        NavigationLink {
                            GateAnswerView(bot:bot,session:session,gate:gate,title:title)
                        } label: {
                            VStack(alignment:.leading) {
                                Text(verbatim:title).font(.caption).foregroundStyle(.secondary)
                                Text(verbatim:gate.question)
                                Text(verbatim:gate.resolution ?? (gate.deferredAt == nil ? "待你处理" : "稍后处理"))
                                    .foregroundStyle(gate.pending ? Color.orange : Color.secondary)
                            }
                        }.disabled(item.status.closed && gate.pending)
                    }
                }
            }
            if item.delivery != nil {
                evidence
                links
            }
            if !item.status.closed {
                Section("等待条件") {
                    if let wait = data.wait {
                        Text(verbatim:wait.reason)
                        LabeledContent("唤醒条件",value:wait.wake)
                        Text("条件满足后，请在原聊天中继续。").font(.caption)
                    }
                    DisclosureGroup("记录等待原因") {
                        TextField("原因",text:$reason,axis:.vertical)
                        TextField("何时继续",text:$wake,axis:.vertical)
                        Button("保存等待") {
                            do {
                                item = try BotItems.mutate(item.id,revision:item.revision,store:.shared) { card in
                                    var data = card.delivery ?? BotDelivery()
                                    data.wait = try .init(reason:BotDelivery.checked(reason),wake:BotDelivery.checked(wake))
                                    card.delivery = data
                                    try card.setStatus(data.gates.isEmpty ? .waiting : .needsYou,note:reason + "\n唤醒条件 · " + wake)
                                }
                                reason = ""
                                wake = ""
                            } catch { problem = error.localizedDescription }
                        }
                    }
                }
            }
        }
        .onAppear { refresh() }
        .onChange(of:item.revision) { _,_ in refresh() }
        .onChange(of:session.busy) { _,busy in if !busy { refresh() } }
        .task(id:reviewID) {
            let card = item
            let original = workspace
            do {
                let report = try await Task.detached(priority:.userInitiated) {
                    try BotDelivery.assessment(card,workspace:original)
                }.value
                guard !Task.isCancelled, card == item else { return }
                assessment = report
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }

    private var evidence: some View {
        Section("逐项目标与检验记录") {
            ForEach(data.goals) { goal in
                NavigationLink {
                    List {
                        Section("验收标准") { Text(verbatim:goal.criterion) }
                        Section("检验步骤 · " + goal.required.title) { Text(verbatim:goal.steps) }
                        ForEach(goal.checks.indices.reversed(),id:\.self) { index in
                            let check = goal.checks[index]
                            Section(check.level.title + (check.passed ? " · 通过" : " · 未通过")) {
                                Text(check.date,style:.date)
                                Text(verbatim:check.evidence).textSelection(.enabled)
                                if let file = check.file { fileLink(file) }
                            }
                        }
                        BotDeliveryBacklinks(session:session,source:.goal(goal.id))
                    }.navigationTitle(goal.name)
                } label: {
                    VStack(alignment:.leading) {
                        Text(verbatim:goal.name)
                        Text(verbatim:assessment.map { $0.goalGaps[goal.id] ?? "通过 · " + goal.required.title } ?? "正在核验…")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            ForEach(gaps.indices,id:\.self) { i in Text(verbatim:gaps[i]).foregroundStyle(.orange) }
        }
    }

    private var links: some View {
        Section("来源与交付") {
            if let chat = item.chatID, chat != item.linkedChatID,
               let bot = session.bots.first(where:{ $0.id == item.creatorID }) {
                Button("打开原始聊天") {
                    do { try session.openBot(bot,chatID:chat) } catch { problem = error.localizedDescription }
                }.disabled(session.busy)
            }
            ForEach(workers) { worker in
                NavigationLink("执行者 · \(worker.taskName) · \(worker.status.title)") {
                    WorkerConversation(worker:worker,session:session,onOpen:nil)
                }
            }
            if !project.isEmpty {
                NavigationLink("工作空间 · " + project) {
                    List {
                        if let workspace {
                            Text(verbatim:workspace.root.lastPathComponent)
                            ForEach((try? workspace.list(".")) ?? [],id:\.self) { path in Text(verbatim:path) }
                        } else { Text("原工作树不可用或绑定已变化").foregroundStyle(.orange) }
                        BotDeliveryBacklinks(session:session,source:.project(project))
                    }.navigationTitle("原工作空间")
                }
            }
            let commits = item.commitSHAs(workers:workers)
            ForEach(commits.sorted(),id:\.self) { sha in
                NavigationLink("本地提交 · " + String(sha.prefix(12))) {
                    BotCommitRecord(session:session,item:item,sha:sha,workers:workers)
                }
            }
            ForEach(data.files,id:\.path) { file in fileLink(file) }
        }
    }

    private func fileLink(_ file: BotDelivery.File) -> some View {
        NavigationLink {
            List {
                if let artifact = file.artifact {
                    Text(verbatim:file.path).textSelection(.enabled)
                    LabeledContent("文件大小",value:"\(file.size) 字节")
                    Text(verbatim:"SHA-256\n" + artifact.sha256).font(.caption.monospaced()).textSelection(.enabled)
                    BotDeliveryIPAButton(session:session,item:item,file:file)
                } else if let workspace, file.current(in:workspace), let url = try? workspace.url(file.path) {
                    Text(verbatim:file.path).textSelection(.enabled)
                    if let body = try? workspace.read(file.path) {
                        Text(verbatim:body).font(.body.monospaced()).textSelection(.enabled)
                    } else { Text("\(file.size) 字节") }
                    ShareLink(item:url)
                } else { Text("文件已删除、变更或原工作树不可用，请重新核验。").foregroundStyle(.orange) }
                BotDeliveryBacklinks(session:session,source:.file(project,file.path))
            }.navigationTitle("交付文件")
        } label: {
            Label(assessment?.current[file] == false ? "文件失效 · " + file.path : file.path,systemImage:"doc")
        }
    }

    private func refresh() {
        do {
            problem = ""
            guard let latest = try BotItems.find(item.id) else { throw Failure("原待办不可用") }
            if latest != item { item = latest }
            run = try latest.runID.map { try BotRuns().load($0) }
            workers = try BotDelivery.relatedWorkers(latest,store:.shared).filter { data.workerIDs.contains($0.id) }
            assessment = nil
            reviewID = UUID()
        } catch { problem = error.localizedDescription }
    }
}

/// A card can outlive both its original chat and the file it references. Never
/// hand a mutable build path to the share sheet or fall back to the active chat.
@MainActor
private struct BotDeliveryIPAButton: View {
    @ObservedObject var session: Session
    let item: BotItem
    let file: BotDelivery.File
    @StateObject private var anchor = ChatShareAnchorProbe.Anchor()
    @State private var preparing = false
    @State private var errorText = ""
    @State private var visible = false

    var body: some View {
        Button(preparing ? "正在核验…" : "核验并分享 IPA",systemImage:"square.and.arrow.up") {
            preparing = true
            errorText = ""
            Task {
                defer { preparing = false }
                do {
                    guard let workspace = session.deliveryWorkspace(item) else { throw Failure("原工作树不可用") }
                    let copy = try await Task.detached(priority:.userInitiated) {
                        try file.snapshot(in:workspace)
                    }.value
                    ChatFileSharePresenter.present(snapshot:copy,anchorView:anchor.view,isStillValid:{
                        visible && session.deliveryWorkspace(item)?.root == workspace.root &&
                            (try? FileShareLink.workspaceToken(for:workspace)) == file.artifact?.workspaceToken
                    },onFinish:{ errorText = $0 ?? "" })
                } catch { errorText = error.localizedDescription }
            }
        }
        .background(ChatShareAnchorProbe(anchor:anchor))
        .disabled(preparing)
        .onAppear { visible = true }
        .onDisappear { visible = false }
        if !errorText.isEmpty { Text(verbatim:errorText).foregroundStyle(.orange) }
    }
}

@MainActor
private struct BotCommitRecord: View {
    @ObservedObject var session: Session
    let item: BotItem
    let sha: String
    let workers: [BotWorker]
    @State private var status = "正在核对本地提交…"
    var body: some View {
        List {
            Text(verbatim:sha).textSelection(.enabled)
            Text(verbatim:status)
            ForEach(workers.filter { BotDeliveryCommit($0,item:item)?.sha == sha }) { worker in
                NavigationLink(worker.taskName) { WorkerConversation(worker:worker,session:session,onOpen:nil) }
                ForEach(worker.autoCommit?.committedPaths ?? [],id:\.self) { path in Text(verbatim:path) }
            }
            ForEach((item.verifiedCommits ?? []).filter { receipt in
                receipt.sha == sha && receipt.belongs(to:item) &&
                    !workers.contains { $0.id == receipt.workerID && $0.attempt == receipt.attempt }
            },id:\.attempt) { receipt in
                Text("历史执行者 · \(receipt.workerID) · \(receipt.attempt)").textSelection(.enabled)
                ForEach(receipt.paths,id:\.self) { path in Text(verbatim:path) }
            }
            BotDeliveryBacklinks(session:session,source:.commit(item.delivery?.origin?.project ?? "",sha))
            NavigationLink("返回待办 · " + item.title) { BotItemDetail(session:session,item:item) }
        }.navigationTitle("本地提交")
        .task {
            guard let workspace = session.deliveryWorkspace(item), workspace.mode == .project else {
                status = "原工作树不可用"
                return
            }
            let reachable = await Task.detached {
                (try? NativeSubagentGitCommitter().verifyCommitReachable(root:workspace.root,sha:sha)) == true
            }.value
            status = reachable ? "已在本地历史确认" : "当前工作树找不到此提交"
        }
    }
}
