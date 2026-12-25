# Sauger

面向 iPhone 和 iPad 的编程 Agent 原型，最低系统版本为 iOS / iPadOS 17。完整目标见 [V1 计划](docs/v1-plan.md)。

### iPad 与本地 Git

宽窗口使用双栏，左侧切换项目和页面，右侧处理会话、设置与代码差异。键盘快捷键 ⌘1 到 ⌘4 分别切换会话、项目、变更和设置。窄窗口使用紧凑导航。侧栏和紧凑布局共用当前项目与会话。

从 0.2.2 起，应用每次启动默认使用本地工具模式。可以直接创建项目、读取与编辑源码、搜索以及查看 Git 状态和差异。无需先运行 Bash 诊断。Git 读取使用静态链接的 libgit2，只支持工作区内含 .git 目录的普通仓库。新项目的 `?? README.md` 表示文件尚未跟踪，内容可以用 read_file 读取。

若诊断显示 posix_spawn 和 errno 1，系统拒绝启动子进程。若提示 openpty，失败发生在申请伪终端时。无需删除项目或修改中转站配置。点“项目 → 检查本地 Git（无需 Bash）”或进入“变更”点刷新。只读 Git 与文件工具可以独立使用，但本地 Git 检查通过不代表 Bash、RootHide Git、提交或推送可用。

## 下载与云构建

