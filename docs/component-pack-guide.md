# Sauger 自定义组件包（ZIP）开发、发布与导入教程

Sauger 采用 **「轻量化核心 App + 按需导入组件包」** 的架构。你可以用标准 `.zip` 格式定制自己的组件包，直接通过 iOS「文件」App 或 Sauger 内置的「组件中心」导入，无需重新编译或重签主应用。

所有导入的组件都会自动校验并解压到 Sauger 文稿目录下的 `Components/` 文件夹中（可在 iOS「文件」App → **我的 iPhone / iPad → Sauger → Components** 查看与二次编辑）。

仓库中 `Examples/Components/` 目录下提供了全部 7 类官方参考样例，配合 `scripts/pack.sh`、`scripts/pack.ps1` 和 `scripts/validate-components.py` 可直接本地打包与校验。

---

## 目录

1. [快速开始：5 分钟做一个组件包](#1-快速开始5-分钟做一个组件包)
2. [6 大组件域与识别格式速查](#2-6-大组件域与识别格式速查)
3. [公共清单字段规范（v1）](#3-公共清单字段规范v1)
4. [各类型组件完整模板与示例](#4-各类型组件完整模板与示例)
   - [4.1 Skill 组件（知识与规范）](#41-skill-组件知识与规范)
   - [4.2 MCP 组件（工具与连接）](#42-mcp-组件工具与连接)
   - [4.3 Runtime 组件（语言运行时）](#43-runtime-组件语言运行时)
   - [4.4 Toolchain 组件（编译、SDK、Linter 与打包）](#44-toolchain-组件编译sdklinter-与打包)
   - [4.5 Workspace 组件（工作台插件）](#45-workspace-组件工作台插件)
   - [4.6 Agent 组件（角色与 Bot 预设）](#46-agent-组件角色与-bot-预设)
   - [4.7 Bundle 组合包（一键多组件套装）](#47-bundle-组合包一键多组件套装)
5. [本地打包、生成校验和与自动校验脚本](#5-本地打包生成校验和与自动校验脚本)
6. [发布到 GitHub Releases（含自动打包 Actions）](#6-发布到-github-releases含自动打包-actions)
7. [在 iPhone / iPad 上导入与管理](#7-在-iphone--ipad-上导入与管理)
8. [安全规范与常见排错](#8-安全规范与常见排错)

---

## 1. 快速开始：5 分钟做一个组件包

下面以制作一个 **Skill 组件包** 为例（完整可运行样例见 `Examples/Components/swift-conventions/`）：

### 第一步：建立目录与文件

```text
my-swift-skill/
├── sauger.skill.json
└── SKILL.md
```

**`sauger.skill.json`**

```json
{
  "format": "sauger.component.skill/v1",
  "id": "example.swift-conventions",
  "name": "Swift 编码规范",
  "version": "1.0.0",
  "summary": "为 Agent 提供团队 Swift 命名、并发与错误处理规范",
  "author": "your-name",
  "license": "MIT",
  "min_sauger_version": "1.2.0",
  "permissions": [],
  "skill": {
    "entry": "SKILL.md",
    "triggers": ["swift", "code-review"]
  }
}
```

**`SKILL.md`**

```markdown
---
description: 团队 Swift 编码与并发规范
---

# Swift 编码规范

1. 优先使用 Swift Concurrency（`async/await`、`actor`），避免新的无保护共享可变状态。
2. 所有面向用户的错误消息提供清晰中文说明，不泄露绝对路径或密钥。
3. 公共方法保持最小职责，核心纯逻辑与 SwiftUI 视图分离以便单元测试。
```

### 第二步：校验并打成标准 `.zip`

```bash
# macOS / Linux（自动生成 checksums.sha256 并打包）
./scripts/pack.sh Examples/Components/swift-conventions dist/example.swift-conventions-1.0.0.zip
python3 scripts/validate-components.py dist/example.swift-conventions-1.0.0.zip
```

```powershell
# Windows PowerShell 5.1+
.\scripts\pack.ps1 -SourceDir Examples\Components\swift-conventions -OutZip dist\example.swift-conventions-1.0.0.zip
```

### 第三步：导入 Sauger

将 `.zip` 隔空投送（AirDrop）或保存到 iPhone / iPad「文件」App，打开 **Sauger → 设置 → 组件中心 → 导入组件包（ZIP）**，确认权限提示后即可自动识别并解压到 `Documents/Components/skills/example.swift-conventions/`。

---

## 2. 6 大组件域与识别格式速查

每个组件包都是标准 `.zip`，Sauger 通过**根目录下的专属识别文件名 + `format` 字段**自动识别类别，无需手动选择分类：

| 组件域 | 根目录识别文件 | 必须填写的 `format` 值 | 解压目录 | 常见用途 |
|---|---|---|---|---|
| **Skill** | `sauger.skill.json` | `sauger.component.skill/v1` | `Components/skills/<id>/` | 技能手册、规范、提示词、项目模板（无 JSON 时兼容纯 `SKILL.md`） |
| **MCP** | `sauger.mcp.json` | `sauger.component.mcp/v1` | `Components/mcp/<id>/` | 远端 HTTPS MCP、本地 WASI/JS MCP、第三方服务连接器 |
| **Runtime** | `sauger.runtime.json` | `sauger.component.runtime/v1` | `Components/runtimes/<id>/` | Python、QuickJS、Go、Lua 等离线语言运行时 |
| **Toolchain** | `sauger.toolchain.json` | `sauger.component.toolchain/v1` | `Components/toolchains/<id>/` | WASM 编译器、iOS SDK、Linter/Formatter、打包预设（兼容原生 `SDKSettings.json`） |
| **Workspace** | `sauger.workspace.json` | `sauger.component.workspace/v1` | `Components/workspace/<id>/` | 编辑器语法/主题、前端预览、浏览器 UserScript、模拟器预设 |
| **Agent** | `sauger.agent.json` | `sauger.component.agent/v1` | `Components/agents/<id>/` | 自定义 Bot 人设、推荐组件清单、工作流模板 |
| **Bundle** | `sauger.bundle.json` | `sauger.component.bundle/v1` | 自动拆解到上述各域目录 | 将多个组件打成一个合集 ZIP 一键安装 |

> **外壳规则**：ZIP 根目录既可以直接放 `sauger.<domain>.json`，也可以外包**一层**文件夹（如 `my-pack/sauger.skill.json`），Sauger 会自动剥离单层外壳。请不要嵌套多层空目录，也不要在一个非 Bundle 的 ZIP 里放两个不同的 `sauger.*.json`。

---

## 3. 公共清单字段规范（v1）

所有 `sauger.<domain>.json` 顶部共用以下公共字段：

| 字段 | 必填 | 类型 | 说明 |
|---|:---:|---|---|
| `format` | 是 | `string` | 固定魔数，必须与文件名对应，如 `sauger.component.skill/v1` |
| `id` | 是 | `string` | 全局唯一标识，仅允许小写字母、数字、`.`、`_`、`-`（3–64 字符，首尾为字母或数字） |
| `name` | 是 | `string` | 组件中心显示的中文或英文名称 |
| `version` | 是 | `string` | 语义化版本号（如 `1.0.0`），用于升级检测 |
| `summary` | 是 | `string` | 简短描述（≤160 字符） |
| `min_sauger_version` | 是 | `string` | 最低兼容的 Sauger 版本号 |
| `author` | 否 | `string` | 作者或维护组织 |
| `license` | 否 | `string` | SPDX 许可标识（如 `MIT`、`Apache-2.0`、`AGPL-3.0-only`） |
| `homepage` | 否 | `string` | GitHub 仓库或文档 HTTPS 链接 |
| `requires_host` | 否 | `string[]` | 所需宿主能力：`wasi` / `wkwebview` / `libgit2` / `packager` / `keychain_sign` / `live_process` / `native_dylib_resign` |
| `dependencies` | 否 | `string[]` | 依赖的其他组件 `id` 列表 |
| `permissions` | 否 | `string[]` | 权限声明：`workspace_read` / `workspace_write` / `network` / `browser_dom` / `keychain_sign` / `simulator_host` |
| `secrets` | 否 | `object[]` | 声明需要用户填入的 Keychain 密钥槽位（**严禁在 ZIP 中写入明文密钥**） |
| `checksums` | 否 | `string` | 校验和文件路径（推荐固定写 `"checksums.sha256"`） |

---

## 4. 各类型组件完整模板与示例

### 4.1 Skill 组件（知识与规范）

```text
swiftui-kit-skill/
├── sauger.skill.json
├── SKILL.md
├── references/
│   └── layout.md
├── templates/
│   └── starter/
│       └── App.swift
└── checksums.sha256
```

```json
{
  "format": "sauger.component.skill/v1",
  "id": "org.myteam.swiftui-kit",
  "name": "SwiftUI 开发技能包",
  "version": "1.0.0",
  "summary": "内置 SwiftUI 最佳实践、参考手册与启动模板",
  "author": "MyTeam",
  "license": "MIT",
  "min_sauger_version": "1.2.0",
  "permissions": [],
  "checksums": "checksums.sha256",
  "skill": {
    "entry": "SKILL.md",
    "triggers": ["swiftui", "ios", "layout"],
    "references": ["references/layout.md"],
    "templates": [
      {
        "id": "starter",
        "title": "SwiftUI 启动模板",
        "path": "templates/starter"
      }
    ]
  }
}
```

---

### 4.2 MCP 组件（工具与连接）

#### 模式 A：远端 Streamable HTTP MCP

```text
github-mcp/
├── sauger.mcp.json
└── README.md
```

```json
{
  "format": "sauger.component.mcp/v1",
  "id": "org.myteam.github-mcp",
  "name": "GitHub MCP 连接器",
  "version": "1.0.0",
  "summary": "通过 HTTPS Streamable MCP 访问 GitHub Issue 与 PR",
  "license": "MIT",
  "min_sauger_version": "1.2.0",
  "permissions": ["network"],
  "secrets": [
    {
      "key": "GITHUB_MCP_TOKEN",
      "label": "GitHub Token",
      "required": true
    }
  ],
  "mcp": {
    "alias": "github",
    "transport": "streamable_http",
    "endpoint": "https://api.githubcopilot.com/mcp/",
    "allowed_hosts": ["api.githubcopilot.com"],
    "auth": {
      "type": "bearer",
      "secret_key": "GITHUB_MCP_TOKEN"
    }
  }
}
```

#### 模式 B：离线本地 WASI MCP（运行在 `wazero` 沙盒内，无需网络与子进程）

```text
sqlite-local-mcp/
├── sauger.mcp.json
├── bin/
│   └── sqlite-mcp.wasm
└── checksums.sha256
```

```json
{
  "format": "sauger.component.mcp/v1",
  "id": "org.myteam.sqlite-local-mcp",
  "name": "离线 SQLite MCP",
  "version": "1.0.0",
  "summary": "在本地 WASI 沙盒中只读检索项目 SQLite 数据表",
  "license": "MIT",
  "min_sauger_version": "1.2.0",
  "requires_host": ["wasi"],
  "permissions": ["workspace_read"],
  "checksums": "checksums.sha256",
  "mcp": {
    "alias": "sqlite_local",
    "transport": "wasi",
    "entry": "bin/sqlite-mcp.wasm",
    "timeout_seconds": 30,
    "memory_limit_mb": 128
  }
}
```

---

### 4.3 Runtime 组件（语言运行时）

```text
python-wasi-runtime/
├── sauger.runtime.json
├── bin/
│   └── python-3.11.3.wasm
├── sysroot/
│   └── python-3.11.3.tar.gz
├── LICENSE
└── checksums.sha256
```

```json
{
  "format": "sauger.component.runtime/v1",
  "id": "official.python-3.11-wasi",
  "name": "Python 3.11 运行时",
  "version": "3.11.3",
  "summary": "离线 Python 3.11 WASI 解释器与标准库",
  "license": "PSF-2.0",
  "min_sauger_version": "1.2.0",
  "requires_host": ["wasi"],
  "permissions": ["workspace_read", "workspace_write"],
  "checksums": "checksums.sha256",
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

---

### 4.4 Toolchain 组件（编译、SDK、Linter 与打包）

#### 示例 A：WASM 编译器包

```text
clang-wasi-toolchain/
├── sauger.toolchain.json
├── bin/
│   ├── clang.wasm
│   └── wasm-ld.wasm
├── sysroot/
│   └── clang-fs.tar.gz
└── checksums.sha256
```

```json
{
  "format": "sauger.component.toolchain/v1",
  "id": "official.clang-wasi",
  "name": "Clang C/C++ WASI 编译器",
  "version": "0.3.0",
  "summary": "离线编译 C / C++ 源码并在 WASI 沙盒中运行",
  "license": "Apache-2.0",
  "min_sauger_version": "1.2.0",
  "requires_host": ["wasi"],
  "permissions": ["workspace_read", "workspace_write"],
  "checksums": "checksums.sha256",
  "toolchain": {
    "role": "wasi_compiler",
    "languages": ["c", "cpp"],
    "compiler_wasm": "bin/clang.wasm",
    "linker_wasm": "bin/wasm-ld.wasm",
    "sysroot": "sysroot/clang-fs.tar.gz"
  }
}
```

#### 示例 B：打包预设包（`role: "packager"`）

```json
{
  "format": "sauger.component.toolchain/v1",
  "id": "org.myteam.ios-ipa-preset",
  "name": "iOS 通用 IPA 打包预设",
  "version": "1.0.0",
  "summary": "提供标准 iOS 17+ Info.plist 模板与受限权限打包规则",
  "license": "MIT",
  "min_sauger_version": "1.2.0",
  "requires_host": ["packager"],
  "permissions": ["workspace_read", "workspace_write"],
  "toolchain": {
    "role": "packager",
    "target_format": "ipa",
    "info_plist_template": "templates/Info.plist",
    "entitlements_template": "templates/Entitlements.plist",
    "minimum_os_version": "17.0"
  }
}
```

> **提示**：你也可以直接导入标准 `iPhoneOS.sdk.zip`（含 `SDKSettings.json` 与 `usr/lib/libSystem.tbd`），无需手写 `sauger.toolchain.json`，Sauger 会自动识别为 SDK 组件。

---

### 4.5 Workspace 组件（工作台插件）

#### 示例 A：内置浏览器自动化与 UserScript 扩展

```text
browser-doc-helper/
├── sauger.workspace.json
├── scripts/
│   ├── inject.js
│   └── outline.js
└── checksums.sha256
```

```json
{
  "format": "sauger.component.workspace/v1",
  "id": "org.myteam.browser-doc-helper",
  "name": "文档站阅读增强",
  "version": "1.0.0",
  "summary": "在内置浏览器中为 Apple 与 Swift 文档页提供结构化提取",
  "license": "MIT",
  "min_sauger_version": "1.2.0",
  "requires_host": ["wkwebview"],
  "permissions": ["browser_dom"],
  "checksums": "checksums.sha256",
  "workspace": {
    "surface": "browser",
    "match_patterns": [
      "https://developer.apple.com/*",
      "https://docs.swift.org/*"
    ],
    "userscripts": [
      { "entry": "scripts/inject.js", "run_at": "document_end" }
    ],
    "tools": [
      {
        "name": "extract_doc_outline",
        "description": "提取当前技术文档页面的标题大纲与代码示例",
        "script": "scripts/outline.js"
      }
    ]
  }
}
```

#### 示例 B：模拟器设备规格预设

```json
{
  "format": "sauger.component.workspace/v1",
  "id": "org.myteam.sim-devices",
  "name": "常用测试机型预设",
  "version": "1.0.0",
  "summary": "为分屏模拟器增加 iPhone SE / Pro Max / iPad mini 视口预设",
  "license": "MIT",
  "min_sauger_version": "1.2.0",
  "requires_host": ["live_process"],
  "permissions": ["simulator_host"],
  "workspace": {
    "surface": "simulator",
    "devices_file": "devices.json"
  }
}
```

---

### 4.6 Agent 组件（角色与 Bot 预设）

```text
code-auditor-bot/
├── sauger.agent.json
├── SOUL.md
└── checksums.sha256
```

```json
{
  "format": "sauger.component.agent/v1",
  "id": "org.myteam.code-auditor",
  "name": "安全与代码审查员",
  "version": "1.0.0",
  "summary": "只读分析代码缺陷、越界风险与性能瓶颈的 Bot 模板",
  "license": "MIT",
  "min_sauger_version": "1.2.0",
  "dependencies": ["org.myteam.swiftui-kit"],
  "permissions": ["workspace_read"],
  "checksums": "checksums.sha256",
  "agent": {
    "soul": "SOUL.md",
    "mascot": "B1",
    "category": "coding",
    "default_policy": {
      "can_write": false,
      "can_delegate": false,
      "connectors": []
    },
    "recommended_components": [
      "org.myteam.swiftui-kit",
      "org.myteam.sqlite-local-mcp"
    ]
  }
}
```

---

### 4.7 Bundle 组合包（一键多组件套装）

适合在 GitHub Releases 上发布「新手全家桶」或「iOS 开发套装」：

```text
sauger-starter-bundle/
├── sauger.bundle.json
├── packages/
│   ├── swiftui-skill/
│   │   ├── sauger.skill.json
│   │   └── SKILL.md
│   ├── python-runtime/
│   │   ├── sauger.runtime.json
│   │   └── bin/python-3.11.3.wasm
│   └── auditor-bot/
│       ├── sauger.agent.json
│       └── SOUL.md
└── checksums.sha256
```

```json
{
  "format": "sauger.component.bundle/v1",
  "id": "org.myteam.starter-bundle",
  "name": "Sauger 开发起步套装",
  "version": "1.0.0",
  "summary": "一键安装 Python 运行时、SwiftUI 规范与审查 Bot 预设",
  "license": "MIT",
  "min_sauger_version": "1.2.0",
  "checksums": "checksums.sha256",
  "bundle": {
    "components": [
      { "path": "packages/swiftui-skill", "optional": false },
      { "path": "packages/python-runtime", "optional": false },
      { "path": "packages/auditor-bot", "optional": true }
    ]
  }
}
```

---

## 5. 本地打包、生成校验和与自动校验脚本

仓库根目录 `scripts/` 已提供跨平台打包与独立校验脚本：

- **`scripts/pack.sh`**（macOS / Linux）：校验唯一 `sauger.<domain>.json`、拒绝符号链接、生成稳定排序的 `checksums.sha256`、输出无系统垃圾文件的标准 ZIP。
- **`scripts/pack.ps1`**（Windows PowerShell 5.1 兼容）：同等功能，并强制使用正斜杠 `/` 作为 ZIP 内部路径，确保与 iOS/Linux 解压器完全兼容。
- **`scripts/validate-components.py`**：独立 Python 3 校验器，支持同时校验组件目录或 `.zip` 包，逐项核验 `format` 魔数、ID 正则、SemVer、权限与 `requires_host` 白名单、无明文密钥字段、必备文件存在性与 `checksums.sha256` 完整性。

使用示例：

```bash
# 打包单个组件
./scripts/pack.sh Examples/Components/swift-conventions dist/swift-conventions.zip

# 校验目录和 ZIP
python3 scripts/validate-components.py Examples/Components/* dist/swift-conventions.zip
```

```powershell
# Windows PowerShell 打包
.\scripts\pack.ps1 -SourceDir Examples\Components\swift-conventions -OutZip dist\swift-conventions.zip
```

---

## 6. 发布到 GitHub Releases（含自动打包 Actions）

如果你要在 GitHub 上维护自己的组件库仓库，推荐采用如下目录结构：

```text
my-sauger-components/
├── README.md
├── components/
│   ├── swift-conventions/
│   │   ├── sauger.skill.json
│   │   └── SKILL.md
│   └── browser-doc-helper/
│       ├── sauger.workspace.json
│       └── scripts/inject.js
├── scripts/
│   ├── pack.sh
│   └── validate-components.py
└── .github/
    └── workflows/
        └── release-components.yml
```

### 自动校验并发布 Release 工作流（`.github/workflows/release-components.yml`）

打一个 `v*` 标签并推送（例如 `git tag v1.0.0 && git push --tags`），GitHub Actions 会自动校验所有组件清单、生成 `checksums.sha256`、打出 `.zip` 并上传到 GitHub Releases：

```yaml
name: Build and Release Sauger Components

on:
  push:
    tags:
      - 'v*'
  workflow_dispatch:

permissions:
  contents: write

jobs:
  package:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - name: Validate manifests and build ZIP packs
        run: |
          mkdir -p dist
          python3 scripts/validate-components.py components/*
          python3 - <<'PY'
          import json, subprocess
          from pathlib import Path

          for comp_dir in sorted(Path("components").iterdir()):
              if not comp_dir.is_dir():
                  continue
              manifest = next(comp_dir.glob("sauger.*.json"))
              data = json.loads(manifest.read_text(encoding="utf-8"))
              out = Path("dist") / f"{data['id']}-{data['version']}.zip"
              subprocess.run(["bash", "scripts/pack.sh", str(comp_dir), str(out)], check=True)
          PY
          python3 scripts/validate-components.py dist/*.zip
          (cd dist && sha256sum *.zip > SHA256SUMS.txt)

      - name: Publish GitHub Release
        if: startsWith(github.ref, 'refs/tags/v')
        uses: softprops/action-gh-release@v2
        with:
          files: |
            dist/*.zip
            dist/SHA256SUMS.txt
```

用户只需在 iPhone / iPad 的 Safari 中打开你的 GitHub Release 页面下载 `.zip`，即可直接导入 Sauger。

---

## 7. 在 iPhone / iPad 上导入与管理

### 方式一：App 内一键导入（推荐）
1. 在 Safari、GitHub Releases 或隔空投送中拿到组件 `.zip`。
2. 打开 **Sauger → 设置 → 组件中心 → 导入组件包（ZIP）**。
3. Sauger 会自动识别组件类型，展示组件名称、版本、权限声明与依赖检查。
4. 确认后自动解压到 `Documents/Components/<分类>/<id>/`，可在全局、指定项目或指定 Bot 中按需开启。

### 方式二：通过「文件」App 直接管理与微调
1. 打开系统 **「文件」App → 我的 iPhone / iPad → Sauger → Components**。
2. 你可以直接编辑已解压组件的 `SKILL.md`、模板或脚本。
3. 回到 Sauger「组件中心」点击 **重新扫描**：
   - 纯文本文件变更会提示刷新指纹；
   - 若修改了 `.wasm` / `.js` 或清单权限字段，Sauger 会要求重新确认授权，防止外部静默提权。

---

## 8. 安全规范与常见排错

### 安全红线（制作与分享组件包必读）
- **绝不打包密钥**：禁止把 API Key、GitHub Token、P12 证书或密码放进 `.zip`，一律改用 `secrets` 槽位声明。
- **绝不打包符号链接与加密包**：普通组件包拒绝符号链接、绝对路径、`..` 路径穿越及带密码保护的 ZIP。
- **原生二进制仅限侧载重签场景**：普通安装请使用 **WASI (`.wasm`) / JS / 纯文本配置**；只有具备开发侧载与同 Team P12 证书的环境才支持 `toolchain.role = "native_dylib"`。

### 常见导入报错对照表

| 报错提示 | 常见原因 | 解决方法 |
|---|---|---|
| `未识别到有效的组件清单` | 根目录没有 `sauger.<domain>.json`，或嵌套了两层以上目录 | 确保解压一层后就能直接看到 `sauger.<domain>.json` |
| `发现多个组件识别文件` | 同一个 ZIP 根目录同时存在两个 `sauger.*.json` | 拆分为两个独立 ZIP，或改用 `sauger.bundle.json` 组织子目录 |
| `format 字段与文件名不匹配` | 例如文件名为 `sauger.skill.json`，但 `format` 写错 | 按第 2 节表格核对 `format` 完整字符串 |
| `SHA-256 校验失败` | 改完文件后未重新生成 `checksums.sha256` | 重新运行 `pack.sh` / `pack.ps1` 更新校验和后再打包 |
| `缺少宿主能力 xxx` | 当前安装的 Sauger 变体未启用某底座（如 `live_process`） | 安装对应的侧载构建，或移除不必要的 `requires_host` 声明 |
| `组件内容已变更，已暂停加载` | 在「文件」App 手动修改了含代码或权限的文件 | 打开「组件中心」核对变更并重新确认信任 |
