import SwiftUI

@MainActor
struct MemorySettingsView: View {
    @ObservedObject var session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var store: ProjectMemory?
    @State private var draft = ProjectMemory.Profile()
    @State private var baseline = ProjectMemory.Profile()
    @State private var choices = [String]()
    @State private var error = ""
    @State private var discard = false
    @State private var clear = false

    private var changed: Bool { draft != baseline }
    private var endpoint: URL? { try? Connection.resolve(session.endpoint) }

    var body: some View {
        NavigationStack {
            Form {
                if let store {
                    Section {
                        LabeledContent("项目",value:store.root.lastPathComponent)
                        LabeledContent("主模型",value:session.activeModel)
                        Text(store.endpoint.absoluteString)
                            .font(.caption.monospaced()).textSelection(.enabled)
                    } footer: {
                        Text("仅适用于这个项目和完整中转站地址。切换中转站后会单独保存记忆和协作配置。")
                    }
                    memorySection
                    roleSection
                    allowedSection
                } else {
                    ContentUnavailableView("尚未加载配置",systemImage:"folder",
                        description:Text("请先选择项目并保存中转站。"))
                }
            }
            .disabled(session.busy)
            .navigationTitle("项目记忆与协作").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button("关闭") { if changed { discard = true } else { dismiss() } }
                        .accessibilityIdentifier("memory-close")
                }
                ToolbarItem(placement:.confirmationAction) {
                    Button("保存") { save() }.disabled(!changed || session.busy || store == nil)
                        .accessibilityIdentifier("memory-save")
                }
            }
            .interactiveDismissDisabled(changed)
            .alert("放弃未保存的修改？",isPresented:$discard) {
                Button("继续编辑",role:.cancel) {}
                Button("放弃",role:.destructive) { dismiss() }
            }
            .alert("保存时清空项目记忆？",isPresented:$clear) {
                Button("取消",role:.cancel) {}
                Button("清空文本",role:.destructive) { draft.notes = "" }
            } message: {
                Text("保留协作模型设置。点“保存”后生效。旧会话中已经提及的内容仍会保留。")
            }
            .alert("配置未更新",isPresented:Binding(get:{ !error.isEmpty },set:{ if !$0 { error = "" } })) {
                Button("知道了",role:.cancel) {}
            } message: { Text(error) }
            .onAppear { load() }
        }
    }

    private var memorySection: some View {
        Section {
            TextEditor(text:$draft.notes)
                .frame(minHeight:130).autocorrectionDisabled().textInputAutocapitalization(.never)
                .accessibilityLabel("长期项目记忆").accessibilityIdentifier("memory-notes")
            HStack {
                Text("\(draft.notes.utf8.count) / 8192 字节").font(.footnote.monospacedDigit())
                    .foregroundStyle(draft.notes.utf8.count > ProjectMemory.Profile.noteLimit ? Color.orange : Color.secondary)
                Spacer()
                Button("清空记忆",role:.destructive) { clear = true }
                    .disabled(draft.notes.isEmpty).accessibilityIdentifier("memory-clear")
            }
        } header: {
            Text("长期项目记忆")
        } footer: {
            Text("可记录编译命令、项目约定和偏好。文本会随后续会话发给本中转站的模型，请勿存放密钥或隐私。即使开启完全访问，AI 提议新增记忆也需单独确认。")
        }
    }

    private var roleSection: some View {
        Section {
            ForEach(WorkerRole.allCases) { role in
                VStack(alignment:.leading,spacing:6) {
                    Label(role.title,systemImage:role.icon).font(.subheadline.weight(.medium))
                    HStack {
                        TextField("跟随主模型",text:Binding(
                            get:{ draft.roles[role.rawValue] ?? "" },
                            set:{ draft.roles[role.rawValue] = $0.isEmpty ? nil : $0 }))
                            .accessibilityIdentifier("memory-model-" + role.rawValue)
                        Menu {
                            Button("跟随主模型") { draft.roles[role.rawValue] = nil }
                            ForEach(choices,id:\.self) { model in
                                Button(model) { draft.roles[role.rawValue] = model }
                            }
                        } label: { Image(systemName:"chevron.up.chevron.down").frame(width:38,height:32) }
                        .accessibilityLabel("选择" + role.title + "模型")
                    }
                }
            }
        } header: {
            Text("固定协作角色")
        } footer: {
            Text("留空跟随当前主模型。可手填同一中转站支持的模型 ID，或从已保存的模型中选择。不同模型可能分别计费。")
        }
        .autocorrectionDisabled().textInputAutocapitalization(.never)
    }

    private var allowedSection: some View {
        Section {
            TextField("每行填写一个模型 ID",text:Binding(
                get:{ draft.allowedModels.joined(separator:"\n") },
                set:{ draft.allowedModels = $0.isEmpty ? [] : $0.components(separatedBy:"\n") }),axis:.vertical)
                .lineLimit(2...12).font(.body.monospaced())
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .accessibilityIdentifier("memory-allowlist")
            ForEach(choices.filter { $0 != session.activeModel },id:\.self) { model in
                Button {
                    if draft.allowedModels.contains(model) { draft.allowedModels.removeAll { $0 == model } }
                    else { draft.allowedModels.append(model) }
                } label: {
                    Label(model,systemImage:draft.allowedModels.contains(model) ? "checkmark.circle.fill" : "circle")
                }
            }
        } header: { Text("自主子代理可用模型") } footer: {
            Text("默认仅主模型可用。可额外允许最多 12 个同站模型。上面的固定角色不会自动加入此列表。")
        }
    }

    private func load() {
        guard store == nil, let root = session.folder, let endpoint else { return }
        do {
            let saved = try ProjectMemory(root:root,endpoint:endpoint)
            baseline = try saved.load()
            draft = baseline
            let existing = (try? RelayProfiles.list()) ?? []
            let models = existing.filter { $0.endpoint == endpoint.absoluteString }.map(\.model)
            choices = Array(Set(models + session.availableModels.map(\.id) + [session.activeModel])).filter { !$0.isEmpty }.sorted()
            store = saved
        } catch { self.error = error.localizedDescription }
    }

    private func save() {
        guard let store, !session.busy, store.root == session.folder, store.endpoint == endpoint else {
            error = "项目或中转站已变化，请重新打开配置"
            return
        }
        do {
            baseline = try store.save(draft,replacing:baseline)
            draft = baseline
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
