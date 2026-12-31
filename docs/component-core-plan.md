# Sauger 轻量化内核与组件核心规划（含 ZIP 组件包规范 v1）

> **定位**：让用户只需安装一个 **约 10–15 MB 的轻量化核心 App**，即可通过导入标准 `.zip` 组件包到 App 文稿目录（`Documents/Components/`），自由拼装 Skill、MCP、语言运行时、编译与打包工具链、工作台扩展及 Bot 角色预设。

---

## 一、总体架构与瘦身目标

### 1.1 体积拆分对比

| 产物构成 | 当前全功能包（~137 MB） | 轻量化核心包（目标 ~10–15 MB） | 迁移去向 |
|---|---:|---:|---|
| 主程序核心（SwiftUI / Agent / Bot / 文件 / Git `libgit2` / 签名 ZIP 引擎 / `wazero` 空壳） | ~10 MB | **保留（~10–12 MB）** | 轻量化核心 App 内置 |
| `PlugIns/LiveProcess.appex`（可选侧载容器壳） | 0.12 MB | **侧载版保留（0.12 MB）** | iOS 不支持动态新增扩展，留极小空壳 |
| 内嵌 4 套 WASI（Python / QuickJS / Go / Clang） | ~45 MB | **移出主包** | `Runtime` / `Toolchain` 标准 ZIP 组件包 |
| 前端框架（Vue / React / SFC 编译器） | ~2.3 MB | **移出主包** | `Workspace` 标准 ZIP 组件包 |
| `NodeMobile.framework`（Node 18） | ~18 MB | **移出轻量化包** | 轻量版由 QuickJS WASI 承接；重度版/侧载重签可选 |
| `CoreCompiler` + `MDK` + 13 个 Swift dylib + `NativeToolchain` | ~64 MB | **移出主包** | 头文件/SDK 走 `Toolchain` ZIP；原生 dylib 侧载版走重签扩展或独立构建 |

### 1.2 系统分层架构

```mermaid
flowchart TD
    User["用户 / iOS 文件 App / GitHub Releases"] -->|"导入标准 .zip 或放入目录"| Inspector["ComponentInspector (ZIP 预检与识别)"]
    Inspector -->|"原子解压与回滚"| DocsDir["Documents/Components/ (用户可见组件本体)"]
    Inspector -->|"SHA-256 指纹与权限审批"| TrustVault["Application Support/SaugerComponents/ (信任库与装配状态)"]

    DocsDir --> Core["ComponentCore / ComponentRegistry"]
    TrustVault --> Core

    Core -->|"按项目 / Bot 装配"| Toolsets["DynamicToolsets (模型按需加载工具)"]
    Core -->|"只读挂载"| WasiHost["宿主底座: wazero WASI 空壳"]
    Core -->|"协议与脚本挂载"| WebHost["宿主底座: WKWebView 容器"]
    Core -->|"规则与模板挂载"| SignHost["宿主底座: libgit2 + ZIP/Mach-O/CMS 签名引擎"]
    Core -->|"预设与测试挂载"| SimHost["宿主底座: LiveProcess.appex (121 KB)"]
```

---

## 二、双层存储与安全边界设计

沿用 `Documents/iPhoneOS.sdk` + `Application Support/SaugerToolchains` 的成熟分离模式，兼顾 **“文件 App 可自由定制”** 与 **“零静默提权”**：

### 2.1 目录结构

```text
Documents/                              # UIFileSharingEnabled = true，文件 App 可见
├── 项目/                                # 现有：用户代码项目（Workspace 严格隔离在此目录内）
├── iPhoneOS.sdk/                       # 现有：兼容保留（Toolchain SDK 组件可无缝映射）
└── Components/                         # 新增：组件库根目录
    ├── skills/<id>/                    # 1. 知识与规范（Skill）
    ├── mcp/<id>/                       # 2. 工具与连接（MCP / 连接器）
    ├── runtimes/<id>/                  # 3. 语言运行时（WASI / JS）
    ├── toolchains/<id>/                # 4. 编译与构建（编译器 / SDK / Linter / 打包预设）
    ├── workspace/<id>/                 # 5. 工作台插件（语法 / 预览 / 浏览器 / 模拟器扩展）
    └── agents/<id>/                    # 6. 角色与编排（Bot 预设）

Application Support/SaugerComponents/   # 内部私有，文件 App 不可见
├── registry.json                       # 全局安装清单、启停状态、按项目/Bot 的绑定表
├── trust.json                          # 每个组件已审批的权限集合 + 全文件 SHA-256 指纹
└── cache/                              # 可执行缓存、索引缓存、侧载重签副本（排除备份）
```

