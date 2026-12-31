# Sauger Issue 33 · 主界面点击可靠性与底部边到边安全区布局说明

## 1. 问题根因总结

### 1.1 主界面按钮多次轻触才响应 / 误点 / 失效
1. **`.buttonStyle(.plain)` 缺失 `.contentShape(Rectangle())` 与热区过小**：主侧栏顶栏（`sidebar.leading`、`folder`、`workspace-menu`）、分区与项目标题行（`bots-add-menu`、`sidebar-new-project`、`project-add-worktree-*` 仅 `29×34–36pt`）、会话顶部栏（`open-sessions`、`chat-actions`、`bot-panel-toggle`、`workspace-tray`）、分屏聊天顶栏、输入区按钮（`attach-file`、`voiceButton`、`sendButton`、`composer-model`）、消息操作（`MessageActions` 仅 `30×32pt`）等大量图标按钮在 `.buttonStyle(.plain)` 下仅命中不透明字形像素，且热区远小于 44pt。
2. **`ZStack` 顶栏透明遮挡与重叠**：`ChatHeader` 与 `SplitChatPane.header` 使用 `ZStack` 将居中标题按钮叠放于左右按钮的 `HStack` 之上，仅靠写死的 `.padding(.horizontal, 82 / 118 / 48 / 80)` 避让，窄屏、分屏或放大热区至 44pt 时会直接遮挡 `chat-actions`、`stop-split-chat` 等按钮。
3. **非聊天 Tab 侧栏按钮死锁**：`WorkspaceLayout` 在 Tab 1/2/3（项目/变更/设置）仍将 Tab 0 的 `currentRightPaneState` 与 `browserPresented` 传给 `WorkspaceLayoutMetrics`，且非聊天顶栏按钮在 `wide == true` 时盲目调用 `toggleShelf()`，导致 iPad 竖屏挂着分屏终端/会话切到非聊天 Tab 时点击侧栏按钮反复切换 `collapsed` 但 `showSidebar` 恒为 `false`。
4. **紧凑模式 `.sheet` 侧栏串联弹窗被 UIKit 丢弃**：当 `app.shelf == true`（iPhone、iPad 窄分屏或竖屏分屏）时，从侧栏点击「新建 Bot」「新建群组」「管理 Bots」或 Bot 群组行会同步执行 `app.shelf = false` 与设置目标 sheet，导致 UIKit 因当前正在关闭 sheet 而静默丢弃新 sheet 弹出。
5. **`List` 同行双按钮冲突**：`SaugerApp.Project` 在 `List` 的同一 `HStack` 中将默认样式的主项目 `Button` 与 `.bordered` 的「安全迁移」`Button` 并列，未给主按钮显式设置 `.buttonStyle(.plain)` 与 `.contentShape(Rectangle())`。
6. **工作树卡片外边距死区与行缩进死区**：侧栏工作树卡片的上下左右外边距未计入按钮热区（两行按钮仅 `22pt` 高）；聊天列表与子代理行（`ConversationRow`、`botChatRow`、`workerRow`）将缩进 `padding(.leading, 38/52/60)` 放在 `Button` 外部，左侧缩进区域不可点。
7. **弹窗派发时序与 1 秒重绘抖动**：`ChatHeader` 的 `ChatActionPalette` 存在 360ms 延迟与再次点击清空 `pendingPalette` 风险，且 `ChatActionPalette` 缺少防快速连点重复触发保护；`SubagentRunningBar` 与 `SubagentRunningSheet` 使用 `TimelineView(.periodic(..., by: 1))` 包裹整个按钮与滚动列表，每秒重建交互视图。

