import SwiftUI

private func formatContextBytes(_ count: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(max(0, count)), countStyle: .file)
}

@MainActor
struct BotWorkersView: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    var onOpen: (() -> Void)? = nil
    @State private var workers = [BotWorker]()
    @State private var filter = Filter.all
    @State private var search = ""
    @State private var problem = ""
    @State private var removing: BotWorker?

    private enum Filter: String, CaseIterable, Identifiable {
        case all, running, open, dormant, released, abandoned
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return "全部"
            case .running: return "进行中"
            case .open: return "保持打开"
            case .dormant: return "休眠"
            case .released: return "已释放"
            case .abandoned: return "已放弃"
            }
        }
        func matches(_ worker: BotWorker) -> Bool {
            switch self {
            case .all: return true
            case .running: return worker.status == .running
            case .open: return worker.lifecycle == .open && worker.hasContext
            case .dormant: return worker.lifecycle == .dormant
            case .released: return worker.lifecycle == .released
            case .abandoned: return worker.lifecycle == .abandoned
            }
        }
    }

    private var visible: [BotWorker] {
        let query = search.trimmingCharacters(in:.whitespacesAndNewlines)
        return workers.filter { worker in
            guard filter.matches(worker) else { return false }
            guard !query.isEmpty else { return true }
            let fields = [worker.taskName, worker.project, worker.model, worker.message,
                          worker.status.title, worker.lifecycleTitle, worker.lifecycleNote ?? ""]
            return fields.contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var body: some View {
        List {
            if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
            if workers.isEmpty && problem.isEmpty {
                ContentUnavailableView("暂无子代理会话",systemImage:"person.2",
                    description:Text("在 Bot 会话里开启自主协作。工作开始后，可以在这里查看每个子代理的任务、生命周期和回复。"))
            } else {
                Section {
                    Picker("状态筛选", selection: $filter) {
                        ForEach(Filter.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("bot-workers-filter")
                }
                if visible.isEmpty && problem.isEmpty {
                    ContentUnavailableView.search(text: search.isEmpty ? filter.title : search)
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
                        Text("每个子代理保留独立的上下文。跟进需打开原项目，使用原中转站。保持打开会在后续轮次完成后继续保留；释放上下文会清空历史但保留元数据；中断记录需核对实际状态后才能放弃。生命周期操作不会停止运行中的任务，也不会撤销文件修改。")
                    }
                }
            }
        }
        .accessibilityIdentifier("bot-workers-list")
        .navigationTitle("子代理会话").navigationBarTitleDisplayMode(.inline)
        .searchable(text:$search,prompt:"搜索子任务、项目、模型或状态")
        .toolbar { Button("刷新",systemImage:"arrow.clockwise") { refresh() } }
        .refreshable { refresh() }
        .onAppear { refresh() }
        .onChange(of:session.busy) { _,_ in refresh() }
        .onChange(of:session.agentStates) { _,_ in refresh() }
        .onChange(of:session.scope) { _,_ in refresh() }
        .onChange(of:session.currentConversationSubagents) { _,_ in refresh() }
        .alert("删除子代理会话？",isPresented:Binding(get:{ removing != nil },set:{ if !$0 { removing = nil } }),
               presenting:removing) { item in
            Button("取消",role:.cancel) {}
            Button("删除",role:.destructive) { remove(item) }
        } message: { item in
            Text("将删除 \(item.taskName) 的本机记录，项目文件和主会话保持不变。")
        }
    }

    private func statusColor(_ status: BotWorker.Status) -> Color {
        switch status {
        case .running: return .blue
        case .completed: return .secondary
        case .interrupted: return .orange
        case .failed: return .red
        }
    }

    private func lifecycleColor(_ worker: BotWorker) -> Color {
        if worker.isKeptOpen { return .blue }
        switch worker.lifecycle {
        case .open, .dormant, .released: return .secondary
        case .abandoned: return .orange
        }
    }

    private func row(_ worker: BotWorker) -> some View {
        VStack(alignment:.leading,spacing:5) {
            HStack {
                Text(verbatim:worker.taskName).font(.headline).lineLimit(1)
                Spacer()
                Text(worker.status.title).font(.caption)
                    .foregroundStyle(statusColor(worker.status))
            }
            Text(verbatim:worker.hasContext ? worker.message : (worker.lifecycleNote ?? worker.message))
                .lineLimit(2).font(.subheadline)
                .foregroundStyle(worker.hasContext ? Color.primary : .secondary)
            HStack {
                Text(worker.lifecycleTitle).foregroundStyle(lifecycleColor(worker))
                if worker.hasContext {
                    Text("· \(worker.turns) 轮 · \(formatContextBytes(worker.contextBytes))")
                } else {
                    Text("· \(worker.turns) 轮")
                }
                Spacer()
                Text(worker.updated,style:.relative)
            }.font(.caption).foregroundStyle(.secondary)
            Text(verbatim:worker.project + " · " + worker.model)
                .lineLimit(1).foregroundStyle(.secondary).font(.caption)
            if let ac = worker.autoCommit, ac.state != .notApplicable {
                HStack(spacing: 6) {
                    Image(systemName: ac.state == .committed ? "checkmark.seal.fill" : (ac.state == .retained ? "exclamationmark.triangle.fill" : "clock"))
                        .font(.caption2)
                        .foregroundStyle(ac.state == .committed ? mint : (ac.state == .retained ? Color.orange : muted))
                    Text(verbatim: autoCommitRowSummary(ac))
                        .font(.caption2)
                        .foregroundStyle(ac.state == .retained ? Color.orange : .secondary)
                        .lineLimit(1)
                }
            }
        }.padding(.vertical,4)
    }

    private func autoCommitRowSummary(_ ac: BotWorkerAutoCommit) -> String {
        switch ac.state {
        case .scheduled:
            return "自动本地提交倒计时：\(ac.remainingSeconds(at: Date())) 秒（仅提交本子代理修改）"
        case .processing:
            return "正在执行本地提交与可达性校验…"
        case .committed:
            return "已自动提交 \(ac.shortCommitSHA ?? "")（临时副本已清理，历史保留）"
        case .skippedNoChanges:
            return "无文件变更 · 已清理临时副本"
        case .retained:
            return "已保留现场 · \(ac.retentionReason ?? "需人工确认")"
        case .cancelled:
            return "已取消自动提交（现场已保留）"
        case .notApplicable:
            return ""
        }
    }

    private func refresh() {
        do {
            let scopeID = session.botWorkspaceScopeID(for: bot.id) ?? ""
            let owner = BotWorkers(botID:bot.id,project:scopeID,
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
struct WorkerConversation: View {
    let worker: BotWorker
    @ObservedObject var session: Session
    let onOpen: (() -> Void)?
    @State private var latest: BotWorker?
    @State private var transcript = [BotWorker.Line]()
    @State private var draft = ""
    @State private var problem = ""
    @State private var notice = ""
    @State private var sendingFollowUp = false
    @State private var lifecycleSheet: LifecycleSheet?

    private enum LifecycleSheet: Identifiable {
        case release(BotWorker)
        case abandon(BotWorker)

        var id: String {
            switch self {
            case .release(let item): return "release-" + item.id
            case .abandon(let item): return "abandon-" + item.id
            }
        }
    }

    private var record: BotWorker { latest ?? worker }
    private var matching: Bool {
        session.endpoint == record.endpoint && session.botWorkspaceScopeID(for: record.botID) == record.project
    }

    var body: some View {
        List {
            BotDeliveryBacklinks(session:session,source:.worker(record.botID,record.id))
            Section {
                LabeledContent("项目",value:record.project)
                LabeledContent("模型",value:record.model)
                LabeledContent("执行权限",value:record.writable ? "独立副本改码" : "只读分析")
                LabeledContent("任务状态",value:record.status.title)
                LabeledContent("生命周期",value:record.lifecycleTitle)
                if let originID = record.originConversationID {
                    LabeledContent("发起会话", value: "\(record.originKind?.title ?? "Bot 会话") · \(originID.prefix(10))…")
                }
                if record.hasContext {
                    LabeledContent("上下文",value:"\(record.turns) 轮 · \(formatContextBytes(record.contextBytes))")
                } else {
                    LabeledContent("上下文",value:"已释放（原 \(formatContextBytes(record.releasedBytes ?? 0))）")
                }
                if let kept = record.keptOpenAt {
                    LabeledContent("保持打开于",value:kept.formatted(date:.abbreviated,time:.shortened))
                }
                if let reviewed = record.reviewedAt {
                    LabeledContent("审阅放弃于",value:reviewed.formatted(date:.abbreviated,time:.shortened))
                }
                if let updated = record.lifecycleUpdated {
                    LabeledContent("生命周期更新",value:updated.formatted(date:.abbreviated,time:.shortened))
                }
                if let note = record.lifecycleNote, !note.isEmpty {
                    LabeledContent("备注") {
                        Text(verbatim:note).textSelection(.enabled)
                    }
                }
            } footer: {
                Text(verbatim:record.endpoint)
            }

            lifecycleSection
            autoCommitSection

            if record.hasContext && !transcript.isEmpty {
                Section("已保存 \(record.turns) 轮") {
                    ForEach(transcript) { line in
                        if line.isTool {
                            let skill = SaugerSkillActivity(tool:line.title,output:line.body)
                            DisclosureGroup(skill?.label ?? line.title) {
                                if skill != nil {
                                    Text(verbatim:line.title).font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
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
            if record.status != .completed || !record.hasContext {
                Section(record.hasContext ? record.status.title : record.lifecycle.title) {
                    Text(verbatim:record.message).textSelection(.enabled)
                    if let issue = record.issue { Text(verbatim:issue).foregroundStyle(.orange) }
                }
            }
            if !notice.isEmpty { Text(notice).foregroundStyle(.secondary) }
            if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
        }
        .navigationTitle(record.taskName).navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("刷新",systemImage:"arrow.clockwise") { refresh() } }
        .refreshable { refresh() }
        .onAppear { refresh() }
        .onChange(of:session.busy) { _,_ in refresh() }
        .onChange(of:session.agentStates) { _,_ in refresh() }
        .onChange(of:session.scope) { _,_ in refresh() }
        .onChange(of:session.currentConversationSubagents) { _,_ in refresh() }
        .safeAreaInset(edge:.bottom) { composer }
        .sheet(item:$lifecycleSheet) { sheet in
            switch sheet {
            case .release(let target):
                LifecycleReviewSheet(
                    title: "释放上下文",
                    worker: target,
                    requiresCheck: false,
                    checkLabel: "",
                    warning: "确认后将清空本机保留的上下文（\(formatContextBytes(target.contextBytes))），仅保留任务元数据与备注。此后不能再继续此会话，也不会撤销已写入的项目文件或停止运行中的任务。",
                    actionTitle: "释放上下文",
                    submitID: "bot-worker-release-submit",
                    enabled: matching && !session.busy
                ) { note, _ in
                    try applyLifecycle(notice: "已释放本地上下文并保留记录元数据。") { owner in
                        try owner.release(target, note: note)
                    }
                }
            case .abandon(let target):
                LifecycleReviewSheet(
                    title: "审阅并放弃中断记录",
                    worker: target,
                    requiresCheck: true,
                    checkLabel: "我已检查实际项目文件与外部状态，确认放弃此中断记录并释放保留的上下文",
                    warning: "放弃不会声称任务已正常停止，不会撤销项目文件修改，也不会更改任务组派发记录。保留的上下文（\(formatContextBytes(target.contextBytes))）将被清空，此后不能继续跟进。",
                    actionTitle: "放弃记录",
                    submitID: "bot-worker-abandon-submit",
                    enabled: matching && !session.busy
                ) { note, checked in
                    try applyLifecycle(notice: "已在审阅后放弃中断记录并释放保留的上下文。") { owner in
                        try owner.abandon(target, note: note, reviewed: checked)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var autoCommitSection: some View {
        if let ac = record.autoCommit, ac.state != .notApplicable {
            Section {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let now = context.date
                    VStack(alignment: .leading, spacing: 6) {
                        LabeledContent("状态", value: ac.state.title)
                        if ac.isCountdownActive {
                            LabeledContent("剩余倒计时", value: "\(ac.remainingSeconds(at: now)) 秒")
                            Text("到期后将仅把本子代理修改的 \(ac.touchedPaths.count) 个文件提交到本地 Git 仓库（绝不推送、不夹带其他未提交或已暂存内容），验证提交可达后仅清理本次独占临时副本，并保留本条历史与提交号。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("取消自动提交并保留现场", role: .destructive) {
                                session.cancelBotWorkerAutoCommit(record)
                                refresh(notice: "已取消自动提交，本地变更与现场已保留。")
                            }
                            .accessibilityIdentifier("worker-detail-cancel-autocommit")
                        }
                        if let sha = ac.commitSHA, !sha.isEmpty {
                            LabeledContent("本地提交号 (SHA)") {
                                Text(verbatim: sha)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                        if !ac.committedPaths.isEmpty {
                            LabeledContent("已提交文件", value: ac.committedPaths.joined(separator: "、"))
                        } else if !ac.touchedPaths.isEmpty {
                            LabeledContent("子代理改动文件", value: ac.touchedPaths.joined(separator: "、"))
                        }
                        if let branch = ac.baselineBranch, !branch.isEmpty {
                            LabeledContent("基线分支", value: branch)
                        }
                        if let cleanedAt = ac.cleanedAt {
                            LabeledContent("临时副本已清理", value: cleanedAt.formatted(date: .abbreviated, time: .shortened))
                        }
                        if let reason = ac.retentionReason, !reason.isEmpty {
                            SettingsNotice(
                                tone: ac.state == .retained ? .warning : .info,
                                text: reason
                            )
                        }
                    }
                }
            } header: {
                Text("Bot 子代理 120 秒自动本地提交与清理")
            } footer: {
                Text("仅适用于 Sauger Bot 创建的子代理；不会删除项目、普通对话、用户工作树或分支，亦不会自动推送。")
            }
        }
    }

    @ViewBuilder
    private var lifecycleSection: some View {
        Section {
            if !matching {
                Text("请切回原项目和中转站后再变更生命周期，避免误操作其他项目记录。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if !record.hasContext {
                Text(record.lifecycle == .abandoned
                     ? "此中断记录已在审阅后放弃，保留的上下文已清空。不会自动重试，也未撤销已写入的项目文件。"
                     : "此会话的上下文已释放，仅保留元数据用于审阅。如需继续相关工作，请发起新的子任务。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                if record.status == .running {
                    Text("任务仍在执行中。本页生命周期操作不会停止运行中的任务，也不会假装任务已停止。")
                        .font(.footnote).foregroundStyle(.orange)
                    if !record.isKeptOpen {
                        Button("完成后保持打开",systemImage:"pin") { keepOpen() }
                            .disabled(latest == nil)
                            .accessibilityIdentifier("bot-worker-keep-open")
                    }
                } else {
                    if !record.isKeptOpen {
                        Button("保持打开",systemImage:"pin") { keepOpen() }
                            .disabled(latest == nil || session.busy)
                            .accessibilityIdentifier("bot-worker-keep-open")
                    }
                    if record.canMarkDormant {
                        Button("设为休眠",systemImage:"moon.zzz") { markDormant() }
                            .disabled(latest == nil || session.busy)
                            .accessibilityIdentifier("bot-worker-dormant")
                    }
                    if record.canRelease {
                        Button("释放上下文",systemImage:"tray.and.arrow.up",role:.destructive) {
                            if let latest { lifecycleSheet = .release(latest) }
                        }
                        .disabled(latest == nil || session.busy)
                        .accessibilityIdentifier("bot-worker-release")
                    }
                    if record.canAbandon {
                        Button("审阅并放弃记录",systemImage:"xmark.circle",role:.destructive) {
                            if let latest { lifecycleSheet = .abandon(latest) }
                        }
                        .disabled(latest == nil || session.busy)
                        .accessibilityIdentifier("bot-worker-abandon")
                    }
                }
            }
        } header: {
            Text("生命周期")
        } footer: {
            if matching && record.hasContext && record.status != .running {
                Text("保持打开与设为休眠不会丢失历史；释放上下文或放弃中断记录均不可恢复，但不会撤销项目文件修改。")
            }
        }
    }

    private var composer: some View {
        VStack(alignment:.leading,spacing:8) {
            if record.lifecycle == .released {
                Text("上下文已释放，不能继续跟进。").font(.footnote)
            } else if record.lifecycle == .abandoned {
                Text("中断记录已放弃，不能继续跟进。").font(.footnote)
            } else if !matching {
                Text("仅供查看，请切换到原项目和中转站后再继续。").font(.footnote)
            } else if session.busy || record.status == .running {
                Text("当前有任务运行中，请完成后再跟进。").font(.footnote)
            } else {
                Text("将把已保存上下文与跟进内容发送给 \(record.model)（\(record.project)），可能产生额外费用。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                HStack(alignment:.bottom) {
                    TextField("给子代理发送后续任务",text:$draft,axis:.vertical)
                        .lineLimit(1...5).textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("bot-worker-message")
                    Button("跟进") { send() }
                        .disabled(latest == nil || sendingFollowUp || session.busy || draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("bot-worker-follow")
                }
            }
        }.frame(maxWidth:.infinity,alignment:.leading).padding().background(.regularMaterial)
    }

    private func owner() -> BotWorkers {
        BotWorkers(botID:worker.botID,project:worker.project,endpoint:worker.endpoint)
    }

    private func refresh(notice message: String = "") {
        do {
            guard let item = try owner().list().first(where:{$0.id == worker.id}) else {
                throw Failure("子代理会话已移除")
            }
            transcript = item.hasContext ? try item.transcript() : []
            latest = item
            notice = message
            problem = ""
        } catch {
            latest = nil
            transcript = []
            notice = ""
            problem = error.localizedDescription
        }
    }

    private func keepOpen() {
        guard matching, let latest else { return }
        if latest.status != .running && session.busy { return }
        do {
            _ = try owner().keepOpen(latest)
            let message = latest.status == .running
                ? "任务仍在运行；已标记完成后保持打开，未改变执行状态。"
                : "已标记为保持打开。"
            refresh(notice: message)
        } catch {
            notice = ""
            problem = error.localizedDescription
        }
    }

    private func markDormant() {
        guard matching, !session.busy, let latest else { return }
        do {
            _ = try owner().markDormant(latest)
            refresh(notice: "已设为休眠，上下文仍保留在本机。")
        } catch {
            notice = ""
            problem = error.localizedDescription
        }
    }

    private func applyLifecycle(notice message: String, operation: (BotWorkers) throws -> BotWorker) throws {
        guard matching, !session.busy else {
            throw Failure("请先切回原项目与中转站，并等待当前任务结束")
        }
        _ = try operation(owner())
        refresh(notice: message)
    }

    private func send() {
        let message = draft.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !sendingFollowUp, !message.isEmpty, matching, !session.busy, let latest, latest.hasContext else { return }
        sendingFollowUp = true
        defer { sendingFollowUp = false }
        do {
            guard try BotStore.shared.bots().contains(where:{$0.id == latest.botID && $0.enabled})
            else { throw Failure("请先启用此 Bot") }
            try session.followWorker(latest,message:draft)
            draft = ""
            onOpen?()
        } catch {
            notice = ""
            problem = error.localizedDescription
        }
    }
}

private struct LifecycleReviewSheet: View {
    let title: String
    let worker: BotWorker
    let requiresCheck: Bool
    let checkLabel: String
    let warning: String
    let actionTitle: String
    let submitID: String
    let enabled: Bool
    let confirm: (String?, Bool) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var checked = false
    @State private var note = ""
    @State private var message = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("子代理信息") {
                    LabeledContent("任务", value: worker.taskName)
                    LabeledContent("状态", value: worker.status.title)
                    LabeledContent("已保存轮次", value: "\(worker.turns)")
                    LabeledContent("上下文大小", value: formatContextBytes(worker.contextBytes))
                    Text(verbatim: worker.message).textSelection(.enabled)
                    if let issue = worker.issue, !issue.isEmpty {
                        Text(verbatim: issue).foregroundStyle(.orange).textSelection(.enabled)
                    }
                    Text("标识 " + worker.id).font(.caption.monospaced()).textSelection(.enabled)
                }
                Section("影响说明") {
                    Text(warning)
                }
                Section("审阅备注（可选）") {
                    TextField("记录核对结果或释放原因", text: $note, axis: .vertical)
                        .lineLimit(2...5)
                }
                if requiresCheck {
                    Section {
                        Toggle(checkLabel, isOn: $checked)
                            .accessibilityIdentifier("bot-worker-abandon-checked")
                    }
                }
                Section {
                    Button(actionTitle, role: .destructive) {
                        do {
                            let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
                            try confirm(trimmed.isEmpty ? nil : trimmed, checked)
                            dismiss()
                        } catch {
                            message = error.localizedDescription
                        }
                    }
                    .disabled(!enabled || (requiresCheck && !checked))
                    .accessibilityIdentifier(submitID)
                }
                if !message.isEmpty {
                    Text(message).foregroundStyle(.red)
                }
            }
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("取消") { dismiss() } }
        }
    }
}
