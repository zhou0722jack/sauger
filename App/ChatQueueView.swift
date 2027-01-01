import SwiftUI

struct ChatQueueStrip: View {
    @EnvironmentObject private var app: Session
    let box: ChatOutbox
    @State private var editing: ChatOutbox.Item?
    @State private var selected = Set<UUID>()
    @State private var text = ""

    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            if let sent = box.submitting.first {
                status(app.busy ? "插话待回执" : "插话未确认",sent)
            } else if let pending = box.steering.first {
                status("等待下一处理节点",pending)
            } else if let delivered = box.delivered.last {
                status("插话已送达",delivered)
            }
            if !box.waiting.isEmpty {
                HStack {
                    Text(app.busy && box.active != nil ? "排队中 · \(box.waiting.count)" : "队列暂停 · \(box.waiting.count)")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if selected.count >= 2 {
                        Button(app.recovery == nil ? "合并发送" : "合并所选") {
                            app.mergeWaiting(selected)
                            selected.removeAll()
                        }
                    }
                    if !app.busy && app.recovery == nil {
                        Button("顺序发送") { app.sendWaiting() }
                            .accessibilityIdentifier("chat-queue-continue")
                    }
                }
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack(spacing:8) {
                        ForEach(box.waiting) { item in card(item) }
                    }
                }
            }
        }
        .font(.caption)
        .padding(.horizontal,12)
        .onChange(of:box.waiting.map(\.id)) { _, ids in selected.formIntersection(ids) }
        .sheet(item:$editing,onDismiss:{
            if app.currentID == box.conversation { app.editingQueuedMessage = nil }
        }) { item in
            let commandIssue = queueCommandIssue(text)
            NavigationStack {
                Form {
                    Section("等待中的消息") {
                        TextEditor(text:$text).frame(minHeight:140)
                        if let commandIssue {
                            Text(commandIssue).foregroundStyle(.orange)
                                .accessibilityIdentifier("chat-queue-command-warning")
                        }
                        Text(details(item)).foregroundStyle(.secondary)
                    }
                }
                .navigationTitle("编辑消息")
                .toolbar {
                    ToolbarItem(placement:.cancellationAction) { Button("取消") { editing = nil } }
                    ToolbarItem(placement:.confirmationAction) {
                        Button("保存") {
                            app.changeWaiting { try $0.edit(item.id,text:text) }
                            editing = nil
                        }.disabled(commandIssue != nil)
                    }
                }
            }.presentationDetents([.medium,.large])
        }
    }

    private func queueCommandIssue(_ text: String) -> String? {
        do {
            try ChatSlashCommandParser.requireOrdinaryMessage(text)
            return nil
        } catch { return error.localizedDescription }
    }

    private func status(_ label: String, _ item: ChatOutbox.Item) -> some View {
        Label(label + " · " + item.prompt,systemImage:"bubble.left")
            .foregroundStyle(.secondary).lineLimit(1)
    }

    private func details(_ item: ChatOutbox.Item) -> String {
        let names = item.attachments.compactMap { box.files[$0]?.name }
        return (item.skills.map { "$" + $0 } + names.map { "📎 " + $0 }).joined(separator:" · ")
    }

    private func card(_ item: ChatOutbox.Item) -> some View {
        HStack(spacing:5) {
            Button {
                if !selected.insert(item.id).inserted { selected.remove(item.id) }
            } label: {
                Image(systemName:selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
                    .frame(width:26,height:40)
            }.accessibilityLabel("选择合并")
            VStack(alignment:.leading,spacing:2) {
                Text(item.text.isEmpty ? item.prompt : item.text).lineLimit(2)
                if item.id == app.nextOnly { Text("下一条单发").foregroundStyle(Color.accentColor) }
                if !details(item).isEmpty { Text(details(item)).foregroundStyle(.secondary).lineLimit(1) }
            }.frame(width:148,alignment:.leading)
            Menu {
                Button("编辑",systemImage:"pencil") {
                    app.editingQueuedMessage = item.id
                    text = item.text
                    editing = item
                }
                if app.acceptingSteering {
                    Button("转为插话",systemImage:"bolt") {
                        app.steerQueued(item.id)
                    }
                }
                if app.recovery == nil && (!app.busy || box.active != nil) {
                    Button(app.busy ? "下一条单发，暂停其余" : "单独发送",systemImage:"arrow.up") {
                        app.sendWaiting(item.id)
                    }
                }
                if let first = box.waiting.first, first.id != item.id {
                    Button("移到最前",systemImage:"arrow.up.to.line") {
                        app.changeWaiting { try $0.move(item.id,to:first.id) }
                    }
                }
                Button("删除",systemImage:"trash",role:.destructive) {
                    app.changeWaiting { try $0.remove(item.id) }
                }
            } label: {
                Image(systemName:"ellipsis").frame(width:32,height:40)
            }.accessibilityLabel("队列操作")
        }
        .padding(.horizontal,5).padding(.vertical,3)
        .background(surface,in:RoundedRectangle(cornerRadius:12))
        .draggable(item.id.uuidString)
        .dropDestination(for:String.self) { values,_ in
            guard let raw = values.first, let id = UUID(uuidString:raw),
                  box.waiting.contains(where: { $0.id == id }) else { return false }
            app.changeWaiting { try $0.move(id,to:item.id) }
            return true
        }
    }
}