### 2.2 关键安全规则

1. **项目与组件双向隔离**：项目 `Workspace` 根目录仍在 `Documents/项目/<项目名>/`，模型读写项目文件时默认不可越界读取或篡改 `Documents/Components/`。
2. **篡改检测与防静默提权**：每次加载组件前核对 `trust.json` 中的内容指纹。
   - 纯数据资源（如 `SKILL.md`、语法配色、设备预设）在外部被修改：标记为“已本地编辑”，提示用户一键刷新指纹即可生效；
   - 包含可执行逻辑（`.wasm`、`.js`、`userscripts`、`native_dylib`）或 `permissions` 扩大：自动暂停该组件，必须由用户重新确认权限后恢复。
3. **密钥绝不落盘 `Documents/`**：组件清单仅声明所需密钥槽位（`secrets` 字段），实际 Token、API Key、P12 私钥继续保存在系统 Keychain（复用 `MCPVault`、`SigningCertificateManager` 与 `ComponentSecretVault`）。
4. **iCloud 备份控制**：对 `runtimes/`、`toolchains/` 等大体积二进制目录自动设置 `isExcludedFromBackup = true`；轻量文本类（`skills/`、`mcp/`、`agents/`）保留默认备份。
5. **反路径穿越与符号链接防御**：复用 `SafeZipExtractor`，导入及运行期扫描一律拒绝 `..`、绝对路径、硬链接、特殊设备文件、越界软链（仅 `iPhoneOS.sdk` 沿用已有的 4 条 Apple 已知测试软链豁免）及加密 ZIP。

---

## 三、6 大正交组件域 + 套装组合包（Bundle）

| 序号 | 域标识 (`domain`) | 根目录识别文件 | `format` 魔数 | 目标目录 | 核心职责 |
|---|---|---|---|---|---|
| 1 | `skill` | `sauger.skill.json`（兜底：`SKILL.md`） | `sauger.component.skill/v1` | `skills/<id>/` | 技能说明、领域规范、提示词、项目脚手架模板 |
| 2 | `mcp` | `sauger.mcp.json` | `sauger.component.mcp/v1` | `mcp/<id>/` | 远端 HTTP/SSE MCP、本地 WASI/JS MCP、Git 平台与第三方连接器 |
| 3 | `runtime` | `sauger.runtime.json` | `sauger.component.runtime/v1` | `runtimes/<id>/` | Python / JS / Go / Lua / Ruby 等 WASI 运行时与标准库 |
| 4 | `toolchain` | `sauger.toolchain.json`（兜底：`SDKSettings.json`） | `sauger.component.toolchain/v1` | `toolchains/<id>/` | WASM 编译器、iOS SDK、头文件、Linter/Formatter、打包与签名预设、侧载原生编译器 |
| 5 | `workspace` | `sauger.workspace.json` | `sauger.component.workspace/v1` | `workspace/<id>/` | 编辑器语法/主题、前端预览器（Vue/React）、浏览器自动化与 UserScript、模拟器预设/扩展 |
| 6 | `agent` | `sauger.agent.json` | `sauger.component.agent/v1` | `agents/<id>/` | 自定义 Bot 人设（`SOUL.md`）、组件依赖清单、权限与工作流模板 |
| + | `bundle` | `sauger.bundle.json` | `sauger.component.bundle/v1` | 拆解至各对应域 | 将上述多个组件打为一个 ZIP，一次导入自动拆分校验安装 |

---

## 四、ZIP 组件包统一格式规范（v1）

### 4.1 容器硬性要求

