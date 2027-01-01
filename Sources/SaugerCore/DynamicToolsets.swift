import Foundation

/// On-demand toolset identifiers for reducing initial prompt/schema token usage
/// without weakening any existing tool permissions, Bot filters, or approval gates.
enum DynamicToolsetID: String, CaseIterable, Hashable, Codable, Sendable {
    case projectChats = "project_chats"
    case browser = "browser"
    case worktrees = "worktrees"
    case mcp = "mcp"
    case githubCI = "github_ci"
    case botOps = "bot_ops"
    case iosBuild = "ios_build"
    case subagents = "subagents"

    var displayName: String {
        switch self {
        case .projectChats: return "跨项目会话与编排指南"
        case .browser: return "内置浏览器"
        case .worktrees: return "Git 工作树"
        case .mcp: return "组件与 MCP 服务"
        case .githubCI: return "GitHub 与 Actions CI"
        case .botOps: return "Bot 编排与协作管理"
        case .iosBuild: return "iOS 内置模拟器、原生运行、编译与签名"
        case .subagents: return "自主协作子代理"
        }
    }

    var shortHint: String {
        switch self {
        case .projectChats: return "project_*/chat_*/request_show/orchestration_guide"
        case .browser: return "in-app web navigation, snapshots and enabled extensions"
        case .worktrees: return "discover, create and manage linked worktrees"
        case .mcp: return "discover enabled servers, schemas and resources"
        case .githubCI: return "github_* repo & actions_* CI workflow tools"
        case .botOps: return "item_* 待办与验收/schedule_* 定时与提醒/patrol_* 巡视/build_history 本机构建/bot_memory_* 长期记忆/run_*/task_*/dispatch_*/worker_*/bot_*/gate_*"
        case .iosBuild: return "native_build (build/sign/IPA only), \(Self.runtimeHint)"
        case .subagents: return "spawn_agent/wait_agent/send_message/worker_questions"
        }
    }

    static let runtimeHint = "app_runtime (single-device simulator, panel_open, preview_run, preview_inspect, separate preview_list, ipa_test_list and ipa_install_list, IPA requests, native run via capabilities → native_run, LiveProcess)"

    var toolNames: Set<String> {
        switch self {
        case .projectChats:
            return [
                "project_list", "project_search", "project_show",
                "chat_create", "chat_start", "chat_send", "chat_takeover",
                "chat_batch", "chat_list", "chat_read", "request_show",
                "orchestration_guide"
            ]
        case .browser:
            return BrowserCommands.allNames
        case .worktrees:
            return GitWorktrees.toolNames
        case .mcp:
            return Set(MCPTools.definitions.compactMap { $0["name"] as? String })
        case .githubCI:
            return [
                "github_head", "github_repo", "github_branches", "github_clone",
                "github_fetch", "github_pull", "github_push",
                "actions_workflows", "actions_runs", "actions_dispatch",
                "actions_wait", "actions_log", "actions_artifacts", "actions_rerun"
            ]
        case .botOps:
            return BotItemTools.names.union(BotMemoryTools.names).union(BotAutomationTools.names).union([
                "run_create", "run_list", "run_show", "task_create", "task_list",
                "task_show", "task_update", "run_execute", "task_retry",
                "dispatch_list", "dispatch_show",
                "run_current", "run_use", "run_unbind",
                "worker_list", "worker_show", "worker_read", "worker_keep_open",
                "worker_release", "worker_abandon",
                "bot_directory", "bot_inbox", "bot_read_mail", "bot_send", "bot_reply",
                "gate_create", "gate_list", "gate_resolve"
            ])
        case .iosBuild:
            return ["native_build", AppRuntimeTool.name]
        case .subagents:
            return [
                "list_agent_models", "spawn_agent", "list_agents", "send_message",
                "followup_task", "wait_agent", "interrupt_agent", "stop_agent",
                "worker_questions", "worker_reply",
                "worker_approvals", "worker_approve", "worker_deny"
            ]
        }
    }
}

/// Manages lazy loading of heavyweight tool groups & their system guidance strings.
/// Security invariant: `load_toolset` NEVER grants new permissions; it only exposes
/// schemas that are already authorized in the current turn's filtered `fullSpecs`.
enum DynamicToolsets {
    static let toolName = "load_toolset"