### 1.2 底部白边未铺满与安全区处理
1. **根部 `GeometryReader` 截断安全区传播**：`WorkspaceLayout.mainGeometryContent` 原本将整棵主界面包裹在未忽略安全区的 `GeometryReader` 中，导致 SwiftUI 在 `GeometryReader` 边界处消费底部安全区，所有子列（`WorkspaceTray`、`BotPanelView`、`SettingsPage`、`SplitSimulatorPane`）以及全部垂直 `Divider()` 均在 Home Indicator 上方 20pt（iPad）/ 34pt（iPhone）处被截断，露出外层 `Color.white` 形成底部白边。
2. **分屏容器 `.clipped()` 裁切背景**：`chatWorkspaceArea` 对各分屏面板施加 `.clipped()`，将 `SplitSimulatorPane`（`#F3F5F8`）等面板背景裁切在安全区边界内；紧凑全屏模拟器槽位使用 `Color.white` 背景也产生白边。
3. **`SettingsFormSurfaceModifier` 二次包裹 `GeometryReader`**：Tab 3 设置页内部同样以 `GeometryReader` 包裹 `Form`，阻断列表自然延伸至底部边缘。
4. **避免重复计算安全区**：保留 SwiftUI 原生 `.container` 与 `.keyboard` 安全区对内容和底栏的单次保护，不手动叠加 `safeAreaInsets.bottom`；通过背景层探针区分键盘态与 Home Indicator 态，使用 `MainInterfaceLayout.bottomChromeMetrics` 在有 Home Indicator 且键盘收起时给底栏提供 4pt 轻呼吸间距（键盘弹出或无底部安全区时 8pt），防止出现双重底部留白并保护 Home 手势、键盘与内容。

---

## 2. 实际改动文件

### 新增文件
- `Sources/SaugerCore/MainInterfaceLayout.swift`：纯布局与交互计算模型（侧栏图标热区宽度、线性无重叠顶栏几何、全 Tab 一键侧栏切换决策、侧栏 `.sheet` 自动收起与根弹窗串联顺序、操作面板派发时序、无重复安全区计算的底部留白策略）。
- `Tests/SaugerTests/MainInterfaceLayoutTests.swift`：覆盖上述全部场景及 `BotPanelView` 内联/弹窗顶栏几何的独立单元测试（11 项测试用例）。
- `UITests/MainInterfaceTouchLayoutTests.swift`：覆盖主界面 44pt 热区、无重叠顶栏、单次轻触、旋转、键盘显隐、非聊天 Tab 侧栏切换、`BotPanelView` 顶栏热区以及 `LocalGitView` 单次直触发创建分支的 XCUITest。
- `docs/main-interface-touch-layout.md`：本文档。

