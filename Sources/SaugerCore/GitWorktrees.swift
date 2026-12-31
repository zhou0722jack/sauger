import Foundation
#if canImport(DeviceShell)
import DeviceShell
#endif

/// Native linked Git worktrees backed by bundled libgit2 (no subprocess).
/// Only sibling directories directly under ProjectStore.root are created or
/// removed, and cleanup only touches clean, unlocked, app-created worktrees
/// without force deletion or branch deletion.
enum GitWorktrees {
    struct Entry: Equatable, Sendable {
        let name: String
        let folderName: String?
        let branch: String?
        let detached: Bool
        let headSHA: String?
        let locked: Bool
        let valid: Bool
        let appCreated: Bool
        let isSiblingProject: Bool
        let clean: Bool?
        /// Populated for Swift callers only when the entry is a verified sibling project.
        /// Never included in model-facing tool output.
        let url: URL?

        var canSafelyRemove: Bool {
            appCreated && isSiblingProject && !locked && valid && clean == true &&
                folderName != nil && url != nil
        }

        func modelObject() -> Object {
            var item: Object = [
                "name": name,
                "detached": detached,
                "locked": locked,
                "valid": valid,
                "app_created": appCreated,
                "is_sibling": isSiblingProject,
                "can_safely_remove": canSafelyRemove
            ]
            if let folderName { item["folder_name"] = folderName }
            if let branch { item["branch"] = branch }
            if let headSHA { item["head_sha"] = headSHA }
            if let clean { item["clean"] = clean }
            return item
        }
    }

    struct Created: Equatable, Sendable {
        let name: String
        let folderName: String
        let branch: String?
        let detached: Bool
        let baseSHA: String
        let url: URL

        init(name: String, folderName: String, branch: String?, detached: Bool = false,
             baseSHA: String, url: URL) {
            self.name = name
            self.folderName = folderName
            self.branch = branch
            self.detached = detached
            self.baseSHA = baseSHA
            self.url = url
        }

        func modelObject(currentProject: String? = nil) -> Object {
            var item: Object = [
                "operation": "create",
                "name": name,
                "folder_name": folderName,
                "detached": detached,
                "base_sha": baseSHA
            ]
            if let branch { item["branch"] = branch }
            if let currentProject { item["current_project"] = currentProject }
            return item
        }
    }

    struct Removed: Equatable, Sendable {
        let name: String
        let folderName: String
        let branchRetained: Bool

        func modelObject(currentProject: String? = nil) -> Object {
            var item: Object = [
                "operation": "remove",
                "name": name,
                "folder_name": folderName,
                "branch_retained": branchRetained
            ]
            if let currentProject { item["current_project"] = currentProject }
            return item
        }
    }

    struct Operations {
        var list: (URL, URL) throws -> [Entry] = { repo, projectsRoot in
            try GitWorktrees.list(repository: repo, projectsRoot: projectsRoot)
        }
        var baseOID: (URL, URL, String?) throws -> String = { repo, projectsRoot, baseSpec in
            try GitWorktrees.baseOID(repository: repo, projectsRoot: projectsRoot, baseSpec: baseSpec)
        }
        var create: (URL, URL, String, String?, String?) throws -> Created = { repo, projectsRoot, folder, branch, baseSpec in
            try GitWorktrees.create(repository: repo, projectsRoot: projectsRoot,
                                    folderName: folder, branch: branch, baseSpec: baseSpec)
        }
        var remove: (URL, URL, String) throws -> Removed = { repo, projectsRoot, name in
            try GitWorktrees.remove(repository: repo, projectsRoot: projectsRoot, name: name)
        }
        var resolveMainRepo: (URL) throws -> URL = { root in
            try GitWorktrees.mainRepository(for: root)
        }
        var worktreeHeadOID: (URL) throws -> String = { root in
            #if SAUGER_NATIVE_GIT
            try RepositoryReport.action(root, "head-oid").trimmingCharacters(in: .whitespacesAndNewlines)
            #else
            throw Failure("当前构建未启用 libgit2")
            #endif
        }
    }

    static let toolNames: Set<String> = ["worktree_list", "worktree_create", "worktree_remove"]
    private static let fm = FileManager.default
    private static let bufferCapacity = 256 * 1024

    static func specs() -> [Object] {
        [
            Tools.function(
                "worktree_list",
                "List linked Git worktrees of the active main repository without exposing filesystem paths."
            ),
            Tools.function(
                "worktree_create",
                "Create a new linked Git worktree as a visible sibling project under the app's projects folder. Defaults to detached HEAD at the current worktree's HEAD commit (or an optional local base_branch / base_commit) without creating a new branch. Pass optional branch only if a new local branch is explicitly needed. Does not switch the current conversation. No force overwrite.",
                ["folder_name": "string", "branch": "string", "base_branch": "string", "base_commit": "string"],
                optional: ["branch", "base_branch", "base_commit"]
            ),
            Tools.function(
                "worktree_remove",
                "Safely remove a clean, unlocked, app-created linked Git worktree sibling project. Rejects modified, untracked, ignored, symlinked, unbranched detached commits, or non-app-created worktrees. No force deletion. Never deletes any branch.",
                ["name": "string"]
            )
        ]
    }

