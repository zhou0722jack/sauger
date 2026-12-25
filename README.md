# Sauger

面向 iPhone 和 iPad 的编程 Agent 原型，最低系统版本为 iOS / iPadOS 17。完整目标见 [V1 计划](docs/v1-plan.md)。

## 0.4.0 模型与上下文

1. 在“设置”中填写中转站 HTTPS 地址和密钥，点“拉取模型列表”，搜索并选择模型，也可以直接填写模型 ID。只填域名时补全 /v1，已有前缀时保持原样。填入 /v1/responses 或 /v1/models 均可。列表使用同一前缀的 GET /models 并按 last_id 分页，最多 50 页。中转站拒绝列出模型时仍可手填。
2. 在“模型与上下文”选择思考强度并设置本地预算。点“保存设置”。配置按中转站地址和模型 ID 分开保存。会话输入框上方也可切换思考强度，下一轮生效。默认不传 reasoning.effort；其他值由模型和中转站决定是否支持。修改同一地址、同一模型的偏好不会清空当前对话。
3. 模型列表带有 context_length、context_window 等字段时会采用返回值。未提供时使用 128,000 tokens 作为本地默认预算，可以手动修正。这个数字不会改变服务端能力。输入框上方的百分比是根据历史、工具定义和序列化字节估算的，不含草稿。点击可查看具体数值，以及上次请求中服务端返回的输入、输出和推理用量。
4. 自动压缩默认在预计占用达到 80% 时触发，可关闭或改为 50% 至 95%。也可点击会话页的上下文百分比，选择“立即压缩”。使用当前模型的 Responses 接口为较早历史生成文字摘要，不要求中转站实现 /responses/compact。摘要请求不提供工具，不发送图片原文或加密推理内容。超长文字会分段，每次压缩最多 8 个摘要请求，每轮最多尝试 3 次压缩，可能产生额外费用。
5. 自动压缩保留项目指令、当前任务和最新的工具调用批次。只有摘要完整并缩短上下文时才使用。摘要可能遗漏细节，原始可见消息仍保存在本地。取消或失败时保留原上下文。若预估仍超上限，会暂停主请求。重启或切换模型后，旧消息只供本机查看，不会自动重新发送。

## 0.3.0 单进程版