### 修改文件（仅限主界面 SwiftUI 与常规权限表述）
- `App/WorkspaceLayout.swift`：移除外层包裹式 `GeometryReader` 改为非包裹 `.background { geometryProbe }`；新增 `PaneDivider`（`.ignoresSafeArea(.container, edges: ...)`，不忽略 `.keyboard`）；在 `.clipped()` 外层为所有分屏与边栏施加对应底色并延伸至窗口边缘（含 `#F3F5F8` 模拟器画布、不碰模拟器内部）；统一使用 `MainInterfaceLayout.effectiveMetrics` 与 `sidebarToggleAction`；引入 `pendingRootSheet` 解决紧凑侧栏 sheet 关闭与新 sheet 弹出竞态；侧栏顶栏/分区头/项目头/底栏按钮补齐 `.contentShape(Rectangle())` 与 40–44pt 间距热区；聊天与子代理行改为整行可点、44pt 高并保留 010 聊天平铺、GPT 图标、子代理点击续聊与结束时间；工作树卡片消除外圈死区；禁用按钮增加透明度反馈。
- `App/Chat.swift`：`ChatHeader` 改为线性无重叠 `HStack`，所有按钮 44×44 + `.contentShape(Rectangle())`；优化 `ChatActionPalette` 派发时序；`Chat`、`workerConversation`、欢迎建议行、恢复提示条、协作进度条与输入区（`voiceButton`、`sendButton`）补齐 44pt 热区与非重复安全区 `bottomPadding`；同步 `ConversationControls` 权限区文案与 Bot 审阅/只读/完全访问状态。
- `App/SplitChatPane.swift`：顶栏改为线性无重叠 `HStack`，所有按钮 44×44 + `.contentShape(Rectangle())`，透传 `bottomPadding` 并将背景延伸至底部边缘。
- `App/ChatActionPalette.swift`：快捷图标与清除搜索按钮扩展至 44×44 + `.contentShape(...)`，增加 `didTrigger` 防连点重复触发。
- `App/ConversationFeed.swift`：回到底部悬浮按钮、消息复制/更多操作（`MessageActions`）、活动分组头（`command-group`）、工具明细行、系统条目行与命令分栏复制按钮均补齐 40–44pt 热区与 `.contentShape(Rectangle())`。
- `App/AttachmentPicker.swift`：添加附件 `+` 按钮扩展至 44×44；`AttachedFiles` 使用 `Group` 包裹 `if/else` 后施加 `.contentShape(Rectangle())`，移除按钮扩至 38×44 + `.contentShape(Rectangle())`。
- `App/ComposerModels.swift`：模型/思考强度胶囊外扩至 `minWidth: 44, minHeight: 44` + `.contentShape(Rectangle())`（保留 36pt 视觉胶囊）；弹窗刷新/完成/清除按钮补齐热区。
- `App/SaugerApp.swift`：根 `WindowGroup` 补齐 `.frame(maxWidth: .infinity, maxHeight: .infinity)` 与全边缘白色背景；`Project` 页 `List` 中主项目按钮与工作树按钮显式使用 `.buttonStyle(.plain)` + `minHeight: 44` + `.contentShape(Rectangle())`，隔离「安全迁移」按钮；`Project` 与 `Changes` 背景延伸至全边缘。
- `App/WorkspaceTray.swift`：工具栏、标签行、关闭标签 `xmark`、其他工作区行与 `WorkspacePanelHeader` 均补齐 44pt 热区与 `.contentShape(Rectangle())`，背景改为 `.background(surface, ignoresSafeAreaEdges: .all)`。
- `App/ChangedFilesCard.swift`：折叠头与文件变更行提升至 `minHeight: 44` 全宽可点。
- `App/ChatMarkdownView.swift`：代码块复制按钮扩展至 `minHeight: 40` + `.contentShape(Rectangle())`。
- `App/SettingsStyle.swift`：`SettingsFormSurfaceModifier` 移除包裹式 `GeometryReader`，改为非包裹宽度探测 + `.background(surface, ignoresSafeAreaEdges: .all)`。
- `App/SubagentRunningBar.swift`：将 `TimelineView` 缩窄至时间/倒计时文本本身，避免每秒重建主按钮和整个滚动列表；关闭按钮扩展至 44×44（保留 30×30 视觉圆），列表卡片行补齐 44pt 全宽可点。
- `App/BotPanelSettingsView.swift`：按 014 权限交互同步 `.review` 展示文案为「按轮授权」/「按轮授权（审阅模式）」，补充「可选仅此操作或本轮已启用范围」说明，并将 `.fullAccess` 副标题同步为当前权限与已启用范围内自动执行。
- `App/BotPanelView.swift`：移除 `panelHeader` 中的 `ZStack` 与固定 `78` 内边距，改为线性无重叠 `HStack`，将关闭（`bot-panel-close`）、筛选（`bot-panel-filter`）、设置（`bot-panel-settings`）三个按钮由 `36×44` 无 `contentShape` 升级为 `44×44` + `.contentShape(Rectangle())`（保留 32×32 筛选圆与 50pt 顶栏高度）；补齐分段器、新建事项/聊天、列表行、历史会话、上级目录、清除搜索与文件栏 `+` 按钮的 44pt 热区；根节点改为 `.background(panelSurface, ignoresSafeAreaEdges: .all)` 并通过非包裹 `bottomInsetProbe` 复用 `MainInterfaceLayout.bottomChromeMetrics` 适配底部搜索栏安全区（避免重复计算安全区）。
- **014 常规 UI 同一动作只触发一次收尾（保留不可逆/覆盖/跨范围保护）**：
  - `App/BotWorkersView.swift`：用户主动点击「跟进」直接执行一次（`sendingFollowUp` + `session.busy` 防连点），在输入框上方前置展示模型/项目与费用提示；保留删除会话弹窗与释放上下文/审阅放弃中断记录弹窗。
  - `App/ModelViews.swift`：`ContextDetails` 中「立即压缩」（`manual-compact`）取消二次 `confirmationDialog`，改为直接调用一次（`triggeringCompact` + `app.busy`/`app.compacting` 防连点），在当前 Section footer 前置说明模型、摘要范围与费用提示。
  - `App/LocalHTTPSSetup.swift`：「生成设备专用 HTTPS 身份」（`local-https-generate`）取消二次 alert，在按钮上方前置 30 天有效期及仅写钥匙串、不改系统信任说明，点击直接单次执行（`busy` 防连点）；保留不可逆的「删除本机 HTTPS 身份？」确认弹窗。
  - `App/LocalGitView.swift`：明确目标的常规操作（创建分支、跟踪/切换分支、合并、保存 Stash、应用并保留 Stash、标记已解决、继续合并/变基）改为单次直接执行（`running` + `session.busy` 防连点），在对应 Section footer 前置行为说明；保留全部不可逆/覆盖/改写历史操作（变基、删除分支、pop/drop Stash、ours/theirs/删除解决冲突、中止合并/变基、放弃冲突编辑器未保存修改）的二次确认。
  - `App/GitHubSyncView.swift`：首次无 `origin` 绑定、已绑定匹配仓库下的拉取快进（`.pull`）与推送当前分支（`.push`，需已登录且匹配已绑定 `origin` 与非空分支）直接单次执行（`submitting` + `session.busy` 防连点），并在同步区 footer 前置目标仓库、分支、非强制推送与 Actions 提示；替换已有 `origin`（变更远端地址）仍保留二次确认。
  - `App/ActionsView.swift`：`ActionRunDetail` 中已完成运行的「重新运行」（`action-run-rerun`）取消二次弹窗，改为同步加锁（`loading` 防连点）直接单次执行并在 Section footer 前置仓库、运行号与额度说明；进行中运行的破坏性「取消运行」（`action-run-cancel`）保留确认弹窗，`ActionDispatch` 保留用户输入分支与参数页。

