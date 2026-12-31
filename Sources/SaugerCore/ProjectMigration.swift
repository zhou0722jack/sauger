import Foundation

/// Safe, optional, user-initiated migration from legacy `.legacyGit` projects
/// (`Documents/项目/<项目名>/.git/`) to the new Files-visible container layout
/// (`Documents/项目/<项目名>/{git/, main/, Builds/, IPA/}` with `main/.git` -> `gitdir: ../git`).
///
/// Safety guarantees:
/// 1. Preflight validation before any disk write (rejects non-legacy, symlinks, active
///    merge/rebase/locks, bare/custom-worktree repos, broken/external/locked linked worktrees,
///    or busy Bots).
/// 2. Full isolated backup outside `Documents/项目/` before any mutation.
/// 3. Inode-preserving same-volume assembly (`<legacy>` becomes `<container>/main` so
///    directory identity for `ProjectMemory`, `TurnSnapshot`, `BotWorkspace`, and
///    `sauger-worktree` markers remains continuous), preserving full Git history, remotes,
///    branches, tags, stashes, reflogs, index, modified/staged/untracked/hidden files,
///    and legacy `NativeBuild-*` folders.
/// 4. Rewrites sibling linked worktrees to sandbox-relocation-safe relative pointers
///    (`../<项目名>/git/worktrees/<admin>`, `../..`, `../../../../<wt>/.git`).
/// 5. Post-migration structural + Git verification and metadata binding updates
///    (`BotWorkspace`, `ProjectSigningStore`).
/// 6. Automatic rollback to the exact original legacy layout on any failure, with clear
///    Chinese diagnostics.
enum ProjectMigration {
    struct LinkedWorktreeInfo: Equatable, Sendable {
        let adminName: String
        let folderName: String
        let worktreeURL: URL
        let adminURL: URL
        let isHealthy: Bool
        let issue: String?
    }

    struct Preflight: Equatable, Sendable {
        let projectID: String
        let currentLayout: ProjectLayout.Kind
        let canMigrate: Bool
        let blockingReasons: [String]
        let warnings: [String]
        let linkedWorktrees: [LinkedWorktreeInfo]
        let currentBranch: String?
        let hasLegacyNativeBuilds: Bool
        let summary: String
    }

    struct Result: Equatable, Sendable {
        let projectID: String
        let containerURL: URL
        let worktreeURL: URL
        let gitDirURL: URL
        let buildsURL: URL
        let ipaURL: URL
        let updatedWorktrees: [String]
        let updatedBotBindings: Int
        let signingPreserved: Bool
        let report: String
    }

    enum FailureStage: String, Sendable {
        case afterStageAssembly
        case duringWorktreeRewrite
        case afterSwapBeforeVerification
        case duringMetadataUpdate
    }

    struct Hooks: Sendable {
        var injectFailure: (@Sendable (FailureStage) throws -> Void)? = nil
        var verifyGitRepository: (@Sendable (URL, URL) throws -> Void)? = nil
    }

    private static let fm = FileManager.default
    private static let activeGitStateEntries = [
        "index.lock", "HEAD.lock", "config.lock", "packed-refs.lock",
        "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG",
        "rebase-merge", "rebase-apply"
    ]

    // MARK: - Preflight (Strictly Read-Only)

