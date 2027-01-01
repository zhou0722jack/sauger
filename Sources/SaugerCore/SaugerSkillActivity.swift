import Foundation

/// Presentation only. Keep the original tool ID and output intact for
/// receipts, error detection, copy, and conversations saved by older builds.
struct SaugerSkillActivity {
    let action: String
    let detail: String
    let icon: String
    var label: String { action + " · " + detail }

    init?(tool: String, output: String, target: String? = nil) {
        let isRunning = output == "处理中…"
        let trimmedTarget = target?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch tool {
        case DynamicToolsets.toolName:
            let label = DynamicToolsets.displayLabel(forRawArgument: trimmedTarget)
                ?? DynamicToolsets.displayLabel(forOutput: output)
                ?? "扩展工具组"
            action = isRunning ? "正在加载技能" : "已加载技能"
            detail = label
            icon = "puzzlepiece.extension"
        case OrchestrationGuide.toolName:
            action = isRunning ? "正在读取 Sauger 技能" : "读取 Sauger 技能"
            if isRunning {
                detail = OrchestrationGuide.title(forReference: trimmedTarget)
            } else {
                let parsed = OrchestrationGuide.activityTitle(for: output)
                if parsed == "编排指南", let trimmedTarget, !trimmedTarget.isEmpty {
                    detail = OrchestrationGuide.title(forReference: trimmedTarget)
                } else {
                    detail = parsed
                }
            }
            icon = "book"
        case "read_skill":
            if let builtInTitle = trimmedTarget.flatMap({ $0.hasPrefix("builtin:") ? BuiltInWorkflowSkills.activityTitle(forBuiltInID: $0) : nil })
                ?? (isRunning ? nil : BuiltInWorkflowSkills.activityTitle(forOutput: output)) {
                action = isRunning ? "正在读取内置技能" : "读取内置技能"
                detail = builtInTitle
                icon = "book"
                return
            }
            let projectHeader = "Untrusted project skill · " + ProjectSkills.base + "/"
            let componentHeader = "Untrusted component skill · "
            let line = output.prefix(200).prefix { !$0.isNewline }
            var skillID: String?
            var isComponent = false
            if line.hasPrefix(projectHeader), line.hasSuffix("/SKILL.md") {
                let parsed = String(line.dropFirst(projectHeader.count).dropLast("/SKILL.md".count))
                if (try? ProjectSkills.Document.skill(parsed).path) != nil {
                    skillID = parsed
                }
            } else if line.hasPrefix(componentHeader) {
                let remainder = String(line.dropFirst(componentHeader.count))
                let compID = remainder.split(separator: "/").first.map(String.init) ?? remainder
                if ComponentManifest.isValidComponentID(compID) {
                    skillID = compID
                    isComponent = true
                }
            }
            if skillID == nil, let trimmedTarget, !trimmedTarget.isEmpty {
                if (try? ProjectSkills.Document.skill(trimmedTarget).path) != nil {
                    skillID = trimmedTarget
                } else {
                    let compID = trimmedTarget.split(separator: "/").first.map(String.init) ?? trimmedTarget
                    if ComponentManifest.isValidComponentID(compID) {
                        skillID = trimmedTarget
                        isComponent = true
                    }
                }
            }
            guard let id = skillID else { return nil }
            let isSauger = id.lowercased() == "sauger"
            if isComponent {
                action = isRunning ? "正在读取组件技能" : "读取组件技能"
            } else if isRunning {
                action = isSauger ? "正在读取 Sauger 技能" : "正在读取项目技能"
            } else {
                action = isSauger ? "读取 Sauger 技能" : "读取项目技能"
            }
            detail = id
            icon = "book"
        case "list_skills":
            action = isRunning ? "正在读取项目技能" : "读取项目技能"
            detail = "技能目录"
            icon = "book"
        case "read_agents":
            let path = (trimmedTarget?.isEmpty == false) ? trimmedTarget! : "."
            action = isRunning ? "正在读取项目指令" : "读取项目指令"
            detail = path == "." ? "根目录 AGENTS.md" : "\(path) · AGENTS.md"
            icon = "doc.text"
        default:
            guard let title = Self.operations[tool] else { return nil }
            action = isRunning ? "正在使用 Sauger 技能" : "使用 Sauger 技能"
            detail = title
            icon = "wrench.and.screwdriver"
        }
    }

