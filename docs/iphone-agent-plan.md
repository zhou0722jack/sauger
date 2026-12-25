# Sauger · iPhone 本机编程 Agent 方案

> 本文保留早期选型和静态检查记录。Nyxian 相关流程暂缓。第一版以 [V1 开发与验收计划](./v1-plan.md) 为准。Git 指定为 RootHide Git CLI，模型使用自定义中转站，libgit2 仅作历史调研记录。

**建议先做真机可行性验证。** 首个目标是让用户在 iPhone 上说“修正空输入导致崩溃的问题，跑回归测试，给我看差异”，Agent 能自己找到代码、提出修改、拿到真实测试结果、继续修正，最后由用户决定是否提交。以下是设计和验收标准，尚未完成真机验证。

## 1. 先确定哪些工作在哪儿做

| 工作 | 执行位置 | 结论 |
| --- | --- | --- |
| 聊天、代码编辑、工具调度、历史恢复 | iPhone 上的 SwiftUI 应用，编译到 iOS ARM64 | 采用原生代码，无需 JIT |
| 模型推理 | 首版经 HTTPS 调用用户选择的模型 API | 假设允许联网推理。项目文件、工具执行和构建留在手机。断网可编辑和使用本地 Git |
| Git | 应用内静态链接 libgit2，用 Objective-C 薄封装接入 Swift | 使用标准 Git 仓库，需优先验证 Nyxian 链接、HTTPS 与凭据回调 |
| iOS 源码编译、运行、导出 | 同一台 iPhone 上的 Nyxian | 先用手动交接跑通。需分别验证无 JIT 运行、导出、签名安装与独立启动 |

**执行环境限制**　普通 iOS 应用能否启动指定的命令行程序，需要在目标手机环境中验证。

本方案假设 Nyxian 已按支持方式安装。若“全手机”还包括从一台未配置过的 iPhone 开始，须单独验证首次安装、证书导入和续签能否全程脱离电脑。

## 2. 从 Codex CLI 复用什么设计

