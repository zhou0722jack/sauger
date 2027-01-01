import SwiftUI

struct ProtocolPicker: View {
    @Binding var selection: ModelProtocol
    var body: some View {
        Picker("协议", selection: $selection) {
            ForEach(ModelProtocol.allCases, id: \.rawValue) { value in
                Text(value.title).tag(value)
            }
        }
        .accessibilityIdentifier("model-protocol")
    }
}

@MainActor
struct AgentSettings: View {
    @ObservedObject var session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var webProvider = WebTools.Provider.selected
    @State private var mcpCounts = (enabled: 0, total: 0)
    @State private var skillCount: Int?
    @State private var hasMemory = false
    @State private var projectComponentCounts = (active: 0, total: 0)

    private var canConfigureMemory: Bool {
        session.folder != nil && !session.chatEndpoint.isEmpty
    }

    private var memoryValue: String {
        guard session.folder != nil else { return "未选项目" }
        guard !session.chatEndpoint.isEmpty else { return "需先配置连接" }
        return hasMemory ? "已配置" : "默认"
    }

    private var skillsValue: String {
        guard session.folder != nil else { return "未选项目" }
        if let skillCount { return skillCount > 0 ? "\(skillCount) 个技能" : "编辑指令" }
        return "查看"
    }

    private var mcpValue: String {
        mcpCounts.total == 0 ? "未添加" : "\(mcpCounts.enabled)/\(mcpCounts.total) 启用"
    }

    private var projectComponentsValue: String {
        guard session.folder != nil else { return "未选项目" }
        return projectComponentCounts.total == 0
            ? "组件中心"
            : "\(projectComponentCounts.active)/\(projectComponentCounts.total) 激活"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        MemorySettingsView(session: session, embedded: true)
                    } label: {
                        SettingsNavRowContent(
                            icon: "brain",
                            title: "项目记忆与协作模型",
                            subtitle: "长期约定、固定协作角色与子代理可用模型",
                            value: memoryValue,
                            accentValue: canConfigureMemory && hasMemory,
                            showsChevron: false
                        )
                    }
                    .disabled(!canConfigureMemory)
                    .accessibilityIdentifier("open-memory")

                    NavigationLink {
                        if let folder = session.folder {
                            SkillsView(root: folder, embedded: true)
                        }
                    } label: {
                        SettingsNavRowContent(
                            icon: "text.book.closed",
                            title: "项目技能与指令",
                            subtitle: "编辑 AGENTS.md 与 $技能说明",
                            value: skillsValue,
                            accentValue: (skillCount ?? 0) > 0,
                            showsChevron: false
                        )
                    }
                    .disabled(session.folder == nil)
                    .accessibilityIdentifier("open-skills")

                    NavigationLink {
                        if let folder = session.folder {
                            let projectID = ProjectLayout.projectID(for: folder)
                            ComponentCenterView(
                                scope: .project(key: projectID, title: projectID),
                                embedded: true
                            )
                        }
                    } label: {
                        SettingsNavRowContent(
                            icon: "puzzlepiece.extension",
                            title: "项目组件装配",
                            subtitle: "为当前项目单独启停已导入的 Skill、MCP 与扩展组件",
                            value: projectComponentsValue,
                            accentValue: projectComponentCounts.active > 0,
                            showsChevron: false
                        )
                    }
                    .disabled(session.folder == nil)
                    .accessibilityIdentifier("open-project-components")
                } header: {
                    Text(session.activeProjectID.map { "当前项目 · \($0)" } ?? "项目配置")
                } footer: {
                    Text("记忆按中转站隔离；配置协作模型后，子代理会额外消耗模型额度。")
                }

                Section {
                    NavigationLink {
                        WebSettings(embedded: true)
                    } label: {
                        SettingsNavRowContent(
                            icon: "globe",
                            title: "联网搜索与网页",
                            subtitle: "设置搜索引擎与公开网页读取规则",
                            value: webProvider.title,
                            accentValue: webProvider == .brave,
                            showsChevron: false
                        )
                    }
                    .accessibilityIdentifier("open-search")

                    NavigationLink {
                        MCPSettings(embedded: true)
                    } label: {
                        SettingsNavRowContent(
                            icon: "point.3.connected.trianglepath.dotted",
                            title: "MCP 服务",
                            subtitle: "管理远程 Streamable HTTP 工具服务",
                            value: mcpValue,
                            accentValue: mcpCounts.enabled > 0,
                            showsChevron: false
                        )
                    }
                    .accessibilityIdentifier("open-mcp")
                } header: {
                    Text("联网与外部工具")
                } footer: {
                    Text("联网查询与 MCP 工具会自动执行，请注意目标范围、数据隐私及可能产生的费用。")
                }
            }
            .settingsFormSurface()
            .navigationTitle("Agent 工具与记忆")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .accessibilityIdentifier("agent-settings-done")
                }
            }
            .onAppear { refreshSummaries() }
        }
        .settingsTheme()
    }

    private func refreshSummaries() {
        webProvider = WebTools.Provider.selected
        let servers = (try? MCPRegistry.list()) ?? []
        mcpCounts = (servers.filter(\.enabled).count, servers.count)

        let folder = session.folder
        let endpoint = try? Connection.resolve(session.chatEndpoint)
        if let folder, let endpoint,
           let profile = try? ProjectMemory(root: folder, endpoint: endpoint).load() {
            hasMemory = !profile.notes.isEmpty || !profile.roles.isEmpty || !profile.allowedModels.isEmpty
        } else {
            hasMemory = false
        }

        guard let folder else {
            skillCount = nil
            projectComponentCounts = (0, 0)
            return
        }
        let compSummary = ComponentCore.shared.summaryCounts(projectKey: ProjectLayout.projectID(for: folder))
        projectComponentCounts = (compSummary.active, compSummary.total)
        Task {
            let count = await Task.detached(priority: .utility) {
                guard let ws = try? Workspace(folder),
                      let catalog = try? ProjectSkills.catalog(ws) else { return nil as Int? }
                return catalog.entries.count
            }.value
            if session.folder == folder {
                skillCount = count
            }
        }
    }
}
