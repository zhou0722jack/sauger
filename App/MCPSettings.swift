import SwiftUI

struct MCPSettings: View {
    var embedded = false
    @Environment(\.dismiss) private var dismiss
    @State private var servers = [MCPServer]()
    @State private var name = ""
    @State private var address = ""
    @State private var secret = ""
    @State private var editing: MCPServer?
    @State private var clearSecret = false
    @State private var pending: MCPServer?
    @State private var checking: Task<Void, Never>?
    @State private var status = ""
    @State private var problem = ""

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
            Section {
                TextField("名称，例如 docs", text: $name)
                    .accessibilityIdentifier("mcp-name")
                TextField("https://example.org/mcp", text: $address)
                    .keyboardType(.URL)
                    .disabled(editing != nil)
                    .accessibilityIdentifier("mcp-address")
                SecureField(editing == nil ? "Bearer 令牌（可选）" : "留空保留现有令牌", text: $secret)
                    .disabled(clearSecret)
                if editing != nil {
                    Toggle("清除现有令牌", isOn: $clearSecret)
                        .onChange(of: clearSecret) { _, value in if value { secret = "" } }
                }
                HStack(spacing: 10) {
                    Button {
                        save()
                    } label: {
                        Label(editing == nil ? "添加服务" : "保存修改", systemImage: editing == nil ? "plus.circle.fill" : "checkmark.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(white: 0.09))
                    .foregroundStyle(.white)
                    .disabled(name.isEmpty || address.isEmpty)
                    .accessibilityIdentifier("mcp-save")
                    if editing != nil {
                        Button("取消编辑") { reset() }
                            .buttonStyle(.bordered)
                    }
                }
                .padding(.vertical, 2)
                if checking != nil {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在协商协议…").font(.footnote).foregroundStyle(muted)
                    }
                }
                if !problem.isEmpty {
                    SettingsNotice(tone: .warning, text: problem)
                }
                if !status.isEmpty {
                    SettingsNotice(tone: .success, text: status)
                }
            } header: {
                Text(editing == nil ? "添加 MCP 服务" : "编辑服务 · \(editing?.id ?? "")")
            } footer: {
                Text("仅支持 HTTPS Streamable HTTP；令牌按完整地址单独存入钥匙串。")
            }

            Section {
                if servers.isEmpty {
                    Text("尚未添加 MCP 服务")
                        .font(.subheadline)
                        .foregroundStyle(muted)
                }
                ForEach(servers) { server in
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(isOn: Binding(get: { server.enabled }, set: { enabled in
                            var updated = server
                            updated.enabled = enabled
                            do {
                                try MCPRegistry.save(updated)
                                if editing == server { editing = updated }
                                reload()
                            } catch { problem = error.localizedDescription }
                        })) {
                            HStack(spacing: 6) {
                                Text(verbatim: server.id)
                                    .font(.headline)
                                    .lineLimit(1)
                                SettingsBadge(
                                    text: server.enabled ? "已启用" : "已停用",
                                    tone: server.enabled ? .positive : .neutral
                                )
                            }
                        }
                        Text(verbatim: server.endpoint.absoluteString)
                            .font(.caption.monospaced())
                            .foregroundStyle(muted)
                            .lineLimit(2)
                            .truncationMode(.middle)
                        HStack(spacing: 16) {
                            Button("测试连接") { check(server) }
                                .disabled(!server.enabled)
                            Spacer()
                            Button("编辑") {
                                reset()
                                editing = server
                                name = server.id
                                address = server.endpoint.absoluteString
                            }
                            Spacer()
                            Button("删除", role: .destructive) { pending = server }
                        }
                        .buttonStyle(.borderless)
                        .font(.footnote.weight(.medium))
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                Text("已配置服务 · \(servers.count)/16")
            } footer: {
                Text("仅连接可信服务。主助手按需调用已启用的工具和资源，返回内容会发往当前模型。")
            }
        }
        .disabled(checking != nil)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .settingsFormSurface()
        .navigationTitle("MCP 服务")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(embedded)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button { dismiss() } label: {
                    if embedded { SettingsBackButtonLabel(title: "返回") }
                    else { Text("完成") }
                }
                .accessibilityIdentifier("mcp-done")
            }
        }
        .alert("删除 MCP 服务及其令牌？", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { server in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                do {
                    try MCPVault.save("", for: server.endpoint)
                    try MCPRegistry.remove(server)
                    reset()
                    reload()
                } catch { problem = error.localizedDescription }
            }
        } message: { server in Text(server.id) }
        .onAppear { reload() }
        .onDisappear { checking?.cancel(); secret = "" }
    }

    private func reload() {
        do { servers = try MCPRegistry.list() }
        catch { problem = error.localizedDescription }
    }

    private func reset() {
        editing = nil
        clearSecret = false
        name = ""
        address = ""
        secret = ""
        problem = ""
        status = ""
    }

    private func save() {
        do {
            let server = try MCPServer(name: name, address: address, enabled: editing?.enabled ?? true)
            let list = try MCPRegistry.list()
            guard !list.contains(where: { ($0.endpoint == server.endpoint || $0.id == server.id) && $0 != editing }),
                  editing != nil || list.count < 16 else { throw Failure("名称或地址重复，或已达到 16 个服务上限") }
            if clearSecret || !secret.isEmpty || editing == nil {
                let value = clearSecret ? "" : secret.trimmingCharacters(in: .whitespacesAndNewlines)
                _ = try MCPClient(server: MCPServer(name: server.id, address: address), token: value)
                try MCPVault.save(value, for: server.endpoint)
            }
            let wasEditing = editing != nil
            try MCPRegistry.save(server)
            reset()
            status = wasEditing ? "已更新服务 \(server.id)" : "已添加服务 \(server.id)"
            reload()
        } catch { problem = error.localizedDescription }
    }

    private func check(_ server: MCPServer) {
        guard checking == nil else { return }
        status = ""
        problem = ""
        checking = Task {
            defer { checking = nil }
            do {
                let remote = try MCPClient(server: server, token: MCPVault.read(server.endpoint))
                let hello = try await remote.perform("initialize")
                let capabilities = hello["capabilities"] as? Object ?? [:]
                let supported = ["tools", "resources"].filter { capabilities[$0] != nil }.joined(separator: "、")
                status = "\(server.id) · 已连接 · \(hello["protocolVersion"] as? String ?? "") · " +
                    (supported.isEmpty ? "未声明工具或资源" : supported)
            } catch is CancellationError {}
            catch { problem = error.localizedDescription }
        }
    }
}