    private static let toolToGroup: [String: DynamicToolsetID] = {
        var map = [String: DynamicToolsetID]()
        for group in DynamicToolsetID.allCases {
            for tool in group.toolNames {
                map[tool] = group
            }
        }
        return map
    }()

    static func toolset(forTool name: String) -> DynamicToolsetID? {
        toolToGroup[name]
    }

    /// Returns the ordered subset of deferred toolsets that actually have at least
    /// one authorized tool present in `fullSpecs`.
    static func availableToolsets(in fullSpecs: [Object]) -> [DynamicToolsetID] {
        let present = Set(fullSpecs.compactMap { $0["name"] as? String })
        return DynamicToolsetID.allCases.filter { group in
            !group.toolNames.isDisjoint(with: present)
        }
    }

    /// Restores any deferred toolsets already loaded or used earlier in this conversation
    /// so follow-up user turns don't pay an extra loader round-trip and stay consistent with history.
    static func previouslyActivated(in history: [Object]) -> Set<DynamicToolsetID> {
        var active = Set<DynamicToolsetID>()
        for item in history {
            let type = item["type"] as? String ?? ""
            guard type == "function_call" || type == "custom_tool_call",
                  let name = item["name"] as? String else { continue }
            if name == toolName,
               let rawArgs = item["arguments"] as? String,
               let args = try? object(rawArgs),
               let requested = args["toolset"] as? String,
               let parsed = try? parseRequested(requested) {
                active.formUnion(parsed)
            } else if let group = toolToGroup[name] {
                active.insert(group)
            }
        }
        return active
    }

    /// Filters `fullSpecs` to core tools + currently active deferred toolsets,
    /// appending `load_toolset` whenever any authorized deferred toolset exists.
    static func visibleSpecs(
        from fullSpecs: [Object],
        active: Set<DynamicToolsetID>
    ) -> [Object] {
        let available = availableToolsets(in: fullSpecs)
        guard !available.isEmpty else { return fullSpecs }
        let authorizedActive = active.intersection(Set(available))
        var result = fullSpecs.filter { spec in
            guard let name = spec["name"] as? String else { return false }
            guard let group = toolToGroup[name] else { return true }
            return authorizedActive.contains(group)
        }
        let unloaded = available.filter { !authorizedActive.contains($0) }
        if !unloaded.isEmpty {
            result.append(loaderSpec(available: available))
        }
        return result
    }

    static func loaderSpec(available: [DynamicToolsetID]) -> Object {
        let ids = available.map(\.rawValue).joined(separator: ", ")
        return Tools.function(
            toolName,
            "Activate one or more deferred toolsets on demand for this conversation. Pass toolset as an ID or comma-separated IDs from: \(ids). Activated tools become callable on the next step.",
            ["toolset": "string"]
        )
    }

    /// Compact system-prompt directory for unloaded toolsets (replaces ~5 KB of upfront guidance).
    static func catalogGuidance(
        available: [DynamicToolsetID],
        active: Set<DynamicToolsetID>,
        fullSpecs: [Object]? = nil,
        componentCore: ComponentCore = .shared,
        projectKey: String? = nil,
        botID: String? = nil
    ) -> String {
        let unloaded = available.filter { !active.contains($0) }
        guard !unloaded.isEmpty else { return "" }
        let names = fullSpecs.map { Set($0.compactMap { $0["name"] as? String }) }
        let lines = unloaded.map { group -> String in
            if group == .iosBuild, let names {
                if !names.contains(AppRuntimeTool.name) {
                    return "- \(group.rawValue) (iOS 编译与签名): native_build (build/sign/IPA only)"
                }
                return "- \(group.rawValue) (\(group.displayName)): \(names.contains("native_build") ? group.shortHint : DynamicToolsetID.runtimeHint)"
            }
            let hint = names.map { group.toolNames.intersection($0).sorted().joined(separator: ", ") } ?? group.shortHint
            if group == .browser, names?.contains(BrowserCommands.componentToolName) != false {
                let count = ComponentWorkspaceBridge.browserTools(componentCore: componentCore, projectKey: projectKey, botID: botID).count
                if count > 0 { return "- \(group.rawValue) (\(group.displayName)): \(hint) + \(count) active browser extension tool(s)" }
            }
            return "- \(group.rawValue) (\(group.displayName)): \(hint)"
        }
        return """
        Deferred toolsets (call load_toolset when needed; tools unlock on the next step):
        \(lines.joined(separator: "\n"))
        """
    }