- **格式**：标准 ZIP32 / ZIP64，仅支持 `Store (0)` 和 `Deflate (8)`，UTF-8 文件名，禁止加密。
- **单层壳自动剥离**：若 ZIP 顶层只有一个文件夹且不含其他有效文件（例如 GitHub 自动打包或 macOS 右键压缩产生的 `my-pack/sauger.skill.json`），解析器自动剥离该外层目录后再识别；自动忽略 `__MACOSX/`、`.DS_Store`、`Thumbs.db`。
- **大小与条目上限**（按组件域分级）：
  - 轻量文本/配置类（`skill`、`mcp`、`agent`）：归档 ≤ 16 MiB，单文件 ≤ 4 MiB，条目 ≤ 512；
  - 常规扩展类（`workspace`）：归档 ≤ 64 MiB，单文件 ≤ 16 MiB，条目 ≤ 4,096；
  - 工具链与运行时类（`runtime`、`toolchain`、`bundle`）：归档 ≤ 512 MiB，单文件 ≤ 256 MiB，解包总量 ≤ 1 GiB，条目 ≤ 100,000。
- **唯一识别原则**：非 `bundle` 包内，规范化根目录下**有且仅能存在一个** `sauger.<domain>.json`，且其 `format` 字段必须与文件名严格一致；同时出现多个识别文件直接拒收。

### 4.2 统一公共头部（所有 `sauger.<domain>.json` 必填）

```json
{
  "format": "sauger.component.<domain>/v1",
  "id": "com.example.component-name",
  "name": "组件显示名称",
  "version": "1.0.0",
  "summary": "一句话说明该组件提供什么能力（≤160 字符）",
  "author": "作者或组织名",
  "license": "MIT",
  "homepage": "https://github.com/owner/repo",
  "min_sauger_version": "1.2.0",
  "requires_host": [],
  "dependencies": [],
  "permissions": [],
  "secrets": [],
  "checksums": "checksums.sha256"
}
```

#### 公共字段约束
- **`id`**：反向域名或小写 slug，匹配 `^[a-z0-9][a-z0-9._-]{1,62}[a-z0-9]$`，禁止包含 `/`、`..` 或保留字；作为落盘目录名与升级唯一键。
- **`version`**：严格 SemVer（`MAJOR.MINOR.PATCH`，可选预发布后缀）。
- **`requires_host`**：枚举白名单，声明所需宿主底座能力：
  - `"wasi"` | `"wkwebview"` | `"libgit2"` | `"packager"` | `"keychain_sign"` | `"live_process"` | `"native_dylib_resign"`
- **`permissions`**：枚举白名单，声明后在导入弹窗中逐项向用户展示：
  - `"workspace_read"`（读取当前项目文件）
  - `"workspace_write"`（写入当前项目文件）
  - `"network"`（发起外部 HTTPS 请求，可配 `allowed_hosts` 白名单）
  - `"browser_dom"`（读写内置浏览器页面内容与交互）
  - `"keychain_sign"`（请求系统钥匙串执行开发签名）
  - `"simulator_host"`（与模拟器/容器交互）
- **`secrets`**：声明所需 Keychain 密钥槽位（绝不在包内存储值）：
  ```json
  [
    { "key": "GITHUB_TOKEN", "label": "GitHub Personal Access Token", "required": true }
  ]
  ```
- **`checksums`**：可选但强烈推荐，指向包内 `checksums.sha256`（标准 `<64位小写hex>  <相对路径>` 格式）；若存在则导入时逐文件强校验，任一不符即拒收。

### 4.3 6 大域与 Bundle 专属主体字段

#### 1. `sauger.skill.json`（知识与规范）
```json
{
  "format": "sauger.component.skill/v1",
  "id": "community.swiftui-patterns",
  "name": "SwiftUI 工程规范",
  "version": "1.0.0",
  "summary": "提供 iOS 17+ SwiftUI 架构指南与脚手架模板",
  "min_sauger_version": "1.2.0",
  "permissions": [],
  "skill": {
    "entry": "SKILL.md",
    "triggers": ["swiftui", "ios-ui"],
    "references": ["references/navigation.md"],
    "templates": [
      { "id": "basic-app", "title": "基础 SwiftUI 应用", "path": "templates/basic-app" }
    ]
  }
}
```
> **兼容兜底**：若 ZIP 根目录无 `sauger.skill.json` 但直接存在合法 `SKILL.md`（≤64 KiB），自动按文件夹/压缩包名生成临时 ID 导入为 `skill` 组件。

