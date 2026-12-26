import SwiftUI

struct ProtocolPicker: View {
    @Binding var selection: ModelProtocol
    var body: some View {
        Picker("协议",selection:$selection) {
            ForEach(ModelProtocol.allCases,id:\.rawValue) { value in
                Text(value.title).tag(value)
            }
        }.accessibilityIdentifier("model-protocol")
    }
}

struct AgentSettings: View {
    @ObservedObject var session: Session
    @Environment(\.dismiss) private var dismiss
    enum Panel: String, Identifiable {
        case memory, skills, web, mcp
        var id: String { rawValue }
    }
    @State private var panel: Panel?
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button("项目记忆与协作模型",systemImage:"brain") { panel = .memory }
                        .disabled(session.folder == nil || session.endpoint.isEmpty)
                        .accessibilityIdentifier("open-memory")
                    Button("项目技能与指令",systemImage:"text.book.closed") { panel = .skills }
                        .disabled(session.folder == nil).accessibilityIdentifier("open-skills")
                } header: { Text(session.folder?.lastPathComponent ?? "请先选择项目") }
                  footer: { Text("项目记忆按中转站地址隔离。配置模型后，可在聊天框选择自主协作。子代理会额外消耗模型额度。") }
                Section {
                    Button("联网搜索与网页",systemImage:"globe") { panel = .web }
                        .accessibilityIdentifier("open-search")
                    Button("MCP 服务",systemImage:"point.3.connected.trianglepath.dotted") { panel = .mcp }
                        .accessibilityIdentifier("open-mcp")
                    NavigationLink("GitHub 账号") { GitHubAccountView() }
                } header: { Text("联网工具") }
                  footer: { Text("联网查询、MCP 调用、推送和构建写操作需要确认。请检查目标、数据范围和可能产生的费用。") }
            }
            .navigationTitle("Agent 工具与记忆").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() }.accessibilityIdentifier("agent-settings-done") }
            .sheet(item:$panel) { item in
                switch item {
                case .skills: if let folder = session.folder { SkillsView(root:folder) }
                case .memory: MemorySettingsView(session:session)
                case .web: WebSettings()
                case .mcp: MCPSettings()
                }
            }
        }
    }
}
