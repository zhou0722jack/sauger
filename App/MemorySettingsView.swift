import SwiftUI

@MainActor
struct MemorySettingsView: View {
    @ObservedObject var session: Session
    var embedded = false
    @Environment(\.dismiss) private var dismiss
    @State private var store: ProjectMemory?
    @State private var draft = ProjectMemory.Profile()
    @State private var baseline = ProjectMemory.Profile()
    @State private var choices = [String]()
    @State private var error = ""
    @State private var discard = false
    @State private var clear = false
    @State private var showAllowlist = false

    private var changed: Bool { draft != baseline }
    private var endpoint: URL? { try? Connection.resolve(session.chatEndpoint) }

    var body: some View {
        Group {
            if embedded {
                content
            } else {
                NavigationStack { content }
                    .settingsTheme()
            }
        }
    }

    private var content: some View {
        Form {
            if let store {
                Section {
                    LabeledContent("项目", value: ProjectLayout.projectID(for: store.root))
                    LabeledContent("主模型", value: session.composerModel.isEmpty ? "未配置" : session.composerModel)
                    Text(verbatim: store.endpoint.absoluteString)
                        .font(.caption.monospaced())
                        .foregroundStyle(muted)
                        .textSelection(.enabled)
                } header: {
                    Text("生效范围")
                } footer: {
                    Text("按项目与完整中转站地址隔离保存。")
                }
                memorySection
                roleSection
                allowedSection
            } else {
                ContentUnavailableView(
                    "尚未加载配置",
                    systemImage: "folder",
                    description: Text("请先选择项目并保存中转站。")
                )
            }
        }
        .disabled(session.busy)
        .settingsFormSurface()
        .navigationTitle("项目记忆与协作")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(embedded)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button {
                    if changed { discard = true } else { dismiss() }
                } label: {
                    if embedded { SettingsBackButtonLabel(title: "返回") }
                    else { Text("关闭") }
                }
                .accessibilityIdentifier("memory-close")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { save() }
                    .disabled(!changed || session.busy || store == nil)
                    .accessibilityIdentifier("memory-save")
            }
        }
        .interactiveDismissDisabled(changed)
        .alert("放弃未保存的修改？", isPresented: $discard) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃", role: .destructive) { dismiss() }
        }
        .alert("保存时清空项目记忆？", isPresented: $clear) {
            Button("取消", role: .cancel) {}
            Button("清空文本", role: .destructive) { draft.notes = "" }
        } message: {
            Text("保留协作模型设置，点击“保存”后生效。旧会话中已提及的内容仍会保留。")
        }
        .alert("配置未更新", isPresented: Binding(get: { !error.isEmpty }, set: { if !$0 { error = "" } })) {
            Button("知道了", role: .cancel) {}
        } message: { Text(error) }
        .onAppear { load() }
    }

    private var memorySection: some View {
        Section {
            TextEditor(text: $draft.notes)
                .frame(minHeight: 130)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityLabel("长期项目记忆")
                .accessibilityIdentifier("memory-notes")
            HStack {
                Text("\(draft.notes.utf8.count) / 8192 字节")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(draft.notes.utf8.count > ProjectMemory.Profile.noteLimit ? Color.orange : muted)
                Spacer()
                Button("清空记忆", role: .destructive) { clear = true }
                    .disabled(draft.notes.isEmpty)
                    .accessibilityIdentifier("memory-clear")
            }
        } header: {
            Text("长期项目记忆")
        } footer: {
            Text("记录编译命令、约定与偏好，将随后续会话发送给本中转站模型，请勿存放密钥或隐私。")
        }
    }

    private var roleSection: some View {
        Section {
            ForEach(WorkerRole.allCases) { role in
                VStack(alignment: .leading, spacing: 6) {
                    Label(role.title, systemImage: role.icon)
                        .font(.subheadline.weight(.medium))
                    HStack {
                        TextField("跟随主模型", text: Binding(
                            get: { draft.roles[role.rawValue] ?? "" },
                            set: { draft.roles[role.rawValue] = $0.isEmpty ? nil : $0 }
                        ))
                        .accessibilityIdentifier("memory-model-" + role.rawValue)
                        Menu {
                            Button("跟随主模型") { draft.roles[role.rawValue] = nil }
                            ForEach(choices, id: \.self) { model in
                                Button(model) { draft.roles[role.rawValue] = model }
                            }
                        } label: {
                            Image(systemName: "chevron.up.chevron.down")
                                .foregroundStyle(muted)
                                .frame(width: 34, height: 30)
                        }
                        .accessibilityLabel("选择" + role.title + "模型")
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("固定协作角色")
        } footer: {
            Text("留空跟随当前主模型，不同模型可能分别计费。")
        }
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
    }

    private var allowedSection: some View {
        let nonEmptyCount = draft.allowedModels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.count
        return Section {
            DisclosureGroup(isExpanded: $showAllowlist) {
                TextField("每行填写一个模型 ID", text: Binding(
                    get: { draft.allowedModels.joined(separator: "\n") },
                    set: { draft.allowedModels = $0.isEmpty ? [] : $0.components(separatedBy: "\n") }
                ), axis: .vertical)
                .lineLimit(2...10)
                .font(.body.monospaced())
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("memory-allowlist")
                ForEach(choices.filter { $0 != session.composerModel }, id: \.self) { model in
                    let selected = draft.allowedModels.contains(model)
                    Button {
                        if selected { draft.allowedModels.removeAll { $0 == model } }
                        else { draft.allowedModels.append(model) }
                    } label: {
                        HStack {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected ? mint : muted)
                            Text(verbatim: model)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                        }
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Text("自主子代理可用模型")
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Text(nonEmptyCount > 0 ? "已允许 \(nonEmptyCount) 个" : "仅主模型")
                        .font(.caption)
                        .foregroundStyle(nonEmptyCount > 0 ? mint : muted)
                }
            }
        } header: {
            Text("高级协作选项")
        } footer: {
            Text("默认仅主模型可用，可额外允许最多 12 个同站模型。固定角色不会自动加入此列表。")
        }
    }

    private func load() {
        guard store == nil, let root = session.folder, let endpoint else { return }
        do {
            let saved = try ProjectMemory(root: root, endpoint: endpoint)
            baseline = try saved.load()
            draft = baseline
            showAllowlist = !baseline.allowedModels.isEmpty
            let existing = (try? RelayProfiles.list()) ?? []
            let models = existing.filter { $0.endpoint == endpoint.absoluteString }.map(\.model)
            choices = Array(Set(models + session.chatModels.map(\.id) + [session.composerModel])).filter { !$0.isEmpty }.sorted()
            store = saved
        } catch { self.error = error.localizedDescription }
    }

    private func save() {
        guard let store, !session.busy, store.root == session.folder, store.endpoint == endpoint else {
            error = "项目或中转站已变化，请重新打开配置"
            return
        }
        do {
            baseline = try store.save(draft, replacing: baseline)
            draft = baseline
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