    // Use exact IDs so a plugin or standard tool is never mislabeled.
    private static let operations: [String:String] = [
        "browser_open":"打开网页", "browser_snapshot":"读取网页内容", "browser_click":"点击网页元素",
        "browser_select":"选择网页选项", "browser_press":"发送网页按键",
        "browser_type":"填写网页内容", "browser_scroll":"滚动网页", "browser_back":"网页后退",
        "browser_forward":"网页前进", "browser_reload":"刷新网页",
        "browser_component_tool":"运行浏览器扩展工具",
        "project_list":"查看项目列表", "project_search":"搜索项目", "project_show":"查看项目详情",
        "chat_list":"查看项目会话", "chat_read":"读取会话", "chat_create":"创建会话",
        "chat_start":"创建会话并执行任务", "chat_send":"向会话发送任务",
        "chat_takeover":"接管会话", "chat_batch":"跨项目批量执行", "request_show":"查询派发请求",
        "git_status":"查看 Git 状态", "git_diff":"查看 Git 差异",
        "worktree_list":"查看工作树", "worktree_create":"创建工作树", "worktree_remove":"清理工作树",
        "github_head":"查看当前提交", "github_repo":"查看 GitHub 仓库", "github_branches":"查看远程分支",
        "github_clone":"克隆仓库", "github_fetch":"获取远程更新", "github_pull":"拉取代码",
        "github_push":"推送提交", "actions_workflows":"查看 GitHub 工作流",
        "actions_runs":"查看构建记录", "actions_dispatch":"触发云构建", "actions_wait":"等待构建",
        "actions_log":"读取构建日志", "actions_artifacts":"查看构建产物", "actions_rerun":"重新构建",
        "run_create":"创建任务组", "run_list":"查看任务组列表", "run_show":"查看任务组详情",
        "run_execute":"执行任务组", "run_current":"查看当前任务组",
        "run_use":"绑定或接管任务组", "run_unbind":"解除任务组绑定",
        "task_create":"创建任务", "task_list":"查看任务列表", "task_show":"查看任务详情",
        "task_update":"更新任务状态", "task_retry":"重新排队失败任务",
        "dispatch_list":"查看派发记录", "dispatch_show":"查看派发详情",
        "worker_list":"查看子代理列表", "worker_show":"查看子代理状态", "worker_read":"读取子代理记录",
        "worker_keep_open":"保留子代理上下文", "worker_release":"释放子代理上下文",
        "worker_abandon":"放弃中断记录", "worker_send":"发送子代理消息",
        "worker_inbox":"查看子代理收件箱", "worker_broadcast":"广播子代理消息",
        "worker_ask":"向主代理提问", "worker_questions":"查看子代理问题", "worker_reply":"答复子代理",
        "worker_approvals":"查看待审批请求", "worker_approve":"批准子代理合并", "worker_deny":"拒绝子代理合并",
        "bot_directory":"查看 Bot 通讯录", "bot_inbox":"查看 Bot 收件箱", "bot_read_mail":"读取 Bot 消息",
        "bot_send":"发送 Bot 消息", "bot_reply":"回复 Bot 消息",
        "item_list":"查看待办列表", "item_show":"查看待办详情", "item_create":"登记待办",
        "item_update":"更新待办", "item_comment":"添加待办评论", "item_assign":"转交待办",
        "item_cancel":"取消待办", "item_start":"启动待办", "item_wait":"登记待办等待",
        "item_goal":"添加验收目标", "item_check":"登记验收结果", "item_link":"关联待办资源",
        "item_complete":"验收结单",
        "schedule_list":"查看本机计划", "schedule_create":"创建本机计划",
        "schedule_update":"更新本机计划", "schedule_control":"控制本机计划",
        "patrol_scan":"执行只读巡查", "patrol_list":"查看巡查建议", "patrol_decide":"处理巡查建议",
        "build_history":"查看本机构建记录",
        "bot_memory_search":"检索已确认记忆", "bot_memory_source":"查看记忆来源",
        "bot_memory_propose":"提议保存 Bot 记忆", "bot_memory_correct":"提议修正 Bot 记忆",
        "bot_memory_deduplicate":"提议合并重复记忆",
        "gate_create":"创建决策节点", "gate_list":"查看决策节点", "gate_resolve":"处理决策",
        "create_file_share_link":"生成文件分享链接"
    ]
}

extension Entry {
    var skillActivity: SaugerSkillActivity? {
        kind == .tool ? SaugerSkillActivity(tool:title,output:text,target:command) : nil
    }
}