struct ChatResumePanel: View {
    @EnvironmentObject private var app: Session
    let box: ChatOutbox
    let recovery: TaskRecovery
    @State private var review = false
    @State private var abandon = false
    private var needsReview: Bool { box.requiresCheck || box.missingLegacyReceipt(in:app.ordinaryHistory) }

    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            Text(recovery.reason.title + " · 队列已暂停").font(.subheadline.bold())
            Text(recovery.prompt).lineLimit(2)
            if let tool = box.lastTool ?? box.uncertain { Text(tool.summary).foregroundStyle(.secondary) }
            HStack {
                Button(needsReview ? "核对后续接" : "继续未完成步骤") {
                    if needsReview { review = true }
                    else { app.resumeOrdinary(verified:false) }
                }.accessibilityIdentifier("prepare-resume")
                Spacer()
                Button("放弃本轮",role:.destructive) { abandon = true }
            }.buttonStyle(.bordered)
        }
        .font(.caption).padding(10).background(surface,in:RoundedRectangle(cornerRadius:12))
        .padding(.horizontal,10)
        .confirmationDialog("放弃本轮并移除相关附件？等待队列仍会保留。",isPresented:$abandon,titleVisibility:.visible) {
            Button("放弃本轮",role:.destructive) { app.dismissResume() }
        }
        .sheet(isPresented:$review) {
            NavigationStack {
                List {
                    Section("先核对实际状态") {
                        if box.missingLegacyReceipt(in:app.ordinaryHistory) {
                            Text("旧版记录只保留了摘要，无法确认完整工具回执，请先检查操作结果。")
                        }
                        if let tool = box.lastTool { toolResult(tool) }
                        if let tool = box.uncertain, tool.id != box.lastTool?.id { toolResult(tool) }
                        if let running = box.runningCommands, !running.isEmpty {
                            Text("未确认退出的命令会话：" + running.keys.sorted().map(String.init).joined(separator:"、"))
                        }
                        Text("请先查看文件、Git 状态和外部任务，确认上次操作是否生效。续接后只处理剩余步骤。")
                        if box.pauseAfterActive == true { Text("本轮为单发，完成后其余队列保持暂停。") }
                    }
                    if !box.submitting.isEmpty {
                        Section("未收到模型回执，续接时将包含以下要求") {
                            ForEach(box.submitting) { Text($0.prompt) }
                        }
                    }
                    Button("我已核对，继续未完成步骤") {
                        review = false
                        app.resumeOrdinary(verified:true)
                    }
                }
                .navigationTitle("核对中断任务")
                .toolbar { ToolbarItem(placement:.cancellationAction) { Button("返回核对") { review = false } } }
            }
        }
    }

    private func toolResult(_ tool: ChatOutbox.Tool) -> some View {
        VStack(alignment:.leading,spacing:4) {
            Text(tool.summary).bold()
            if let output = tool.output ?? (app.ordinaryHistory.last(where:{ $0["call_id"] as? String == tool.id && $0["output"] != nil })?["output"] as? String) {
                Text(verbatim:String(output.prefix(1000))).font(.caption.monospaced()).textSelection(.enabled)
            }
        }
    }
}

struct ChatSkillPicker: View {
    @EnvironmentObject private var app: Session
    @Environment(\.dismiss) private var dismiss
    @State private var ids = [String]()
    @State private var issue: String?

    var body: some View {
        NavigationStack {
            List {
                if let issue { Text(issue) }
                else if ids.isEmpty { Text("当前项目没有可选技能，也可在消息中输入 $技能名。") }
                ForEach(ids,id:\.self) { id in
                    Button {
                        if app.selectedChatSkills.contains(id) { app.selectedChatSkills.removeAll { $0 == id } }
                        else { app.selectedChatSkills.append(id) }
                    } label: {
                        HStack {
                            Text("$" + id)
                            Spacer()
                            if app.selectedChatSkills.contains(id) { Image(systemName:"checkmark") }
                        }
                    }
                }
            }
            .navigationTitle("选择技能")
            .toolbar { ToolbarItem(placement:.confirmationAction) { Button("完成") { dismiss() } } }
            .task(id:app.currentID) {
                guard let root = app.folder else { return }
                do {
                    let names = try await Task.detached(priority:.userInitiated) {
                        try ProjectSkills.catalog(Workspace(root)).entries.map(\.id)
                    }.value
                    if !Task.isCancelled { ids = names }
                } catch { issue = error.localizedDescription }
            }
        }.presentationDetents([.medium,.large])
    }
}