登录有权访问仓库的 GitHub 账号，打开 [iOS build](https://github.com/zhou0722jack/sauger/actions/workflows/ios.yml)，选择成功的构建，在 Artifacts 区域下载 `Sauger-unsigned.ipa`。产物保留 14 天。可在工作流页面选择 **Run workflow** 手动重建。推送至 main 的源码、测试、工程配置或工作流变更也会触发构建。

[构建流程](.github/workflows/ios.yml) 在 macOS 上运行 Swift 和本地 Git 测试，使用 Release 配置编译通用应用，验证 ARM64、设备系列及 iPad 方向声明，添加运行时文件，打包并记录 SHA-256。手动运行时可勾选 iPad 预览，在构建后启动模拟器截图。工作流不读取个人中转站密钥，不使用开发者证书。安装前需要对嵌套代码和应用进行适当签名，并配置描述文件。应用签名本身不授予子进程权限。

## 当前实现

| 模块 | 已写入源码的功能 | 验证情况 |
| --- | --- | --- |
| [SwiftUI 客户端](App/SaugerApp.swift) | 会话、项目目录选择、Git 差异、设置、逐次审批和停止任务 | Xcode 编译、链接和未签名打包通过 |
| [中转站](Sources/SaugerCore/Relay.swift) | 自定义 HTTPS Responses 地址、Bearer Key、流式文本、最终响应解析、拒绝重定向 | 模拟网络测试通过，尚未连接个人中转站 |
| [任务循环](Sources/SaugerCore/Agent.swift) | 一轮多次调用、串行工具执行、普通和自由格式结果回传、拒绝和重复 ID 处理 | 脚本模型配合真实文件与命令测试通过 |
| [项目编辑](Sources/SaugerCore/Workspace.swift) | 目录、搜索、读取、多文件补丁、移动、冲突检查和失败时尝试恢复 | 临时工作区测试通过 |
| [命令会话](Sources/SaugerCore/Shell.swift) | 分段输出、会话编号、标准输入、退出码、取消 | Windows Git Bash 管道、macOS 管道及伪终端测试通过 |
| [设备进程](Sources/DeviceShell/DeviceShell.c) | 在宿主权限内使用 posix_spawn 启动 Bash，支持管道和伪终端，合并标准输出和错误 | 未验证 RootHide 真机运行和无 JIT 依赖 |
| [本地存储](App/Storage.swift) | 按端点保存 Keychain 密钥，SQLite 保存可见记录，按文稿目录中的项目名恢复选择 | 待验证钥匙串和设备重启恢复 |
| [项目管理](Sources/SaugerCore/ProjectStore.swift) | 创建 Git 项目，读取“文件”中复制进来的目录，区分 Git 仓库与普通文件夹 | 桌面测试用 Git 提交并检查两种初始化结果 |

### 运行核心测试

安装 Swift 6.4 工具链和 Git Bash 后，在仓库根目录运行以下命令。Windows 测试默认使用 Git for Windows 的标准安装路径。macOS 测试使用 /bin/bash 和设备进程适配器。

~~~sh
swift test --disable-swift-testing
~~~

测试在临时目录建库并使用临时提交身份。没有向真实中转站发请求，不需要 API Key。重点用例 [testRepair](Tests/SaugerTests/AgentTests.swift) 让模拟模型连续发起读取和测试，收到退出码 1 后发出补丁，再次执行并核对退出码 0。网络用例使用本地 URLProtocol 模拟返回数据。

### 手机端使用路径

[Sauger.xcodeproj](Sauger.xcodeproj/project.pbxproj) 使用 Xcode 16 的同步目录格式。首次使用 Xcode 前在仓库根目录执行 `bash ci/prepare-git.sh`，下载并校验 [静态 libgit2](https://github.com/Lakr233/libgit2.xcframework)。Package.swift 默认测试跨平台核心，云端另启用 SAUGER_NATIVE_GIT。云构建额外执行 [运行时组装脚本](ci/runtime.py)，仅运行 xcodebuild 不会自动下载这些命令行工具。

1. 打开应用后在“项目”中点“新建 Git 项目”。输入项目名即可创建带 README.md 的空仓库，默认分支为 main。也可以在系统“文件”中将整个文件夹复制到“我的 iPhone”或“我的 iPad”中的“Sauger → 项目”，回到应用后点项目名。旧版选过的外部目录不会自动复制。卸载应用前请备份文稿。
2. 可选的命令行诊断位于“项目 → 高级选项 → 检查并启用 Bash”。仅在检查通过后才会在本次启动中向模型提供命令工具，每条命令仍需批准。可随时在同一位置恢复本地模式。若执行中 posix_spawn 再次失败，该轮后续请求会移除命令工具。交互终端需单独测试。
3. 在“设置”里填入中转站 Base URL、模型 ID 和 API Key。只填域名时补全 /v1/responses，已有前缀时保留。保存并测试会使用两个合成请求验证一次性工具结果回传，可能产生模型费用。地址和密钥均未预装。
4. 在“会话”输入任务。首次发送前检查项目和目标地址。每次运行 Shell、写入标准输入、传图和应用补丁前需要批准。可在“变更”页手动刷新 Git 状态和差异。

### 内置命令与设备限制

0.2.0 云构建按 [软件包清单](ci/roothide.lock.json) 校验 SHA-256，只提取选定命令、依赖库和数据文件。包内 Runtime/bin 包含 RootHide Bash 5.2.15、Git 2.39.1、HTTP(S) 助手及常用命令。Runtime/lib 放置依赖库，PCRE2 由源码关闭 JIT 构建。默认路径按当前应用位置解析。如选择自定义 Bash，使用对应环境的工具。在设置中点“使用内置 Bash 和 Git”可恢复默认。

在普通 iOS 环境中，系统可能阻止子进程启动，部分动态库也可能需要兼容的 RootHide 宿主。应用不会修改系统权限。创建项目直接写入标准 Git 目录、HEAD 和配置，不启动命令行。macOS 的进程测试不能证明手机可用。

### 工具和限制

[工具定义](Sources/SaugerCore/Tools.swift) 在 iOS 客户端中包含 15 项。默认模式提供其中 13 项，移除 exec_command 和 write_stdin。

- 命令与编辑包括 `exec_command`、`write_stdin`、`apply_patch` 和 `view_image`。
- 文件操作包括 `list_files`、`read_file` 和 `search_text`。
- 本地 Git 查询包括 `git_status` 和 `git_diff`。向模型传输状态或差异之前会请求批准。
- 交互与状态包括 `update_plan`、`request_user_input`、`send_message_to_user_async`、`environment_info`、`curr_time` 和 `sleep`。

当前只覆盖 Codex 工具集的一部分。MCP、多 Agent、Code Mode、插件和托管工具尚未接入。补丁默认用 JSON 参数，也可以切换为自由文本 custom 工具，尚未加入 Lark 语法约束。客户端要求中转站返回带完整 output 的 response.completed。没有 Chat Completions 适配器。Git 的暂存、提交和推送可通过已批准的命令执行，当前无独立操作按钮。

每轮最多 12 次模型请求，同轮命令会话在结束时关闭。跨轮上下文只驻留内存。重启后显示本地历史，不自动重发。SQLite 会保存可见消息和工具输出，其中可能包含源码，请勿输入密钥或执行会输出凭据的命令。

项目文件工具限制相对路径、拒绝符号链接及常见敏感文件。**Shell 受宿主系统权限限制，工作目录本身不提供文件隔离。** 批准命令前请检查完整内容及其访问范围。中转站会接收已批准的工具结果，读取文件和检索文本在会话授权后自动执行。
