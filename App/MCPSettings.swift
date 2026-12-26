import SwiftUI

struct MCPSettings: View {
    @Environment(\.dismiss) private var dismiss
    @State private var servers = [MCPServer]()
    @State private var name = ""
    @State private var address = ""
    @State private var secret = ""
    @State private var editing: MCPServer?
    @State private var clearSecret = false
    @State private var pending: MCPServer?
    @State private var checking: Task<Void,Never>?
    @State private var status = ""
    @State private var problem = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("名称，例如 docs",text:$name).accessibilityIdentifier("mcp-name")
                    TextField("https://example.org/mcp",text:$address)
                        .keyboardType(.URL).disabled(editing != nil)
                        .accessibilityIdentifier("mcp-address")
                    SecureField(editing == nil ? "Bearer 令牌（可选）" : "留空保留现有令牌",text:$secret)
                        .disabled(clearSecret)
                    if editing != nil {
                        Toggle("清除现有令牌",isOn:$clearSecret)
                            .onChange(of:clearSecret) { _, value in if value { secret = "" } }
                    }
                    Button(editing == nil ? "添加服务" : "保存修改") { save() }
                        .disabled(name.isEmpty || address.isEmpty)
                        .accessibilityIdentifier("mcp-save")
                    if editing != nil { Button("取消编辑") { reset() } }
                } header: { Text(editing == nil ? "添加 MCP 服务" : "编辑服务") }
                  footer: {
                      Text("仅支持 HTTPS Streamable HTTP。令牌按完整地址单独存入钥匙串。请使用可信服务，地址中不要包含密钥。")
                  }
                if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
                if !status.isEmpty { Text(status).font(.callout).textSelection(.enabled) }
                if checking != nil { ProgressView("正在协商协议…") }
                Section {
                    if servers.isEmpty { Text("尚未添加 MCP 服务").foregroundStyle(.secondary) }
                    ForEach(servers) { server in
                        VStack(alignment:.leading,spacing:8) {
                            Toggle(server.id,isOn:Binding(get:{ server.enabled },set:{ enabled in
                                var updated = server
                                updated.enabled = enabled
                                do {
                                    try MCPRegistry.save(updated)
                                    if editing == server { editing = updated }
                                    reload()
                                } catch { problem = error.localizedDescription }
                            }))
                            Text(verbatim:server.endpoint.absoluteString)
                                .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(3)
                            HStack {
                                Button("测试连接") { check(server) }.disabled(!server.enabled)
                                Spacer()
                                Button("编辑") {
                                    reset()
                                    editing = server
                                    name = server.id
                                    address = server.endpoint.absoluteString
                                }
                                Spacer()
                                Button("删除",role:.destructive) { pending = server }
                            }.buttonStyle(.borderless).font(.callout)
                        }.padding(.vertical,5)
                    }
                } header: { Text("服务 · \(servers.count)/16") }
                  footer: {
                      Text("测试连接只向所选服务发送握手请求。主助手按需发现工具和资源，每次外发都要求你确认，即使已开启完全访问权限。工具可在远端执行操作，结果可能包含敏感内容并发往模型。")
                  }
            }
            .disabled(checking != nil)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .navigationTitle("MCP 服务").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("mcp-done")
                }
            }
            .alert("删除 MCP 服务及其令牌？",isPresented:Binding(
                get:{ pending != nil },set:{ if !$0 { pending = nil } }),presenting:pending) { server in
                    Button("取消",role:.cancel) {}
                    Button("删除",role:.destructive) {
                        do {
                            try MCPVault.save("",for:server.endpoint)
                            try MCPRegistry.remove(server)
                            reset()
                            reload()
                        } catch { problem = error.localizedDescription }
                    }
                } message: { server in Text(server.id) }
        }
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
            let server = try MCPServer(name:name,address:address,enabled:editing?.enabled ?? true)
            let list = try MCPRegistry.list()
            guard !list.contains(where:{ ($0.endpoint == server.endpoint || $0.id == server.id) && $0 != editing }),
                  editing != nil || list.count < 16 else { throw Failure("名称或地址重复，或已达到 16 个服务上限") }
            if clearSecret || !secret.isEmpty || editing == nil {
                let value = clearSecret ? "" : secret.trimmingCharacters(in:.whitespacesAndNewlines)
                _ = try MCPClient(server:MCPServer(name:server.id,address:address),token:value)
                try MCPVault.save(value,for:server.endpoint)
            }
            try MCPRegistry.save(server)
            reset()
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
                let remote = try MCPClient(server:server,token:MCPVault.read(server.endpoint))
                let hello = try await remote.perform("initialize")
                let capabilities = hello["capabilities"] as? Object ?? [:]
                let supported = ["tools","resources"].filter { capabilities[$0] != nil }.joined(separator:"、")
                status = "\(server.id) · 已连接 · \(hello["protocolVersion"] as? String ?? "") · " +
                    (supported.isEmpty ? "未声明工具或资源" : supported)
            } catch is CancellationError {}
            catch { problem = error.localizedDescription }
        }
    }
}
