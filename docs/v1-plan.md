# Sauger V1 · iPhone 编程 Agent 开发与验收计划

**目标**　用户在 iPhone 上填入中转站地址、API Key 和模型名，选择一个本地 Git 项目，要求 Agent 修复一个问题。Agent 在同一台手机上检索、编辑、运行命令、读取失败结果并重试，展示真实 Git 差异，经确认后提交。全程不开 JIT，无电脑或远程执行器参与日常开发。

**构建方式**　GitHub Actions 负责云端测试和未签名 IPA 打包。当前阶段不使用 Nyxian。开发签名、安装和真机验收仍待完成。

**0.3.0 变更**　设备反馈显示 posix_spawn 被拒绝，现已改为 Swift 进程内命令解释器及静态链接的 libgit2。本文中依赖 RootHide、Bash、PTY 与外部程序的条目仅作早期方案记录。当前命令范围见 [README](../README.md)，尚未完成新版真机与真实中转站联调。

## 1. 版本边界和架构

| 要求 | 实现决定 | 通过标准 |
| --- | --- | --- |
| Codex CLI 工具调用 | 固定 [openai/codex f8cc658](https://github.com/openai/codex/tree/f8cc658d4616a071489aa0d2d67a04b57cb20412/codex-rs) 作为首版协议基准 | 按第 3 节对照实际工具清单、调用格式、行为、结果与错误。未通过的项目必须明确列出 |
| RootHide Git | 调用 RootHide 的真实 git 可执行文件，使用标准工作区、索引和对象库 | 同一个仓库可在终端和 Agent 互相验证。libgit2、网页 API 或模拟输出都不能代替验收 |
| 自定义中转站 | 手机直接通过 HTTPS 请求用户配置的 Responses 接口 | 除配置的模型服务，日常执行无需电脑、云主机或额外代理 |
| ARM64 和无 JIT | SwiftUI 前端，Swift 并发管理会话，必要时用 C 或 Objective-C 接入运行环境 | 手机冷启动后，未启用 JIT、未连接调试器时重复完成验收 |
| 手机改码与测试 | 在手机上编辑文件、执行可用的本地测试并收集日志 | 记录源码版本、测试结果和真实退出状态。缺少运行环境时标记为未运行 |

建议将 UI、模型连接、工具调度和命令执行拆开，便于在同一台手机上验证两种部署形态。

```text
SwiftUI  项目 · 会话 · 变更 · 设置
   │
AgentSession ── ModelClient ── 用户中转站 /v1/responses
   │                   └───── Keychain 只向选定主机提供密钥
   ├── SQLite  任务、审批、调用结果和恢复点
   └── ToolRegistry → 参数校验 → 权限判断 → 执行 → 结果回传
           ├── 文件、补丁、图片、计划、用户交互
           ├── 进程会话 → Shell / PTY → RootHide Git 和本地工具
           ├── MCP、协作工具与中转站支持的托管工具
           └── 测试 → 手机本地可用的测试工具
```

先在能提供 RootHide 依赖的手机环境里验证命令，再验证 Agent 自身能否启动进程、获取输出并访问同一工作树。记录实际使用的宿主、依赖和权限。

**Shell 是命令解释器。** 用户可以直接说“看看我改了哪些文件”。Agent 可以直接调用 RootHide Git 执行 `git status --short`，也可以通过 Shell 执行 `git status --short && git diff --stat`。其中 `&&` 由 Shell 解释，表示前一条命令成功后再执行后一条。应用负责检查权限并将结果交回模型。用户无需手动输入命令。

## 2. 中转站接入

按当前 Codex 的自定义 Responses 配置设计。实际地址由用户在手机上填入，不在源码中绑定个人服务。下列域名仅作示例。

| 设置 | 规则 |
| --- | --- |
| Base URL | 支持 `https://relay.example/v1`、带路径前缀的地址及完整 `.../v1/responses`。去除尾部斜杠，已有版本段不重复追加。只填域名时建议补全 /v1，保存前展示最终请求地址 |
| API Key | 安全输入，按连接和主机保存在 iOS Keychain。请求使用 `Authorization: Bearer <key>`。更换主机须重新绑定密钥，禁止跨主机携带认证重定向 |
| 模型 | 用户填写中转站模型 ID，可选从同一前缀的 /models 加载。列表不可用时仍可手填。模型别名以中转站返回和实测为准 |
| 协议 | 默认 POST 到 Responses 端点，JSON 请求，流式 SSE。若中转只支持 Chat Completions，另设明确的兼容模式，并展示缺失能力 |
| 流量范围 | 首次连接测试仅发送合成内容。首次发送项目信息前展示目标主机和数据范围，隐藏凭据、证书和敏感文件。Git 认证与模型 Key 分开 |

**“测试连接”分项显示结果**，避免仅靠 /models 判断兼容性。

1. 请求一条短响应，记录认证、模型可用性、首包时间和结束状态。区分 401、403、404、429、网络超时和服务端故障。
2. 用只读的 `probe_echo` 做一次真实往返。要求模型调用工具，手机生成一次性测试值并返回，第二次响应必须包含该值。这个工具只用于连接测试。
3. 实测 SSE 分片、同一响应多个调用、工具参数跨包、取消、断线、调用结果续接。验证中转是否保留工具名称、命名空间、调用 ID 和必要的上下文项。
4. 单独测原生 custom 工具与 Lark 语法，用临时文件验证 `apply_patch`。若仅支持 JSON 函数，将补丁文本包装成一个字符串参数，标记为“函数兼容模式”，单独记录与原生协议的差异。
5. 按连接、模型和工具配置保存能力报告。仅在已验证支持时使用 previous_response_id，否则按顺序回传必要的响应项和工具结果。模型不支持工具时明确提示，不能将普通文本里的命令当工具执行。

协议参考 [Responses API](https://developers.openai.com/api/reference/resources/responses/methods/create/) 和 [Function calling](https://developers.openai.com/api/docs/guides/function-calling/)。自定义中转站的兼容程度以实测为准。

## 3. Codex CLI 工具对齐

Codex 会随模型、功能开关、运行环境和已连接服务改变工具列表。依据 [工具注册逻辑](https://github.com/openai/codex/blob/f8cc658d4616a071489aa0d2d67a04b57cb20412/codex-rs/core/src/tools/spec_plan.rs#L1545) 建立版本化清单，记录源版本、配置、名称、命名空间、参数结构、启用条件、回传格式与测试用例。既要核对模型可直接看到的工具，也要覆盖延迟发现的工具。

| 工具组 | V1 对齐范围 | 关键验收 |
| --- | --- | --- |
| 命令与交互 | `exec_command`、`write_stdin` | 工作目录、环境选择、超时与分段输出、退出码、会话 ID、TTY、连续输入、停止和清理。实际运行管道与长任务 |
| 编辑与图片 | `apply_patch`、`view_image` | 支持新增、修改、删除、移动、多文件补丁和冲突。图片按真实多模态输入回传，核对中转支持 |
| 计划与沟通 | `update_plan`、`request_user_input`、`request_user_input_async`、`send_message_to_user_async`、`request_permissions` | 任务列表、同步等待、异步回复、审批接受与拒绝、取消后停止副作用 |
| 环境及上下文 | `environment_info`、`wait_for_environment`、`curr_time`、`sleep`、`get_context_remaining`、`new_context`、`get_additional_context`、`codex_settings.list/update` | 返回真实环境和状态。上下文估计值注明来源，变更设置需审批 |
| 工具发现和 MCP | `tool_search`、`list_mcp_resources`、`list_mcp_resource_templates`、`read_mcp_resource`、动态工具、命名空间 | 使用一个可控 MCP 服务完成发现、调用、资源读取及失败回传。stdio 依赖本地进程，远程服务单独授权 |
| 多 Agent | `list_agent_models`、`spawn_agent`、`send_message`、`followup_task`、`list_agents`、`wait_agent`、`interrupt_agent`、`stop_agent`，以及旧版 `send_input`、`resume_agent`、`close_agent` | 按配置选择对应版本。子任务独立上下文，读可并发，同一工作树串行写入，支持停止、超时、结果归并及费用上限 |
| 扩展与托管能力 | 插件发现与安装请求、Code Mode 执行和等待、联网搜索、图像生成等 | 区分本地运行和服务端能力。Code Mode 要验证无 JIT 解释执行。插件安装需要真实安装渠道，服务端工具需中转站支持 |

手机附加的文件读取、搜索、Git 面板与测试入口共用同一套权限和日志。附加工具不能替代 `exec_command` 或交互式进程。外部插件集合依用户配置变化，不声称内置所有第三方服务。

**完整性判定**　按基准配置生成预期清单，与手机版注册表逐项比较。每项标注“原生通过 / 兼容适配通过 / 缺失 / 当前配置未启用”。启用项缺失、仅有空实现或结果无法回传时，不能标为完整兼容。实验性或依赖外部服务的工具列出具体启用条件，禁止通过隐藏失败项缩小基准。

### 调用循环

1. 创建 Thread 和 Turn，读取适用的 AGENTS.md、项目状态和用户授权。每个调用生成独立事件卡片。
2. 按响应和输出项 ID 拼接增量，参数完整且合法才调度。函数调用按 `call_id` 返回 `function_call_output`，自由格式调用返回 `custom_tool_call_output`。保留原始事件顺序和必要的推理项。
3. 并行读操作，按工作树串行写入。写入前绑定已审阅的差异与原文版本。超时、失败、审批拒绝和取消都要返回真实状态。输出截断需标记。
4. 回传结果并继续模型请求，直到完成、等待用户或达到预算。网络重连按调用 ID 去重。提交或推送过程中断时先检查状态，禁止盲目重试。
5. iOS 切后台前保存任务状态。恢复时核查进程是否存活，已结束或丢失的会话明确告知模型。不能假设手机允许常驻后台。

源码参考 [Shell 参数](https://github.com/openai/codex/blob/f8cc658d4616a071489aa0d2d67a04b57cb20412/codex-rs/core/src/tools/handlers/shell_spec.rs)、[补丁语法](https://github.com/openai/codex/blob/f8cc658d4616a071489aa0d2d67a04b57cb20412/codex-rs/core/src/tools/handlers/apply_patch_spec.rs) 和 [工具审批](https://github.com/openai/codex/blob/f8cc658d4616a071489aa0d2d67a04b57cb20412/codex-rs/core/src/tools/orchestrator.rs)。

## 4. Shell、RootHide Git 与无 JIT 验证

### Shell 选型

保留 Shell。建议优先验证 **RootHide Bash 5.2.15**，用于模型提交的命令、管道和交互式会话。用 **RootHide Dash 0.5.12** 验证基本进程启动和 POSIX 命令。Dash 缺少部分 Bash 语法，不能静默切换执行同一脚本。

已按 [RootHide 索引](https://roothide.github.io/procursus/dists/iphoneos-arm64e/1900/main/binary-iphoneos-arm64e/Packages) 和 [Procursus 索引](https://apt.procurs.us/dists/1900/main/binary-iphoneos-arm64/Packages) 校验两套发行包的 SHA-256，解包读取了下列八个主程序的 Mach-O 头。它们都是 iOS ARM64 可执行文件，最低系统版本标记为 16.0。尚未在真机运行。

| Shell | RootHide 版本 | Procursus rootless 版本 |
| --- | --- | --- |
| Bash | 5.2.15 | 5.2.21 |
| Dash | 0.5.12 | 0.5.12 |
| Zsh | 5.9 | 5.9 |
| Fish | 3.4.1 | 3.7.1 |

RootHide Bash 与 Git 都引用 libiosexec 和 libvrootapi。Bash 还要加载 readline、history 和 ncursesw。Dash 另需 libedit。Procursus rootless 版本使用另一套库路径，不能假定与 RootHide 互换。单独复制 Shell 主程序不足以提供运行环境。

**M0A 的测试顺序**　先由 Agent 启动 Bash 并运行内建命令 `printf ok`，再执行 `git --version && git status --short` 验证外部程序和工作目录。接着用 `git diff --stat | cat` 验证管道，最后用 `read -r line` 和 `write_stdin` 验证同一会话内的输入、输出和取消。分别记录失败原因，整组测试在无 JIT 下完成后才能标记通过。

### RootHide Git

已在电脑临时目录下载 [RootHide 软件源索引](https://roothide.github.io/procursus/dists/iphoneos-arm64e/1900/main/binary-iphoneos-arm64e/Packages) 中的 Git 2.39.1 包。包的 SHA-256 与索引一致。包名标注 iphoneos-arm64e，实际解析到的 git 主程序为 iOS ARM64 Mach-O，最低系统版本 16.0。当前客户端源码以 iOS 17 为最低版本。

**待验证的依赖**　主程序需要 libiosexec、libpcre2、libintl 和 RootHide 的 libvrootapi 等。HTTPS 使用独立的 git-remote-http 辅助程序和 libcurl。需在目标手机环境确认这些依赖可用，并验证 Agent 能启动主程序与辅助程序。

**无 JIT 检查**　Git 主程序引用了 PCRE2 JIT 接口。[Git 2.39.1 搜索代码](https://github.com/git/git/blob/v2.39.1/grep.c#L317-L336) 会查询运行库能力后决定是否启用。先检查实际加载的库，优先使用 [PCRE2_CONFIG_JIT](https://www.pcre.org/current/doc/html/pcre2_config.html) 返回 0 的构建。若库开启 JIT，需准备兼容的禁用 JIT 构建并复测，不以主程序架构代替整条调用链的验证。

| 真机实验 | 需要记录的证据 |
| --- | --- |
| 启动与交互 | Agent 自己启动命令，记录 git --version、git --exec-path、实际工作目录、标准输出、错误、退出码。用等待输入的进程验证 write_stdin |
| 离线仓库 | 在临时目录 init，创建含中文和空格的路径，add、commit、diff、log、branch、switch、worktree，重启后再次核对 HEAD |
| 网络 | HTTPS clone 小仓库、fetch、取消下载，明确授权后向测试分支 push。核实辅助进程、TLS 和认证，不把令牌拼进 URL |
| 保护已有项目 | 已有暂存与未暂存修改分别保留。模型通过 Shell 发起的写入、提交和推送也受审批约束。无法确定副作用时展示整条命令并等待确认 |
| 恢复能力 | 重启应用后重新打开仓库，核对 HEAD、工作区、历史记录和进程状态 |

若真机无法启动 RootHide Git 或交互式 Shell，V1 的核心要求尚未满足。保留日志和可复现样例，优先解决运行环境，不擅自改用远程执行或其他 Git 后端。

## 5. 页面与交付顺序

**项目页**展示根目录、分支、当前改动和运行环境。**会话页**展示流式回答、工具参数与真实结果、命令输入框、审批和停止。**变更页**允许逐文件查看差异、暂存、提交与推送。**设置页**管理中转站、模型、密钥和分项自检。首屏能区分“模型可用”“工具可用”“Git 可用”和“Shell 可用”。

| 顺序 | 交付件 | 最低验收条件 |
| --- | --- | --- |
| M0A | 最小设备验证工程 | 在无 JIT 的手机环境中，由 Agent 启动真实 Shell、保持会话、执行 RootHide Git 并获取退出码 |
| M0B | 中转站测试页 | 通过认证、流式、多调用、工具结果回传、自由格式补丁五项测试，列出协议缺口 |
| M1 | 单任务编程闭环 | 用户发一句任务，模型自动查仓库、搜索、读文件、补丁、执行失败测试、修复再测、展示 diff，用户拒绝提交后 HEAD 不变 |
| M2 | 工具兼容报告 | 覆盖第 3 节工具组，核对基准清单，补齐缺项。验证断线、并发冲突、重复事件、权限拒绝和取消 |
| M3 | 手机端开发与测试 | 在手机上运行样例项目的回归测试，将结果关联到对应源码版本，重启应用后核对仓库与任务状态 |

测试报告须包含源码版本、实际退出状态和执行日志。手机端缺少对应测试工具时，明确显示未运行及原因。

**首个演示任务**　给已有未提交修改的样例项目增加空输入处理。模型先运行可重复失败的测试，应用补丁后重测通过。人工核对原有修改未丢失，批准后仅提交本任务文件。重新打开应用，终端、Git 面板与任务记录中的提交 ID 一致。任何模拟返回值都只能作为开发测试，不能计入真机验收。