    static func list(repository: URL, projectsRoot: URL? = nil) throws -> [Entry] {
        #if SAUGER_NATIVE_GIT
        return try GitOperations.withWaitingLock {
            try Task.checkCancellation()
            let (repoURL, rootURL) = try validateLocations(repository: repository, projectsRoot: projectsRoot)
            return try listLocked(repoURL: repoURL, rootURL: rootURL)
        }
        #else
        throw Failure("当前构建未启用 libgit2")
        #endif
    }

    static func baseOID(repository: URL, projectsRoot: URL? = nil,
                        baseBranch: String? = nil, baseCommit: String? = nil) throws -> String {
        guard !(baseBranch != nil && baseCommit != nil) else {
            throw Failure("不能同时指定基础分支和基础提交编号")
        }
        if let baseBranch {
            try validateBranchName(baseBranch, label: "基础分支名")
        }
        if let baseCommit {
            guard isCommitSHA(baseCommit) else { throw Failure("基础提交编号无效") }
        }
        return try baseOID(repository: repository, projectsRoot: projectsRoot, baseSpec: baseCommit ?? baseBranch)
    }

    static func baseOID(repository: URL, projectsRoot: URL? = nil, baseSpec: String?) throws -> String {
        if let baseSpec {
            if !isCommitSHA(baseSpec) {
                try validateBranchName(baseSpec, label: "基础分支名")
            }
        }
        #if SAUGER_NATIVE_GIT
        return try GitOperations.withWaitingLock {
            try Task.checkCancellation()
            let (repoURL, _) = try validateLocations(repository: repository, projectsRoot: projectsRoot)
            let raw = try invoke(repoPath: repoURL.path, op: "base-oid", baseBranch: baseSpec ?? "")
            let sha = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isCommitSHA(sha) else { throw Failure("无法读取基础提交编号") }
            return sha
        }
        #else
        throw Failure("当前构建未启用 libgit2")
        #endif
    }

    static func create(repository: URL, projectsRoot: URL, folderName: String,
                       branch: String? = nil, baseBranch: String? = nil,
                       baseCommit: String? = nil) throws -> Created {
        guard !(baseBranch != nil && baseCommit != nil) else {
            throw Failure("不能同时指定基础分支和基础提交编号")
        }
        if let baseBranch {
            try validateBranchName(baseBranch, label: "基础分支名")
        }
        if let baseCommit {
            guard isCommitSHA(baseCommit) else { throw Failure("基础提交编号无效") }
        }
        return try create(repository: repository, projectsRoot: projectsRoot,
                          folderName: folderName, branch: branch, baseSpec: baseCommit ?? baseBranch)
    }

    static func create(repository: URL, projectsRoot: URL, folderName: String,
                       branch: String? = nil, baseSpec: String? = nil) throws -> Created {
        try validateFolderName(folderName)
        if let branch {
            try validateBranchName(branch, label: "新分支名")
        }
        if let baseSpec, !isCommitSHA(baseSpec) {
            try validateBranchName(baseSpec, label: "基础分支名")
        }
        #if SAUGER_NATIVE_GIT
        return try GitOperations.withLock {
            try Task.checkCancellation()
            let (repoURL, rootURL) = try validateLocations(repository: repository, projectsRoot: projectsRoot)
            let mainProjectID = ProjectLayout.projectID(for: repoURL)
            guard folderName.caseInsensitiveCompare(mainProjectID) != .orderedSame else {
                throw Failure("工作树目录名不能与主项目重名")
            }
            let targetURL = rootURL.appendingPathComponent(folderName, isDirectory: true)
            guard !entryExists(at: targetURL), try !hasSiblingCollision(in: rootURL, name: folderName) else {
                throw Failure("该名称已存在，请换一个目录名")
            }
            let adminName = makeAdminName(for: folderName)
            let raw = try invoke(repoPath: repoURL.path, op: "create", name: adminName,
                                 targetPath: targetURL.path, branch: branch ?? "",
                                 baseBranch: baseSpec ?? "")
            try Task.checkCancellation()
            let obj = try parseObject(raw)
            guard let returnedName = obj["name"] as? String, returnedName == adminName,
                  let returnedFolder = obj["folder_name"] as? String, returnedFolder == folderName,
                  let baseSHA = obj["base_sha"] as? String, isCommitSHA(baseSHA) else {
                throw Failure("创建工作树后返回信息无效")
            }
            let returnedBranch = obj["branch"] as? String
            let detached = (obj["detached"] as? Bool) ?? (returnedBranch == nil)
            if let branch {
                guard returnedBranch == branch, !detached else {
                    throw Failure("创建工作树后分支信息不匹配")
                }
            } else {
                guard returnedBranch == nil, detached else {
                    throw Failure("创建工作树后未处于预期的分离 HEAD 状态")
                }
            }
            return Created(name: returnedName, folderName: returnedFolder, branch: returnedBranch,
                           detached: detached, baseSHA: baseSHA, url: targetURL)
        }
        #else
        throw Failure("当前构建未启用 libgit2")
        #endif
    }