#### 2. `sauger.mcp.json`（工具与连接）
支持两种模式：**远端 HTTPS Streamable MCP** 与 **本地 WASI/JS 进程内 MCP**（零子进程）：
```json
{
  "format": "sauger.component.mcp/v1",
  "id": "community.sqlite-mcp",
  "name": "本地 SQLite MCP 工具",
  "version": "1.0.0",
  "summary": "在 WASI 沙盒中查询与检查项目内的 SQLite 数据库",
  "min_sauger_version": "1.2.0",
  "requires_host": ["wasi"],
  "permissions": ["workspace_read"],
  "mcp": {
    "alias": "sqlite",
    "transport": "wasi",
    "entry": "bin/sqlite-mcp.wasm",
    "timeout_seconds": 30,
    "memory_limit_mb": 128
  }
}
```
远端 MCP 模式示例：
```json
"mcp": {
  "alias": "github",
  "transport": "streamable_http",
  "endpoint": "https://api.githubcopilot.com/mcp/",
  "auth": { "type": "bearer", "secret_key": "GITHUB_TOKEN" },
  "allowed_hosts": ["api.githubcopilot.com"]
}
```

#### 3. `sauger.runtime.json`（语言运行时）
```json
{
  "format": "sauger.component.runtime/v1",
  "id": "official.python-wasi",
  "name": "Python 3.11 (WASI)",
  "version": "3.11.3",
  "summary": "离线 Python 3.11 解释器与标准库，供终端与 Agent 执行脚本",
  "min_sauger_version": "1.2.0",
  "requires_host": ["wasi"],
  "permissions": ["workspace_read", "workspace_write"],
  "runtime": {
    "language": "python",
    "engine": "wasi",
    "wasm": "bin/python-3.11.3.wasm",
    "sysroot": "sysroot/python-3.11.3.tar.gz",
    "commands": ["python", "python3"],
    "file_extensions": [".py"],
    "default_timeout_seconds": 60,
    "memory_limit_mb": 256
  }
}
```

#### 4. `sauger.toolchain.json`（编译、SDK、Linter 与打包）
通过 `toolchain.role` 细分 6 种角色：`"sdk"` | `"wasi_compiler"` | `"toolchain_headers"` | `"linter"` | `"packager"` | `"native_dylib"`：
```json
{
  "format": "sauger.component.toolchain/v1",
  "id": "official.clang-wasi",
  "name": "Clang / C++ (WASI)",
  "version": "0.3.0",
  "summary": "离线 C / C++ / Objective-C WASI 编译器与链接器",
  "min_sauger_version": "1.2.0",
  "requires_host": ["wasi"],
  "permissions": ["workspace_read", "workspace_write"],
  "toolchain": {
    "role": "wasi_compiler",
    "languages": ["c", "cpp", "objc"],
    "compiler_wasm": "bin/clang.wasm",
    "linker_wasm": "bin/wasm-ld.wasm",
    "sysroot": "sysroot/clang-fs.tar.gz"
  }
}
```
> **兼容兜底**：直接导入包含 `SDKSettings.json` 与 `usr/lib/libSystem.tbd` 的 Apple/第三方 `iPhoneOS.sdk.zip` 时，自动识别为 `role: "sdk"` 并复用 `NativeSDKManager` 校验逻辑。
> **侧载原生编译器说明**：`role: "native_dylib"` 必须声明 `"requires_host": ["keychain_sign", "native_dylib_resign"]`，仅在开发侧载且具备同 Team P12 证书时允许导入与重签加载。

