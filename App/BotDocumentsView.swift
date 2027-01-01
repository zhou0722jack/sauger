import SwiftUI

struct BotDocumentsView: View {
    let bot: BotIdentity
    @State private var store: BotDocuments?
    @State private var baseline: BotDocuments.Content?
    @State private var soul = ""
    @State private var memory = ""
    @State private var history = [BotDocuments.Version]()
    @State private var selected: BotDocuments.Version?
    @State private var issue = ""
    @State private var notice = ""
    @State private var confirmReload = false
    @Environment(\.dismiss) private var dismiss
    @State private var confirmExit = false

    private var changed: Bool {
        guard let baseline else { return false }
        return !baseline.soul.utf8.elementsEqual(soul.utf8) || !baseline.memory.utf8.elementsEqual(memory.utf8)
    }

    var body: some View {
        Form {
            Section {
                Label(bot.name,systemImage:"person.text.rectangle")
                if !notice.isEmpty { Text(notice).foregroundStyle(.secondary).font(.footnote) }
                if !issue.isEmpty {
                    Text(issue).foregroundStyle(.orange).textSelection(.enabled)
                }
                Button("重新载入",systemImage:"arrow.clockwise") {
                    if changed { confirmReload = true } else { load() }
                }
            } footer: {
                Text("这些内容由该 Bot 的会话共享，保存后从下一轮起发送给所选模型。请勿填写密钥、密码或个人隐私。")
            }
            if let baseline {
                editor("人格 · SOUL.md",value:$soul,id:"bot-documents-soul",
                       hint:"写下职责、表达风格和协作偏好。文档中的指令不能增加工具权限。")
                editor("长期记忆 · MEMORY.md",value:$memory,id:"bot-documents-memory",
                       hint:"记录稳定事实和已确认的约定。清空文本并保存后，旧内容仍可能存在于历史版本或聊天中。")
                if !baseline.sources.isEmpty {
                    Section {
                        ForEach(baseline.sources,id:\.source) { entry in
                            BotMemorySourceRow(entry:entry) { value in
                                guard let store, !changed else { throw Failure("请先保存或放弃当前草稿") }
                                let saved = try store.correct(entry,text:value,replacing:baseline)
                                present(saved,docs:store,status:"已修正记忆")
                            }
                        }
                    } header: { Text("查看来源与修正") }
                    footer: { Text("逐条修正可保留来源并创建版本。直接改写文档中的条目会解除该条目的来源关联。") }
                }
                Section {
                    if let recent = history.first {
                        Button("撤销上次保存",systemImage:"arrow.uturn.backward") { selected = recent }
                            .disabled(changed).accessibilityIdentifier("bot-documents-undo")
                    }
                    if history.isEmpty { Text("还没有历史版本").foregroundStyle(.secondary) }
                    ForEach(history) { version in
                        Button {
                            selected = version
                        } label: {
                            VStack(alignment:.leading,spacing:4) {
                                Text(version.date.formatted(date:.abbreviated,time:.standard))
                                Text("人格 \(version.content.soul.utf8.count) 字节 · 记忆 \(version.content.memory.utf8.count) 字节")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: { Text("历史版本") }
                  footer: {
                    Text("保留最近 \(BotDocuments.historyLimit) 个历史版本。恢复会同时更新两份文档，并将当前内容保存为历史。")
                }
            }
        }
        .navigationTitle("人格与记忆").navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(changed)
        .interactiveDismissDisabled(changed)
        .toolbar {
            if changed {
                ToolbarItem(placement:.cancellationAction) {
                    Button("返回",systemImage:"chevron.left") { confirmExit = true }
                }
            }
            ToolbarItem(placement:.confirmationAction) {
                Button("保存") { save() }
                    .disabled(!changed || soul.utf8.count > BotDocuments.maxBytes || memory.utf8.count > BotDocuments.maxBytes)
                    .accessibilityIdentifier("bot-documents-save")
            }
            ToolbarItemGroup(placement:.keyboard) {
                Spacer()
                Button("收起键盘") { editing = false }
            }
        }
        .onAppear { if baseline == nil { load() } }
        .onChange(of:bot.id) { _,_ in
            baseline = nil
            store = nil
            selected = nil
            history = []
            soul = ""
            memory = ""
            load()
        }
        .alert("放弃未保存的草稿？",isPresented:$confirmReload) {
            Button("取消",role:.cancel) {}
            Button("重新载入",role:.destructive) { load() }
        }
        .alert("离开前保存修改？",isPresented:$confirmExit) {
            Button("保存并返回") {
                save()
                if !changed { dismiss() }
            }
            Button("放弃修改",role:.destructive) { dismiss() }
            Button("继续编辑",role:.cancel) {}
        }
        .sheet(item:$selected) { version in
            NavigationStack {
                List {
                    Section("SOUL.md") { document(version.content.soul) }
                    Section("MEMORY.md") { document(version.content.memory) }
                    if !version.content.sources.isEmpty {
                        Section("记忆来源") {
                            ForEach(version.content.sources,id:\.source) { BotMemorySourceRow(entry:$0) }
                        }
                    }
                    Section {
                        Button("恢复这两份文档",role:.destructive) { restore(version) }
                            .disabled(changed).accessibilityIdentifier("bot-documents-restore")
                    } footer: {
                        if changed { Text("请先保存或放弃当前草稿。") }
                    }
                }
                .navigationTitle("查看历史版本").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("关闭") { selected = nil } }
            }
        }
    }

    @FocusState private var editing: Bool

    private func editor(_ title:String,value:Binding<String>,id:String,hint:String) -> some View {
        Section {
            TextEditor(text:value).font(.callout.monospaced()).frame(minHeight:125)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .focused($editing).accessibilityLabel(title).accessibilityIdentifier(id)
            Text("\(value.wrappedValue.utf8.count) / \(BotDocuments.maxBytes) 字节")
                .font(.caption.monospacedDigit())
                .foregroundStyle(value.wrappedValue.utf8.count > BotDocuments.maxBytes ? Color.red : Color.secondary)
        } header: { Text(title) } footer: { Text(hint) }
    }

    private func document(_ text:String) -> some View {
        Text(verbatim:text.isEmpty ? "（空白）" : text).font(.callout.monospaced()).textSelection(.enabled)
    }

    private func load() {
        do {
            let docs = try BotDocuments(botID:bot.id)
            let current = try docs.read()
            store = docs
            present(current,docs:docs,status:"")
        } catch { issue = error.localizedDescription }
    }

    private func present(_ value:BotDocuments.Content,docs:BotDocuments,status:String) {
        baseline = value
        soul = value.soul
        memory = value.memory
        notice = status
        issue = ""
        history = []
        do { history = try docs.history() }
        catch { issue = "历史读取失败 · " + error.localizedDescription }
    }

    private func save() {
        guard let store,let baseline else { return }
        editing = false
        do {
            let saved = try store.save(soul:soul,memory:memory,replacing:baseline)
            present(saved,docs:store,status:"已保存")
        } catch { notice = ""; issue = error.localizedDescription }
    }

    private func restore(_ version:BotDocuments.Version) {
        guard let store,let baseline,!changed else { return }
        selected = nil
        do {
            let value = try store.restore(version,replacing:baseline)
            present(value,docs:store,status:"已恢复历史版本")
        } catch { notice = ""; issue = error.localizedDescription }
    }
}
