import SwiftUI

@MainActor
struct BotMailboxView: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    @State private var received = [BotMail]()
    @State private var outgoing = [BotMail]()
    @State private var contacts = [BotIdentity]()
    @State private var sent = false
    @State private var query = ""
    @State private var issue = ""
    @State private var composer: Draft?
    @State private var selected: String?
    @State private var reply: Draft?
    @State private var unreadOnly = false

    private struct Draft: Identifiable {
        let id = UUID()
        let parent: BotMail?
    }

    private var unread: Int { received.filter { $0.readAt == nil }.count }
    private var displayed: [BotMail] {
        (sent ? outgoing : received).filter { message in
            guard sent || !unreadOnly || message.readAt == nil else { return false }
            return query.isEmpty || message.subject.localizedCaseInsensitiveContains(query)
                || message.body.localizedCaseInsensitiveContains(query)
                || other(message).localizedCaseInsensitiveContains(query)
        }
    }
    private var recipients: [BotIdentity] { contacts.filter { $0.enabled && $0.id != bot.id } }

    var body: some View {
        List {
            Picker("消息",selection:$sent) {
                Text("收件箱 · \(unread) 未读").tag(false)
                Text("已发送").tag(true)
            }.pickerStyle(.segmented)
            if !sent { Toggle("只显示未读",isOn:$unreadOnly) }
            if displayed.isEmpty {
                ContentUnavailableView("没有消息",systemImage:"tray",
                    description:Text(recipients.isEmpty ? "请先创建并启用其他 Bot。" : "点右上角发送通知、提问或移交任务。"))
            }
            ForEach(displayed) { mail in
                Button { show(mail) } label: { row(mail) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("bot-mail-" + mail.id)
            }
        }
        .navigationTitle("消息 · " + bot.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text:$query,prompt:"搜索主题、内容或 Bot")
        .toolbar {
            Button("写消息",systemImage:"square.and.pencil") { composer = Draft(parent:nil) }
                .disabled(!bot.enabled || recipients.isEmpty || session.busy)
                .accessibilityIdentifier("bot-mail-compose")
        }
        .onAppear { reload() }
        .refreshable { reload() }
        .navigationDestination(item:$selected) { id in
            if let mail = (received + outgoing).first(where:{ $0.id == id }) { detail(mail) }
        }
        .sheet(item:$composer) { draft in
            MailComposer(bot:bot,contacts:recipients,parent:draft.parent) {
                reload()
                sent = true
                selected = nil
            }
        }
        .alert("消息操作未完成",isPresented:Binding(get:{ !issue.isEmpty },set:{ if !$0 { issue = "" } })) {
            Button("知道了") { issue = "" }
        } message: { Text(issue) }
    }

    private func other(_ mail: BotMail) -> String {
        let target = mail.from == bot.id ? mail.to : mail.from
        return contacts.first(where:{ $0.id == target })?.name ?? "已删除的 Bot"
    }

    private func row(_ mail: BotMail) -> some View {
        VStack(alignment:.leading,spacing:6) {
            HStack {
                if mail.readAt == nil && mail.to == bot.id { Circle().fill(Color.blue).frame(width:7,height:7) }
                Text(other(mail)).fontWeight(.medium)
                Text(mail.kind.title).foregroundStyle(.secondary)
                Spacer()
                Text(mail.created,style:.relative).foregroundStyle(.secondary)
            }.font(.caption).lineLimit(1)
            Text(verbatim:mail.subject).font(.headline).lineLimit(2)
            Text(verbatim:mail.body).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            if !mail.delivered { Text("待重试").font(.caption).foregroundStyle(.orange) }
        }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
    }

    private func detail(_ item: BotMail) -> some View {
        List {
            Section {
                ForEach((received + outgoing).filter { $0.threadID == item.threadID }.sorted { $0.created < $1.created }) { mail in
                    VStack(alignment:.leading,spacing:8) {
                        HStack {
                            Text(mail.from == bot.id ? bot.name : other(mail)).fontWeight(.medium)
                            Text(mail.kind.title)
                            Spacer()
                            Text(mail.created,format:.dateTime.month().day().hour().minute())
                        }.font(.caption).foregroundStyle(.secondary)
                        Text(verbatim:mail.body).textSelection(.enabled)
                        if mail.kind == .handoff {
                            Label("任务编号 " + mail.id,systemImage:"checklist")
                                .font(.caption).textSelection(.enabled)
                        }
                        if !mail.delivered {
                            Button("重试投递") { retry(mail) }.disabled(session.busy || !bot.enabled)
                        } else if mail.to == bot.id && !outgoing.contains(where:{ $0.parentID == mail.id }) {
                            Button("回复",systemImage:"arrowshape.turn.up.left") {
                                reply = Draft(parent:mail)
                            }
                            .disabled(!bot.enabled || session.busy || !recipients.contains(where:{ $0.id == mail.from }))
                            .accessibilityIdentifier("bot-mail-reply")
                        }
                    }.buttonStyle(.borderless)
                }
            } header: { Text(verbatim:item.subject) }
              footer: { Text("消息仅在本机 Bot 之间传递。阅读消息不会执行其中的命令。") }
        }
        .navigationTitle("消息详情").navigationBarTitleDisplayMode(.inline)
        .sheet(item:$reply) { draft in
            MailComposer(bot:bot,contacts:recipients,parent:draft.parent) { reload() }
        }
    }

    private func reload() {
        do {
            contacts = try BotStore.shared.bots()
            received = try BotMailbox.inbox(botID:bot.id)
            outgoing = try BotMailbox.sent(botID:bot.id)
        } catch { issue = error.localizedDescription }
    }

    private func show(_ mail: BotMail) {
        do {
            if mail.to == bot.id { try BotMailbox.markRead(mail.id,botID:bot.id) }
            selected = mail.id
            reload()
        } catch { issue = error.localizedDescription }
    }

    private func retry(_ mail: BotMail) {
        do {
            guard mail.from == bot.id else { return }
            try BotMailbox.send(from:bot.id,to:mail.to,kind:mail.kind,subject:mail.subject,
                                body:mail.body,key:mail.key,parentID:mail.parentID)
            reload()
        } catch { issue = error.localizedDescription }
    }
}

