# Sauger

面向 iPhone 的编程 Agent 原型。已通过 GitHub Actions 构建 iOS 17+ ARM64 未签名 IPA，尚未在真机上验收。完整目标见 [V1 计划](docs/v1-plan.md)。

## 下载与云构建

登录有权访问仓库的 GitHub 账号，打开 [iOS build](https://github.com/zhou0722jack/sauger/actions/workflows/ios.yml)，选择成功的构建，在 Artifacts 区域下载 `Sauger-unsigned.ipa`。产物保留 14 天。可在工作流页面选择 **Run workflow** 手动重建。推送至 main 的源码、测试、工程配置或工作流变更也会触发构建。

[构建流程](.github/workflows/ios.yml) 在 macOS 上运行 Swift 测试，使用 Release 配置编译 iPhone 应用，验证 ARM64 和 iOS 平台，打包并记录 SHA-256。仅在测试和检查全部通过后上传 IPA。工作流不读取个人中转站密钥，不使用开发者证书。安装前需要使用合适的签名和描述文件。签名本身不提供 RootHide、Bash、Git 或启动子进程的权限。

## 当前实现

| 模块 | 已写入源码的功能 | 验证情况 |
| --- | --- | --- |
| [SwiftUI 客户端](App/SaugerApp.swift) | 会话、项目目录选择、Git 差异、设置、逐次审批和停止任务 | Xcode 编译、链接和未签名打包通过 |
| [中转站](Sources/SaugerCore/Relay.swift) | 自定义 HTTPS Responses 地址、Bearer Key、流式文本、最终响应解析、拒绝重定向 | 模拟网络测试通过，尚未连接个人中转站 |
| [任务循环](Sources/SaugerCore/Agent.swift) | 一轮多次调用、串行工具执行、普通和自由格式结果回传、拒绝和重复 ID 处理 | 脚本模型配合真实文件与命令测试通过 |
| [项目编辑](Sources/SaugerCore/Workspace.swift) | 目录、搜索、读取、多文件补丁、移动、冲突检查和失败时尝试恢复 | 临时工作区测试通过 |
| [命令会话](Sources/SaugerCore/Shell.swift) | 分段输出、会话编号、标准输入、退出码、取消 | Windows Git Bash 管道、macOS 管道及伪终端测试通过 |
| [设备进程](Sources/DeviceShell/DeviceShell.c) | 在宿主权限内使用 posix_spawn 启动 Bash，支持管道和伪终端，合并标准输出和错误 | 未验证 RootHide 真机运行和无 JIT 依赖 |
| [本地存储](App/Storage.swift) | 按端点保存 Keychain 密钥，SQLite 保存可见记录，书签记住项目目录 | 待验证钥匙串、文件提供器和重启恢复 |

### 运行核心测试

安装 Swift 6.4 工具链和 Git Bash 后，在仓库根目录运行以下命令。Windows 测试默认使用 Git for Windows 的标准安装路径。macOS 测试使用 /bin/bash 和设备进程适配器。

~~~sh
swift test --disable-swift-testing
~~~

测试在临时目录建库并使用临时提交身份。没有向真实中转站发请求，不需要 API Key。重点用例 [testRepair](Tests/SaugerTests/AgentTests.swift) 让模拟模型连续发起读取和测试，收到退出码 1 后发出补丁，再次执行并核对退出码 0。网络用例使用本地 URLProtocol 模拟返回数据。

### 手机端使用路径

[Sauger.xcodeproj](Sauger.xcodeproj/project.pbxproj) 采用 Xcode 16 的同步目录格式，直接包含 App 与 Sources。Package.swift 用于核心测试。当前没有附带任何 Bash、Git 或第三方动态库。无需 Wine 和 Nyxian。

1. 在“项目”中选择受信任的 Git 目录，按实际运行环境在“设置”填写 Bash 绝对路径。默认值 /usr/bin/bash 是候选路径，不能保证普通 iOS 环境存在该程序或允许启动进程。
2. 在“项目”中运行 Bash 与 Git 检查，并独立运行交互终端检查。成功时应看到真实的 Git 路径、版本、工作区状态，以及交互检查的 PTY_OK 和退出码 0。核对二进制与依赖来源，普通 Git 版本字符串不足以证明 RootHide 或无 JIT。
3. 在“设置”里填入中转站 Base URL、模型 ID 和 API Key。只填域名时补全 /v1/responses，已有前缀时保留。保存并测试会使用两个合成请求验证一次性工具结果回传，可能产生模型费用。地址和密钥均未预装。
4. 在“会话”输入任务。首次发送前检查项目和目标地址。每次运行 Shell、写入标准输入、传图和应用补丁前需要批准。可在“变更”页手动刷新 Git 状态和差异。

### 工具和限制

[工具定义](Sources/SaugerCore/Tools.swift) 包含 13 项。

- 命令与编辑包括 `exec_command`、`write_stdin`、`apply_patch` 和 `view_image`。
- 文件操作包括 `list_files`、`read_file` 和 `search_text`。
- 交互与状态包括 `update_plan`、`request_user_input`、`send_message_to_user_async`、`environment_info`、`curr_time` 和 `sleep`。

当前只覆盖 Codex 工具集的一部分。MCP、多 Agent、Code Mode、插件和托管工具尚未接入。补丁默认用 JSON 参数，也可以切换为自由文本 custom 工具，尚未加入 Lark 语法约束。客户端要求中转站返回带完整 output 的 response.completed。没有 Chat Completions 适配器。Git 的暂存、提交和推送可通过已批准的命令执行，当前无独立操作按钮。

每轮最多 12 次模型请求，同轮命令会话在结束时关闭。跨轮上下文只驻留内存。重启后显示本地历史，不自动重发。SQLite 会保存可见消息和工具输出，其中可能包含源码，请勿输入密钥或执行会输出凭据的命令。

项目文件工具限制相对路径、拒绝符号链接及常见敏感文件。**Shell 受宿主系统权限限制，工作目录本身不提供文件隔离。** 批准命令前请检查完整内容及其访问范围。中转站会接收已批准的工具结果，读取文件和检索文本在会话授权后自动执行。
