import SwiftUI

@MainActor
struct BotMonitorView: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    @State private var repository = ""
    @State private var failures = true
    @State private var successes = false
    @State private var pushes = false
    @State private var pulls = false
    @State private var issues = false
    @State private var configured: BotMonitor.State?
    @State private var linked = false
    @State private var confirm = false
    @State private var notice = ""
    @State private var job: Task<Void,Never>?

    private var resolution: BotWorkspaceResolution { session.resolveBotWorkspace(for: bot.id) }
    private var project: String { resolution.binding?.folderID ?? "" }
    private var matches: Bool {
        resolution.isBoundHealthy && configured?.settings.project == project && configured?.settings.endpoint == session.endpoint
    }

    var body: some View {
        Form {
            if let state = configured {
                Section {
                    LabeledContent("仓库",value:state.settings.repository)
                    LabeledContent("本地项目",value:state.settings.project)
                    LabeledContent("中转站",value:state.settings.endpoint)
                    if let last = state.lastSuccess {
                        LabeledContent("上次成功",value:last.formatted(date:.abbreviated,time:.shortened))
                        LabeledContent("上次新事件",value:String(state.lastCount))
                    } else { Text("等待首次检查建立基线") }
                    if let issue = state.issue { Text(issue).foregroundStyle(.orange) }
                    if !matches { Text("当前项目或中转站不同，已暂缓检查。").foregroundStyle(.orange) }
                    Button("立即检查",systemImage:"arrow.clockwise") { check() }
                        .disabled(job != nil || !matches || !linked || !bot.enabled)
                        .accessibilityIdentifier("monitor-check")
                    Button("停止监控",role:.destructive) {
                        do {
                            job?.cancel()
                            try BotMonitor.disable(botID:bot.id)
                            configured = nil
                            notice = "已停止监控。已加入唤醒队列的事件请单独处理。"
                        } catch { notice = error.localizedDescription }
                    }.accessibilityIdentifier("monitor-off")
                } header: { Text("已保存的监控") }
            }
            if job != nil { ProgressView("正在检查 GitHub…") }
            if !notice.isEmpty { Text(notice).font(.callout).textSelection(.enabled) }
            if !linked { Text("请先在此 Bot 的连接器中允许 GitHub。").foregroundStyle(.orange) }
            Section {
                LabeledContent("绑定项目",value:resolution.isBoundHealthy ? project : "请先为该 Bot 绑定项目")
                LabeledContent("中转站",value:session.endpoint.isEmpty ? "请先配置模型" : session.endpoint)
                TextField("owner/repo 或 GitHub HTTPS 地址",text:$repository)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("monitor-repo")
                Toggle("工作流失败或超时",isOn:$failures)
                Toggle("工作流成功",isOn:$successes)
                Toggle("推送",isOn:$pushes)
                Toggle("拉取请求",isOn:$pulls)
                Toggle("议题",isOn:$issues)
                Button(configured == nil ? "开启监控" : "保存监控") { confirm = true }
                    .disabled(job != nil || !linked || !bot.enabled || !resolution.isBoundHealthy || project.isEmpty ||
                              session.endpoint.isEmpty || repository.isEmpty ||
                              !(failures || successes || pushes || pulls || issues))
                    .accessibilityIdentifier("monitor-save")
            } header: { Text("订阅事件") }
              footer: {
                Text("每个 Bot 可绑定一个仓库。首次检查或更改范围后只记录基线。前台运行时每 5 分钟读取最近 30 个工作流和 100 个仓库事件。长时间离线或事件量大时可能漏报。")
            }
        }
        .navigationTitle("GitHub 监控")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { load() }
        .onDisappear { job?.cancel() }
        .alert("允许定期读取 GitHub？",isPresented:$confirm) {
            Button("取消",role:.cancel) {}
            Button("确认") { enable() }
        } message: {
            Text("\(repository)\n使用当前 GitHub 账号读取所选事件。仓库名、事件类型、编号、构建状态和提交编号会进入唤醒队列，处理时可能发送给中转站。监控本身不触发构建。")
        }
    }

    private func load() {
        do {
            linked = try BotConnectors.load(botID:bot.id).github
            configured = try BotMonitor.load(botID:bot.id)
            if let config = configured?.settings {
                repository = config.repository
                failures = config.failures
                successes = config.successes
                pushes = config.pushes
                pulls = config.pulls
                issues = config.issues
            } else if repository.isEmpty, let folder = resolution.boundProjectRoot {
                repository = (try? GitHubProject(GitOperations.remote(folder,"origin")).slug) ?? ""
            }
        } catch { notice = error.localizedDescription }
    }

    private func enable() {
        do {
            let scope = try BotMonitor.Settings(repository:GitHubProject(repository).slug,project:project,
                endpoint:session.endpoint,failures:failures,successes:successes,pushes:pushes,pulls:pulls,issues:issues)
            _ = try GitHubAccount.token()
            try BotMonitor.enable(botID:bot.id,settings:scope)
            load()
            check()
        } catch { notice = error.localizedDescription }
    }

    private func check() {
        guard job == nil else { return }
        notice = ""
        job = Task {
            defer { job = nil }
            do {
                let count = try await BotMonitor.tick(botID:bot.id,project:project,endpoint:session.endpoint,force:true) {
                    try await MainActor.run { try GitHubAccount.token() }
                }
                if !Task.isCancelled { notice = "本次新增 \(count) 条唤醒事件" }
            } catch { if !Task.isCancelled { notice = error.localizedDescription } }
            configured = try? BotMonitor.load(botID:bot.id)
        }
    }
}
