import SwiftUI

@MainActor
struct BotSchedulesView: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    @State private var schedules = [BotSchedule]()
    @State private var events = [BotWake.Event]()
    @State private var editing: BotSchedule?
    @State private var removing: BotSchedule?
    @State private var issue = ""

    var body: some View {
        List {
            Section {
                Button("添加定时任务",systemImage:"plus.circle") { create() }
                    .accessibilityIdentifier("schedule-add")
                if !issue.isEmpty {
                    Text(issue).foregroundStyle(.orange).font(.footnote)
                }
            } footer: {
                Text("回到前台时合并补查。聊天创建的提醒和巡视直接回到原会话，模型任务按唤醒设置领取。")
            }
            Section("定时任务 · \(schedules.count)") {
                if schedules.isEmpty { Text("还没有定时任务").foregroundStyle(.secondary) }
                ForEach(schedules) { entry in
                    row(entry)
                }
            }
            Section("最近运行") {
                if events.isEmpty { Text("还没有运行记录").foregroundStyle(.secondary) }
                ForEach(events.prefix(100),id:\.id) { event in
                    history(event)
                }
            }
        }
        .navigationTitle("自动化").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("刷新",systemImage:"arrow.clockwise") { load() }
        }
        .onAppear { load() }
        .refreshable { load() }
        .sheet(item:$editing,onDismiss:load) { item in
            BotScheduleEditor(item:item)
        }
        .alert("删除定时任务？",isPresented:Binding(get:{ removing != nil },set:{ if !$0 { removing = nil } }),
               presenting:removing) { entry in
            Button("取消",role:.cancel) {}
            Button("删除",role:.destructive) { perform { try BotSchedules().remove(entry) } }
        } message: { item in
            Text("停止今后的“\(item.title)”触发，保留事件记录。")
        }
    }

    private func row(_ item:BotSchedule) -> some View {
        VStack(alignment:.leading,spacing:7) {
            HStack {
                Text(item.title).font(.headline)
                Spacer()
                Toggle("启用",isOn:Binding(get:{ item.enabled },set:{ value in
                    var updated = item
                    updated.enabled = value
                    perform { try BotSchedules().save(updated) }
                })).labelsHidden().accessibilityLabel("启用 \(item.title)").disabled(item.automation?.fired == true)
            }
            Text(item.detail + " · " + item.zoneID).font(.subheadline)
            Text(item.project + " · " + item.endpoint)
                .foregroundStyle(.secondary).font(.caption).lineLimit(2)
            if let date = item.nextFire, let zone = TimeZone(identifier:item.zoneID) {
                Text("下次 \(date.formatted(.dateTime.year().month().day().hour().minute().timeZone().withZone(zone)))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if item.automation?.single == true { Text(item.automation?.fired == true ? "已触发" : "在聊天中修改条件") }
                else { Button("编辑") { editing = item } }
                Spacer()
                Button("删除",role:.destructive) { removing = item }
            }.font(.subheadline).buttonStyle(.borderless)
        }.padding(.vertical,4)
    }

    private func history(_ event:BotWake.Event) -> some View {
        let title = schedules.first { event.key.hasPrefix($0.keyPrefix) }?.title ?? "已删除的计划"
        let states = ["pending":"待处理","running":"执行中","succeeded":"已完成",
                      "failed":"失败","cancelled":"已取消","interrupted":"已中断"]
        return DisclosureGroup {
            Text(event.prompt).font(.callout).textSelection(.enabled)
            if let text = event.result, !text.isEmpty {
                Text(text).font(.callout).textSelection(.enabled)
            }
        } label: {
            VStack(alignment:.leading,spacing:5) {
                Text(title).lineLimit(1)
                Text((states[event.status.rawValue] ?? event.status.rawValue) + " · " + event.dueAt.formatted())
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func load() {
        perform {}
    }

    private func perform(_ body:() throws -> Void) {
        do {
            try body()
            schedules = try BotSchedules().list(botID:bot.id)
            events = try BotWake().list(botID:bot.id).filter {
                ["schedule",BotAutomation.localKind,BotAutomation.taskKind].contains($0.kind)
            }.sorted { $0.created > $1.created }
            issue = ""
        } catch { issue = error.localizedDescription }
    }

    private func create() {
        let resolution = session.resolveBotWorkspace(for: bot.id)
        guard let scopeID = resolution.scopeProjectID, let endpoint = try? session.connection().endpoint else {
            issue = resolution.issueMessage ?? "请先在设置中保存 HTTPS 中转站和模型，并确保该 Bot 的工作空间可用。"
            return
        }
        do {
            var item = BotSchedule(botID:bot.id,project:scopeID,endpoint:endpoint.absoluteString)
            item.automation = BotAutomation(origin:try session.automationOrigin(bot),key:item.id,action:.task)
            editing = item
        } catch { issue = error.localizedDescription }
    }
}

private extension Date.FormatStyle {
    func withZone(_ zone: TimeZone) -> Self {
        var copy = self
        copy.timeZone = zone
        return copy
    }
}

private struct BotScheduleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var item: BotSchedule
    @State private var issue = ""
    private let weekdays = ["周日","周一","周二","周三","周四","周五","周六"]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("标题",text:$item.title).accessibilityIdentifier("schedule-title")
                    TextField("希望 Bot 做什么？",text:$item.prompt,axis:.vertical)
                        .lineLimit(3...8).accessibilityIdentifier("schedule-prompt")
                    Toggle("启用",isOn:$item.enabled)
                } footer: {
                    Text("任务仅在 \(item.project) 使用 \(item.endpoint) 时处理。不要填写凭据。自动执行会消耗模型额度。")
                }
                Section {
                    Picker("周期",selection:$item.frequency) {
                        ForEach(BotSchedule.Frequency.allCases,id:\.self) { Text($0.label).tag($0) }
                    }.accessibilityIdentifier("schedule-frequency")
                    if item.frequency == .weekly {
                        Picker("星期",selection:$item.weekday) {
                            ForEach(1...7,id:\.self) { n in Text(weekdays[n-1]).tag(n) }
                        }
                    }
                    if item.frequency != .cron {
                        if item.frequency != .hourly {
                            Picker("小时",selection:$item.hour) {
                                ForEach(0..<24,id:\.self) { n in Text("\(n) 时").tag(n) }
                            }
                        }
                        Picker("分钟",selection:$item.minute) {
                            ForEach(0..<60,id:\.self) { n in Text("\(n) 分").tag(n) }
                        }
                    }
                    if item.frequency == .cron || item.frequency == .rrule {
                        TextField(item.frequency == .cron ? "0 9 * * 1-5" : "FREQ=WEEKLY;BYDAY=MO,FR",
                                  text:$item.expression,axis:.vertical)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityIdentifier("schedule-expression")
                    }
                    NavigationLink {
                        ScheduleZonePicker(zone:$item.zoneID)
                    } label: {
                        LabeledContent("时区",value:item.zoneID)
                    }
                } footer: {
                    if item.frequency == .cron {
                        Text("五段数字 Cron，依次为分、时、日、月、星期（周日 0 或 7）。支持 *、列表、范围和步长。")
                    } else if item.frequency == .rrule {
                        Text("支持 HOURLY、DAILY、WEEKLY 和 BYDAY、BYHOUR、BYMINUTE。每周须指定 BYDAY。未指定时分沿用所选时间，每小时默认忽略小时。")
                    } else {
                        Text("按所选时区触发。夏令时跳过不存在的时刻，重复的时刻只取第一次。")
                    }
                }
                if !issue.isEmpty { Text(issue).foregroundStyle(.orange) }
            }
            .navigationTitle(item.revision == 0 ? "新建定时任务" : "编辑定时任务")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) {
                    Button("保存") {
                        do { try BotSchedules().save(item); dismiss() }
                        catch { issue = error.localizedDescription }
                    }.accessibilityIdentifier("schedule-save")
                }
            }
        }
    }
}

private struct ScheduleZonePicker: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var zone: String
    @State private var query = ""
    private var choices: [String] {
        let all = Set(TimeZone.knownTimeZoneIdentifiers + [TimeZone.current.identifier,"UTC",zone])
        return all.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }.sorted()
    }
    var body: some View {
        List(choices,id:\.self) { value in
            Button {
                zone = value
                dismiss()
            } label: {
                HStack {
                    Text(value)
                    Spacer()
                    if value == zone { Image(systemName:"checkmark") }
                }
            }
        }.searchable(text:$query,prompt:"搜索时区").navigationTitle("时区")
    }
}
