# 第二轮 032–039 内置 Skill 集成说明

本轮在 `Sources/SaugerCore/BuiltInWorkflowSkills.swift` 中补全 8 项本地内置技能，经 `ProjectSkills.workflows(for:)` 接入模型 `list_skills` / `read_skill` 链路，并沿用第二轮 005 的 `ChatSlashSkillRegistry` 与 `extraAuthorizedBotWorkflowIDs` 扩展槽接入 Bot 会话的 `/` 菜单。所有技能均为只读引导文本，按当前会话权限动态过滤工具范围，不新增外部连接器，也不向普通聊天或 `/` 菜单自动加入外部入口。

## 技能清单与真实工具映射

| 编号 | Skill ID | 名称 | 核心真实工具 | 权限与拒绝边界 |
| --- | --- | --- | --- | --- |
| 032 (item 71) | `builtin:items` | 待办管理 | `item_list`、`item_show`、`item_create`、`item_update`、`item_comment`、`item_assign`、`item_cancel`、`item_start`、`item_wait`、`item_goal`、`item_check`、`item_link`、`item_complete`、`bot_directory` | 仅 Bot 会话；普通聊天与子代理拒绝；只读 Bot 仅开放 `item_list`/`item_show`；`planOnly` 仅登记/编辑计划并阻断启动与结单；已授权的取消直接执行，跨 Bot 共享须由用户决定，不转移执行授权 |
| 033 (item 72) | `builtin:goals` | 目标管理 | Bot：`run_current`、`run_list`、`run_show`、`run_create`、`run_use`、`run_unbind`、`run_execute`、`task_*`、`gate_*`、`item_goal`、`item_wait`、`item_complete`、`worker_*`；普通聊天：`update_plan`、`request_user_input`、可选 `subagents` | 按当前会话实际工具动态生成；只读与不可委托 Bot 阻断创建与派发；隔离/只读子代理不可读取 |
| 034 (item 73) | `builtin:automations` | 本机自动化 | `schedule_list`、`schedule_create`、`schedule_update`、`schedule_control`、`item_wait` | 仅 Bot 会话；普通聊天、`planOnly`、自动复核与子代理拒绝；只读 Bot 仅开放 `schedule_list`；独立 Bot 拒绝 `action="patrol"`；明确前台与恢复每 30 秒检查、错过周期合并一次与三重去重 |
| 035 (item 74) | `builtin:memory` | 长期记忆 | Bot 原聊天：`bot_memory_search`、`bot_memory_source`、`bot_memory_propose`、`bot_memory_correct`、`bot_memory_deduplicate`；普通项目聊天：`propose_memory` | Bot 记忆仅限用户直接发起的 Bot 主/任务聊天（`memoryTurn != nil`）；只读与 `planOnly` 仅允许检索与查来源；已授权写入直接执行，拒绝后本轮停止；拦截隐私与凭据 |
| 036 (item 75) | `builtin:review` | 独立验收 | `item_show`、`item_check`、`item_complete`、`item_comment`、`item_wait`、`task_show`、`dispatch_show`、`worker_read`、`build_history`、`git_status`、`git_diff`、`read_file`、`exec_command`、`native_build`、`app_runtime` | 区分 `inspection`/`build`/`test`/`simulation`/`device` 不可互代；未验证项禁止标为通过；`device` 通过须用户确认；隔离副本 `worker_copy` 构建记录不可替代主工作区验收；兼容「差异与批注」核对与退回返修 |
| 037 (item 76) | `builtin:recovery` | 中断恢复 | `item_show`、`item_wait`、`item_start`、`run_current`、`run_show`、`task_list`、`task_show`、`task_update`、`task_retry`、`dispatch_list`、`dispatch_show`、`worker_list`、`worker_show`、`worker_read`、`worker_keep_open`、`worker_release`、`worker_abandon`、`build_history`、`request_show`、`wait_agent`、`interrupt_agent`、`stop_agent`、`write_stdin` | 只读与隔离副本子代理拒绝；`task_retry` 仅限已知 `failed` 且 `<3` 次，拒绝 `interrupted` 与已熔断任务；`worker_release` 拒绝 `interrupted`；`worker_abandon` 不回滚文件；本机构建自动修复限 2 次 |
| 038 (item 77) | `builtin:artifacts` | 产物交付 | `create_file_share_link`（004）、`item_link`、`item_check`、`item_show`、`native_build`、`app_runtime`、`build_history`、`list_files`、`read_file`、`git_status` | 需具备 `create_file_share_link`；`planOnly`、自动复核与子代理拒绝；锁定 `expected_sha256`、当前工作空间 `scope` 与目录指纹 `ws`；阻断受保护文件、历史旧包误发与自动上传 |
| 039 (item 78) | `builtin:look-around` | 主动巡查 | `patrol_scan`、`patrol_list`、`patrol_decide`、`schedule_create(action="patrol")`、`item_list`、`build_history` | 仅限绑定授权项目的 Bot 会话；普通聊天、独立 Bot、`planOnly`、自动复核与子代理拒绝；只读 Bot 仅开放 `patrol_list`；只读检查上限 2000 项，先去重分级，按用户确认再采纳（仅入 `planned`）、忽略或稍后 |

## 005 `/` 菜单接入边界

- `App/BotBuiltInSkillsSession.swift` 通过 `ChatSlashSkillRegistry.shared.registerBotBuiltInSkills(BuiltInWorkflowSkills.slashMenuSkills)` 和 `slashCommandHandlers.extraAuthorizedBotWorkflowIDs` 接入 `Session.init()`。
- 严格保留 005 的 7 条斜杠命令与原有 7 项内置技能，不加入 `/mcp`、`mcp`、`github-ci`、自定义 `.agents/skills/*`、组件技能或 `orchestration_guide`。
- 普通项目聊天不展示 Bot 专属 032–039 菜单项；Bot 聊天按当前是否启用、工作空间模式（绑定项目 vs 独立空间）、当前会话 ID 与是否处于仅计划模式动态裁剪可见项。

## 验证命令

在独立临时构建目录执行（Linux SwiftPM，例如 WSL2 `Ubuntu-xtool`）：

```bash
swift test --scratch-path /tmp/sauger-builtin-skills-tests -j 3 --filter "BuiltInWorkflowSkillsTests|ChatSlashAndContextTests|DynamicToolsetsAndDisplayTests|ProjectSkillsTests|FileShareLinkTests|BotDeliveryTests|BotAutomationTests|BotMemoryToolsTests|TurnAuthorizationTests"
```
