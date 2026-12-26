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
                    Button {
                        edit = ProfileForm()
                    } label: {
                        SettingsNavRowContent(
                            icon: "plus",
                            title: "添加中转站或模型",
                            subtitle: "保存多组接口地址与模型，随时一键切换",
                            accentValue: true,
                            showsChevron: true
                        )
                    }
                    .accessibilityIdentifier("relay-profile-add")
                    if !problem.isEmpty {
                        SettingsNotice(tone: .warning, text: problem)
                    }
                }
                Section {
                    if profiles.isEmpty {
                        Text("还没有已保存的连接，点击上方添加或先在设置页保存当前连接。")
                            .font(.subheadline)
                            .foregroundStyle(muted)
                            .padding(.vertical, 4)
                    }
                    ForEach(profiles) { profile in
                        let current = isCurrent(profile)
                        HStack(spacing: 12) {
                            Button { activate(profile) } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: current ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(current ? mint : muted)
                                        .accessibilityLabel(current ? "当前使用" : "切换")
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(verbatim: profile.label.isEmpty ? profile.model : profile.label)
                                                .font(.headline)
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            if current {
                                                SettingsBadge(text: "当前", tone: .positive)
                                            }
                                        }
                                        if !profile.label.isEmpty {
                                            Text(verbatim: profile.model)
                                                .font(.subheadline)
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                        Text(verbatim: profile.endpoint)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(muted)
                                            .lineLimit(2)
                                            .truncationMode(.middle)
                                            .multilineTextAlignment(.leading)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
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
                                Image(systemName: "ellipsis.circle")
                                    .foregroundStyle(muted)
                                    .frame(width: 44, height: 44)
                            }
                            .accessibilityLabel("管理 \(profile.model)")
                            .buttonStyle(.borderless)
                        }
                    }
                } header: {
                    Text("已保存的连接 · \(profiles.count)")
                } footer: {
                    Text("轻点切换并恢复对应会话。相同接口地址共用钥匙串密钥，上下文偏好按模型分别保存。")
                }
            }
            .disabled(session.busy)
            .settingsFormSurface()
            .navigationTitle("中转站与模型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .accessibilityIdentifier("relay-profile-close")
                }
            }
            .navigationDestination(isPresented: Binding(
                get: { edit != nil },
                set: { if !$0 { edit = nil } }
            )) {
                if let form = edit {
                    RelayProfileForm(form: form, session: session) {
                        edit = nil
                        reload()
                    }
                }
            }
            .onAppear { reload() }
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
        .settingsTheme()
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
    @State private var showAdvanced = false

    private var resolvedAddress: URL? {
        try? Connection.resolve(form.address, using: form.api)
    }

    var body: some View {
        Form {
            Section {
                TextField("显示名称（可选）", text: $form.label)
                ProtocolPicker(selection: $form.api).disabled(form.item != nil)
                    .onChange(of: form.api) { _, _ in key = ""; models = [] }
                TextField("HTTPS 中转站地址", text: $form.address)
                    .keyboardType(.URL).disabled(form.item != nil)
                    .accessibilityIdentifier("relay-profile-address")
                    .onChange(of: form.address) { _, value in
                        if let detected = Connection.detect(value) { form.api = detected }
                        key = ""; models = []
                    }
                SecureField("API Key · 可留空复用此地址密钥", text: $key)
                    .accessibilityIdentifier("relay-profile-secret")
                    .onChange(of: key) { _, _ in models = [] }
                TextField("模型 ID", text: $form.model).disabled(form.item != nil)
                    .accessibilityIdentifier("relay-profile-model")
                if form.item == nil {
                    Button { fetch() } label: {
                        if lookup != nil {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在拉取模型…")
                            }
                        } else {
                            Label("拉取模型列表", systemImage: "arrow.down.circle")
                        }
                    }
                }
                if !problem.isEmpty {
                    SettingsNotice(tone: .warning, text: problem)
                }
            } header: {
                Text("连接信息")
            } footer: {
                if let resolvedAddress {
                    Text(resolvedAddress.absoluteString)
                }
            }

            if form.api == .responses {
                Section {
                    DisclosureGroup(isExpanded: $showAdvanced) {
                        Toggle("自由格式补丁", isOn: $form.customPatch)
                        Text("默认使用 JSON 函数补丁，仅在兼容接口需要时开启。")
                            .font(.caption)
                            .foregroundStyle(muted)
                    } label: {
                        HStack {
                            Text("高级选项")
                            Spacer()
                            Text(form.customPatch ? "自由格式补丁" : "默认")
                                .font(.caption)
                                .foregroundStyle(form.customPatch ? mint : muted)
                        }
                    }
                }
            }

            Section {
                Button { save() } label: {
                    Label("保存并使用", systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(white: 0.09))
                .foregroundStyle(.white)
                .accessibilityIdentifier("relay-profile-save")
            } footer: {
                Text("更换同一地址的密钥会影响此地址下的所有模型。")
            }
        }
        .disabled(session.busy || lookup != nil)
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .settingsFormSurface()
        .navigationTitle(form.item == nil ? "添加连接" : "编辑连接")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
        }
        .sheet(isPresented: $choosing) {
            ModelList(models: models, selected: form.model) { form.model = $0.id }
        }
        .alert("替换此地址的共用密钥？", isPresented: $replacing) {
            Button("取消", role: .cancel) {}
            Button("替换并使用", role: .destructive) { save(confirmed: true) }
        } message: { Text(form.address) }
        .onAppear {
            if form.customPatch { showAdvanced = true }
        }
        .onDisappear { lookup?.cancel() }
    }

    private func fetch() {
        guard lookup == nil else { return }
        problem = ""
        lookup = Task {
            defer { lookup = nil }
            do {
                let address = try Connection.resolve(form.address, using: form.api)
                let secret = try key.isEmpty ? Vault.read(address) : key
                let values = try await Relay().models(address.absoluteString, key: secret)
                try Task.checkCancellation()
                try session.rememberModels(values, address: address, secret: secret)
                models = values
                choosing = true
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }

    private func save(confirmed: Bool = false) {
        do {
            let profile = try RelayProfile(endpoint: Connection.resolve(form.address, using: form.api).absoluteString, model: form.model,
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
            try session.rememberModels(models, address: address, secret: connection.key)
            try RelayProfiles.remember(endpoint: profile.endpoint, model: profile.model,
                                       customPatch: profile.customPatch, label: profile.label)
            key = ""
            saved()
        } catch { problem = error.localizedDescription }
    }
}