### 明确未触碰范围
未修改 `App/Session.swift`、`App/SplitTerminalPane.swift`、`App/Console.swift`、`App/Runner.swift`、模拟器内部实现（`SplitSimulatorPane.swift`、`SimulatorDeviceView.swift` 等）、核心运行逻辑与 `xtool/`；保留工作区所有已有改动及 `Examples/SimulatorPreview/*` 预览文件，未执行提交、推送或发版。

---

## 3. 验证命令、结果与证据位置

| 验证项 | 命令 | 结果 | 证据日志 |
| --- | --- | --- | --- |
| Windows 布局与界面相关单测（隔离 `.build/issue33/win-tests`，`-j 2`） | `$env:TEMP="$env:LOCALAPPDATA\Temp"; swift test --scratch-path ".build\issue33\win-tests" -j 2 --filter "MainInterfaceLayoutTests\|SplitTerminalLayoutTests\|SidebarWorkspaceTests\|SettingsPresentationTests\|ChatTimelineTests\|ChatMarkdownTests\|WorkspacePanelTests"` | **43/43 通过，0 失败**（退出码 `0`，含 `MainInterfaceLayoutTests` 11/11） | `.build/issue33/win-layout-tests.log` |
| WSL Ubuntu-xtool Linux 布局相关单测（隔离 `/tmp/sauger-issue33/linux-tests`，`-j 2`） | `wsl.exe -d Ubuntu-xtool -- bash -lc "cd /mnt/d/worktree/sauger && TMPDIR=/dev/shm /opt/swift/usr/bin/swift test --scratch-path /tmp/sauger-issue33/linux-tests -j 2 --filter 'MainInterfaceLayoutTests\|SplitTerminalLayoutTests\|SidebarWorkspaceTests\|SettingsPresentationTests\|ChatTimelineTests\|ChatMarkdownTests\|WorkspacePanelTests'"` | **43/43 通过，0 失败**（退出码 `0`，含 `MainInterfaceLayoutTests` 11/11） | `.build/issue33/linux-layout-tests.log` |
| iPhoneOS 26.5 SDK 第一批 16 个主界面文件类型检查（含 `BotPanelView.swift`） | `wsl.exe -d Ubuntu-xtool -- bash -c "bash /mnt/d/worktree/sauger/.build/issue33/ios-typecheck.sh"` | **全部 16 个主文件通过，0 错误 0 警告**（退出码 `0`） | `.build/issue33/ios-app-typecheck.log` · `.build/issue33/ios-typecheck.sh` |
| iPhoneOS 26.5 SDK 第二批 7 个文件类型检查（`BotPanelView.swift` + 6 个一次直触发 UI 文件） | `wsl.exe -d Ubuntu-xtool -- bash -c "bash /mnt/d/worktree/sauger/.build/issue33/ios-typecheck-batch2.sh"` | **全部 7 个主文件通过，0 错误 0 警告**（退出码 `0`） | `.build/issue33/ios-batch2-typecheck.log` · `.build/issue33/ios-typecheck-batch2.sh` |
| iPhoneOS 26.5 SDK XCUITest 类型检查（最新含 `BotPanelView` 与 `LocalGitView` 用例） | 同第二批脚本第二阶段（`MainInterfaceTouchLayoutTests.swift`、`TabletTests.swift`、`BotHubTests.swift`、`SimulatorImportTests.swift`） | **全部 4 个 UI 测试文件通过，0 错误 0 警告**（退出码 `0`） | `.build/issue33/ios-uitests-batch2-typecheck.log` |