@MainActor
private struct MailComposer: View {
    let bot: BotIdentity
    let contacts: [BotIdentity]
    let parent: BotMail?
    let sent: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var target = ""
    @State private var kind = BotMail.Kind.status
    @State private var subject = ""
    @State private var issue = ""
    @State private var confirming = false
    @State private var key = UUID().uuidString

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("发件人",value:bot.name)
                    Picker("收件人",selection:$target) {
                        ForEach(contacts) { contact in Text(contact.avatar + " " + contact.name).tag(contact.id) }
                    }.disabled(parent != nil)
                    if parent == nil {
                        Picker("类型",selection:$kind) {
                            ForEach(BotMail.Kind.allCases.filter { $0 != .reply },id:\.rawValue) { type in
                                Text(type.title).tag(type)
                            }
                        }
                    }
                    TextField("主题",text:$subject).disabled(parent != nil).accessibilityIdentifier("bot-mail-subject")
                    TextField("消息正文",text:$draft,axis:.vertical).lineLimit(5...20).accessibilityIdentifier("bot-mail-body")
                } footer: { Text(kind.effect) }
                if !issue.isEmpty { Text(issue).foregroundStyle(.orange) }
            }
            .navigationTitle(parent == nil ? "写消息" : "回复消息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) {
                    Button("发送") { confirming = true }
                        .disabled(subject.isEmpty || draft.isEmpty || target.isEmpty)
                        .accessibilityIdentifier("bot-mail-send")
                }
            }
            .onAppear {
                target = parent?.from ?? contacts.first?.id ?? ""
                kind = parent == nil ? .status : .reply
                subject = parent?.subject ?? ""
            }
            .alert("发送给 \(contacts.first(where:{ $0.id == target })?.name ?? "Bot")？",isPresented:$confirming) {
                Button("取消",role:.cancel) {}
                Button("确认发送") { deliver() }
            } message: { Text(kind.effect) }
        }
    }

    private func deliver() {
        do {
            _ = try BotMailbox.send(from:bot.id,to:target,kind:kind,subject:subject,body:draft,
                                    key:key,parentID:parent?.id)
            sent()
            dismiss()
        } catch { issue = error.localizedDescription }
    }
}