#### 5. `sauger.workspace.json`（工作台插件）
通过 `workspace.surface` 区分承载面：`"editor"` | `"web_preview"` | `"browser"` | `"simulator"`：
```json
{
  "format": "sauger.component.workspace/v1",
  "id": "community.browser-reader",
  "name": "网页文档提取扩展",
  "version": "1.0.0",
  "summary": "在内置浏览器中为技术文档站点注入大纲与正文提取工具",
  "min_sauger_version": "1.2.0",
  "requires_host": ["wkwebview"],
  "permissions": ["browser_dom"],
  "workspace": {
    "surface": "browser",
    "match_patterns": ["https://developer.apple.com/*", "https://docs.swift.org/*"],
    "userscripts": [
      { "entry": "scripts/extract.js", "run_at": "document_end" }
    ],
    "tools": [
      { "name": "extract_doc_outline", "description": "提取当前文档页结构化大纲", "script": "scripts/outline.js" }
    ]
  }
}
```

#### 6. `sauger.agent.json`（角色与 Bot 预设）
```json
{
  "format": "sauger.component.agent/v1",
  "id": "community.ios-reviewer-bot",
  "name": "iOS 审查助手",
  "version": "1.0.0",
  "summary": "专注 SwiftUI 与内存安全审查的只读 Bot 预设",
  "min_sauger_version": "1.2.0",
  "dependencies": ["community.swiftui-patterns"],
  "permissions": ["workspace_read"],
  "agent": {
    "soul": "SOUL.md",
    "mascot": "B1",
    "category": "coding",
    "default_policy": {
      "can_write": false,
      "can_delegate": false,
      "connectors": []
    },
    "recommended_components": ["community.swiftui-patterns", "official.swift-wasi"]
  }
}
```
> 安全铁律：导入 `agent` 预设仅创建模板/草稿身份，**绝不自动授予写权限、联网连接器或开启定时任务**（与现有 `BotTemplates` 一致）。

#### 7. `sauger.bundle.json`（套装组合包）
```json
{
  "format": "sauger.component.bundle/v1",
  "id": "official.starter-pack",
  "name": "Sauger 基础开发套装",
  "version": "1.0.0",
  "summary": "一键安装 Python、QuickJS、前端预览与基础编程技能",
  "min_sauger_version": "1.2.0",
  "bundle": {
    "components": [
      { "path": "packages/python-wasi", "optional": false },
      { "path": "packages/quickjs-wasi", "optional": false },
      { "path": "packages/vue-react-preview", "optional": true }
    ]
  }
}
```

---

## 五、导入、校验与生命周期流程

```mermaid
flowchart LR
    Pick["选择 .zip 或检测 Documents 变更"] --> PreScan["SafeZipExtractor 中央目录预检"]
    PreScan --> Detect["识别唯一 sauger.*.json 或兜底格式"]
    Detect --> Validate["Schema + 宿主能力 + 体积上限校验"]
    Validate --> Stage["解压至临时目录并校验 checksums.sha256"]
    Stage --> Prompt["弹窗展示：组件域 / 版本 / 权限 / 缺失依赖"]
    Prompt -->|"用户确认"| Commit["原子移入 Documents/Components/<domain>/<id>/"]
    Commit --> Record["写入 Application Support/trust.json & registry.json"]
    Record --> Mount["挂载至 DynamicToolsets / Engine / UI 面板"]
```

---

## 六、代码架构与现有模块集成规划

### 6.1 新增模块（`Sources/SaugerCore/Components/` & `App/`）

| 模块 | 职责 |
|---|---|
| `Sources/SaugerCore/Components/ComponentManifest.swift` | 公共头 + 6 大域 + Bundle 的 Codable 模型、SemVer/ID/权限/白名单校验 |
| `Sources/SaugerCore/Components/ComponentInspector.swift` | 基于 `SafeZipExtractor.inspectFiles` 的免解压识别器（含单层壳剥离、兜底兼容、冲突拦截） |
| `Sources/SaugerCore/Components/ComponentTrustVault.swift` | 管理 `Application Support/SaugerComponents/` 下的 `registry.json`、`trust.json`、SHA-256 指纹与篡改检测，以及 `ComponentSecretVault` Keychain 隔离存储 |
| `Sources/SaugerCore/Components/ComponentInstaller.swift` | 临时解压、全文件校验、原子安装、覆盖升级与失败回滚、备份排除标记、文稿目录重扫与安全卸载 |
| `Sources/SaugerCore/Components/ComponentCore.swift` | 运行期统一注册表：融合「内置底座 + 已安装组件」，提供按全局/项目/Bot 查询装配结果的单一事实源 |
| `Engine/component_runtime_store.go` | 泛化现有 `toolchain_store.go`，让 `wazero` 按注册表动态加载外部 `Documents/Components/runtimes/` 与 `toolchains/` |
| `App/ComponentCenterView.swift` | 「设置 → 组件中心」与项目/Bot 装配面板：导入 `.zip`、分类管理、权限与指纹状态、一键启停、重新扫描 `Documents/Components/` |

