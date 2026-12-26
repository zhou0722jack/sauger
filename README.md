# Sauger

面向 iPhone 和 iPad 的编程 Agent 原型，最低系统版本为 iOS / iPadOS 17。完整目标见 [V1 计划](docs/v1-plan.md)。

## 0.11.0 Agent 协作与工具

在设置页或会话顶部的“…”中打开“Agent 工具与记忆”。单 Agent 仍为默认模式。网络请求、协作和 CI 可能产生额外费用。请先用测试项目核对授权范围。

### 协作与记忆

- 从输入框左下角选择“自主协作 · 并行改码”。主模型可列出允许的模型、派发子任务、追加消息、等待、打断和关闭任务。每轮最多创建 12 个子代理，至多 3 个同时工作，共 24 次任务和追问。子代理的上下文仅保留到本轮结束。原有固定团队按分析、审查和测试设计分工，只读。
- 可写子任务在独立文本副本里使用补丁和本地程序测试。副本最多 4096 项、16 MiB，单文件 1 MiB，排除 Git 元数据、凭据、依赖缓存、二进制及链接。单批最多合并 32 个文件，差异最多 128 KiB。主工作区同名文件发生变化时拒绝整批写回。完全访问开启时可自动合并无冲突改动。子代理不能再派发子代理或调用远端工具。
- “项目记忆与协作模型”按项目与完整接口地址保存最多 8 KiB 记忆、固定角色模型和自主代理可用的其他模型 ID。始终使用当前中转站，模型提议的记忆需手动批准。清除记忆不会抹去已经发送的内容或模型回复。
- “项目技能与指令”管理项目内的 `.agents/skills/<名称>/SKILL.md` 和 `AGENTS.md`。每轮更新根目录指令和技能目录，模型可按需读取技能及指定路径的上级指令。同层优先读取 `AGENTS.override.md`。技能文本本身不会自动运行脚本。

### 模型、网络与任务恢复

- 设置或新建中转站时选择 OpenAI Responses（流式）、Chat Completions 或 Anthropic Messages（均为非流式）。可填写 HTTPS 基础地址或完整接口路径。各协议使用独立的完整端点保存密钥、模型设置和会话。兼容协议使用 JSON 函数工具，Anthropic 不发送 OpenAI 的思考强度。附件、工具调用和模型列表需服务端支持。
- “MCP 服务”可配置 HTTPS Streamable HTTP 服务和独立令牌。模型可以发现工具的输入结构、按名称调用工具、浏览资源与模板、读取资源。每次远端操作单独确认并建立连接。暂不支持 stdio、旧式双端点 SSE、OAuth 或跨调用保持服务端会话。
- “联网搜索与网页”默认检索中文或英文维基百科。通用搜索需单独配置 Brave Search 密钥。网页读取只支持公开 HTTPS 静态文本，拒绝重定向、内网和超限响应。网页与外部工具的内容均需核实。
- 模型连接在开始返回内容前遇到部分网络错误、429 或暂时性服务故障，最多退避重试 2 次。中转站可能已收到原请求，实际费用以服务商账单为准。工具调用不随网络重试自动重放。崩溃、中止或失败后可点“准备继续”，核对恢复的指令再发送。记录只到最近一组完整工具结果，需重新选择附件。原进程、子代理与完全访问授权不恢复。

### 从构建失败到修复

先设置 Git 提交身份和 GitHub 账号，并为本地项目绑定 GitHub HTTPS origin。会话右上角选择“准备修复云构建”可生成任务草稿。检查内容后发送。模型可在当前会话中使用仓库查询、克隆、获取、快进拉取、推送、工作流查询、触发、等待、失败日志、重跑和产物链接。推送前核对仓库、分支与提交编号。日志先下载筛选，确认摘录后才发往模型。请仔细检查，自动脱敏可能漏掉敏感信息。

模型依据工具结果决定是否修改、测试并提交新代码。构建按运行编号及提交核对。重跑旧任务使用原提交。单轮最多 3 次工作流触发或重跑请求，结果不明时停止重复提交。完全访问不会跳过远程写操作审批。运行期间请保持应用在前台。构建成功后可用返回的链接或已有 Actions 界面下载产物。

