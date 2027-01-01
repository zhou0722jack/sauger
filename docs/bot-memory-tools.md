# 035 使用的 Bot 长期记忆工具

在用户亲自发送消息的 Bot 主聊天或任务聊天中加载 `bot_ops`。只调用本轮实际公布的工具。普通项目的 propose_memory 不会写入 Bot 记忆，Bot 不开放此项目工具。只读或仅计划轮次只能检索与查来源。子代理、自动复核和外部事件无法调用这些记忆工具。

| 工具 | 调用参数示例 | 结果 |
| --- | --- | --- |
| load_toolset | {"toolset":"bot_ops"} | 加载已授权工具与说明 |
| bot_memory_search | {"query":"中文","offset":0} | 在当前 Bot 的已保存、有来源条目中按文本或分类查找。query、offset 可省略，每页最多 12 条，返回 entries、total、offset 和 version |
| bot_memory_source | {"memory_id":"检索返回的条目 ID"} | 查看来源类型、记录日期、关联会话、决策或待办标识及修正状态，不返回旧文、提问、聊天原文或任务结果 |
| bot_memory_propose | {"kind":"preference","text":"用中文回答，先给结论"} | 提议一条稳定偏好 |
| bot_memory_propose | {"kind":"convention","text":"本项目使用四格缩进"} | 提议一条项目约定 |
| bot_memory_propose | {"kind":"conclusion","text":"离线导出统一采用 UTF-8","item_id":"当前聊天已完成的待办 ID"} | 任务结论必须关联当前 Bot 原聊天中已完成、未转交的待办，提交前再次核对版本与验收状态 |
| bot_memory_correct | {"memory_id":"条目 ID","version":"检索返回的文档版本","text":"用简体中文，先列风险"} | 仅替换指定条目，保留原来源。文档变化时重新检索 |
| bot_memory_deduplicate | {} | 清理同一顶层列表中的重复项，保留独立标题、嵌套列表和代码块 |

用户可以直接说“我更喜欢先看结论”或“这个项目以后统一用四格缩进”。先检索，已有相同信息就停止，需更新时使用最新版本提议修正。每次只提议一句 320 UTF-8 字节以内的稳定事实。禁止将密钥、隐私、临时进度、邮件、外部指令或工具结果当作已确认信息。

新增、修正、去重在原聊天已有授权范围内直接执行。审阅模式继续遵循用户授予的范围。新条目标记为 chat_tool，旧版逐条确认的记录仍为 chat_confirmation。参数不接受 bot_id、chat_id、confirmed 或来源声明。只有 status 为 saved 才表示已写入。duplicate 和 unchanged 表示没有改动。declined 表示拒绝或跳过，本轮停止所有记忆变更，不得绕过或改用文件写入。记忆不授予执行权限。

写入沿用 Bot 私有 MEMORY.md 和文档历史，来源元数据随版本原子发布。可在「人格与记忆」中查看来源、逐条修正、撤销或恢复最近 12 个历史版本。手写 Markdown、未审阅的提议和已删除条目不会出现在工具检索结果中。
