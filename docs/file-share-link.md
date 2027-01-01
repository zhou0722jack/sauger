# 模型生成文件分享链接（第二轮 004）

为已授权的项目文件与构建产物生成可点击的应用内文件分享链接，复用 `ChatMarkdown` 与 iOS/iPadOS 原生 `UIActivityViewController`。

## 核心能力与样式约定

- **支持类型**：已授权工作空间内的源码（`.swift`、`.py` 等）、文档（`.md`、`.pdf` 等）、图片（`.png`、`.jpg` 等）、压缩包（`.zip`）、应用包（`.ipa`），以及 `.containerGit` 下的 `IPA/NativeBuild-<UUID>/...`、`Builds/NativeBuild-<UUID>/...` 与旧布局 `NativeBuild-<UUID>/...` 构建产物。
- **正文样式（参照 `e412`）**：在聊天正文中直接显示文件名或自定义标题，使用与正文同色（`Color(white: 0.12)`）的略加粗文字（`.semibold`）与常显细下划线（`Text.LineStyle.single`）。仅链接文字带下划线，句末标点不带线，不添加额外的「点击分享」文案、按钮或卡片。
- **原生分享**：单击链接文字直接弹出系统分享面板，传入隔离临时目录中的真实本地文件 URL（完整保留文件名和扩展名，不分享路径字符串，不上传文件，不创建公网链接）。用户可选择「存储到文件」「隔空投送」或其他应用，取消或完成后可再次点击。
- **普通链接不变**：`http://` / `https://` 网页链接与普通项目相对路径链接继续走原有 `ChatLinkPreview` 行为，聊天输入链路不变。

## 安全、工作树与版本校验

每条 `sauger-share://file?...` 链接强制携带并校验 4 项标识（缺任意一项均视为 `.blocked`，绝不默认匹配任意工作区）：

| 参数 | 作用 |
| --- | --- |
| `path` | 规范化的工作空间相对路径或构建产物相对路径（禁止绝对路径、`..`、符号链接、硬链接、目录及 `.env` / `.git` / `.p12` / `.pem` / `.mobileprovision` / Bot 私有文件） |
| `scope` | 工作空间作用域 ID（项目/工作树文件夹 ID 或独立 Bot 作用域 ID），阻止跨项目与跨工作树分享 |
| `ws` | 当前工作空间根目录文件系统指纹（`BotWorkspace.directoryFingerprint`）的 SHA-256 前缀，阻止同名目录替换或工作树切换后误分享 |
| `sha256` | 生成链接时的文件完整 SHA-256，阻止同名旧包/文件被新版本替换后静默分享另一内容，点击时明确提示重新生成链接 |

此外，在异步准备分享副本与 UIKit 弹出期间会持续校验 `FileShareLink.SessionStamp`（`conversationID`、`botID`、`workerRouteID`、`scopeID`、`canonicalRootPath`、`workspaceToken`），若期间切换聊天、Bot 或工作树，会自动取消并清理临时副本，绝不在新聊天中弹出旧分享面板。

## 模型工具与内置 Skill

- **模型工具**：`create_file_share_link`（参数：`path` 必填，`title` 可选，`expected_sha256` 可选）。
- **内置 Skill**：`builtin:file-share`（当会话具备 `create_file_share_link` 时通过 `list_skills` / `read_skill` 提供）。

## 供 038 使用的调用示例

### 1. 模型工具调用（JSON 参数）

```jsonl
{"path":"IPA/NativeBuild-9ED1DEEC-20B8-446E-A77C-C9B04620AE58/CounterApp.ipa","expected_sha256":"09e6abf3b7ec9bd70e9aef7d4bcdfd8f310ace7fbcffea1054d7f276ec6fbd84"}
{"path":"exports/项目源码.zip","title":"项目源码.zip"}
{"path":"Sources/App.swift"}
```

工具返回 JSON（示例）：

```json
{
  "markdown": "[CounterApp.ipa](sauger-share://file?path=IPA%2FNativeBuild-9ED1DEEC-20B8-446E-A77C-C9B04620AE58%2FCounterApp.ipa&scope=Counter&ws=a1b2c3d4e5f60718293a4b5c&sha256=09e6abf3b7ec9bd70e9aef7d4bcdfd8f310ace7fbcffea1054d7f276ec6fbd84)",
  "url": "sauger-share://file?path=IPA%2FNativeBuild-9ED1DEEC-20B8-446E-A77C-C9B04620AE58%2FCounterApp.ipa&scope=Counter&ws=a1b2c3d4e5f60718293a4b5c&sha256=09e6abf3b7ec9bd70e9aef7d4bcdfd8f310ace7fbcffea1054d7f276ec6fbd84",
  "title": "CounterApp.ipa",
  "path": "IPA/NativeBuild-9ED1DEEC-20B8-446E-A77C-C9B04620AE58/CounterApp.ipa",
  "file_name": "CounterApp.ipa",
  "bytes": 75091,
  "sha256": "09e6abf3b7ec9bd70e9aef7d4bcdfd8f310ace7fbcffea1054d7f276ec6fbd84",
  "scope": "Counter",
  "workspace_token": "a1b2c3d4e5f60718293a4b5c",
  "is_build_artifact": true
}
```

模型在聊天回复中直接嵌入 `markdown`，把句末标点放在链接外部：

```markdown
IPA 已打包完成，直接点击 [CounterApp.ipa](sauger-share://file?path=...&scope=Counter&ws=...&sha256=...)。
```

### 2. Swift 代码直接调用（如 038 构建/交付流程拼装消息）

```swift
let link = try FileShareLink.create(
    path: record.artifactPath,              // 例如 "IPA/NativeBuild-<UUID>/CounterApp.ipa"
    title: nil,                             // 省略则默认显示真实文件名 CounterApp.ipa
    in: workspace,
    scope: nil,                             // 省略则自动按当前工作树/Bot 作用域计算
    expectedSHA256: record.artifactSHA256   // 校验磁盘产物与构建记录一致，防同名旧包误链
)
let replyText = "产物已就绪：\(link.markdown)。"
```

若产物在生成链接前已被同名文件替换，`FileShareLink.create` 会立即抛出 SHA-256 不匹配错误；若生成链接后产物被替换、移动或删除，用户点击链接时 `ChatMarkdownView` 会弹窗明确提示重新生成链接。

## 验证说明

- **核心自动化测试**（独立临时构建目录）：
  `swift test --scratch-path /tmp/sauger-file-share-tests -j 3 --filter "FileShareLinkTests|ChatMarkdownTests|DynamicToolsetsAndDisplayTests|ProjectSkillsTests|TurnAuthorizationTests"`
- **真机待验项（iPhone + iPad 分屏）**：
  1. iPhone 单屏聊天点击 `.swift` / `.md` / `.png` / `.zip` / `.ipa` 分享链接，确认底部系统分享面板直接弹出、文件名与扩展名正确、可「存储到文件」或「隔空投送」、取消后可再次点击。
  2. iPad 宽屏及 Sauger 左右双聊天分屏（主会话 + `SplitChatPane`）分别点击左右两栏链接，确认弹窗锚定在对应分屏栏内且不崩溃、各自分别校验所属工作区。
  3. 对照 `e412` 截图目视核对正文同色略加粗 + 常显细下划线，句末标点不带下划线，普通 HTTPS 网页链接仍弹出原预览/浏览器流程。
  4. 删除/移动文件或覆写同名包后再次点击旧链接，确认弹窗明确提示且不分享错误文件。