    static func remove(repository: URL, projectsRoot: URL, name: String) throws -> Removed {
        try validateAdminName(name)
        #if SAUGER_NATIVE_GIT
        return try GitOperations.withLock {
            try Task.checkCancellation()
            let (repoURL, rootURL) = try validateLocations(repository: repository, projectsRoot: projectsRoot)
            let entries = try listLocked(repoURL: repoURL, rootURL: rootURL)
            guard let entry = entries.first(where: { $0.name == name }) else {
                throw Failure("找不到指定的工作树")
            }
            guard entry.appCreated else {
                throw Failure("只能安全清理本应用创建的链接工作树")
            }
            guard entry.isSiblingProject, let folderName = entry.folderName, let targetURL = entry.url else {
                throw Failure("目标不在当前项目的同级项目目录下，已拒绝清理")
            }
            guard !entry.locked else {
                throw Failure("工作树已锁定，已拒绝自动清理")
            }
            guard entry.valid else {
                throw Failure("工作树状态无效，已拒绝自动清理")
            }
            guard entry.clean == true else {
                throw Failure("工作树包含未提交、未跟踪、已忽略或不可安全清理的内容，已拒绝清理")
            }
            try ensureNotSymlink(targetURL, label: "目标工作树目录")
            guard try directoryID(targetURL) != directoryID(repoURL) else {
                throw Failure("不能清理主仓库本身")
            }
            let raw = try invoke(repoPath: repoURL.path, op: "remove", name: name,
                                 targetPath: targetURL.path)
            try Task.checkCancellation()
            let obj = try parseObject(raw)
            guard let returnedName = obj["name"] as? String, returnedName == name,
                  let returnedFolder = obj["folder_name"] as? String, returnedFolder == folderName,
                  (obj["branch_retained"] as? Bool) == true else {
                throw Failure("清理工作树后返回信息无效")
            }
            return Removed(name: returnedName, folderName: returnedFolder, branchRetained: true)
        }
        #else
        throw Failure("当前构建未启用 libgit2")
        #endif
    }