[云端验证记录](https://github.com/zhou0722jack/sauger/actions/runs/51774544451) 包含 14 项核心测试和 iPad 模拟器界面测试。模拟器实际创建了 Demo 仓库，并在项目终端执行 `git status && cat README.md | wc -l`。新版尚未在用户设备或真实中转站上验收。

Agent 的 `exec_command` 和 `write_stdin` 与手动终端共用 [Swift 命令解释器](Sources/SaugerCore/Shell.swift)。命令直接调用应用内的文件工具和静态链接的 libgit2。IPA 不再附带 Bash、RootHide Git 可执行文件、外部命令目录或独立动态库，无需 JIT 和子进程权限。0.2.x 中的 Bash 路径和启用选项已移除。已有项目和模型设置继续沿用。

### 快速上手

1. 在“项目”中打开已有项目或新建 Git 项目。文件放在“文件 → 我的 iPhone / 我的 iPad → Sauger → 项目”。保留应用数据升级前建议备份项目。
2. 点“运行单进程自检”验证管道及交互输入，再点“打开项目终端”。终端无需 API Key，手动命令和输出留在本机。每行新命令都从项目根目录开始，可用 `cd Sources && ls` 连续操作。
3. 如需本地提交，在“设置 → 本地 Git”填写姓名和邮箱并保存。这些信息会写入提交历史。提交需单独执行并确认完整暂存区，未设置身份、暂存区已变化或预览被截断时不会提交。
4. 使用模型前填写 HTTPS 中转站地址、模型 ID 和 API Key。连接测试会发出两次合成请求，可能产生费用。Agent 命令执行前需要授权，返回结果会发送到中转站。手动终端直接执行你输入的命令，提交仍需确认。

以下示例可以逐条在新项目中试用。

~~~sh
git status && ls -la
cat README.md | wc -l
printf 'hello\nworld\n' | grep -n world
read -r answer && echo "$answer"
git add README.md
git diff --cached
git commit -m "Initial README"
git log --oneline
~~~

在 read 后输入一行文字并回车即可继续。可点“轮询”获取长任务输出，或点“停止”。会话由应用管理，不分配系统 PTY。模型的命令会话在每轮结束时关闭，支持空输入轮询及 Ctrl-C 中止。

### 命令范围

- 内置 `help` 列出支持的命令。支持单、双引号、变量、管道、条件执行、分号、输入重定向、覆盖与追加。管道在内存中传递 UTF-8 文本，每段上限 1 MiB。命令会话最多四个。普通文件操作限制在项目内，不支持符号链接和常见凭据路径。
- 支持 pwd、cd、ls、cat、grep（字面搜索）、head、tail、wc、sort、uniq、mkdir、touch、cp、mv、rm、echo、printf、read、sleep、exit 等。rm 仅删除单个文本文件。重定向会修改目标文件，运行前请检查路径。
- Git 支持工作区状态、已暂存和未暂存差异、统计、当前分支、最近 40 条提交、文本文件暂存和本地提交。需要项目内的 .git 目录。git add . 只处理当前可读的文本文件，跳过被忽略的新文件，不暂存已删除文件。新文件未暂存时显示 ??，可用 cat 查看。
- 解释器只实现上面的命令子集。不支持运行任意二进制、完整 Bash 脚本、通配符、命令替换、系统编译器、Git 网络操作或外部钩子。未知命令返回 127。若需要运行未支持的测试程序，Agent 应如实说明未执行。
- iPad 支持原生横竖屏、宽窗口双栏和窄窗口导航。键盘快捷键 ⌘1 到 ⌘4 分别切换会话、项目、变更和设置。

## 下载与云构建

登录有权访问仓库的 GitHub 账号，打开 [iOS build](https://github.com/zhou0722jack/sauger/actions/workflows/ios.yml)，选择成功的构建，在 Artifacts 区域下载 `Sauger-unsigned.ipa`。产物保留 14 天。可在工作流页面选择 **Run workflow** 手动重建。推送至 main 的源码、测试、工程配置或工作流变更也会触发构建。

[构建流程](.github/workflows/ios.yml) 在 macOS 上运行 Swift 和本地 Git 测试，使用 Release 配置编译通用应用，验证 ARM64、设备系列及 iPad 方向声明，核对应用只包含一个 Mach-O 可执行文件，打包并记录 SHA-256。手动运行时可勾选 iPad 预览，在构建后启动模拟器截图。工作流不读取个人中转站密钥，不使用开发者证书。安装前需要对应用进行适当签名，并配置描述文件。应用签名本身不授予子进程权限。

## 当前实现

| 模块 | 已写入源码的功能 | 验证情况 |
| --- | --- | --- |
| [SwiftUI 客户端](App/SaugerApp.swift) | 会话、项目目录选择、Git 差异、设置、逐次审批和停止任务 | Xcode 编译、链接和未签名打包通过 |
| [中转站](Sources/SaugerCore/Relay.swift) | 自定义 HTTPS Responses 地址、Bearer Key、流式文本、最终响应解析、拒绝重定向 | 模拟网络测试通过，尚未连接个人中转站 |
| [任务循环](Sources/SaugerCore/Agent.swift) | 一轮多次调用、串行工具执行、普通和自由格式结果回传、拒绝和重复 ID 处理 | 脚本模型配合真实文件与命令测试通过 |
| [项目编辑](Sources/SaugerCore/Workspace.swift) | 目录、搜索、读取、多文件补丁、移动、冲突检查和失败时尝试恢复 | 临时工作区测试通过 |
| [命令会话](Sources/SaugerCore/Shell.swift) | 分段输出、会话编号、标准输入、退出码、取消 | 使用内置解释器独立测试 |
| [本地 Git](Sources/DeviceShell/NativeGit.c) | 通过 libgit2 直接调用 Git 读写操作 | macOS 启用静态库集成测试 |
| [本地存储](App/Storage.swift) | 按端点保存 Keychain 密钥，SQLite 保存可见记录，按文稿目录中的项目名恢复选择 | 待验证钥匙串和设备重启恢复 |
| [项目管理](Sources/SaugerCore/ProjectStore.swift) | 创建 Git 项目，读取“文件”中复制进来的目录，区分 Git 仓库与普通文件夹 | 桌面测试用 Git 提交并检查两种初始化结果 |

### 运行核心测试

安装 Swift 工具链后，在仓库根目录运行以下命令。基础测试无需安装 Bash 或 Git。macOS 云构建还会运行包含实际 libgit2 操作的测试。

~~~sh
swift test --disable-swift-testing
~~~

云端 Git 测试在临时目录建库并使用临时提交身份。没有向真实中转站发请求，不需要 API Key。重点用例 [testRepair](Tests/SaugerTests/AgentTests.swift) 让模拟模型连续发起读取和测试，收到退出码 1 后发出补丁，再次执行并核对退出码 0。网络用例使用本地 URLProtocol 模拟返回数据。

首次使用 Xcode 前在仓库根目录执行 `bash ci/prepare-git.sh`，下载并校验 [静态 libgit2](https://github.com/Lakr233/libgit2.xcframework)。Package.swift 默认测试跨平台核心，云端另启用 SAUGER_NATIVE_GIT。

### 工具和限制

[工具定义](Sources/SaugerCore/Tools.swift) 在 iOS 客户端中包含 15 项。默认启用进程内命令。

- 命令与编辑包括 `exec_command`、`write_stdin`、`apply_patch` 和 `view_image`。
- 文件操作包括 `list_files`、`read_file` 和 `search_text`。
- 本地 Git 查询包括 `git_status` 和 `git_diff`。向模型传输状态或差异之前会请求批准。
- 交互与状态包括 `update_plan`、`request_user_input`、`send_message_to_user_async`、`environment_info`、`curr_time` 和 `sleep`。

当前只覆盖 Codex 工具集的一部分。MCP、多 Agent、Code Mode、插件和托管工具尚未接入。补丁默认用 JSON 参数，也可以切换为自由文本 custom 工具，尚未加入 Lark 语法约束。客户端要求中转站返回带完整 output 的 response.completed。没有 Chat Completions 适配器。

每轮最多 12 次主任务模型请求，摘要请求单独计算。同轮命令会话在结束时关闭。跨轮上下文只驻留内存。重启后显示本地历史，不自动重发。SQLite 会保存可见消息和工具输出，其中可能包含源码，请勿输入密钥或执行会输出凭据的命令。

读取文件和搜索文本在会话授权后自动执行。仅打开可信项目，批准命令或补丁前检查其内容与数据范围。
