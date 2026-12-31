# Sauger 项目目录布局与旧项目安全迁移

## 一、可见项目容器布局（新建 / 克隆默认）

在苹果「文件」App 的 `我的 iPhone / iPad → Sauger → 项目`（`Documents/项目/<项目名>/`）下，新建和从 GitHub 克隆的项目默认采用四目录容器结构：

```text
Documents/项目/<项目名>/
├── git/          # 实际 Git 仓库元数据（HEAD、config、objects/、refs/、index、worktrees/）
├── main/         # 主工作区源码目录（目录名稳定为 main）
│   ├── .git      # 普通文本文件，内容严格为相对指针：gitdir: ../git
│   └── ...       # 源码与项目文件
├── Builds/       # 原生编译与链接产物（NativeBuild-<UUID>/）
└── IPA/          # 原生打包导出的 IPA（NativeBuild-<UUID>/*.ipa）与导入的 IPA 副本（<UUID>/）
```

### 核心设计原则

1. **主工作区目录名稳定，分支按 Git 实际读取**：主工作区目录固定为 `main/`，侧栏和头部状态栏均直接从 Git 读取实际当前分支名（如 `main`、`develop`、`feature/foo` 或 `分离 HEAD`），不再写死 `master`。
2. **多项目不串用记录**：即使多个新项目的工作区目录末级都叫 `main`，应用统一通过 `ProjectLayout.projectID(for:)` 解析顶层容器名 `<项目名>` 作为项目标识，隔离普通聊天（`Journal`）、侧栏分组、Bot 绑定、项目记忆、撤销快照、组件作用域、签名配置、模拟器运行记录与 IPA 副本。
3. **不把 Git 元数据或构建产物当源码**：`Workspace`、文件树、代码搜索、编辑器、交互预览扫描、回合快照和并行子代理副本均严格限定在 `main/` 工作区内部；普通模型文件工具禁止访问 `.git`、`../git`、`../Builds`、`../IPA` 及任何符号链接越界路径。
4. **跨沙盒路径变更不失效**：`main/.git` 使用相对指针 `gitdir: ../git`；新建与迁移后的链接工作树均使用相对指针（`../<项目名>/git/worktrees/<admin>`、`../..`、`../../../../<工作树名>/.git`）；项目签名配置采用稳定项目键（`sauger-project-v2:<项目名>`）并兼容旧键回退；新项目的导入 IPA 副本随项目存放在 `IPA/` 目录内。应用重启、升级或 iOS 沙盒容器 UUID 前缀变化后仍可继续读写。

---

## 二、旧项目兼容与严格判定规则

旧项目**无需迁移即可直接打开、编辑、提交、构建和同步**。`ProjectLayout` 严格区分以下四种布局，避免误判：

| 布局类型 | 判定条件 | 工作区根目录 | 说明 |
| --- | --- | --- | --- |
| 新容器布局（`containerGit`） | 容器根目录**不存在** `.git`；存在非符号链接目录 `git/`（含单链普通文件 `HEAD` 及 `config` 或 `objects/`，且无 `commondir`）；存在非符号链接目录 `main/`；且 `main/.git` 为单链普通文件且内容严格等于 `gitdir: ../git` | `项目/<项目名>/main` | 新构建写入 `Builds/` / `IPA/`；仍兼容读取 `main/NativeBuild-*` 与旧 Application Support 副本 |
| 旧版 Git 仓库（`legacyGit`） | `项目/<项目名>/.git` 为非符号链接目录且含 `HEAD` | `项目/<项目名>` | 即使项目内原本存在名为 `git`、`main`、`Builds`、`IPA` 的子目录，也绝不会被误判为新容器 |
| 旧链接工作树（`legacyLinkedWorktree`） | `项目/<工作树名>/.git` 为非符号链接普通文件 | `项目/<工作树名>` | 经 `GitWorktrees.verifyMetadata` 双向校验相对或规范绝对指针后归组到所属主仓库 |
| 本地普通目录（`plainFolder`） | 不满足上述条件（含符号链接 `.git`、指向外部的非法 `main/.git` 或普通文件夹内碰巧有 `git/main/Builds/IPA` 子目录） | `项目/<项目名>` | 作为普通本地目录正常使用 |

---

## 三、旧项目可选安全迁移

用户可在 **项目 → 我的项目** 列表中点击旧版 Git 仓库右侧的 **「安全迁移」** 按钮（或选中旧项目后的可选迁移卡片）打开迁移面板。迁移完全可选，不强制执行。

### 迁移步骤与安全保障

1. **只读预检（Preflight，零写入）**：
   - 仅允许对 `legacyGit` 主仓库执行迁移（已迁移项目、普通目录、链接工作树会给出清晰说明并阻止）。
   - 校验 `.git`、`HEAD`、`config`、`objects` 非符号链接且完好；拒绝裸仓库（`bare = true`）和指向外部的自定义 `core.worktree`。
   - 拒绝存在未完成操作或锁文件的仓库（`index.lock`、`HEAD.lock`、`config.lock`、`packed-refs.lock`、`MERGE_HEAD`、`CHERRY_PICK_HEAD`、`REVERT_HEAD`、`BISECT_LOG`、`rebase-merge`、`rebase-apply`）。
   - 逐一检查 `.git/worktrees/*` 中的所有链接工作树：验证工作树未锁定、无进行中合并/变基/锁文件、位于 `Documents/项目/` 同级目录、非符号链接且 `.git` 双向指向一致；任意一项不安全即阻断迁移并完整保留旧布局。
   - 检查绑定到该项目或其工作树的 Bot 是否存在运行中任务，忙碌时阻断迁移。
2. **隔离备份（Backup）**：
   - 迁移前在 `Documents/项目/` 之外的应用私有临时目录（`0700`）完整复制旧项目，并在内存中快照所有链接工作树的原始 `.git`、`commondir`、`gitdir`、Bot 绑定与签名配置。
3. **同卷保节点迁移与链接更新**：
   - 在 `Documents/项目/` 下创建隐藏暂存目录（`.sauger-migrate-stage-<UUID>`），将 `.git` 移至 `git/`，将原项目目录本身移至 `main/`（保留原工作目录 inode，且原仓库内已有的 `git/`、`main/`、`Builds/`、`IPA/` 等源码目录安全保留在 `main/` 下不冲突），写入 `main/.git`（`gitdir: ../git\n`），新建 `Builds/` 与 `IPA/`。
   - 将所有通过预检的链接工作树更新为相对指针（`../<项目名>/git/worktrees/<admin>`、`../..`、`../../../../<工作树名>/.git`），并保持 `sauger-worktree` 归属标记中的目录 inode 一致。
   - 原子替换为 `Documents/项目/<项目名>`。
4. **迁移后校验与绑定保持**：
   - 核验新容器结构、`HEAD` 字节、`index` 字节、工作区文件清单、所有链接工作树元数据校验以及 libgit2 仓库读写状态。
   - 保留完整 Git 历史、远端配置、分支、标签、储藏、暂存区索引、未提交修改、未跟踪文件、旧 `NativeBuild-*` 目录、普通聊天记录、项目记忆（同 inode 与项目 ID）、项目签名配置（同步保存至稳定键）与 Bot 绑定（更新 `gitFingerprint`）。
5. **失败自动回滚（Rollback）**：
   - 迁移组装、工作树重写、原子替换、校验或元数据更新中任意一步出错，自动恢复链接工作树原 `.git`（尽量原位写入保 inode）、恢复 Bot 与签名记录、逆向还原或从隔离备份完整恢复旧目录布局，并核验恢复后的旧布局可用，随后向用户返回明确失败原因。
