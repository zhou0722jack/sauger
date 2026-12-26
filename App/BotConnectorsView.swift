import SwiftUI

@MainActor
struct BotConnectorsView: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    @State private var access = BotConnectors()
    @State private var servers = [MCPServer]()
    @State private var account: String?
    @State private var search = ""
    @State private var issue = ""
    @State private var showMCP = false
    @State private var showWeb = false
    @State private var clearing = false

    private var unavailable: [String] {
        access.bindings.keys.filter { alias in
            !servers.contains(where:{ $0.id == alias && access.permits($0) })
        }.sorted()
    }

    var body: some View {
        Form {
            Section {
                Toggle("GitHub 与 Actions",isOn:binding(\.github))
                    .accessibilityIdentifier("bot-connector-github")
                NavigationLink {
                    GitHubAccountView()
                } label: {
                    LabeledContent("GitHub 账号",value:account.map { "@" + $0 } ?? "未登录")
                }
            } header: {
                Text(verbatim:BotAvatar.plainPrefix(bot.avatar) + bot.name)
            } footer: {
                Text("允许该 Bot 请求仓库同步和构建工具。推送和构建会自动执行。事件监控需另外开启。")
            }
            Section {
                Toggle("搜索与网页读取",isOn:binding(\.web))
                    .accessibilityIdentifier("bot-connector-web")
                Button { showWeb = true } label: {
                    LabeledContent("搜索服务",value:search)
                }
            } footer: {
                Text("允许 Bot 搜索、读取网页并操控本会话的内置浏览器。网页内容会发往当前模型。Brave 可能收费。")
            }
            Section {
                if servers.isEmpty { Text("尚未添加 MCP 服务").foregroundStyle(.secondary) }
                ForEach(servers) { server in
                    Toggle(isOn:Binding(get:{ access.permits(server) },set:{ enabled in
                        change { next in
                            if enabled { try next.grant(server) }
                            else { next.revoke(server.id) }
                        }
                    })) {
                        VStack(alignment:.leading,spacing:4) {
                            Text(verbatim:server.id + (server.enabled ? "" : " · 已停用"))
                            Text(verbatim:server.endpoint.absoluteString)
                                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }.disabled(!server.enabled)
                        .accessibilityIdentifier("bot-connector-mcp-" + server.id)
                }
                ForEach(unavailable,id:\.self) { alias in
                    Button("移除失效授权 · " + alias,role:.destructive) {
                        change { $0.revoke(alias) }
                    }
                }
                Button("管理 MCP 服务",systemImage:"point.3.connected.trianglepath.dotted") { showMCP = true }
            } header: {
                Text("MCP 服务")
            } footer: {
                Text("按名称与完整地址授权，服务地址变化后需重新开启。启用后允许发现、调用工具及读取资源，请求会直接发送。")
            }
            Section {
                if !issue.isEmpty { Text(issue).foregroundStyle(.red) }
                Button("撤销此 Bot 的所有连接器权限",role:.destructive) { clearing = true }
                    .disabled(access == BotConnectors() && issue.isEmpty)
                    .accessibilityIdentifier("bot-connector-clear")
            } footer: {
                Text("开关仅控制此 Bot 的连接器工具。账号、搜索服务和 MCP 配置由应用共用，凭据保存在本机钥匙串。撤销权限不会清除账号或中断已发送的请求。")
            }
        }
        .disabled(session.busy)
        .navigationTitle("连接器").navigationBarTitleDisplayMode(.inline)
        .onAppear { reload() }
        .sheet(isPresented:$showMCP,onDismiss:reload) { MCPSettings() }
        .sheet(isPresented:$showWeb,onDismiss:reload) { WebSettings() }
        .confirmationDialog("撤销所有连接器权限？",isPresented:$clearing,titleVisibility:.visible) {
            Button("撤销权限",role:.destructive) {
                do {
                    try BotConnectors.clear(botID:bot.id)
                    reload()
                } catch { issue = error.localizedDescription }
            }
        }
    }

    private func binding(_ path: WritableKeyPath<BotConnectors,Bool>) -> Binding<Bool> {
        Binding(get:{ access[keyPath:path] },set:{ enabled in
            change { $0[keyPath:path] = enabled }
        })
    }

    private func change(_ mutate:(inout BotConnectors) throws -> Void) {
        guard !session.busy else { return }
        do {
            var next = access
            try mutate(&next)
            try next.save(botID:bot.id,replacing:access)
            access = next
            issue = ""
        } catch {
            reload()
            issue = error.localizedDescription
        }
    }

    private func reload() {
        access = BotConnectors()
        account = nil
        servers = []
        issue = ""
        let source = WebTools.Provider.selected
        search = source == .brave && (try? WebSecret.read()) == nil ? "Brave · 未配置密钥" : source.title
        do {
            access = try BotConnectors.load(botID:bot.id)
            servers = try MCPRegistry.list()
            account = try GitHubAccount.login()
        } catch { issue = error.localizedDescription }
    }
}
