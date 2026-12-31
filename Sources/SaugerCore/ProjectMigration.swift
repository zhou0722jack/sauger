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
/// 6. Journalled rollback, with identity checks and explicit recovery diagnostics.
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
        let backupURL: URL
        let report: String
    }

    enum FailureStage: String, Sendable {
        case afterBackupCopy, beforeFirstMove, afterGitMove, afterMainMove
        case afterOriginalParked, afterLinkedRewrite, afterBotWrite
        case beforeRollback, afterUnpublish, afterReplacementParked, afterGitRestored
        case afterStageAssembly
        case duringWorktreeRewrite
        case afterSwapBeforeVerification
        case duringMetadataUpdate
    }

    /// Test-only signal simulating process exit without executing the catch-path rollback.
    struct Interrupted: Error {}

    struct Hooks: Sendable {
        var availableBytes: (@Sendable () throws -> UInt64)? = nil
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

        do {
            if let tx = try pendingTransactions(root: canonicalRoot).first(where: { $0.record.folders.contains(projectID) }) {
                return blocked(.plainFolder, ["项目有待恢复的迁移，请先恢复：\(tx.directory.path)"])
            }
        } catch { return blocked(.plainFolder, [error.localizedDescription]) }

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

        let index = gitDir.appendingPathComponent("index")
        if ProjectLayout.entryExists(index), !ProjectLayout.isRegularSingleLinkFile(index, maxBytes: Int.max) {
            blocking.append(".git/index 不可用或为链接文件")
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
        } else {
            blocking.append("无法解析 .git/config")
        }

        // Inspect linked worktrees in `.git/worktrees/*`
        let worktreesDir = gitDir.appendingPathComponent("worktrees", isDirectory: true)
        if ProjectLayout.entryExists(worktreesDir) {
            if ProjectLayout.isSymbolicLink(worktreesDir) || !ProjectLayout.isDirectory(worktreesDir) {
                blocking.append(".git/worktrees 不是有效本地目录")
            } else if let adminNames = try? fm.contentsOfDirectory(atPath: worktreesDir.path).sorted() {
                for adminName in adminNames {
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
        do {
            _ = try affectedBots([projectID] + linkedWorktrees.filter(\.isHealthy).map(\.folderName),
                                 root: canonicalRoot, store: botStore)
        } catch { blocking.append(error.localizedDescription) }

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
            summary = "预检通过：可将「\(projectID)」（\(branchText)，\(wtText)）安全迁移为 git / main / Builds / IPA 容器结构；迁移前会保留隔离备份，失败时将尝试自动回滚。"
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
            throw Failure("无法安全迁移「\(check.projectID)」：\(check.summary)")
        }

        let projectID = check.projectID
        let canonicalRoot = store.root.standardizedFileURL.resolvingSymlinksInPath()
        let legacyURL = canonicalRoot.appendingPathComponent(projectID, isDirectory: true)
        let legacyGitURL = legacyURL.appendingPathComponent(".git", isDirectory: true)

        let tx = try Transaction.prepare(check, store: store, botStore: botStore, signingStore: signingStore, hooks: hooks)
        let stageGit = tx.stage.appendingPathComponent(ProjectLayout.containerGitName)
        let stageMain = tx.stage.appendingPathComponent(ProjectLayout.containerMainName)
        var moved = false
        do {
            try hooks.injectFailure?(.beforeFirstMove)
            try tx.validate()
            try tx.require(tx.stage, tx.record.stageID)
            try tx.require(legacyURL, tx.record.mainID)
            try tx.require(legacyGitURL, tx.record.gitID)
            try Backup.move(legacyGitURL, stageGit)
            moved = true
            try hooks.injectFailure?(.afterGitMove)

            try tx.require(tx.stage, tx.record.stageID)
            try tx.require(stageGit, tx.record.gitID)
            try tx.require(legacyURL, tx.record.mainID)
            try Backup.move(legacyURL, stageMain)
            try hooks.injectFailure?(.afterMainMove)
            for index in tx.record.changes.indices {
                try tx.install(index, hooks: hooks)
                if index == 0 { try hooks.injectFailure?(.afterStageAssembly) }
            }
            let updatedWorktreeNames = check.linkedWorktrees.map(\.folderName)
            try hooks.injectFailure?(.duringWorktreeRewrite)
            try tx.require(tx.stage, tx.record.stageID)
            try tx.require(stageMain, tx.record.mainID)
            try tx.require(stageGit, tx.record.gitID)
            try Backup.move(tx.stage, legacyURL)
            try hooks.injectFailure?(.afterSwapBeforeVerification)
            try tx.verifyPublished()

            // Step 3: Post-migration integrity verification.
            let finalDesc = ProjectLayout.inspectContainer(legacyURL)
            guard finalDesc.layout == .containerGit,
                  let finalGitDir = finalDesc.gitDirURL,
                  let finalBuildsDir = finalDesc.buildsURL,
                  let finalIPADir = finalDesc.ipaURL else {
                throw Failure("迁移后容器结构校验未通过")
            }

            // Verify HEAD, index, and working-tree files preserved intact.
            let backupGit = tx.backup.appendingPathComponent(".git")
            try Backup.compare(backupGit.appendingPathComponent("HEAD"), finalGitDir.appendingPathComponent("HEAD"))
            if ProjectLayout.entryExists(backupGit.appendingPathComponent("index")) {
                try Backup.compare(backupGit.appendingPathComponent("index"), finalGitDir.appendingPathComponent("index"))
            }
            let migratedEntries = try fm.contentsOfDirectory(atPath: finalDesc.worktreeURL.path).sorted()
            guard try migratedEntries == fm.contentsOfDirectory(atPath: tx.backup.path).sorted() else {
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
            try tx.verifyPublished()
            try tx.updateMetadata(botStore: botStore, signingStore: signingStore, hooks: hooks)
            try hooks.injectFailure?(.duringMetadataUpdate)
            try tx.verifyPublished()
            try tx.finish("committed")
            let updatedBots = tx.record.bots.count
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
                signingPreserved: tx.record.signing != nil,
                backupURL: tx.directory,
                report: report
            )
        } catch is Interrupted {
            throw Interrupted()
        } catch {
            let reason = error.localizedDescription
            do {
                if moved {
                    try tx.rollback(botStore: botStore, signingStore: signingStore, hooks: hooks)
                } else {
                    // Never mutate the project or sibling worktrees before our first successful rename.
                    try tx.finish("not-started")
                }
            } catch {
                let issue = RecoveryIssue(folders: tx.record.folders, directory: tx.directory, reason: error.localizedDescription)
                throw Failure("迁移失败：\(reason)。\(issue.message)")
            }
            let status = moved ? "已自动回滚并校验旧布局" : "移动前中止，未改动原仓库"
            throw Failure("迁移失败，\(status)：\(reason)。备份：\(tx.directory.path)")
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
