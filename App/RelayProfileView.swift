import SwiftUI

@MainActor
struct RelayProfileView: View {
    @ObservedObject var session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var profiles: [RelayProfile] = []
    @State private var edit: ProfileForm?
    @State private var deletion: RelayProfile?
    @State private var problem = ""

    private func isCurrent(_ item: RelayProfile) -> Bool {
        item.endpoint == session.endpoint && item.model == session.model
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button("添加中转站或模型", systemImage: "plus.circle") {
                        edit = ProfileForm()
                    }.accessibilityIdentifier("relay-profile-add")
                    if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
                }
                Section {
                    ForEach(profiles) { profile in
                        HStack(spacing: 12) {
                            Button { activate(profile) } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: isCurrent(profile) ? "checkmark.circle.fill" : "circle")
                                        .accessibilityLabel(isCurrent(profile) ? "当前使用" : "切换")
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(profile.label.isEmpty ? profile.model : profile.label)
                                            .font(.headline).foregroundStyle(.primary)
                                        if !profile.label.isEmpty { Text(profile.model).font(.subheadline) }
                                        Text(profile.endpoint).font(.caption.monospaced()).foregroundStyle(.secondary)
                                            .multilineTextAlignment(.leading)
                                    }
                                    Spacer(minLength: 0)
                                }.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("relay-profile-switch-" + profile.model)
                            Menu {
                                Button("编辑连接", systemImage: "pencil") { edit = ProfileForm(item: profile) }
                                Button("同站添加模型", systemImage: "plus") {
                                    edit = ProfileForm(address: profile.endpoint)
                                }
                                Button("删除连接", systemImage: "trash", role: .destructive) {
                                    deletion = profile
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                            }.accessibilityLabel("管理 \(profile.model)").buttonStyle(.borderless)
                        }
                    }
                } header: { Text("已保存的连接 · \(profiles.count)") }
                  footer: {
                    Text("轻点切换并恢复相应会话。切换后会直接向所选地址发送后续请求。相同完整接口地址的模型共用钥匙串中的密钥，思考强度和上下文偏好分别保存。")
                }
            }
            .disabled(session.busy)
            .navigationTitle("中转站与模型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.accessibilityIdentifier("relay-profile-close")
                }
            }
            .onAppear { reload() }
            .sheet(item: $edit) { form in
                RelayProfileForm(form: form, session: session) {
                    edit = nil
                    reload()
                }
            }
            .alert("删除连接？", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
                   presenting: deletion) { item in
                Button("取消", role: .cancel) {}
                Button("删除", role: .destructive) { remove(item) }
            } message: { item in
                let shared = profiles.contains { $0.id != item.id && $0.endpoint == item.endpoint }
                Text("\(item.model)\n\(item.endpoint)\n" +
                     (shared ? "该地址仍有其他模型，共用密钥将保留。" : "同时移除此地址的钥匙串密钥。") +
                     (isCurrent(item) ? "将断开当前连接。" : "") + "本地会话记录会保留。")
            }
        }
    }

    private func reload() {
        do {
            try RelayProfiles.remember(endpoint: session.endpoint, model: session.model,
                                       customPatch: session.customPatch)
            profiles = try RelayProfiles.list()
            problem = ""
        } catch { problem = error.localizedDescription }
    }

    private func activate(_ item: RelayProfile) {
        do {
            try session.configure(item.connection(key: Vault.read))
            dismiss()
        } catch { problem = error.localizedDescription }
    }

    private func remove(_ item: RelayProfile) {
        guard !session.busy else { return }
        do {
            try RelayProfiles.remove(item) { address in
                try Vault.remove(address)
                session.forgetModels(address)
            }
            if isCurrent(item) {
                for key in ["endpoint", "model", "custom"] { UserDefaults.standard.removeObject(forKey: key) }
                session.endpoint = ""
                session.model = ""
                session.customPatch = false
                session.probe = ""
                session.reset()
            }
            reload()
        } catch { problem = error.localizedDescription }
    }
}

private struct ProfileForm: Identifiable {
    let id = UUID()
    let item: RelayProfile?
    var address: String
    var label: String
    var model: String
    var customPatch: Bool
    var api: ModelProtocol