    static func run(_ name: String, _ args: Object, workspace: Workspace,
                    review: @escaping (Review) async -> String?,
                    ops: Operations = Operations()) async throws -> String {
        guard let spec = specs().first(where: { $0["name"] as? String == name }) else {
            throw Failure("未知的工作树工具")
        }
        do { try Tools.validate(args, against: spec) }
        catch { throw Failure("工作树工具参数无效。不支持绝对路径、强制删除或删除分支选项。") }

        let root = workspace.root
        let desc = ProjectLayout.descriptor(for: root)
        let local = desc.id
        guard isVisible(local) else { throw Failure("项目名称包含不可显示字符") }

        let parent = desc.projectsRootURL
        guard parent.lastPathComponent == "项目" else {
            throw Failure("工作树功能仅支持应用“项目”目录下的项目")
        }
        try ensureNotSymlink(parent, label: "项目根目录")
        try ensureNotSymlink(desc.containerURL, label: "当前项目目录")
        try ensureNotSymlink(root, label: "当前项目工作区目录")
        let parentID = try directoryID(parent)
        let repoID = try directoryID(root)
        let store = try ProjectStore(documents: parent.deletingLastPathComponent())
        guard try directoryID(store.root) == parentID,
              try directoryID(store.open(local)) == repoID else {
            throw Failure("项目目录已变化，请刷新")
        }

        func requestApproval(_ title: String, _ detail: String) async throws {
            try Task.checkCancellation()
            let answer = await review(Review(title: title, detail: detail))
            try Task.checkCancellation()
            guard answer != nil else { throw Failure("用户拒绝了本次工作树操作，请勿重试") }
        }

        func verifyActiveProjectUnchanged() throws {
            guard try directoryID(store.root) == parentID,
                  try directoryID(store.open(local)) == repoID else {
                throw Failure("授权后项目目录已变化，操作已取消")
            }
        }

        let isLinkedWorktree = desc.layout == .legacyLinkedWorktree
        let mainRepo = isLinkedWorktree ? try ops.resolveMainRepo(root) : root
        let mainLocal = ProjectLayout.projectID(for: mainRepo)

        switch name {
        case "worktree_list":
            let entries = try ops.list(mainRepo, store.root)
            let payload = try json([
                "operation": "list",
                "current_project": local,
                "main_project": mainLocal,
                "worktrees": entries.map { $0.modelObject() }
            ] as Object)
            try await requestApproval("将工作树列表发送给模型？", payload)
            return payload

        case "worktree_create":
            let folderName = args["folder_name"] as? String ?? ""
            let branch = args["branch"] as? String
            let baseBranch = args["base_branch"] as? String
            let baseCommit = args["base_commit"] as? String
            try validateFolderName(folderName)
            if let branch { try validateBranchName(branch, label: "新分支名") }
            guard !(baseBranch != nil && baseCommit != nil) else {
                throw Failure("不能同时指定 base_branch 和 base_commit")
            }
            if let baseBranch { try validateBranchName(baseBranch, label: "基础分支名") }
            if let baseCommit, !isCommitSHA(baseCommit) {
                throw Failure("基础提交编号无效")
            }
            guard folderName.caseInsensitiveCompare(local) != .orderedSame,
                  folderName.caseInsensitiveCompare(mainLocal) != .orderedSame else {
                throw Failure("工作树目录名不能与主项目或当前目录重名")
            }
            let effectiveBaseSpec: String?
            if let baseCommit {
                effectiveBaseSpec = baseCommit
            } else if let baseBranch {
                effectiveBaseSpec = baseBranch
            } else if isLinkedWorktree {
                let currentOID = try ops.worktreeHeadOID(root)
                guard isCommitSHA(currentOID) else {
                    throw Failure("当前工作树尚无有效提交，无法创建新工作树")
                }
                effectiveBaseSpec = currentOID
            } else {
                effectiveBaseSpec = nil
            }
            let baseSHA = try ops.baseOID(mainRepo, store.root, effectiveBaseSpec)
            let baseLabel = baseBranch ?? (baseCommit.map { String($0.prefix(7)) } ?? (isLinkedWorktree ? "\(local) HEAD" : "HEAD"))
            let modeLine = branch.map { "新建分支：\($0)" }
                ?? "模式：分离 HEAD（不创建新分支；后续提交如需长期保留，请新建本地分支）"
            let detail = [
                "主项目：\(mainLocal)",
                "新建同级项目：\(folderName)",
                modeLine,
                "起点：\(baseLabel)（\(baseSHA)）",
                "将在应用“项目”目录下创建链接工作树，不会切换当前会话，也不会覆盖已有目录或分支。"
            ].joined(separator: "\n")
            try await requestApproval("创建链接工作树？", detail)
            try Task.checkCancellation()
            try verifyActiveProjectUnchanged()
            guard try ops.baseOID(mainRepo, store.root, effectiveBaseSpec) == baseSHA else {
                throw Failure("授权后基础分支或提交已变化，操作已取消")
            }
            let created = try ops.create(mainRepo, store.root, folderName, branch, effectiveBaseSpec)
            return try json(created.modelObject(currentProject: local))

        case "worktree_remove":
            let wtName = args["name"] as? String ?? ""
            try validateAdminName(wtName)
            let entries = try ops.list(mainRepo, store.root)
            guard let target = entries.first(where: { $0.name == wtName }) else {
                throw Failure("找不到指定的工作树")
            }
            guard target.canSafelyRemove, let folderName = target.folderName, let targetURL = target.url else {
                throw Failure("该工作树不符合安全清理条件（必须是本应用创建、位于同级项目目录、未锁定且完全干净，且无未归属分支的分离 HEAD 提交）")
            }
            try ensureNotSymlink(targetURL, label: "目标工作树目录")
            let targetID = try directoryID(targetURL)
            guard targetID != repoID, targetID != (try directoryID(mainRepo)) else {
                throw Failure("不能清理主仓库或当前活动工作树本身")
            }
            let branchLabel = target.branch ?? (target.detached ? "分离头指针" : "未知")
            let detail = [
                "主项目：\(mainLocal)",
                "工作树记录：\(wtName)",
                "同级项目：\(folderName)",
                "当前分支：\(branchLabel)",
                "仅清理干净且无未跟踪、忽略文件或未归属分支提交的应用工作树；不会强制删除，也不会删除分支。"
            ].joined(separator: "\n")
            try await requestApproval("安全清理链接工作树？", detail)
            try Task.checkCancellation()
            try verifyActiveProjectUnchanged()
            let refreshed = try ops.list(mainRepo, store.root).first(where: { $0.name == wtName })
            guard let current = refreshed, current == target, let currentURL = current.url,
                  (try? ensureNotSymlink(currentURL, label: "目标工作树目录")) != nil,
                  (try? directoryID(currentURL)) == targetID else {
                throw Failure("授权后工作树状态已变化，操作已取消")
            }
            let removed = try ops.remove(mainRepo, store.root, wtName)
            return try json(removed.modelObject(currentProject: local))

        default:
            throw Failure("未知的工作树工具")
        }
    }

