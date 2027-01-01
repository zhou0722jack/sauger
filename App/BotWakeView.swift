import SwiftUI

@MainActor
struct BotWakeView: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    @State private var events = [BotWake.Event]()
    @State private var enabled = false
    @State private var otherRoute = false
    @State private var issue = ""
    @State private var confirmation: Confirmation?
    private let queue = BotWake()

    private enum Confirmation: Identifiable {
        case enable, retry(BotWake.Event), clear
        var id: String {
            switch self {
            case .enable: return "enable"
            case .retry(let event): return event.id
            case .clear: return "clear"
            }
        }
    }

    private var resolution: BotWorkspaceResolution { session.resolveBotWorkspace(for: bot.id) }
    private var project: String? { resolution.scopeProjectID }
    private var targetReady: Bool { bot.enabled && project != nil && !session.endpoint.isEmpty }
    private var waiting: [BotWake.Event] {
        events.filter { $0.status == .pending || $0.status == .running }
            .sorted { $0.dueAt < $1.dueAt }
    }
    private var attention: [BotWake.Event] {
        events.filter { $0.status == .failed || $0.status == .interrupted }
    }
    private var history: [BotWake.Event] {
        events.filter { $0.status == .cancelled || $0.status == .succeeded }
    }

    var body: some View {
        List {
            Section {
                Toggle("自动处理到期事件",isOn:Binding(get:{ enabled },set:{ value in
                    if value { confirmation = .enable }
                    else { change { try queue.setAutomatic(false,botID:bot.id) } }
                }))
                .disabled(!enabled && !targetReady)
                .accessibilityIdentifier("wake-automatic")
                if otherRoute {
                    Text("已绑定其他项目或中转站。要改用当前设置，请先关闭再开启。")
                        .font(.footnote).foregroundStyle(.orange)
                } else if !targetReady {
                    Text(resolution.issueMessage ?? "请先启用 Bot 并连接 HTTPS 模型接口。").font(.footnote).foregroundStyle(.secondary)
                } else if enabled {
                    LabeledContent("工作范围",value:resolution.displayLocation)
                    Text(verbatim:session.endpoint).font(.caption).foregroundStyle(.secondary)
                }
            } header: { Text(bot.name) }
              footer: {
                  Text("在应用前台且空闲时处理，可能产生模型费用。中断的事件需要核对，再手动重排。")
              }
            if !issue.isEmpty { Text(issue).foregroundStyle(.orange) }
            if events.isEmpty {
                ContentUnavailableView("暂无唤醒事件",systemImage:"bell",
                    description:Text("来自定时任务、消息和构建监控的事件会在这里显示。"))
            }
            if !attention.isEmpty {
                Section("需要核对") { ForEach(attention) { eventRow($0) } }
            }
            if !waiting.isEmpty {
                Section("处理队列") { ForEach(waiting) { eventRow($0) } }
            }
            if !history.isEmpty {
                Section("已结束") {
                    ForEach(history) { eventRow($0) }
                    Button("清理已结束记录",role:.destructive) { confirmation = .clear }
                }
            }
        }
        .navigationTitle("事件唤醒").navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("刷新",systemImage:"arrow.clockwise") { reload() } }
        .onAppear { reload() }
        .onChange(of:session.scope) { _,_ in reload() }
        .onReceive(NotificationCenter.default.publisher(for:.botWakeChanged).receive(on:RunLoop.main)) { notification in
            if notification.object == nil || notification.object as? String == bot.id { reload() }
        }
        .alert(item:$confirmation) { action in
            switch action {
            case .enable:
                return Alert(title:Text("允许自动处理事件？"),
                             message:Text("将使用当前项目 \(project ?? "") 和中转站 \(session.endpoint) 只读处理已到期及以后的事件。会发送事件内容、Bot 人格与记忆及按需读取的项目源码，可能产生模型费用。"),
                             primaryButton:.default(Text("开启")) {
                                change { try queue.setAutomatic(true,botID:bot.id,project:project,endpoint:session.endpoint) }
                             },secondaryButton:.cancel(Text("取消")))
            case .retry(let event):
                return Alert(title:Text("已核对上次操作？"),
                             message:Text("请先检查文件、提交和云端任务。重新排队可能重复执行已生效的操作。"),
                             primaryButton:.destructive(Text("已核对，重新排队")) {
                                change { try queue.retry(event) }
                             },secondaryButton:.cancel(Text("取消")))
            case .clear:
                return Alert(title:Text("移除已完成和已取消的记录？"),
                             message:Text("只保留用于防止重复派发的事件标识。"),
                             primaryButton:.destructive(Text("清理")) {
                                change { try queue.clearHistory(botID:bot.id) }
                             },secondaryButton:.cancel(Text("取消")))
            }
        }
    }

    private func eventRow(_ event: BotWake.Event) -> some View {
        DisclosureGroup {
            VStack(alignment:.leading,spacing:10) {
                Text(verbatim:event.prompt).textSelection(.enabled)
                if let target = event.project { LabeledContent("项目",value:target) }
                if let endpoint = event.endpoint { Text(verbatim:endpoint).font(.caption) }
                if let text = event.result, !text.isEmpty {
                    Text(verbatim:text).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if event.status == .pending {
                    if !event.matches(project:project,endpoint:session.endpoint) {
                        Text("请切换到对应的项目和中转站。").foregroundStyle(.orange)
                    } else {
                        TimelineView(.periodic(from:.now,by:1)) { context in
                            Button("立即处理",systemImage:"play") {
                                change { try session.consumeEvent(event) }
                            }
                            .disabled(!targetReady || session.busy || event.dueAt > context.date)
                            .accessibilityIdentifier("wake-run-" + event.id)
                        }
                    }
                }
                if event.status == .failed || event.status == .interrupted {
                    Button("核对并重新排队",systemImage:"arrow.clockwise") { confirmation = .retry(event) }
                }
                if [.failed,.interrupted,.pending].contains(event.status) {
                    Button("取消事件",role:.destructive) {
                        change { try queue.cancel(id:event.id,botID:bot.id) }
                    }
                }
            }.buttonStyle(.borderless).padding(.vertical,8)
        } label: {
            VStack(alignment:.leading,spacing:5) {
                let kinds = ["mail":"消息","schedule":"定时任务","github":"GitHub","gate":"决策",
                             "worker":"子代理","upkeep":"记忆整理","group":"群聊",BotItemHandoff.kind:"转交待办"]
                Text("\(kinds[event.kind] ?? event.kind) · \(event.status.title)").font(.subheadline.weight(.medium))
                Text(verbatim:event.prompt).lineLimit(2).foregroundStyle(.secondary)
                Text(event.dueAt.formatted() + " · 已执行 \(event.attempt) 次")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func change(_ work: () throws -> Void) {
        do { try work(); reload() }
        catch { issue = error.localizedDescription }
    }

    private func reload() {
        do {
            events = try queue.list(botID:bot.id)
            enabled = try queue.automatic(botID:bot.id)
            otherRoute = try enabled && !queue.automatic(botID:bot.id,project:project,endpoint:session.endpoint)
            issue = ""
        } catch { issue = error.localizedDescription }
    }
}