查阅 [openai/codex 源码快照 f8cc658](https://github.com/openai/codex/tree/f8cc658d4616a071489aa0d2d67a04b57cb20412/codex-rs)。下表中的文件链接均指向这次核对的版本。

| 参考实现 | 手机端设计 |
| --- | --- |
| [App Server 协议](https://developers.openai.com/codex/app-server/) | Thread 绑定项目和历史，Turn 对应一次用户任务，Item 对应文本、工具调用、差异或审批。首版在进程内传事件，省去本地服务器 |
| [turn.rs](https://github.com/openai/codex/blob/f8cc658d4616a071489aa0d2d67a04b57cb20412/codex-rs/core/src/session/turn.rs#L834-L958) | 一轮模型响应可以触发多次工具调用，执行结果交回模型后继续，直到完成、取消、暂停或达到预算 |
| [router.rs](https://github.com/openai/codex/blob/f8cc658d4616a071489aa0d2d67a04b57cb20412/codex-rs/core/src/tools/router.rs) 和 [registry.rs](https://github.com/openai/codex/blob/f8cc658d4616a071489aa0d2d67a04b57cb20412/codex-rs/core/src/tools/registry.rs#L806) | 工具注册表记录名字、参数结构、权限、超时、并发规则与处理函数。只向模型公布本机当前可用的工具 |
| [orchestrator.rs](https://github.com/openai/codex/blob/f8cc658d4616a071489aa0d2d67a04b57cb20412/codex-rs/core/src/tools/orchestrator.rs) 和 [apply_patch.rs](https://github.com/openai/codex/blob/f8cc658d4616a071489aa0d2d67a04b57cb20412/codex-rs/core/src/tools/handlers/apply_patch.rs) | 把审批和文件写入分开。按修改前内容生成可审查的补丁，批准后再检查版本并落盘 |
| [exec_command.rs](https://github.com/openai/codex/blob/f8cc658d4616a071489aa0d2d67a04b57cb20412/codex-rs/core/src/tools/handlers/unified_exec/exec_command.rs#L303) 和 [git_process.rs](https://github.com/openai/codex/blob/f8cc658d4616a071489aa0d2d67a04b57cb20412/codex-rs/git-utils/src/git_process.rs#L32-L49) | 桌面进程管理与 Git 子进程需要替换。文件操作、Git、检查器各自有原生实现。无法执行的命令要返回明确原因 |

## 3. 一次任务怎样跑完

界面分为**项目、对话、变更**三个页面。项目页显示仓库、分支、未提交改动和模型。对话页显示流式回复、可展开的工具卡片、停止与继续。变更页按文件查看增删行、编辑、撤销本轮补丁、暂存和提交。底部始终显示最近一次测试对应的源码版本。

1. 选择项目后，读取适用的 AGENTS.md、当前分支与工作区状态。记录已有未提交修改，按需读取文件片段。首次向外部模型发送源码前显示服务地址和共享范围。
2. Swift 的 AgentSession 用 actor 串行管理任务。ModelClient 通过 URLSession 接收模型事件。首个适配器使用 [Responses API 函数调用](https://developers.openai.com/api/docs/guides/function-calling/)，其他服务实现相同接口。
3. 收齐调用参数后校验工具名、结构、路径、权限和预算。读取可以并发，修改文件、变更 Git 索引及制作构建快照按仓库串行。禁止根据普通回复中的代码块自动执行操作。
4. 工具返回真实结果，包含调用编号、状态、摘要、文件版本、截断标志和错误。通过相同的 `call_id` 回传 `function_call_output`，按接口要求保留上下文和必要的推理项。拒绝、超时、失败同样回传。
5. 模型可以根据失败日志再次修改。等待手动构建时保存为“待验证”，收到匹配源码的日志后再继续。首版建议每轮最多 12 次模型请求，超限或连续重复失败就暂停。
6. SQLite 记录任务事件、审批对象、调用编号和结果。切到 Nyxian 前落盘，回前台恢复。中断时状态不明的提交或推送先核对仓库和远端，禁止直接重放。

### 第一批工具

| 工具 | 实际行为 | 默认授权 |
| --- | --- | --- |
| `list_files`、`search_text`、`read_file` | 本地遍历、文本搜索、按行读取，有大小限制 | 已授权项目内自动执行，排除凭据、证书和 .git 内部文件 |
| `apply_patch` | 新增、更新、删除文本，返回逐文件 diff 和冲突 | 首版逐批预览，用户可授权本轮普通修改。删除单独确认 |
| `git_status`、`git_diff`、`git_log` | 返回未跟踪、已暂存、未暂存及历史记录 | 本地只读自动执行 |
| `git_stage`、`git_commit`、`git_push` | 按路径暂存，核对提交树，按明确远端及分支推送 | 展示范围后确认，推送独立确认 |
| `run_checks` | 用已编入应用的校验器检查 JSON、plist、冲突标记等 | 自动执行，单项列明通过、失败、未运行 |
| `prepare_build`、`import_test_result` | 生成对应源码快照、导入构建诊断和测试报告 | 明确显示正在等待用户切换应用，未收到结果不能报通过 |

例如，用户要求修复空输入时，正常顺序是查状态 → 搜函数及调用点 → 读局部源码 → 生成补丁与回归用例 → 批准写入 → 检查 → 导出测试快照 → 导入失败日志 → 再修正 → 重测 → 展示 Git 差异。只有用户要求提交时才进入提交流程。

## 4. 原生 Git 的实现与证据

使用 [libgit2 C API](https://libgit2.org/docs/reference/main/index.html) 操作真实的工作区、索引、对象库和引用。用户可以离线建库、查看差异、切分支和提交。若用户在对话框输入 `git status`，可以直接映射到同一处理函数。首版明确支持命令子集，保留标准 Git 数据格式，不提供任意命令解释器。

**已完成静态检查**。候选依赖为第三方 [Lakr233/libgit2.xcframework](https://github.com/Lakr233/libgit2.xcframework) 的 [upstream.22ebbe6b0404.1 发布包](https://github.com/Lakr233/libgit2.xcframework/releases/tag/upstream.22ebbe6b0404.1)。在电脑临时目录校验了压缩包，其 SHA-256 与 [Package.swift](https://github.com/Lakr233/libgit2.xcframework/blob/main/Package.swift) 中的值一致。

```text
5e94c4c91990146f2acd672af23bfc7059d6614fdff9b302130f92bef69d569a
```

解析 Info.plist 和通用二进制头后，确认 `ios-arm64_arm64e/libgit2.framework` 包含 arm64、arm64e 两份静态归档及 git2.h。两个归档中都找到了初始化、状态、差异、提交、克隆、拉取和推送的 API 名称。**这只证明有对应架构的候选库**，尚未在 Nyxian 里链接或运行。正式采用前固定版本、核对来源及许可。

### 真机接入实验

1. 在 Nyxian 新建最小 Objective-C 应用，先排除 Swift 模块导入的影响。手机解压发布包，仅取 iOS 真机目录。把静态框架放到工程 Vendor 目录，避免放进会复制到应用资源的 Resources。
2. 按实际工程路径设置框架和头文件搜索路径，指定链接 libgit2、Security、CoreFoundation、z 和 iconv。检查编译、链接日志，确认库确已进入最终 ARM64 可执行文件。若模块导入失败，尝试直接引用 C 头文件并显式链接静态归档。
3. 在临时项目调用 `git_libgit2_init`、`git_libgit2_version`、`git_repository_init`，新建中文文件并提交，修改一行再读取 diff。杀掉应用重开后，HEAD、提交记录和未提交修改应保持一致。
4. 测试 HTTPS 克隆公开小仓库、fetch 和取消。私库凭据由 Keychain 提供给指定主机的凭据回调。推送只在用户明确授权的测试远端和新分支上验收。候选包的 SSH 依赖外部 ssh 程序，首版关闭这条路径。
5. 本地 Git 通过后再接 SwiftUI。若 Nyxian 无法链接这个最小示例，优先处理链接链路，暂缓完整 UI 开发。

**保护用户已有工作**。默认把仓库放在应用本地目录。外部项目按 [Apple 目录授权方式](https://developer.apple.com/documentation/uikit/providing-access-to-directories) 选择并保留书签。文件提供器不支持可靠的 Git 锁文件或原子改名时，使用本地副本，明确告知同步方向。限制越界路径和符号链接，补丁先校验原文再写入，保留逐文件恢复记录。撤销只处理本轮改动。提交前展示完整暂存区，若混入用户已有暂存内容就暂停，禁止默认全量暂存、强推或清空工作区。

## 5. 无 JIT 的测试和打包

### 主流程 · iOS 原生工程

[Apple 的运行时限制](https://support.apple.com/guide/security/security-of-runtime-process-sec15bfe098e/web) 和 [代码签名要求](https://support.apple.com/guide/security/app-code-signing-process-sec7c917bf14/web) 决定了要把“修改文本”和“执行新程序”分开。Agent 本体只执行已编译进去的工具，不动态加载刚下载或生成的机器码，不要求开启 JIT、连接调试器或常驻桌面服务。

核对了 [Nyxian 工程扫描与链接选项](https://github.com/emexlab/Nyxian/blob/9236c22f146a0f63bb597e629573e151ae4d4df7/Nyxian/LindChain/IDEBuilder/NXPhaseEngine.m#L30-L80)、[项目与包路径](https://github.com/emexlab/Nyxian/blob/9236c22f146a0f63bb597e629573e151ae4d4df7/Nyxian/LindChain/IDEFoundation/NXProject.m#L513) 和 [构建导出实现](https://github.com/emexlab/Nyxian/blob/9236c22f146a0f63bb597e629573e151ae4d4df7/Nyxian/LindChain/IDEBuilder/NXBuilder.swift#L245-L277)。工程会扫描 Swift、C、C++、Objective-C 和 Objective-C++ 文件，并区分运行与导出。没有确认可供第三方应用直接启动构建并取回日志的稳定接口。

1. **交接源码。** 优先验证能否通过“文件”选择 Nyxian 已有工程并获准读写。若不可见，用文件分享把工作树快照交给 Nyxian，保留它创建的 Config 和 Resources。排除 .git、令牌、证书和旧构建产物。切换前校验文件清单，避免误用上次快照。
2. **执行真实回归测试。** 用独立 Nyxian 测试工程包含本次改动的业务源码、测试入口和样例，避免两个 main 被扫描进同一目标。用一条故意失败的断言确认测试确实执行，修复后再跑。UI 行为另做真机操作验收。构建成功不能代表回归通过。
3. **带结果回到对话。** 快照编号基于文件内容，覆盖未提交修改。测试报告包含编号、测试名、实际值、预期值、通过数、失败数及日志。首版支持分享文件或粘贴诊断，人工粘贴单独标注。没有对应编号、源码已变或零用例时保持“待验证”。模型可继续读取诊断并修复。
4. **导出与安装。** 同一源码版本在 Nyxian 生成应用并导出 IPA。分别记录导出、可用开发签名、安装、独立冷启动和重启手机后启动结果。按 [官方安装说明](https://emexlabs.org/Nyxian/docs/installation/) 核对系统版本、开发者账号、应用扩展和证书。打包和可安装性分别验收。

若要求在对话中按一次就全自动编译、测试、回传，需先取得并实测 Nyxian 的可调用构建接口，或另行评估内置编译器与签名运行环境。首版只承诺自动完成可在 Agent 内执行的步骤。

## 6. 实施顺序和停止条件

| 阶段 | 在 iPhone 上必须看到的结果 | 未通过时的决定 |
| --- | --- | --- |
| P0 环境 | 无 JIT 下，新建最小 Nyxian 应用，运行、导出、安装、独立冷启动。记录手机型号、iOS、Nyxian、SDK、签名方式 | 先定位安装、签名或运行限制。 |
| P1 Git | 本地建库、两次提交、差异、重开、HTTPS 克隆实际成功 | 区分静态链接失败、文件系统失败和网络失败 |
| P2 工具 | 固定模拟响应先测调度，再接真实模型，连续完成搜索、读取、修改、查看差异。拒绝修改时文件不变 | 先解决模型协议、审批或写入错误 |
| P3 修复循环 | 故意失败 → 导入日志 → 模型修复 → 同一用例通过。过期报告被拒绝。切换应用后可恢复，提交不重复 | 明确手动步骤和自动化缺口，不宣称无人值守 |
| P4 交付 | 在手机上用 Agent 修改一个真实小项目，复核 diff、提交、用同版源码导出 IPA 并安装验收 | 只标记已通过的步骤，保留失败记录和复现条件 |

**立项判断**。若接受在线模型、原生工具集和首版手动切换 Nyxian，值得做 P0 和 P1。若要求无人工切换，优先验证构建接口，再决定是否投入完整应用开发。