## 0.10.0 本机运行环境

[SaugerLab](Examples/SaugerLab) 包含各功能的入口文件和预期结果。将整个目录复制到 Sauger 文稿的“项目”中。在“运行与测试”里选择文件，或在项目终端输入命令。以下是当前版本的能力与限制，后面的旧版说明仅记录当时的设计。

### 手动运行与文件权限

- 默认运行时使用项目快照。手动运行可开启“实时读写项目文件”，逐次确认后在程序运行期间读取文件、创建目录并写入文本或二进制数据。单文件最多 16 MiB，每次最多写入 64 MiB、修改 128 项。拒绝越界路径、链接、隐藏文件、常见凭据、删除与重命名。编译程序会先读取源码快照。停止或异常退出不会撤回已经写入的内容。
- 对 JavaScript 文件可开启“原生 Node.js 18”。该模式在应用进程内使用 [Node.js Mobile 18.20.4](https://github.com/nodejs-mobile/nodejs-mobile/releases/tag/v18.20.4) 和禁用 JIT 的 V8，每次运行使用独立 Worker，支持 CommonJS、ES 模块、标准库及事件循环。预填标准输入，最多运行 180 秒。原生扩展和外部进程不受支持。签名时须包含 NodeMobile.framework。
- **原生 Node.js 只适合经过审查的可信项目和依赖。** 它拥有应用容器与网络访问能力，可以读取其他项目和聊天数据，文件变化立即生效。每次手动运行需明确授权。Agent 与项目终端不能选择该模式，它们的 `node` 命令使用 QuickJS 兼容层，支持 Buffer、事件、计时器、CommonJS、部分 fs/promises 和 readline/promises。完全访问开关也不会启用原生 Node.js 或实时写入。
- “允许切到后台后继续”只用于用户从运行页启动的程序和测试。iOS 26 可申请持续处理，系统拒绝或低版本时尝试短期后台时长。系统到期会取消任务，需回到前台进行输入与确认，程序自身超时限制仍有效。强制退出会终止程序。

### 工具与命令

| 功能 | 使用与限制 |
|---|---|
| npm 与 pip | `npm install` 读取 package.json，`npm install --include=dev` 加入开发依赖，`pip install -r requirements.txt` 读取依赖清单。支持稳定数字版本、范围、依赖递归、冲突回溯、常用 Python 标记和 extras。只接受纯 JS 和通用纯 Python wheel。项目锁文件为 .sauger-packages.json，最多 32 个包，每份归档 4 MiB，总计 12 MiB。单版本扁平依赖，不运行安装脚本、原生扩展、URL 或 Git 依赖 |
| React、Vue 和 Vite 项目 | 在“运行与测试”选择含 type=module 的 index.html。通过 esbuild 和 Vue 编译器在本机处理 React 18、Vue 3 单文件组件、TS/JSX 和 CSS。仅加载入口同目录及子目录文件。兼容常用 Vite 项目结构，没有运行 Vite 插件和 HMR 服务，不支持任意第三方前端包 |
| Bash 脚本 | `bash check.sh` 或 `./check.sh`。支持函数、位置参数、一维数组、case、here-doc、source、命令替换、条件和循环、set -euo pipefail。未实现 GNU Bash 全部语法、进程替换、作业控制和任意外部程序 |
| Make、CMake 和 CTest | 支持 -C、include、变量、通配符、常用模式与对象规则、本地库依赖、子目录、头文件、部分编译选项和测试筛选。每目标最多 8 个同语言的 C/C++ 源文件，按源码依赖在内存中链接，不输出 .a 或宿主二进制。未覆盖完整构建语言、系统包和自定义命令 |
| 本地语言项目 | 可选 go.mod、Cargo.toml、Package.swift，或执行 `go run .`、`cargo run`、`swift run`。支持 Go 项目子包及本地 replace，Rust 2015/18/21 模块和一层本地 path 库（按源模块加载），SwiftPM 静态目标声明及本地库（最多四个目标）。不执行清单代码、构建钩子或解析远端包 |
| HTTP 开发服务器 | 项目页选择静态站点目录与入口，默认 index.html，监听 127.0.0.1。支持 GET、HEAD、刷新、日志及复制地址。单文件上限 8 MiB。关闭面板即停止，切到后台可能暂停。前端源码请使用上述模块预览，服务器用于静态网页和已有构建产物 |
| SQLite | 项目页创建或打开 .db、.db3、.sqlite、.sqlite3 文件，查看表、视图、列和行。每次执行一条 SQL，写入需确认，禁止附加外部库和加载扩展。结果最多 200 行，单个值和总输出会截断，长查询可取消 |

## 0.9.0 项目编辑与会话工具

### 打开项目文件

在“项目”页点“编辑器”，或从聊天顶部的“…”菜单打开“项目文件与编辑器”。iPad 宽屏可并排浏览文件树和代码，窄屏点左上角展开文件树。可按路径搜索、展开目录，用加号新建文件或目录。树和编辑器沿用工作区路径限制，跳过 Git 内部数据、常见凭据、受保护的依赖目录与符号链接。

- 选择文件会打开一个标签页。每个标签保留各自的编辑内容。⌘S 保存当前文件，⇧⌘S 保存全部，⌘W 关闭当前标签。关闭前会询问是否保存，未保存的草稿只存在当前编辑器内。磁盘内容变化后会阻止覆盖，先复制修改，再通过“编辑选项”重新载入。
- 支持编辑 1 MiB 以内的 UTF-8 文本。编辑器提供行列位置、缩进和 16 种语法的词法高亮，超过 256 KiB 或着色片段过多时暂停高亮。
- 打开“变更 → 读取工作树 → 左右对照”，按文件和暂存状态查看删除与新增内容。可切换单栏布局。Git 未跟踪的文件要先暂存才有内容差异，二进制或截断的补丁无法完整对照。

### 撤销 AI 修改

发送任务时会在应用私有目录保存工作区快照，任务结束或取消后比较前后文件。点聊天顶部“…”中的“撤销 AI 修改”，核对时间和文件清单后确认。只恢复当前项目、当前会话最近一次有记录的文件变化。发现文件内容或权限已变时会阻止整批撤销。建议任务执行期间不要在其他应用同时修改项目，同期外部修改也可能被计入该轮。

快照不包含 Git 索引、提交、分支、空目录或工作区排除项。每次最多 4096 项、每文件 16 MiB、合计 48 MiB。超限可取消或明确跳过，本轮无快照时旧快照仍可能存在。每会话最多保留最近 3 次有效改动，总存档预算 128 MiB。清空或删除会话会同时清理对应快照。意外退出导致记录不完整时无法安全撤销。

### 附件、中转站和用量

- 选择项目并配置模型后，在输入框点回形针添加照片、图片、UTF-8 文本或 PDF。每轮最多 4 个附件，总计 8 MiB。文本单个最多 256 KiB，PDF 最多 4 MiB、20 页。图片使用首帧缩小到最长边 2048 像素并转成 JPEG。每次工具续接会向该轮主模型重新发送附件，可能产生额外费用。中转站和模型需支持相应的 Responses 输入类型。附件原始数据不随会话持久化，文件名、模型引用和工具结果可保存在记录中。切换会话会清空待发附件。
- 点聊天框中的模型名，或打开“设置 → 中转站管理”切换配置。相同完整端点的不同模型共享钥匙串密钥，各自保存模型偏好与会话。切换连接后需重新确认源码共享，完全访问权限会关闭。
- 在“设置 → 用量与费用”查看今日、本月和累计记录。按中转站和模型填写每百万输入、缓存输入、输出的美元或人民币单价。按当前单价估算历史记录，推理 token 已计入输出。缺少单价或关键明细会标注未计价。未收到结束事件的请求无法计入，实际费用以中转站账单为准。

### 开发工具链

Python、JavaScript、Go、C 和 C++ 随 IPA 提供。首次运行 Swift、Objective-C/Objective-C++ 或 Rust 前到“设置 → 开发工具链”分别下载，也可从“运行与测试”进入。应用从 npm 公开仓库下载固定版本的工具包，检查大小和 SHA-256，仅解出白名单文件。安装在应用私有目录，离线可用，可手动移除。下载内容是解释运行的 WASM 和支持文件，仍无需 JIT。下载安装不需要 GitHub 登录。语言与可用内存限制见 0.7.0。

## 0.8.0 Git 与 GitHub

1. 打开“设置 → GitHub 账号”，验证 GitHub.com 个人访问令牌（PAT）。模型的 API Key 与 GitHub 令牌分开保存在钥匙串。公开仓库支持匿名克隆与获取。只给令牌授权需要的仓库，私库读取需要 Contents 读权限，推送需要写权限，改工作流文件还需 Workflows 写权限。查看构建需要 Actions 读权限，操作构建需要写权限。
2. 打开“项目 → 从 GitHub 克隆”，选择账号下的仓库或输入 `owner/repo`、`https://github.com/owner/repo.git`。完整克隆成功后才会移入应用文稿并选中。已有本地项目可在“项目 → GitHub 同步与 Actions”中绑定 GitHub 上已有仓库的 origin。仅支持 github.com HTTPS，不接受带凭据的地址、SSH、子模块递归或 Git LFS 文件下载。
3. 在“设置 → 本地 Git”保存提交者姓名和邮箱。在终端用 `git add README.md`、`git commit -m "第一次提交"` 创建提交。回到同步页，获取只更新远端引用，拉取仅快进当前同名分支。遇到分叉，在“分支、合并与储藏”中选择远端分支合并或变基。推送前核对仓库和分支，仅推送当前分支到同名远端分支，禁止强推。网络操作由用户在界面发起，Agent 与终端不接触 GitHub 令牌。
4. 进入“GitHub Actions”查看运行、任务步骤和日志，导出日志、ZIP 或 IPA。选择已启用手动运行的工作流，填写分支或标签，按需输入 JSON 对象（本仓库可用 `{"ipad_preview":true}`）。支持取消与重跑。运行记录每页 30 条，工作流、任务及产物各显示前 100 条。日志上限 8 MiB，产物上限 512 MiB。提供 SHA-256 时先核验再导出，外层 ZIP 需自行解压。未签名 IPA 仍需签名。

### 本地命令

| 操作 | 示例 |
|---|---|
| 列出、创建、切换、删除已合并分支 | `git branch -a`、`git branch topic`、`git switch topic`、`git switch main`、`git branch -d topic` |
| 从远端跟踪引用建立本地分支 | `git switch --track origin/topic` |
| 合并、变基 | `git merge topic`、`git rebase origin/main`，暂停后使用相应子命令的 `--continue` 或 `--abort` |
| 列出和解决冲突 | `git conflicts`、`git resolve --working README.md`，也可用 `--ours`、`--theirs` 或 `--delete` |
| 储藏与恢复 | `git stash push -m "进行中"`、`git stash list`、`git stash apply 0`、`git stash pop 0`、`git stash drop 0` |

变基会重写历史，冲突中的 ours 指变基基底，theirs 指正在重放的提交。手动编辑保存后要标记为已解决。中止会丢弃本次冲突解决的修改。储藏包含未跟踪文件，弹出产生冲突时保留储藏。上述写操作需直接输入固定参数。开启完全访问权限后，Agent 可自动批准这些本地操作，手动终端仍会询问。

## 0.7.0 本地开发工具

[示例项目](Examples/SaugerDemo) 包含动态网页、交互式文件写入、语言示例、Makefile 和 CMakeLists.txt。可复制到 Sauger 文稿内的“项目”文件夹中试用。

在项目页点“运行与测试”，选择文件运行，或在“项目终端”中输入下列命令。Agent 使用相同的解释器。项目代码、编译与测试均在设备上处理。下载第三方依赖、调用模型、使用受限的 curl 需要网络。云构建只负责生成应用。

| 能力 | 使用方法与边界 |
|---|---|
| 动态网页 | 选中 .html 或 .htm 预览。允许同目录及子目录里的 JS、CSS、字体和图片，支持刷新、关闭脚本和控制台。使用系统 WKWebView 的临时数据存储，阻止外部导航和远程资源。请只预览可信项目。WebKit 管理其自己的系统进程 |
| Python 包 | `pip install six==1.17.0`、`pip list`、`pip uninstall six`。仅支持纯 Python 通用 wheel，不运行安装脚本 |
| JavaScript 包 | `npm install is-number@7.0.0`、`npm list`、`npm uninstall is-number`。`node file.js` 和 .cjs 走 QuickJS CommonJS 兼容层，支持 require、JSON、部分 fs/path/assert/process。不包含 V8、原生插件和完整 Node.js 事件循环 |
| 脚本与搜索 | `bash build.sh` 或 `sh -c`。支持变量、简单算术、if/else、for、while、until、test、read、set -e、引号及通配符。grep 默认正则，-F 字面匹配。支持 find、sed、awk 常用子集。不是完整 GNU Bash，不支持后台任务、命令替换或函数 |
| 公开 HTTPS GET | `curl -fsS https://pypi.org/pypi/six/json`。仅允许直接输入的静态公开地址。白名单见 [ShellExtrasFetch](Sources/SaugerCore/ShellExtrasFetch.swift)，不带认证、查询参数和重定向，UTF-8 上限 1 MiB |
| Swift | `swift main.swift` 将单文件 Swift 源码编译、链接为 WASI 程序并解释执行。只支持可用的核心库，不支持 UIKit、SwiftUI、宏、原生 iOS 工程 |
| Objective-C | `objc main.m` 通过 Clang 与 GNUstep libobjc2 编译运行，支持基本类及消息发送。没有 Apple Foundation 或 UIKit |
| Go 与 Rust | `go run main.go` 走 Yaegi 解释器。`rust main.rs` 使用 Miri 解释 Rust 2021。适合单文件程序，不执行 go build、go get 或 Cargo |
| C/C++ 项目 | `make`、`make run`、`make test`、`cmake -S . -B build`、`cmake --build build`、`cmake --run 目标`、`ctest`。解析本地目标、基本依赖、变量和测试声明。构建只在内存中链接，运行时重新编译。不支持通用构建脚本、外部库、任意编译选项和生成宿主二进制 |

依赖按项目保存在 .sauger-packages.json，安装时核对注册表摘要，使用时再次检查。每个归档上限 4 MiB，缓存文件最多 12 MiB。不会自动递归安装传递依赖，需要显式列出依赖包。依赖请从可信来源安装。纯脚本包仍可能使用当前环境不支持的标准库或系统功能。

**交互与保存**　在运行页留空标准输入，程序请求输入时可逐行回答，或者点 EOF。Python 使用 input()，QuickJS 使用 readline()，C 使用 scanf。终端与 Agent 可通过 write_stdin 输入和轮询。显式重定向或管道输入用尽后即为 EOF。运行成功后，支持新增和修改不超过 32 个 UTF-8 文本文件，每个文件最多 1 MiB，合计 4 MiB。写入前校验原始内容，默认展示路径与文本预览。拒绝、运行失败、取消或发现冲突时不会写回程序快照。完全访问权限会替 Agent 批准写回，手动终端与运行页仍需确认。此流程不支持删除或写回二进制文件。

**资源消耗**　完整工具链显著增大体积。Swift 前端在桌面上可占用约 4 GiB 内存。真机启动前会根据当前可用应用内存检查预算，Swift 需约 4400 MiB，Go、Rust、Objective-C 约 2050 MiB，C/C++ 约 1350 MiB，Python 约 680 MiB。阈值为工程估算，实际内存随代码变化，可能触发系统终止。在资源不足的设备上优先使用 JavaScript 和小型 Python 项目。

## 0.6.0 会话与协作

布局参考 [Orca 官方界面](https://github.com/stablyai/orca/blob/main/docs/assets/readme-hero.jpg)。宽屏使用工具栏、项目和会话列表、聊天标签页以及可收起的协作与变更面板。窄屏在会话页左上角打开列表，点右上角查看协作与变更。

- **会话**　选择项目后点“＋”或按 ⌘N 新建。首次发送的文字用于自动命名，列表支持标题搜索、置顶、重命名与删除。每个项目、中转站和模型组合有独立的会话列表。切换项目或会话前须等当前任务结束或先停止。
- **恢复**　SQLite 保存每个会话的可见消息、草稿和当前有效的 Responses 上下文，包括工具参数、结果、图片、加密推理项和压缩摘要。重启自动打开上次会话，首次向模型发送前重新询问。不会保存 Keychain 中的密钥或完全访问授权。数据库可能包含源码和敏感输出，不要把密钥写入聊天或项目文件。旧版记录只有可见文字，升级时按原项目与模型迁移，无法恢复原始工具调用。压缩后的会话继续使用摘要。
- **任务中断**　每组工具全部返回后写入检查点。强制退出后恢复到最后一个完整检查点，保留任务提示供核对，不自动重新执行命令、文件写入或提交。正在运行的程序和终端会话无法跨重启恢复。
- **多 Agent**　输入框内点“单 Agent”切换协作人数。默认只用主 Agent。选择三人或四人时，代码分析、风险审查以及可选的测试设计会并行请求同一中转站和模型。辅助 Agent 仅可列出目录、读取与搜索文本和查询时间，每人最多 4 次请求，各自独立处理最近对话片段。主 Agent 收到报告后执行修改和测试。单个辅助任务失败会标记为未完成。额外请求可能产生费用，停止按钮取消整组任务。

## 0.5.0 本地运行与测试

在“项目”中选择目录，打开“运行与测试”，选择入口、填写标准输入，再点“运行文件”。这里显示退出码、耗时和合并的标准输出与错误，支持停止和重新运行。手动运行不需要模型或 API Key。也可在项目终端或 Agent 的 `exec_command` 中逐条执行以下命令。

~~~sh
python -c 'print(sum(range(10)))'
echo 21 | python -c 'print(int(input()) * 2)'
js -e 'console.assert(6 * 7 === 42); console.log("ok")'
run main.py
run demo.js
run main.c < input.txt
run main.cpp -- argument
python -m unittest discover
~~~

后五条需要项目里存在对应的源码、输入或测试。单元测试入口为标准库 unittest，自动发现 test*.py，未发现任何用例会返回失败。可以要求 Agent 先复现失败、读取输出、修改文件、再运行相同测试。运行中如果返回 session_id，需要用空输入的 write_stdin 轮询到真实退出码。交互输入与保存方式见 0.7.0 说明。

| 类型 | 实现与范围 |
| --- | --- |
| Python | CPython 3.11.3 的 WASI 版本，支持本地模块和随附标准库。支持受限纯 Python 依赖，不支持原生扩展 |
| JavaScript | QuickJS，支持本地 ES 模块、console.log、console.assert、stdin 字符串和 scriptArgs。CommonJS 兼容与网页交互见 0.7.0 |
| C 和 C++ | Clang 8、wasm-ld 和 WASI 标准库。终端支持最多 8 个同语言源文件与本地头文件编译链接，例如 `run main.c math.c -- 参数`。运行页默认编译选中的单文件。C++ 默认 C++17。不输出本机 Mach-O 文件 |
| HTML | 由系统 WebKit 渲染静态 HTML、本地 CSS 和内嵌数据图片。禁用页面脚本与外部导航，JavaScript 文件请单独运行 |

**执行边界**　[引擎](Engine/runtime.go) 使用 [wazero](https://github.com/tetratelabs/wazero) 的解释器，在应用内串行执行 WASI 程序，无需 JIT。程序只看到工作目录下选定的 UTF-8 源码与数据快照，不挂载宿主文件系统，不传递应用环境变量，不提供网络套接字。每份快照最多 1000 个文件、8 MiB，单文件最多 1 MiB。默认排除隐藏目录、符号链接和常见凭据路径。0.7.0 起允许受控写回。审批执行命令时请确认项目可信，程序输出可能包含快照内的文件内容并发回模型。

WASM 线性内存上限通常为 192 MiB，部分编译器与链接器为 512 MiB，解释器、编译器和 App 自身还会使用更多内存。较大 C++ 头文件可能耗时一分钟以上并产生超过 1 GiB 的进程内存峰值。低内存设备有被系统终止的风险。脚本与单元测试限时 90 秒，Go、Rust、C/C++、Objective-C、Swift 限时 180 秒。超时返回 124，执行环境异常或超过 256 KiB 输出返回 125，取消返回 130。程序自行返回的非零退出码也会保留。不能直接运行完整 iOS 工程或任意本机程序。

### 会话工具审批

选择项目后，可在聊天输入框下方打开“完全访问权限”。默认关闭。开启后，Agent 会自动执行项目内命令、输入交互内容、改删文件、提交全部已暂存的更改，并向当前模型发送图片、Git 差异和工具结果。只在信任项目和中转站时开启。首次共享源码的确认、需要用户回答的问题及手动终端的提交确认仍然保留。

关闭开关后，后续操作恢复原审批规则，已执行的操作不会撤销。切换项目、模型或中转站，清空会话或重启应用时，开关会自动关闭。开关不改变项目目录限制或系统权限。

## 0.4.0 模型与上下文

1. 在“设置”中填写中转站 HTTPS 地址和密钥，点“拉取模型列表”，搜索并选择模型，也可以直接填写模型 ID。只填域名时补全 /v1，已有前缀时保持原样。填入 /v1/responses 或 /v1/models 均可。列表使用同一前缀的 GET /models 并按 last_id 分页，最多 50 页。中转站拒绝列出模型时仍可手填。
2. 在“模型与上下文”选择思考强度并设置本地预算。点“保存设置”。配置按中转站地址和模型 ID 分开保存。会话输入框上方也可切换思考强度，下一轮生效。默认不传 reasoning.effort；其他值由模型和中转站决定是否支持。修改同一地址、同一模型的偏好不会清空当前对话。
3. 模型列表带有 context_length、context_window 等字段时会采用返回值。未提供时使用 128,000 tokens 作为本地默认预算，可以手动修正。这个数字不会改变服务端能力。输入框上方的百分比是根据历史、工具定义和序列化字节估算的，不含草稿。点击可查看具体数值，以及上次请求中服务端返回的输入、输出和推理用量。
4. 自动压缩默认在预计占用达到 80% 时触发，可关闭或改为 50% 至 95%。也可点击会话页的上下文百分比，选择“立即压缩”。使用当前模型的 Responses 接口为较早历史生成文字摘要，不要求中转站实现 /responses/compact。摘要请求不提供工具，不发送图片原文或加密推理内容。超长文字会分段，每次压缩最多 8 个摘要请求，每轮最多尝试 3 次压缩，可能产生额外费用。
5. 自动压缩保留项目指令、当前任务和最新的工具调用批次。只有摘要完整并缩短上下文时才使用。摘要可能遗漏细节，原始可见消息仍保存在本地。取消或失败时保留原上下文。若预估仍超上限，会暂停主请求。

## 0.3.0 单进程版

[云端验证记录](https://github.com/zhou0722jack/sauger/actions/runs/51774544451) 包含 14 项核心测试和 iPad 模拟器界面测试。模拟器实际创建了 Demo 仓库，并在项目终端执行 `git status && cat README.md | wc -l`。新版尚未在用户设备或真实中转站上验收。

Agent 的 `exec_command` 和 `write_stdin` 与手动终端共用 [Swift 命令解释器](Sources/SaugerCore/Shell.swift)。命令直接调用应用内的文件工具和静态链接的 libgit2。IPA 不再附带 Bash、RootHide Git 可执行文件、外部命令目录或独立动态库，无需 JIT 和子进程权限。0.2.x 中的 Bash 路径和启用选项已移除。已有项目和模型设置继续沿用。

### 快速上手

1. 在“项目”中打开已有项目或新建 Git 项目。文件放在“文件 → 我的 iPhone / 我的 iPad → Sauger → 项目”。保留应用数据升级前建议备份项目。
2. 点“运行单进程自检”验证管道及交互输入，再点“打开项目终端”。终端无需 API Key，手动命令和输出留在本机。每行新命令都从项目根目录开始，可用 `cd Sources && ls` 连续操作。
3. 如需本地提交，在“设置 → 本地 Git”填写姓名和邮箱并保存。这些信息会写入提交历史。提交需单独执行，默认确认完整暂存区，未设置身份、暂存区已变化或预览被截断时不会提交。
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
- 支持 pwd、cd、ls、cat、grep（正则和字面搜索）、head、tail、wc、sort、uniq、mkdir、touch、cp、mv、rm、echo、printf、read、sleep、exit 等。rm 仅删除单个文本文件。重定向会修改目标文件，运行前请检查路径。
- Git 支持工作区状态、已暂存和未暂存差异、统计、当前分支、最近 40 条提交、文本文件暂存和本地提交。需要项目内的 .git 目录。git add . 只处理当前可读的文本文件，跳过被忽略的新文件，不暂存已删除文件。新文件未暂存时显示 ??，可用 cat 查看。
- 解释器只实现命令子集。不支持运行任意二进制、完整 Bash 脚本、命令替换、系统编译器或外部钩子。GitHub 网络操作见 0.8.0 界面说明。未知命令返回 127。若需要运行未支持的测试程序，Agent 应如实说明未执行。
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

首次使用 Xcode 前在 Apple Silicon Mac 上安装 Go 1.25 或更高版本、Python 3 和 Xcode，执行以下准备命令。云端固定使用 Go 1.27.5。Package.swift 默认仅测试跨平台核心，云端还启用 SAUGER_NATIVE_GIT 和 SAUGER_WASI。提交消息中带有 [test-only] 的推送仅编译、测试，不生成 IPA。

~~~sh
bash ci/prepare-git.sh
bash ci/prepare-engine.sh macosx iphoneos iphonesimulator
(cd Engine && SAUGER_LANGS="$PWD/assets" go test -count=1 -timeout 10m ./...)
~~~

构建脚本下载经固定哈希验证的 [LiveCodes 工具链](ci/extra-languages.py)，编译 [Yaegi](Engine/gorunner) 的 WASI 入口，并校验 [静态 libgit2](https://github.com/Lakr233/libgit2.xcframework) 和 [Runno 的 WASI 资源](https://www.npmjs.com/package/@runno/sandbox/v/0.10.3)，将解释器和所需模块静态链接进主程序。资源及生成库不提交到仓库。第三方声明见 [Engine/notices](Engine/notices) 和构建时生成的 Notices 目录。

### 工具和限制

[工具定义](Sources/SaugerCore/Tools.swift) 在 iOS 客户端中包含 15 项。默认启用进程内命令。

- 命令与编辑包括 `exec_command`、`write_stdin`、`apply_patch` 和 `view_image`。
- 文件操作包括 `list_files`、`read_file` 和 `search_text`。
- 本地 Git 查询包括 `git_status` 和 `git_diff`。向模型传输状态或差异之前会请求批准。
- 交互与状态包括 `update_plan`、`request_user_input`、`send_message_to_user_async`、`environment_info`、`curr_time` 和 `sleep`。

当前只覆盖 Codex 工具集的一部分。多 Agent 使用应用内并行调度，尚未提供 Codex 的全部子任务管理命令。MCP、Code Mode、插件和托管工具尚未接入。补丁默认用 JSON 参数，也可以切换为自由文本 custom 工具，尚未加入 Lark 语法约束。客户端要求中转站返回带完整 output 的 response.completed。没有 Chat Completions 适配器。

每轮最多 12 次主任务模型请求，摘要请求和协作请求单独计算。同轮命令会话在结束时关闭。

读取文件和搜索文本在会话授权后自动执行。仅打开可信项目，批准命令或补丁前检查其内容与数据范围。