    init(item: RelayProfile? = nil, address: String = "") {
        self.item = item
        self.address = item?.endpoint ?? address
        api = Connection.detect(item?.endpoint ?? address) ?? .responses
        label = item?.label ?? ""
        model = item?.model ?? ""
        customPatch = item?.customPatch ?? false
    }
}

@MainActor
private struct RelayProfileForm: View {
    @State var form: ProfileForm
    @ObservedObject var session: Session
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var problem = ""
    @State private var replacing = false
    @State private var lookup: Task<Void, Never>?
    @State private var models: [ModelInfo] = []
    @State private var choosing = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("显示名称（可选）", text: $form.label)
                    ProtocolPicker(selection:$form.api).disabled(form.item != nil)
                        .onChange(of:form.api) { _,_ in key = ""; models = [] }
                    TextField("HTTPS 中转站地址", text: $form.address)
                        .keyboardType(.URL).disabled(form.item != nil)
                        .accessibilityIdentifier("relay-profile-address")
                        .onChange(of: form.address) { _,value in if let detected = Connection.detect(value) { form.api = detected }; key = ""; models = [] }
                    SecureField("API Key · 可留空复用此地址的密钥", text: $key)
                        .accessibilityIdentifier("relay-profile-secret")
                        .onChange(of: key) { _,_ in models = [] }
                    TextField("模型 ID", text: $form.model).disabled(form.item != nil)
                        .accessibilityIdentifier("relay-profile-model")
                    if form.item == nil {
                        Button("拉取模型列表") { fetch() }
                    }
                    if form.api == .responses { Toggle("自由格式补丁", isOn: $form.customPatch) }
                } footer: {
                    if let address = try? Connection.resolve(form.address,using:form.api) {
                        Text(address.absoluteString)
                    }
                }
                if lookup != nil { ProgressView("正在拉取模型…") }
                if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
                Section {
                    Button("保存并使用") { save() }.accessibilityIdentifier("relay-profile-save")
                } footer: { Text("仅对可信地址使用密钥。更换同一地址的密钥会影响此地址下的所有模型。") }
            }
            .disabled(session.busy || lookup != nil)
            .autocorrectionDisabled().textInputAutocapitalization(.never)
            .navigationTitle(form.item == nil ? "添加连接" : "编辑连接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
            .sheet(isPresented: $choosing) {
                ModelList(models: models, selected: form.model) { form.model = $0.id }
            }
            .alert("替换此地址的共用密钥？", isPresented: $replacing) {
                Button("取消", role: .cancel) {}
                Button("替换并使用", role: .destructive) { save(confirmed: true) }
            } message: { Text(form.address) }
            .onDisappear { lookup?.cancel() }
        }
    }

    private func fetch() {
        guard lookup == nil else { return }
        problem = ""
        lookup = Task {
            defer { lookup = nil }
            do {
                let address = try Connection.resolve(form.address,using:form.api)
                let secret = try key.isEmpty ? Vault.read(address) : key
                let values = try await Relay().models(address.absoluteString, key: secret)
                try Task.checkCancellation()
                try session.rememberModels(values,address:address,secret:secret)
                models = values
                choosing = true
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }

    private func save(confirmed: Bool = false) {
        do {
            let profile = try RelayProfile(endpoint: Connection.resolve(form.address,using:form.api).absoluteString, model: form.model,
                                           customPatch: form.api == .responses && form.customPatch, label: form.label)
            let address = try Connection.resolve(profile.endpoint)
            let current = try Vault.read(address)
            var options = ModelOptions.load(address, profile.model)
            if let match = models.first(where: { $0.id == profile.model }) { options.apply(match) }
            let connection = try Connection(profile.endpoint, model: profile.model,
                                            key: key.isEmpty ? current : key,
                                            customPatch: profile.customPatch, options: options)
            if !confirmed && !current.isEmpty && current != connection.key {
                replacing = true
                return
            }
            try session.configure(connection)
            try session.rememberModels(models,address:address,secret:connection.key)
            try RelayProfiles.remember(endpoint: profile.endpoint, model: profile.model,
                                       customPatch: profile.customPatch, label: profile.label)
            key = ""
            saved()
        } catch { problem = error.localizedDescription }
    }
}