### 6.2 与现有系统对接点

- **`DynamicToolsets.swift` & `Tools.swift`**：每个已启用组件动态贡献所属 toolset 与 Tool Schema；未安装/未启用的组件不向模型暴露任何工具定义，保持上下文极简。
- **`ProjectSkills.swift`**：合并扫描项目内 `.agents/skills/` 与全局/本项目已启用的 `Documents/Components/skills/`。
- **`MCPTools.swift`**：扩展支持本地 `wasi` / `js` 传输层，统一复用现有的 `MCPVault`（Keychain）和审批弹窗。
- **`BotRuntime.swift`**：每个 Bot 可独立勾选启用的组件集合，继续服从 `BotPolicy` 权限上限。
- **`xtool/build.py` & `Engine/embedded_ios.go`**：新增 `-Lite`（轻量化核心）构建开关，不内嵌 4 套 WASI、前端框架与 `NodeMobile`，并自动配套产出官方拆分组件 `.zip` 包（Python / QuickJS / Go / Clang / Vue-React）。

---

## 七、分期实施与验收路线

| 阶段 | 核心目标 | 主要交付 | 验收标准 |
|---|---|---|---|
| **阶段 0：规范定稿与文档落地** | 固化格式标准与开发者文档 | 落地 `docs/component-core-plan.md`、`docs/component-pack-guide.md`、`scripts/pack.sh`、`scripts/pack.ps1`、`scripts/validate-components.py` 与 `Examples/Components/` 7 类样例 | 7 类（6 域 + Bundle）样例目录与 ZIP 均可通过校验脚本与单元测试 |
| **阶段 1：组件核心骨架 + 导入器 + 管理 UI** | 跑通全流程（不含引擎重构） | `ComponentManifest` / `ComponentInspector` / `ComponentTrustVault` / `ComponentInstaller` / `ComponentCore` / `ComponentCenterView` | 能导入、识别、解压、升级、回滚、删除全部 6 域 + Bundle ZIP；外部篡改能准确拦截；单测全绿 |
| **阶段 2：首批接入 Skill / MCP / Agent / Workspace** | 让轻量定制包立即产生真实价值 | 接入全局/项目 Skill 挂载、远端 & 本地 WASI MCP、Bot 预设导入、浏览器 UserScript & 模拟器设备预设 | 导入自定义 Skill/MCP/Agent/Workspace ZIP 后，在对话、Bot 和工作台中立即可用 |
| **阶段 3：引擎外置化与 `-Lite` 轻量化 IPA** | 实现“10–15 MB 极简 App + 外置运行时/编译组件” | 泛化 Go `wazero` 外部组件加载；`xtool/build.py -Lite` 产出轻量化核心 IPA + 官方拆分 Runtime/Toolchain/Frontend ZIP 包 | 轻量化 IPA ≤ 18 MB，冷启动无语言包也能正常对话；导入 Python/QuickJS/Clang/SDK ZIP 后完整恢复运行与编译能力 |
| **阶段 4（可选进阶）：侧载原生编译器组件** | 探索将 `CoreCompiler` 15 个原生 dylib 外置为重签组件 | 仅在 `-LiveProcess` + 本机 P12 环境下，导入 `native_dylib` ZIP → 本机重签 → `dlopen` 绑定 `NativeBuild` | 轻量化侧载包导入原生编译器组件后可离线编译 `HelloSwiftUI` 并通过 LiveProcess 启动 |