    static func preflight(
        projectID rawID: String,
        in store: ProjectStore,
        botStore: BotStore? = .shared
    ) -> Preflight {
        let projectID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        var blocking = [String]()
        var warnings = [String]()
        var linkedWorktrees = [LinkedWorktreeInfo]()

        func blocked(_ layout: ProjectLayout.Kind, _ reasons: [String], branch: String? = nil, hasLegacyBuilds: Bool = false) -> Preflight {
            Preflight(
                projectID: projectID,
                currentLayout: layout,
                canMigrate: false,
                blockingReasons: reasons,
                warnings: warnings,
                linkedWorktrees: linkedWorktrees,
                currentBranch: branch,
                hasLegacyNativeBuilds: hasLegacyBuilds,
                summary: reasons.joined(separator: "；")
            )
        }

        guard (try? ProjectStore.validateNameFormat(projectID)) == projectID else {
            return blocked(.plainFolder, ["项目名称无效，无法执行迁移"])
        }
        guard !ProjectLayout.isSymbolicLink(store.root), ProjectLayout.isDirectory(store.root) else {
            return blocked(.plainFolder, ["文稿中的“项目”目录不可用或为符号链接"])
        }

        let canonicalRoot = store.root.standardizedFileURL.resolvingSymlinksInPath()
        let projectURL = canonicalRoot.appendingPathComponent(projectID, isDirectory: true)
        guard ProjectLayout.entryExists(projectURL) else {
            return blocked(.plainFolder, ["找不到项目「\(projectID)」，可能已移动或删除"])
        }
        if ProjectLayout.isSymbolicLink(projectURL) {
            return blocked(.plainFolder, ["项目「\(projectID)」是符号链接，为安全起见拒绝迁移"])
        }
        guard ProjectLayout.isDirectory(projectURL) else {
            return blocked(.plainFolder, ["项目「\(projectID)」不是本地目录"])
        }

        let desc = ProjectLayout.inspectContainer(projectURL)
        switch desc.layout {
        case .containerGit:
            return blocked(.containerGit, ["该项目已使用新的容器布局（git / main / Builds / IPA），无需重复迁移"])
        case .legacyLinkedWorktree:
            return blocked(.legacyLinkedWorktree, ["该项目是链接工作树，请对所属主仓库项目执行安全迁移；迁移主仓库时会自动更新此工作树的相对链接"])
        case .plainFolder:
            return blocked(.plainFolder, ["该项目是普通本地目录（非 Git 仓库），可直接继续使用，无需迁移"])
        case .legacyGit:
            break
        }

        // Validate `.git` directory integrity
        let gitDir = projectURL.appendingPathComponent(".git", isDirectory: true)
        let headURL = gitDir.appendingPathComponent("HEAD", isDirectory: false)
        let configURL = gitDir.appendingPathComponent("config", isDirectory: false)
        let objectsURL = gitDir.appendingPathComponent("objects", isDirectory: true)

        if ProjectLayout.isSymbolicLink(gitDir) || !ProjectLayout.isDirectory(gitDir) {
            blocking.append("项目中的 .git 不是有效的本地目录")
        }
        if ProjectLayout.isSymbolicLink(headURL) || !ProjectLayout.isRegularSingleLinkFile(headURL, maxBytes: 4096) {
            blocking.append(".git/HEAD 缺失、损坏或为链接文件")
        }
        if ProjectLayout.isSymbolicLink(objectsURL) || !ProjectLayout.isDirectory(objectsURL) {
            blocking.append(".git/objects 目录缺失或为符号链接")
        }
        if ProjectLayout.isSymbolicLink(configURL) || !ProjectLayout.isRegularSingleLinkFile(configURL, maxBytes: 1 << 20) {
            blocking.append(".git/config 缺失、过大或为链接文件")
        }
        if ProjectLayout.entryExists(gitDir.appendingPathComponent("commondir", isDirectory: false)) {
            blocking.append(".git 目录包含 commondir，疑似异常工作树结构，拒绝迁移")
        }

        // Check active merge/rebase/lock states in main `.git`
        for stateFile in activeGitStateEntries {
            let entry = gitDir.appendingPathComponent(stateFile)
            if ProjectLayout.entryExists(entry) {
                blocking.append("检测到未完成的 Git 操作或锁文件（.git/\(stateFile)），请先完成或中止后再迁移")
            }
        }

        // Inspect config for bare=true or external core.worktree
        if let configText = ProjectLayout.readSmallUTF8File(configURL, maxBytes: 1 << 20) {
            if configText.lowercased().range(of: #"(?m)^\s*bare\s*=\s*true\s*$"#, options: .regularExpression) != nil {
                blocking.append("不支持迁移裸仓库（bare = true）")
            }
            if let customWorktree = ProjectLayout.readCoreWorktree(from: configText) {
                let resolvedWT: URL
                if customWorktree.hasPrefix("/") {
                    resolvedWT = URL(fileURLWithPath: customWorktree, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
                } else {
                    resolvedWT = gitDir.appendingPathComponent(customWorktree, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
                }
                if resolvedWT.path != projectURL.path {
                    blocking.append("检测到自定义 core.worktree（\(customWorktree)），为避免破坏外部工作区已阻止迁移")
                }
            }
        }

        // Inspect linked worktrees in `.git/worktrees/*`
        let worktreesDir = gitDir.appendingPathComponent("worktrees", isDirectory: true)
        if ProjectLayout.entryExists(worktreesDir) {
            if ProjectLayout.isSymbolicLink(worktreesDir) || !ProjectLayout.isDirectory(worktreesDir) {
                blocking.append(".git/worktrees 不是有效本地目录")
            } else if let adminNames = try? fm.contentsOfDirectory(atPath: worktreesDir.path).sorted() {
                for adminName in adminNames where !adminName.hasPrefix(".") {
                    let info = inspectLinkedWorktree(
                        adminName: adminName,
                        worktreesDir: worktreesDir,
                        mainProjectURL: projectURL,
                        projectsRoot: canonicalRoot
                    )
                    linkedWorktrees.append(info)
                    if !info.isHealthy, let issue = info.issue {
                        blocking.append(issue)
                    }
                }
            } else {
                blocking.append("无法读取 .git/worktrees 目录内容")
            }
        }

        // Check active Bot work for main project or any linked worktree
        if let botStore, let bots = try? botStore.bots() {
            let affectedFolders = Set([projectID] + linkedWorktrees.map(\.folderName))
            for bot in bots {
                if let binding = try? BotWorkspace.loadBinding(botID: bot.id, store: botStore),
                   affectedFolders.contains(binding.folderID),
                   (try? BotWorkspace.hasActiveWork(botID: bot.id, store: botStore)) == true {
                    blocking.append("绑定到此项目或其工作树的 Bot「\(bot.name)」有正在执行的任务，请等待完成后再迁移")
                }
            }
        }

        // Collect helpful non-blocking notices
        let topEntries = (try? fm.contentsOfDirectory(atPath: projectURL.path)) ?? []
        let hasLegacyBuilds = topEntries.contains { $0.hasPrefix("NativeBuild-") }
        if hasLegacyBuilds {
            warnings.append("检测到旧构建目录（NativeBuild-*），迁移后将原样保留在 main/ 中并继续可访问；新构建将输出至 Builds/ 与 IPA/。")
        }
        let reservedNames = Set([
            ProjectLayout.containerGitName.lowercased(),
            ProjectLayout.containerMainName.lowercased(),
            ProjectLayout.containerBuildsName.lowercased(),
            ProjectLayout.containerIPAName.lowercased()
        ])
        let overlappingNames = topEntries.filter { reservedNames.contains($0.lowercased()) }.sorted()
        if !overlappingNames.isEmpty {
            warnings.append("原仓库根目录包含同名文件/目录（\(overlappingNames.joined(separator: "、"))），迁移后将完整保留在 main/ 内，不会与外层容器目录冲突。")
        }

        let headInfo = ProjectLayout.readMainHead(gitDir: gitDir)
        let canMigrate = blocking.isEmpty
        let summary: String
        if canMigrate {
            let wtText = linkedWorktrees.isEmpty ? "无链接工作树" : "含 \(linkedWorktrees.count) 个可同步更新的链接工作树"
            let branchText = headInfo.branch ?? (headInfo.detached ? "分离 HEAD" : "未知分支")
            summary = "预检通过：可将「\(projectID)」（\(branchText)，\(wtText)）安全迁移为 git / main / Builds / IPA 容器结构；迁移前会创建隔离备份并在失败时自动回滚。"
        } else {
            summary = blocking.joined(separator: "；")
        }

        return Preflight(
            projectID: projectID,
            currentLayout: .legacyGit,
            canMigrate: canMigrate,
            blockingReasons: blocking,
            warnings: warnings,
            linkedWorktrees: linkedWorktrees,
            currentBranch: headInfo.branch,
            hasLegacyNativeBuilds: hasLegacyBuilds,
            summary: summary
        )
    }

    // MARK: - Safe Migration with Backup, Verification & Rollback

    @discardableResult
    static func migrate(
        projectID rawID: String,
        in store: ProjectStore,
        botStore: BotStore? = .shared,
        signingStore: ProjectSigningStore? = .shared,
        hooks: Hooks = Hooks()
    ) throws -> Result {
        try ParallelWorkspace.serialized {
            try migrateLocked(
                projectID: rawID,
                in: store,
                botStore: botStore,
                signingStore: signingStore,
                hooks: hooks
            )
        }
    }

    private static func migrateLocked(
        projectID rawID: String,
        in store: ProjectStore,
        botStore: BotStore?,
        signingStore: ProjectSigningStore?,
        hooks: Hooks
    ) throws -> Result {
        let check = preflight(projectID: rawID, in: store, botStore: botStore)
        guard check.canMigrate else {
            throw Failure("无法安全迁移「\(check.projectID)」（已保留原旧布局）：\(check.summary)")
        }

        let projectID = check.projectID
        let canonicalRoot = store.root.standardizedFileURL.resolvingSymlinksInPath()
        let legacyURL = canonicalRoot.appendingPathComponent(projectID, isDirectory: true)
        let legacyGitURL = legacyURL.appendingPathComponent(".git", isDirectory: true)

        // Snapshot pre-migration integrity baseline before touching disk.
        let originalHeadData = try Data(contentsOf: legacyGitURL.appendingPathComponent("HEAD"))
        let indexURL = legacyGitURL.appendingPathComponent("index")
        let originalIndexData = ProjectLayout.entryExists(indexURL) ? try Data(contentsOf: indexURL) : nil
        let originalWorktreeEntries = Set(
            try fm.contentsOfDirectory(atPath: legacyURL.path).filter { $0 != ".git" }
        )

        var originalLinkedGitfiles = [String: Data]()
        var originalAdminPointers = [String: (commondir: Data, gitdir: Data)]()
        for wt in check.linkedWorktrees {
            originalLinkedGitfiles[wt.folderName] = try Data(contentsOf: wt.worktreeURL.appendingPathComponent(".git"))
            originalAdminPointers[wt.adminName] = (
                commondir: try Data(contentsOf: wt.adminURL.appendingPathComponent("commondir")),
                gitdir: try Data(contentsOf: wt.adminURL.appendingPathComponent("gitdir"))
            )
        }

        // Snapshot Bot bindings & signing config for rollback.
        let affectedFolders = Set([projectID] + check.linkedWorktrees.map(\.folderName))
        var originalBotBindings = [String: BotProjectBinding]()
        if let botStore, let bots = try? botStore.bots() {
            for bot in bots {
                if let binding = try? BotWorkspace.loadBinding(botID: bot.id, store: botStore),
                   affectedFolders.contains(binding.folderID) {
                    originalBotBindings[bot.id] = binding
                }
            }
        }
        let stableKey = ProjectLayout.stableSigningKey(for: legacyURL)
        let legacyPathKey = legacyURL.path
        let hadStableSigningBefore = signingStore?.hasExplicitConfig(projectKey: stableKey) ?? false
        let existingLegacySigning = signingStore?.explicitConfig(projectKey: legacyPathKey)

        // Step 1: Create complete isolated backup outside `Documents/项目/`.
        let backupRoot = fm.temporaryDirectory
            .standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent("SaugerMigrateBackup-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: backupRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let backupLegacyURL = backupRoot.appendingPathComponent("legacy-project", isDirectory: true)
        do {
            try fm.copyItem(at: legacyURL, to: backupLegacyURL)
        } catch {
            try? fm.removeItem(at: backupRoot)
            throw Failure("创建迁移前隔离备份失败，原项目未作任何改动：\(error.localizedDescription)")
        }

        // Step 2: Same-volume hidden staging directory under `Documents/项目/`.
        let stageURL = canonicalRoot.appendingPathComponent(".sauger-migrate-stage-" + UUID().uuidString, isDirectory: true)
        let stageGitURL = stageURL.appendingPathComponent(ProjectLayout.containerGitName, isDirectory: true)
        let stageMainURL = stageURL.appendingPathComponent(ProjectLayout.containerMainName, isDirectory: true)
        let stageBuildsURL = stageURL.appendingPathComponent(ProjectLayout.containerBuildsName, isDirectory: true)
        let stageIPAURL = stageURL.appendingPathComponent(ProjectLayout.containerIPAName, isDirectory: true)

        var movedGitToStage = false
        var movedLegacyToStageMain = false
        var swappedStageToFinal = false
        var modifiedLinkedFolders = [String]()
        var modifiedBotBindings = false
        var wroteStableSigning = false

        func performRollback() {
            // 1. Restore linked worktree `.git` files first (preserving inode when possible).
            for folder in modifiedLinkedFolders {
                if let originalBytes = originalLinkedGitfiles[folder] {
                    let wtGitFile = canonicalRoot
                        .appendingPathComponent(folder, isDirectory: true)
                        .appendingPathComponent(".git", isDirectory: false)
                    try? Self.writeInPlacePreservingInode(originalBytes, to: wtGitFile)
                }
            }

            // 2. Restore Bot bindings & signing config if mutated.
            if modifiedBotBindings, let botStore {
                for (botID, binding) in originalBotBindings {
                    try? BotWorkspace.restoreBindingForMigration(botID: botID, binding: binding, store: botStore)
                }
            }
            if wroteStableSigning, !hadStableSigningBefore, let signingStore {
                try? signingStore.remove(projectKey: stableKey)
            }

            // 3. Fast in-place reversal preserving original inode whenever possible.
            var restored = false
            let activeContainer = swappedStageToFinal ? legacyURL : stageURL
            let activeMain = activeContainer.appendingPathComponent(ProjectLayout.containerMainName, isDirectory: true)
            let activeGit = activeContainer.appendingPathComponent(ProjectLayout.containerGitName, isDirectory: true)

            if movedLegacyToStageMain && movedGitToStage &&
               ProjectLayout.isDirectory(activeMain) && ProjectLayout.isDirectory(activeGit) {
                let restoreTemp = canonicalRoot.appendingPathComponent(".sauger-migrate-restore-" + UUID().uuidString, isDirectory: true)
                do {
                    // Restore linked worktrees' admin `commondir` & `gitdir` files.
                    for (adminName, orig) in originalAdminPointers {
                        let adminDir = activeGit
                            .appendingPathComponent("worktrees", isDirectory: true)
                            .appendingPathComponent(adminName, isDirectory: true)
                        if ProjectLayout.isDirectory(adminDir) {
                            try orig.commondir.write(to: adminDir.appendingPathComponent("commondir"), options: .atomic)
                            try orig.gitdir.write(to: adminDir.appendingPathComponent("gitdir"), options: .atomic)
                        }
                    }
                    // Restore original config from backup in case `core.worktree` was edited.
                    let backupConfig = backupLegacyURL.appendingPathComponent(".git/config")
                    if ProjectLayout.entryExists(backupConfig) {
                        let origConfig = try Data(contentsOf: backupConfig)
                        try origConfig.write(to: activeGit.appendingPathComponent("config"), options: .atomic)
                    }
                    let pointerFile = activeMain.appendingPathComponent(".git", isDirectory: false)
                    if ProjectLayout.entryExists(pointerFile) {
                        try fm.removeItem(at: pointerFile)
                    }
                    try fm.moveItem(at: activeMain, to: restoreTemp)
                    try fm.moveItem(at: activeGit, to: restoreTemp.appendingPathComponent(".git", isDirectory: true))
                    try? fm.removeItem(at: activeContainer)
                    if ProjectLayout.entryExists(legacyURL) {
                        try? fm.removeItem(at: legacyURL)
                    }
                    try fm.moveItem(at: restoreTemp, to: legacyURL)
                    restored = ProjectLayout.inspectContainer(legacyURL).layout == .legacyGit
                } catch {
                    try? fm.removeItem(at: restoreTemp)
                    restored = false
                }
            } else if movedGitToStage && !movedLegacyToStageMain && ProjectLayout.isDirectory(stageGitURL) && ProjectLayout.isDirectory(legacyURL) {
                let targetGit = legacyURL.appendingPathComponent(".git", isDirectory: true)
                if !ProjectLayout.entryExists(targetGit) {
                    try? fm.moveItem(at: stageGitURL, to: targetGit)
                }
                restored = ProjectLayout.inspectContainer(legacyURL).layout == .legacyGit
            }

            // 4. Fallback: full restore from isolated backup if fast reversal did not complete.
            if !restored {
                if ProjectLayout.entryExists(legacyURL) {
                    try? fm.removeItem(at: legacyURL)
                }
                if (try? fm.copyItem(at: backupLegacyURL, to: legacyURL)) != nil {
                    restored = ProjectLayout.inspectContainer(legacyURL).layout == .legacyGit
                }
            }

            try? fm.removeItem(at: stageURL)
            if restored {
                try? fm.removeItem(at: backupRoot)
            }
        }

        do {
            try fm.createDirectory(at: stageURL, withIntermediateDirectories: false)
            try fm.createDirectory(at: stageBuildsURL, withIntermediateDirectories: false)
            try fm.createDirectory(at: stageIPAURL, withIntermediateDirectories: false)

            // Move `.git` -> `stage/git`
            try fm.moveItem(at: legacyGitURL, to: stageGitURL)
            movedGitToStage = true

            // Strip any redundant `core.worktree` so relative `main/.git -> ../git` resolves workdir cleanly.
            let stageConfigURL = stageGitURL.appendingPathComponent("config", isDirectory: false)
            if let configText = ProjectLayout.readSmallUTF8File(stageConfigURL, maxBytes: 1 << 20),
               ProjectLayout.readCoreWorktree(from: configText) != nil {
                let cleaned = ProjectLayout.stripCoreWorktree(from: configText)
                try Data(cleaned.utf8).write(to: stageConfigURL, options: .atomic)
            }

            // Move `<legacy>` itself -> `stage/main` (preserves original directory inode!)
            try fm.moveItem(at: legacyURL, to: stageMainURL)
            movedLegacyToStageMain = true

            // Write exact relative gitdir pointer in `stage/main/.git`
            try Data(ProjectLayout.containerGitPointer.utf8).write(
                to: stageMainURL.appendingPathComponent(".git", isDirectory: false),
                options: .atomic
            )

            try hooks.injectFailure?(.afterStageAssembly)

            // Update every verified sibling linked worktree to use relative pointers.
            var updatedWorktreeNames = [String]()
            for wt in check.linkedWorktrees {
                let stagedAdmin = stageGitURL
                    .appendingPathComponent("worktrees", isDirectory: true)
                    .appendingPathComponent(wt.adminName, isDirectory: true)
                guard ProjectLayout.isDirectory(stagedAdmin) else {
                    throw Failure("迁移过程中工作树元数据缺失：\(wt.adminName)")
                }
                let relCommon = "../..\n"
                let relGitdir = "../../../../\(wt.folderName)/.git\n"
                let relWorktreeGitFile = "gitdir: ../\(projectID)/\(ProjectLayout.containerGitName)/worktrees/\(wt.adminName)\n"
                try Data(relCommon.utf8).write(to: stagedAdmin.appendingPathComponent("commondir"), options: .atomic)
                try Data(relGitdir.utf8).write(to: stagedAdmin.appendingPathComponent("gitdir"), options: .atomic)
                let wtGitFile = wt.worktreeURL.appendingPathComponent(".git", isDirectory: false)
                try Self.writeInPlacePreservingInode(Data(relWorktreeGitFile.utf8), to: wtGitFile)
                modifiedLinkedFolders.append(wt.folderName)
                updatedWorktreeNames.append(wt.folderName)
            }

            try hooks.injectFailure?(.duringWorktreeRewrite)

            // Atomically publish container into `Documents/项目/<projectID>`.
            try fm.moveItem(at: stageURL, to: legacyURL)
            swappedStageToFinal = true

            try hooks.injectFailure?(.afterSwapBeforeVerification)

            // Step 3: Post-migration integrity verification.
            let finalDesc = ProjectLayout.inspectContainer(legacyURL)
            guard finalDesc.layout == .containerGit,
                  let finalGitDir = finalDesc.gitDirURL,
                  let finalBuildsDir = finalDesc.buildsURL,
                  let finalIPADir = finalDesc.ipaURL else {
                throw Failure("迁移后容器结构校验未通过")
            }

            // Verify HEAD, index, and working-tree files preserved intact.
            let migratedHead = try Data(contentsOf: finalGitDir.appendingPathComponent("HEAD"))
            guard migratedHead == originalHeadData else {
                throw Failure("迁移后 HEAD 内容校验不一致")
            }
            if let originalIndexData {
                let migratedIndex = try Data(contentsOf: finalGitDir.appendingPathComponent("index"))
                guard migratedIndex == originalIndexData else {
                    throw Failure("迁移后 Git 暂存区索引校验不一致")
                }
            }
            let migratedEntries = Set(
                try fm.contentsOfDirectory(atPath: finalDesc.worktreeURL.path).filter { $0 != ".git" }
            )
            guard migratedEntries == originalWorktreeEntries else {
                throw Failure("迁移后工作区文件清单与迁移前不一致")
            }

            // Verify all linked worktrees resolve cleanly back to `<container>/git/worktrees/<admin>`.
            for wt in check.linkedWorktrees {
                let verifiedAdmin = try GitWorktrees.verifyMetadata(wt.worktreeURL) { repo, _ in
                    guard repo.standardizedFileURL.resolvingSymlinksInPath().path ==
                          finalDesc.worktreeURL.standardizedFileURL.resolvingSymlinksInPath().path else {
                        return []
                    }
                    return [GitWorktrees.Entry(
                        name: wt.adminName,
                        folderName: wt.folderName,
                        branch: nil,
                        detached: false,
                        headSHA: nil,
                        locked: false,
                        valid: true,
                        appCreated: true,
                        isSiblingProject: true,
                        clean: nil,
                        url: wt.worktreeURL
                    )]
                }
                let expectedAdmin = finalGitDir
                    .appendingPathComponent("worktrees", isDirectory: true)
                    .appendingPathComponent(wt.adminName, isDirectory: true)
                    .standardizedFileURL.resolvingSymlinksInPath()
                guard verifiedAdmin.standardizedFileURL.resolvingSymlinksInPath().path == expectedAdmin.path else {
                    throw Failure("迁移后工作树「\(wt.folderName)」元数据指向校验失败")
                }
            }

            // Native Git / custom verification hook.
            if let verifyHook = hooks.verifyGitRepository {
                try verifyHook(finalDesc.worktreeURL, canonicalRoot)
            } else {
                #if SAUGER_NATIVE_GIT
                _ = try RepositoryReport.action(finalDesc.worktreeURL, "status")
                _ = try RepositoryReport.action(finalDesc.worktreeURL, "branch")
                if !check.linkedWorktrees.isEmpty {
                    let listed = try GitWorktrees.list(repository: finalDesc.worktreeURL, projectsRoot: canonicalRoot)
                    for wt in check.linkedWorktrees {
                        guard listed.contains(where: { $0.name == wt.adminName && $0.valid && $0.folderName == wt.folderName }) else {
                            throw Failure("libgit2 校验迁移后的工作树「\(wt.folderName)」未通过")
                        }
                    }
                }
                #endif
            }

            // Step 4: Preserve Bot bindings & per-project signing config.
            var updatedBots = 0
            if let botStore, !originalBotBindings.isEmpty {
                updatedBots = try BotWorkspace.refreshBindingsAfterMigration(
                    botIDs: Array(originalBotBindings.keys),
                    projectStore: store,
                    store: botStore
                )
                modifiedBotBindings = true
            }

            var signingPreserved = false
            if let signingStore, !hadStableSigningBefore, let legacyConfig = existingLegacySigning {
                var migratedConfig = ProjectSigningConfig(
                    projectKey: stableKey,
                    autoSignEnabled: legacyConfig.autoSignEnabled,
                    selectedProfileID: legacyConfig.selectedProfileID,
                    bundleIdentifierOverride: legacyConfig.bundleIdentifierOverride,
                    targetDeviceUDID: legacyConfig.targetDeviceUDID,
                    requestedEntitlements: legacyConfig.requestedEntitlements,
                    updatedAt: legacyConfig.updatedAt
                )
                migratedConfig.automaticProfileID = legacyConfig.automaticProfileID
                migratedConfig.automaticBundleID = legacyConfig.automaticBundleID
                migratedConfig.useProjectBundleID = legacyConfig.useProjectBundleID
                try signingStore.save(migratedConfig)
                wroteStableSigning = true
                signingPreserved = true
            } else if hadStableSigningBefore {
                signingPreserved = true
            }

            try hooks.injectFailure?(.duringMetadataUpdate)

            // Migration completely succeeded & verified -> remove temporary backup.
            try? fm.removeItem(at: backupRoot)

            let wtSummary = updatedWorktreeNames.isEmpty
                ? "无链接工作树"
                : "已同步更新 \(updatedWorktreeNames.count) 个链接工作树（\(updatedWorktreeNames.joined(separator: "、"))）"
            let botSummary = updatedBots > 0 ? "，已保持 \(updatedBots) 个 Bot 绑定" : ""
            let report = "已安全迁移「\(projectID)」至新容器布局（git / main / Builds / IPA），完整保留历史、分支、远端、索引、未提交/未跟踪文件与会话记录（\(wtSummary)\(botSummary)）。"

            return Result(
                projectID: projectID,
                containerURL: finalDesc.containerURL,
                worktreeURL: finalDesc.worktreeURL,
                gitDirURL: finalGitDir,
                buildsURL: finalBuildsDir,
                ipaURL: finalIPADir,
                updatedWorktrees: updatedWorktreeNames,
                updatedBotBindings: updatedBots,
                signingPreserved: signingPreserved,
                report: report
            )
        } catch {
            performRollback()
            throw Failure("安全迁移失败，已自动回滚并保留原旧布局：\(error.localizedDescription)")
        }
    }

    // MARK: - Linked Worktree Preflight Inspector

    private static func inspectLinkedWorktree(
        adminName: String,
        worktreesDir: URL,
        mainProjectURL: URL,
        projectsRoot: URL
    ) -> LinkedWorktreeInfo {
        let adminURL = worktreesDir.appendingPathComponent(adminName, isDirectory: true)
        func broken(_ reason: String, folder: String = adminName, wtURL: URL? = nil) -> LinkedWorktreeInfo {
            LinkedWorktreeInfo(
                adminName: adminName,
                folderName: folder,
                worktreeURL: wtURL ?? projectsRoot.appendingPathComponent(folder, isDirectory: true),
                adminURL: adminURL,
                isHealthy: false,
                issue: reason
            )
        }

        guard (try? GitWorktrees.validateAdminName(adminName)) != nil else {
            return broken("链接工作树记录名「\(adminName)」无效，无法安全迁移")
        }
        guard !ProjectLayout.isSymbolicLink(adminURL), ProjectLayout.isDirectory(adminURL) else {
            return broken("工作树元数据 .git/worktrees/\(adminName) 不可用或为符号链接")
        }
        if ProjectLayout.entryExists(adminURL.appendingPathComponent("locked", isDirectory: false)) {
            return broken("工作树记录「\(adminName)」已锁定，请先解锁后再迁移")
        }
        for stateFile in activeGitStateEntries {
            if ProjectLayout.entryExists(adminURL.appendingPathComponent(stateFile)) {
                return broken("工作树「\(adminName)」有未完成的 Git 操作或锁文件（\(stateFile)），请先完成或中止后再迁移")
            }
        }
        guard ProjectLayout.isRegularSingleLinkFile(adminURL.appendingPathComponent("HEAD"), maxBytes: 4096),
              let gitdirRaw = ProjectLayout.readSmallUTF8File(adminURL.appendingPathComponent("gitdir"), maxBytes: 4096),
              let commondirRaw = ProjectLayout.readSmallUTF8File(adminURL.appendingPathComponent("commondir"), maxBytes: 4096) else {
            return broken("工作树「\(adminName)」缺少有效的 HEAD、gitdir 或 commondir 文件")
        }

        let cleanCommon = ProjectLayout.stripTrailingNewlines(commondirRaw)
        let resolvedCommon = resolvePointer(cleanCommon, relativeTo: adminURL)
        let expectedCommon = mainProjectURL.appendingPathComponent(".git", isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        guard resolvedCommon.path == expectedCommon.path else {
            return broken("工作树「\(adminName)」的 commondir 未指向当前主仓库，拒绝迁移")
        }

        let cleanGitdir = ProjectLayout.stripTrailingNewlines(gitdirRaw)
        let resolvedGitFile = resolvePointer(cleanGitdir, relativeTo: adminURL)
        guard resolvedGitFile.lastPathComponent == ".git" else {
            return broken("工作树「\(adminName)」的 gitdir 未指向 .git 文件")
        }
        let wtURL = resolvedGitFile.deletingLastPathComponent()
        let folderName = wtURL.lastPathComponent
        guard (try? GitWorktrees.validateFolderName(folderName)) != nil else {
            return broken("工作树「\(adminName)」的目录名「\(folderName)」无效", folder: folderName, wtURL: wtURL)
        }
        let wtParent = wtURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        guard wtParent.path == projectsRoot.path else {
            return broken("工作树「\(folderName)」不在应用“项目”同级目录下（属于外部或嵌套路径），无法安全迁移", folder: folderName, wtURL: wtURL)
        }
        guard wtURL.path != mainProjectURL.path else {
            return broken("工作树「\(folderName)」与主仓库目录冲突", folder: folderName, wtURL: wtURL)
        }
        guard ProjectLayout.entryExists(wtURL), !ProjectLayout.isSymbolicLink(wtURL), ProjectLayout.isDirectory(wtURL) else {
            return broken("工作树目录「\(folderName)」不存在或为符号链接，请先修复或清理后再迁移", folder: folderName, wtURL: wtURL)
        }
        let wtGitFile = wtURL.appendingPathComponent(".git", isDirectory: false)
        guard let wtGitText = ProjectLayout.readSmallUTF8File(wtGitFile, maxBytes: 4096) else {
            return broken("工作树「\(folderName)」缺少有效的 .git 指针文件", folder: folderName, wtURL: wtURL)
        }
        let trimmedPtr = ProjectLayout.stripTrailingNewlines(wtGitText)
        guard trimmedPtr.hasPrefix("gitdir: ") else {
            return broken("工作树「\(folderName)」的 .git 文件格式无效", folder: folderName, wtURL: wtURL)
        }
        let targetAdmin = resolvePointer(String(trimmedPtr.dropFirst(8)), relativeTo: wtURL)
        guard targetAdmin.path == adminURL.standardizedFileURL.resolvingSymlinksInPath().path else {
            return broken("工作树「\(folderName)」的 .git 指针未回指当前主仓库记录「\(adminName)」", folder: folderName, wtURL: wtURL)
        }

        return LinkedWorktreeInfo(
            adminName: adminName,
            folderName: folderName,
            worktreeURL: wtURL,
            adminURL: adminURL,
            isHealthy: true,
            issue: nil
        )
    }

    private static func writeInPlacePreservingInode(_ data: Data, to url: URL) throws {
        guard !ProjectLayout.isSymbolicLink(url) else {
            throw Failure("拒绝写入符号链接文件：\(url.lastPathComponent)")
        }
        if ProjectLayout.isRegularSingleLinkFile(url, maxBytes: 4096) {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            return
        }
        try data.write(to: url, options: .atomic)
    }

    private static func resolvePointer(_ raw: String, relativeTo baseDir: URL) -> URL {
        var clean = raw
        while clean.count > 1 && clean.hasSuffix("/") { clean.removeLast() }
        if clean.hasPrefix("/") {
            return URL(fileURLWithPath: clean).standardizedFileURL.resolvingSymlinksInPath()
        }
        #if os(Windows)
        if clean.count >= 3,
           let first = clean.first, first.isASCII && first.isLetter,
           clean[clean.index(after: clean.startIndex)] == ":",
           clean[clean.index(clean.startIndex, offsetBy: 2)] == "/" {
            return URL(fileURLWithPath: clean).standardizedFileURL.resolvingSymlinksInPath()
        }
        #endif
        return baseDir.appendingPathComponent(clean).standardizedFileURL.resolvingSymlinksInPath()
    }
}