---

## 4. 明确未实机验证项（不得视为真机实测通过）

本机无真实 iPad / iPhone 设备或 macOS XCUITest 运行环境，以下项目尚未在真机实测：
1. **真机 iPad / iPhone 触摸响应手感**：侧栏展开/新建、Bot 与项目行、工作树卡片、顶部菜单（`chat-actions` / `workspace-menu`）、输入区与聊天列表在真机手指一次轻触、快速滚动后轻触、长按上下文菜单下的实际响应表现。
2. **真机底部背景铺满与安全区视觉核验**：iPhone（刘海/灵动岛 34pt Home Indicator）与 iPad（20pt Home Indicator）在全屏、1/3 窄分屏、Slide Over、Stage Manager、横竖屏旋转及软件键盘/外接键盘快捷键栏弹出与收起后，底部背景（含 `SplitSimulatorPane` `#F3F5F8`、`WorkspaceTray`、`BotPanelView`、`SettingsPage` 及 `PaneDivider`）是否全程铺满窗口边缘且无双重安全区留白或遮挡。
3. **真机 XCUITest 执行**：`UITests/MainInterfaceTouchLayoutTests.swift` 及既有 `TabletTests`、`BotHubTests`、`SimulatorImportTests` 仅完成 iPhoneOS 26.5 SDK 类型检查，尚未在真机或 macOS Xcode Simulator 实际执行。

---

## 5. 需要协调器关注与衔接的事项

1. **最终 IPA 打包前统一联调**：本分工按要求未修改 `xtool/` 且未争用最终 IPA 输出；合并各分工后需在统一 Release 构建及真机签名安装后做一次真机冒烟，重点核验 iPad 主界面与 `BotPanelView` 单次轻触、底边铺满，以及 6 个常规 UI 入口的一次直触发和破坏性操作保护。
2. **其余授权入口**：本次仅按通知更新了 `App/BotPanelSettingsView.swift`、`App/Chat.swift` 文案与上述 6 个常规 UI 文件；`App/Session.swift`、`App/Runner.swift`、终端、模型工具与安装核心文件均未触碰。