    // MARK: - Internal helpers

    #if SAUGER_NATIVE_GIT
    private static func listLocked(repoURL: URL, rootURL: URL) throws -> [Entry] {
        let raw = try invoke(repoPath: repoURL.path, op: "list")
        let array = try parseArray(raw)
        var entries: [Entry] = []
        entries.reserveCapacity(array.count)
        for obj in array {
            guard let name = obj["name"] as? String,
                  let detached = obj["detached"] as? Bool,
                  let locked = obj["locked"] as? Bool,
                  let valid = obj["valid"] as? Bool,
                  let appCreated = obj["app_created"] as? Bool,
                  let isSibling = obj["is_sibling"] as? Bool else {
                throw Failure("工作树列表格式无效")
            }
            let rawFolder = obj["folder_name"] as? String
            var verifiedFolder: String?
            var verifiedURL: URL?
            if isSibling, let rawFolder, (try? validateFolderName(rawFolder)) != nil {
                let candidate = rootURL.appendingPathComponent(rawFolder, isDirectory: true)
                if (try? ensureNotSymlink(candidate, label: "工作树目录")) != nil {
                    verifiedFolder = rawFolder
                    verifiedURL = candidate
                }
            }
            let branch = (obj["branch"] as? String).flatMap { isVisible($0) ? $0 : nil }
            let headSHA = (obj["head_sha"] as? String).flatMap { isCommitSHA($0) ? $0 : nil }
            let clean = obj["clean"] as? Bool
            entries.append(Entry(
                name: name,
                folderName: verifiedFolder,
                branch: branch,
                detached: detached,
                headSHA: headSHA,
                locked: locked,
                valid: valid,
                appCreated: appCreated && verifiedURL != nil,
                isSiblingProject: isSibling && verifiedURL != nil,
                clean: clean,
                url: verifiedURL
            ))
        }
        return entries
    }

    private static func invoke(repoPath: String, op: String, name: String = "",
                               targetPath: String = "", branch: String = "",
                               baseBranch: String = "") throws -> String {
        guard ![repoPath, op, name, targetPath, branch, baseBranch].contains(where: { $0.utf8.contains(0) }) else {
            throw Failure("工作树参数包含非法字符")
        }
        var buffer = [CChar](repeating: 0, count: bufferCapacity)
        let status = sg_worktree(repoPath, op, name, targetPath, branch, baseBranch, &buffer, bufferCapacity)
        let text = String(cString: buffer)
        guard status == 0 else {
            throw Failure(text.isEmpty ? "工作树操作失败" : text)
        }
        return text
    }
    #endif

    /// Only accept a gitfile pointing to an app-created worktree of a
    /// sibling project. An arbitrary imported gitfile is never opened.
    static func metadata(_ root: URL) throws -> URL {
        try verifyMetadata(root) { main, base in
            try list(repository: main, projectsRoot: base)
        }
    }

    static func mainRepository(for root: URL) throws -> URL {
        let meta = try metadata(root)
        let parent = meta.deletingLastPathComponent()
        if meta.lastPathComponent == ".git" {
            return parent
        }
        // A linked worktree admin may itself be named "git".
        if meta.lastPathComponent == ProjectLayout.containerGitName,
           ProjectLayout.descriptor(for: root).layout == .containerGit {
            return parent.appendingPathComponent(ProjectLayout.containerMainName, isDirectory: true)
        }
        // Linked worktree admin dir: <main>/.git/worktrees/<adminName> OR <container>/git/worktrees/<adminName>
        let worktrees = parent
        let common = worktrees.deletingLastPathComponent()
        let ownerContainer = common.deletingLastPathComponent()
        if common.lastPathComponent == ProjectLayout.containerGitName {
            return ownerContainer.appendingPathComponent(ProjectLayout.containerMainName, isDirectory: true)
        }
        return ownerContainer
    }