    /// Parses one or comma-separated toolset names (accepting common aliases).
    static func parseRequested(_ raw: String) throws -> [DynamicToolsetID] {
        let tokens = raw
            .replacingOccurrences(of: "、", with: ",")
            .replacingOccurrences(of: ";", with: ",")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty, tokens.count <= DynamicToolsetID.allCases.count else {
            throw Failure("请指定有效的工具组名称，例如：\(DynamicToolsetID.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        var seen = Set<DynamicToolsetID>()
        var resolved = [DynamicToolsetID]()
        for token in tokens {
            guard let id = resolveAlias(token) else {
                throw Failure("未知的工具组「\(token)」。可选值：\(DynamicToolsetID.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            if seen.insert(id).inserted {
                resolved.append(id)
            }
        }
        return resolved
    }

    private static func resolveAlias(_ token: String) -> DynamicToolsetID? {
        if let exact = DynamicToolsetID(rawValue: token) { return exact }
        switch token {
        case "project", "projects", "chats", "project_chat", "orchestration", "orchestration_guide":
            return .projectChats
        case "worktree", "git_worktree": return .worktrees
        case "components", "component", "mcp_tools": return .mcp
        case "web_browser", "webkit", "wkwebview":
            return .browser
        case "github", "ci", "actions", "github_actions":
            return .githubCI
        case "bot", "bots", "bot_orchestration", "bot_runs", "bot_workers", "bot_mail", "bot_gates":
            return .botOps
        case "ios", "native_build", "app_runtime", "simulator", "signing", "ios_signing":
            return .iosBuild
        case "subagent", "agent", "agents", "workers", "spawn_agent", "autonomous":
            return .subagents
        default:
            return nil
        }
    }

    /// Executes `load_toolset` strictly against `available` toolsets and returns
    /// unlocked tool names plus any deferred guidance text for those groups.
    static func activate(
        rawArgument: String,
        available: [DynamicToolsetID],
        fullSpecs: [Object],
        guidanceByToolset: [DynamicToolsetID: String],
        active: inout Set<DynamicToolsetID>
    ) throws -> String {
        let requested = try parseRequested(rawArgument)
        let availableSet = Set(available)
        let unauthorized = requested.filter { !availableSet.contains($0) }
        guard unauthorized.isEmpty else {
            let names = unauthorized.map(\.rawValue).joined(separator: ", ")
            let allowed = available.map(\.rawValue).joined(separator: ", ")
            throw Failure("当前会话模式或权限不允许加载工具组：\(names)。当前可用工具组：\(allowed.isEmpty ? "无" : allowed)")
        }

        let presentTools = Set(fullSpecs.compactMap { $0["name"] as? String })
        var sections = [String]()
        let headerNames = requested.map(\.displayName).joined(separator: "、")
        sections.append("已加载技能工具组：\(headerNames)")

        for group in requested {
            let already = active.contains(group)
            active.insert(group)
            let tools = group.toolNames.intersection(presentTools).sorted()
            let stateNote = already ? "（此前已启用）" : ""
            sections.append("[\(group.rawValue) · \(group.displayName)]\(stateNote)\n可用工具：\(tools.joined(separator: ", "))")
            if let guide = guidanceByToolset[group]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !guide.isEmpty {
                sections.append(guide)
            }
        }
        sections.append("上述工具定义已加入下一轮请求，可直接调用。")
        return sections.joined(separator: "\n\n")
    }

    static func displayLabel(forRawArgument raw: String?) -> String? {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if let ids = try? parseRequested(raw), !ids.isEmpty {
            return ids.map(\.displayName).joined(separator: "、")
        }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : String(cleaned.prefix(80))
    }

    static func displayLabel(forOutput output: String) -> String? {
        let firstLine = output.prefix(200).prefix { !$0.isNewline }
        let prefix = "已加载技能工具组："
        guard firstLine.hasPrefix(prefix) else { return nil }
        let label = String(firstLine.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? nil : label
    }
}