    /// Validates `.git` metadata for:
    /// - Legacy main repository (`<proj>/.git/` directory)
    /// - Container main repository (`<proj>/main/.git` -> exact `gitdir: ../git` with `<proj>/git/` directory)
    /// - App-created linked worktree (`<wt>/.git` -> relative or canonical absolute `<proj>/(git|.git)/worktrees/<admin>`)
    /// Accepts both relative (`../..`, `../../../../<wt>/.git`, `../<proj>/(git|.git)/worktrees/<admin>`)
    /// and legacy absolute pointers while normalizing iOS `/var` vs `/private/var` ancestor prefixes
    /// without relaxing any symlink, hardlink, or sibling-ownership checks.
    static func verifyMetadata(
        _ root: URL,
        listWorktrees: (URL, URL) throws -> [Entry]
    ) throws -> URL {
        let invalid = Failure("无法确认链接工作树与主仓库的关系，请检查项目目录")
        try ensureNotSymlink(root, label: "工作树目录")
        let base = root.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        let canonicalRoot = base.appendingPathComponent(root.lastPathComponent, isDirectory: true)
        try ensureNotSymlink(canonicalRoot, label: "工作树目录")
        let git = canonicalRoot.appendingPathComponent(".git")
        try ensureNotSymlink(git, label: ".git 元数据")
        let attrs = try fm.attributesOfItem(atPath: git.path)
        if attrs[.type] as? FileAttributeType == .typeDirectory { return git }

        func line(_ url: URL) throws -> String {
            try ensureNotSymlink(url, label: "Git 元数据")
            let info = try fm.attributesOfItem(atPath: url.path)
            #if os(Windows)
            let refCountOK = (info[.referenceCount] as? NSNumber)?.intValue ?? 1 == 1
            #else
            let refCountOK = (info[.referenceCount] as? NSNumber)?.intValue == 1
            #endif
            guard info[.type] as? FileAttributeType == .typeRegular,
                  let size = info[.size] as? NSNumber, (1...4096).contains(size.intValue),
                  refCountOK else { throw invalid }
            return try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .newlines)
        }

        func stripTrailingSlash(_ value: String) -> String {
            var s = value
            while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
            return s
        }

        func hasCleanAbsolutePath(_ value: String) -> Bool {
            guard !value.utf8.contains(0), !value.contains("\\"),
                  value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
                return false
            }
            let trimmed = stripTrailingSlash(value)
            #if os(Windows)
            let isAbsolute: Bool
            let tail: Substring
            if trimmed.hasPrefix("/") {
                isAbsolute = true
                tail = trimmed.dropFirst()
            } else if trimmed.count >= 3,
                      let first = trimmed.first, first.isASCII && first.isLetter,
                      trimmed[trimmed.index(after: trimmed.startIndex)] == ":",
                      trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)] == "/" {
                isAbsolute = true
                tail = trimmed.dropFirst(3)
            } else {
                isAbsolute = false
                tail = ""
            }
            guard isAbsolute else { return false }
            let parts = tail.split(separator: "/", omittingEmptySubsequences: false)
            return !parts.isEmpty && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
            #else
            guard trimmed.hasPrefix("/") else { return false }
            let parts = trimmed.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            return !parts.isEmpty && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
            #endif
        }

        let raw = try line(git)

        // Case 1: Split container main repository (`<container>/main/.git` -> exact `gitdir: ../git`).
        if canonicalRoot.lastPathComponent == ProjectLayout.containerMainName,
           (raw == "gitdir: ../git" || raw == "gitdir: ../git/") {
            let container = base
            try ensureNotSymlink(container, label: "项目容器目录")
            guard !ProjectLayout.entryExists(container.appendingPathComponent(".git")) else {
                throw invalid
            }
            let containerGit = container.appendingPathComponent(ProjectLayout.containerGitName, isDirectory: true)
            guard ProjectLayout.isValidContainerGitMetadata(
                gitDir: containerGit,
                mainDir: canonicalRoot,
                mainGitFile: git
            ) else {
                throw invalid
            }
            return containerGit
        }

        // Case 2: Linked worktree directly under `Documents/项目/<wtName>`.
        guard base.lastPathComponent == "项目", raw.hasPrefix("gitdir: ") else { throw invalid }
        let rawAdminPath = stripTrailingSlash(String(raw.dropFirst(8)))
        guard !rawAdminPath.utf8.contains(0), !rawAdminPath.contains("\\"),
              rawAdminPath.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw invalid
        }

        let mainName: String
        let commonFolderName: String
        let adminName: String

        if rawAdminPath.hasPrefix("../") {
            // Strict relative format: `../<mainName>/(git|.git)/worktrees/<adminName>`
            let parts = rawAdminPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 5,
                  parts[0] == "..",
                  parts[2] == ".git" || parts[2] == ProjectLayout.containerGitName,
                  parts[3] == "worktrees" else {
                throw invalid
            }
            mainName = parts[1]
            commonFolderName = parts[2]
            adminName = parts[4]
        } else {
            guard hasCleanAbsolutePath(rawAdminPath) else { throw invalid }
            let parsedAdmin = URL(fileURLWithPath: rawAdminPath, isDirectory: true).standardizedFileURL
            let parsedWorktrees = parsedAdmin.deletingLastPathComponent()
            let parsedCommon = parsedWorktrees.deletingLastPathComponent()
            let parsedMain = parsedCommon.deletingLastPathComponent()
            guard parsedWorktrees.lastPathComponent == "worktrees",
                  parsedCommon.lastPathComponent == ".git" || parsedCommon.lastPathComponent == ProjectLayout.containerGitName,
                  parsedMain.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path == base.path else {
                throw invalid
            }
            mainName = parsedMain.lastPathComponent
            commonFolderName = parsedCommon.lastPathComponent
            adminName = parsedAdmin.lastPathComponent
        }

        try validateFolderName(mainName)
        try validateAdminName(adminName)

        let mainContainer = base.appendingPathComponent(mainName, isDirectory: true)
        let common = mainContainer.appendingPathComponent(commonFolderName, isDirectory: true)
        let worktrees = common.appendingPathComponent("worktrees", isDirectory: true)
        let admin = worktrees.appendingPathComponent(adminName, isDirectory: true)
        guard mainContainer.path != canonicalRoot.path else { throw invalid }

        for url in [mainContainer, common, worktrees, admin] {
            try ensureNotSymlink(url, label: "Git")
            guard try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeDirectory else {
                throw invalid
            }
        }

        let mainRepoURL: URL
        if commonFolderName == ProjectLayout.containerGitName {
            let mainDir = mainContainer.appendingPathComponent(ProjectLayout.containerMainName, isDirectory: true)
            let mainGitFile = mainDir.appendingPathComponent(".git", isDirectory: false)
            guard !ProjectLayout.entryExists(mainContainer.appendingPathComponent(".git")),
                  ProjectLayout.isValidContainerGitMetadata(gitDir: common, mainDir: mainDir, mainGitFile: mainGitFile) else {
                throw invalid
            }
            mainRepoURL = mainDir
        } else {
            mainRepoURL = mainContainer
        }

        // Accept standard relative "../..[/]" as well as libgit2's canonical absolute "<common>[/]".
        let commondirRaw = try line(admin.appendingPathComponent("commondir"))
        let commondirValid: Bool
        if commondirRaw == "../.." || commondirRaw == "../../" {
            commondirValid = true
        } else if hasCleanAbsolutePath(commondirRaw) {
            let commondirTarget = URL(fileURLWithPath: stripTrailingSlash(commondirRaw), isDirectory: true)
                .standardizedFileURL.resolvingSymlinksInPath()
            commondirValid = commondirTarget.path == common.path
        } else {
            commondirValid = false
        }
        guard commondirValid else { throw invalid }

        // Accept relative `../../../../<wtFolder>/.git` (sandbox-relocation-safe) or legacy absolute path.
        let gitdirRaw = try line(admin.appendingPathComponent("gitdir"))
        let gitdirClean = stripTrailingSlash(gitdirRaw)
        let gitdirValid: Bool
        if gitdirClean.hasPrefix("../../../../") {
            let parts = gitdirClean.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            gitdirValid = parts.count == 6 &&
                parts[0] == ".." && parts[1] == ".." && parts[2] == ".." && parts[3] == ".." &&
                parts[4] == canonicalRoot.lastPathComponent &&
                parts[5] == ".git"
        } else if hasCleanAbsolutePath(gitdirClean) {
            let gitdirTarget = URL(fileURLWithPath: gitdirClean, isDirectory: false)
                .standardizedFileURL.resolvingSymlinksInPath()
            gitdirValid = gitdirTarget.path == git.path
        } else {
            gitdirValid = false
        }
        guard gitdirValid else { throw invalid }

        guard try listWorktrees(mainRepoURL, base).contains(where: {
            $0.name == adminName &&
            $0.appCreated &&
            $0.valid &&
            $0.url?.standardizedFileURL.resolvingSymlinksInPath().path == canonicalRoot.path
        }) else { throw invalid }

        return admin
    }

    private static func validateLocations(repository: URL, projectsRoot: URL?) throws -> (repo: URL, root: URL) {
        let repoInput = repository.standardizedFileURL
        try ensureNotSymlink(repoInput, label: "主项目目录")
        let repo = repoInput.resolvingSymlinksInPath()
        try ensureNotSymlink(repo, label: "主项目目录")
        guard (try? fm.attributesOfItem(atPath: repo.path)[.type] as? FileAttributeType) == .typeDirectory else {
            throw Failure("请选择有效的主项目目录")
        }
        let desc = ProjectLayout.descriptor(for: repo)
        guard desc.isMainRepository, let gitDir = desc.gitDirURL else {
            throw Failure("工作树操作仅支持主仓库项目（需要主仓库的 Git 元数据目录）")
        }
        try ensureNotSymlink(desc.containerURL, label: "主项目目录")
        try ensureNotSymlink(gitDir, label: "Git 元数据")
        guard (try? fm.attributesOfItem(atPath: gitDir.path)[.type] as? FileAttributeType) == .typeDirectory else {
            throw Failure("工作树操作仅支持主仓库项目（需要主仓库的 Git 元数据目录）")
        }
        let rootInput = (projectsRoot ?? desc.projectsRootURL).standardizedFileURL
        try ensureNotSymlink(rootInput, label: "项目根目录")
        let root = rootInput.resolvingSymlinksInPath()
        try ensureNotSymlink(root, label: "项目根目录")
        guard (try? fm.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType) == .typeDirectory else {
            throw Failure("项目根目录必须是本地目录")
        }
        guard try directoryID(desc.projectsRootURL) == directoryID(root) else {
            throw Failure("主项目必须直接位于指定的项目根目录下")
        }
        return (desc.worktreeURL.standardizedFileURL.resolvingSymlinksInPath(), root)
    }

    private static func ensureNotSymlink(_ url: URL, label: String) throws {
        if (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil {
            throw Failure("\(label)不能是符号链接")
        }
    }

    private static func entryExists(at url: URL) -> Bool {
        if (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil { return true }
        return fm.fileExists(atPath: url.path)
    }

    private static func hasSiblingCollision(in root: URL, name: String) throws -> Bool {
        let items = try fm.contentsOfDirectory(atPath: root.path)
        return items.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    private static func directoryID(_ url: URL) throws -> String {
        guard url.isFileURL else { throw Failure("项目目录必须是本地路径") }
        try ensureNotSymlink(url, label: "目录")
        let attrs = try fm.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory else {
            throw Failure("项目目录不可用")
        }
        #if canImport(Darwin)
        guard let volume = attrs[.systemNumber] as? NSNumber,
              let file = attrs[.systemFileNumber] as? NSNumber else {
            throw Failure("无法识别项目目录")
        }
        return "\(volume):\(file)"
        #else
        return url.standardizedFileURL.resolvingSymlinksInPath().path
        #endif
    }

    private static func isVisible(_ value: String) -> Bool {
        !value.utf8.contains(0) &&
            value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }

    private static func isCommitSHA(_ value: String) -> Bool {
        value.utf8.count == 40 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    static func validateFolderName(_ raw: String) throws {
        guard !raw.isEmpty, raw.utf8.count <= 160,
              raw == raw.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.hasPrefix("."), !raw.hasSuffix("."), isVisible(raw),
              raw.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:")) == nil
        else { throw Failure("请输入有效的同级项目目录名，不能以点开头或包含路径分隔符") }
    }

    static func validateAdminName(_ name: String) throws {
        guard !name.isEmpty, name.utf8.count <= 128,
              let first = name.utf8.first,
              (65...90).contains(first) || (97...122).contains(first) || (48...57).contains(first),
              name.utf8.allSatisfy({
                  (65...90).contains($0) || (97...122).contains($0) ||
                      (48...57).contains($0) || $0 == 45 || $0 == 95
              })
        else { throw Failure("工作树记录名称无效") }
    }

    static func validateBranchName(_ branch: String, label: String) throws {
        guard !branch.isEmpty, branch != "HEAD", branch.utf8.count <= 240,
              !branch.hasPrefix("-"), !branch.hasPrefix("refs/"),
              !branch.hasPrefix("/"), !branch.hasSuffix("/"),
              !branch.hasSuffix("."), !branch.contains(".."), !branch.contains("@{"),
              isVisible(branch),
              !branch.contains(where: \.isWhitespace),
              branch.rangeOfCharacter(from: CharacterSet(charactersIn: "\\:~^?*[]")) == nil
        else { throw Failure("\(label)无效，请提供本地分支短名称") }
        let segments = branch.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.allSatisfy({
            !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".") && !$0.hasSuffix(".lock")
        }) else { throw Failure("\(label)无效，请提供本地分支短名称") }
    }

    private static func makeAdminName(for folderName: String) -> String {
        var slug = ""
        var lastDash = false
        for byte in folderName.lowercased().utf8 {
            let isAlnum = (97...122).contains(byte) || (48...57).contains(byte)
            if isAlnum {
                slug.append(Character(UnicodeScalar(byte)))
                lastDash = false
            } else if !slug.isEmpty && !lastDash {
                slug.append("-")
                lastDash = true
            }
            if slug.count >= 24 { break }
        }
        while slug.hasSuffix("-") { slug.removeLast() }
        if slug.isEmpty { slug = "wt" }
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12)
        return "sauger-\(slug)-\(hex)"
    }

    private static func parseObject(_ text: String) throws -> Object {
        guard let data = text.data(using: .utf8),
              let parsed = try JSONSerialization.jsonObject(with: data) as? Object else {
            throw Failure("工作树返回数据格式无效")
        }
        return parsed
    }

    private static func parseArray(_ text: String) throws -> [Object] {
        guard let data = text.data(using: .utf8),
              let parsed = try JSONSerialization.jsonObject(with: data) as? [Object] else {
            throw Failure("工作树列表数据格式无效")
        }
        return parsed
    }
}
