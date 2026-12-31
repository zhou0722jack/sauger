import Foundation

// MARK: - Sidebar Hierarchy Models

struct SidebarWorktreeNode: Identifiable, Equatable, Sendable {
    let folderID: String
    let url: URL
    let projectID: String
    let isMain: Bool
    let isRepository: Bool
    let actualBranch: String?
    let detached: Bool
    let adminName: String?

    var id: String { folderID }

    var displayName: String {
        if isMain {
            return isRepository ? "master" : "本地目录"
        }
        return folderID
    }
}

struct SidebarProjectGroup: Identifiable, Equatable, Sendable {
    let id: String
    let mainProject: ProjectStore.Project
    let worktrees: [SidebarWorktreeNode]

    var mainWorktree: SidebarWorktreeNode {
        worktrees[0]
    }

    var allFolderIDs: [String] {
        worktrees.map(\.folderID)
    }

    func worktree(folderID: String) -> SidebarWorktreeNode? {
        worktrees.first { $0.folderID == folderID }
    }
}

// MARK: - Trusted Worktree Grouping

enum ProjectWorktreeGrouper {
    struct Probe: Sendable {
        var listWorktrees: @Sendable (URL, URL) throws -> [GitWorktrees.Entry]
        var validateMetadata: @Sendable (URL) throws -> URL
        var readBranch: @Sendable (URL) -> (branch: String?, detached: Bool)
    }

    static func liveProbe() -> Probe {
        Probe(
            listWorktrees: { repo, root in
                try GitWorktrees.list(repository: repo, projectsRoot: root)
            },
            validateMetadata: { root in
                try GitWorktrees.metadata(root)
            },
            readBranch: { url in
                #if SAUGER_NATIVE_GIT
                if let branch = try? GitOperations.run(url, "current"),
                   !branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return (branch.trimmingCharacters(in: .whitespacesAndNewlines), false)
                }
                if let oid = try? RepositoryReport.action(url, "head-oid"),
                   isCommitSHA(oid.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    return (nil, true)
                }
                return (nil, false)
                #else
                return readHeadFallback(at: url)
                #endif
            }
        )
    }

    /// Fast, non-blocking provisional grouping used before an async filesystem/Git scan finishes.
    /// Reuses previously known valid parent-child associations (including persisted parent cache
    /// for real linked `.git` files) while never merging independent `.git` directories or plain folders.
    static func provisionalGroups(
        projects: [ProjectStore.Project],
        previous: [SidebarProjectGroup],
        branches: [String: String],
        cachedParents: [String: String] = [:]
    ) -> [SidebarProjectGroup] {
        let projectByID = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0) })
        var claimed = Set<String>()
        var childrenByMain = [String: [SidebarWorktreeNode]]()
        var previousNodes = [String: SidebarWorktreeNode]()

        for oldGroup in previous {
            guard let main = projectByID[oldGroup.id], isMainGitDirectory(main) else { continue }
            var linked = [SidebarWorktreeNode]()
            for node in oldGroup.worktrees where !node.isMain {
                previousNodes[node.folderID] = node
                guard let sibling = projectByID[node.folderID],
                      sibling.id != main.id,
                      !claimed.contains(sibling.id),
                      isLinkedGitFile(sibling) else { continue }
                claimed.insert(sibling.id)
                linked.append(SidebarWorktreeNode(
                    folderID: sibling.id,
                    url: sibling.url,
                    projectID: main.id,
                    isMain: false,
                    isRepository: true,
                    actualBranch: branches[sibling.id] ?? node.actualBranch,
                    detached: node.detached,
                    adminName: node.adminName
                ))
            }
            if !linked.isEmpty {
                childrenByMain[main.id] = linked
            }
        }

        // Apply persisted verified parent cache on cold launch / refresh ONLY for real linked `.git` files.
        for project in projects where !claimed.contains(project.id) && isLinkedGitFile(project) {
            guard let parentID = cachedParents[project.id],
                  parentID != project.id,
                  let main = projectByID[parentID],
                  isMainGitDirectory(main) else { continue }
            claimed.insert(project.id)
            let old = previousNodes[project.id]
            let node = SidebarWorktreeNode(
                folderID: project.id,
                url: project.url,
                projectID: main.id,
                isMain: false,
                isRepository: true,
                actualBranch: branches[project.id] ?? old?.actualBranch,
                detached: old?.detached ?? (branches[project.id] == nil),
                adminName: old?.adminName
            )
            childrenByMain[main.id, default: []].append(node)
        }

        for mainID in Array(childrenByMain.keys) {
            childrenByMain[mainID]?.sort {
                $0.folderID.localizedStandardCompare($1.folderID) == .orderedAscending
            }
        }

        var groups = [SidebarProjectGroup]()
        groups.reserveCapacity(projects.count)
        for project in projects where !claimed.contains(project.id) {
            let mainNode = SidebarWorktreeNode(
                folderID: project.id,
                url: project.url,
                projectID: project.id,
                isMain: true,
                isRepository: project.isRepository,
                actualBranch: branches[project.id],
                detached: false,
                adminName: nil
            )
            let linked = childrenByMain[project.id] ?? []
            groups.append(SidebarProjectGroup(
                id: project.id,
                mainProject: project,
                worktrees: [mainNode] + linked
            ))
        }
        return groups
    }

    /// Groups verified sibling linked worktrees under their main Git repository using trusted
    /// `GitWorktrees.list` and `GitWorktrees.metadata`. Never moves directories or rewrites
    /// history; on any error or untrusted gitfile, preserves every folder as a top-level item.
    static func group(
        projects: [ProjectStore.Project],
        projectsRoot: URL,
        probe: Probe = liveProbe()
    ) -> [SidebarProjectGroup] {
        let normalizedRoot = projectsRoot.standardizedFileURL.resolvingSymlinksInPath()
        let projectByID = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0) })

        var claimedSiblings = Set<String>()
        var linkedByMain = [String: [(ProjectStore.Project, GitWorktrees.Entry)]]()

        for main in projects where isMainGitDirectory(main) {
            let mainCanonical = main.url.standardizedFileURL.resolvingSymlinksInPath()
            guard let entries = try? probe.listWorktrees(main.url, normalizedRoot) else {
                continue
            }
            var verified = [(ProjectStore.Project, GitWorktrees.Entry)]()
            for entry in entries {
                guard entry.valid,
                      entry.appCreated,
                      entry.isSiblingProject,
                      let folderName = entry.folderName,
                      folderName != main.id,
                      !claimedSiblings.contains(folderName),
                      let sibling = projectByID[folderName],
                      isLinkedGitFile(sibling) else {
                    continue
                }
                let siblingCanonical = sibling.url.standardizedFileURL.resolvingSymlinksInPath()
                if let entryURL = entry.url {
                    let entryCanonical = entryURL.standardizedFileURL.resolvingSymlinksInPath()
                    guard entryCanonical.path == siblingCanonical.path else { continue }
                }
                guard let adminURL = try? probe.validateMetadata(sibling.url) else {
                    continue
                }
                let adminCanonical = adminURL.standardizedFileURL.resolvingSymlinksInPath()
                let worktreesDir = adminCanonical.deletingLastPathComponent()
                let commonDir = worktreesDir.deletingLastPathComponent()
                let ownerMain = commonDir.deletingLastPathComponent()
                guard worktreesDir.lastPathComponent == "worktrees",
                      commonDir.lastPathComponent == ".git",
                      adminCanonical.lastPathComponent == entry.name,
                      ownerMain.path == mainCanonical.path else {
                    continue
                }
                claimedSiblings.insert(folderName)
                verified.append((sibling, entry))
            }
            if !verified.isEmpty {
                linkedByMain[main.id] = verified.sorted {
                    $0.0.id.localizedStandardCompare($1.0.id) == .orderedAscending
                }
            }
        }

        var groups = [SidebarProjectGroup]()
        groups.reserveCapacity(projects.count)
        for project in projects where !claimedSiblings.contains(project.id) {
            let mainHead: (branch: String?, detached: Bool) = project.isRepository
                ? probe.readBranch(project.url)
                : (nil, false)
            let mainNode = SidebarWorktreeNode(
                folderID: project.id,
                url: project.url,
                projectID: project.id,
                isMain: true,
                isRepository: project.isRepository,
                actualBranch: mainHead.branch,
                detached: mainHead.detached,
                adminName: nil
            )
            let linkedNodes: [SidebarWorktreeNode] = (linkedByMain[project.id] ?? []).map { sibling, entry in
                var branch = entry.branch
                var detached = entry.detached
                if branch == nil && !detached {
                    let inspected = probe.readBranch(sibling.url)
                    branch = inspected.branch
                    detached = inspected.detached
                }
                return SidebarWorktreeNode(
                    folderID: sibling.id,
                    url: sibling.url,
                    projectID: project.id,
                    isMain: false,
                    isRepository: true,
                    actualBranch: branch,
                    detached: detached,
                    adminName: entry.name
                )
            }
            groups.append(SidebarProjectGroup(
                id: project.id,
                mainProject: project,
                worktrees: [mainNode] + linkedNodes
            ))
        }
        return groups
    }

    static func isMainGitDirectory(_ project: ProjectStore.Project) -> Bool {
        guard project.isRepository else { return false }
        let fm = FileManager.default
        let gitURL = project.url.appendingPathComponent(".git")
        if (try? fm.destinationOfSymbolicLink(atPath: gitURL.path)) != nil {
            return false
        }
        guard (try? fm.attributesOfItem(atPath: gitURL.path)[.type] as? FileAttributeType) == .typeDirectory else {
            return false
        }
        return fm.fileExists(atPath: gitURL.appendingPathComponent("HEAD").path)
    }

    static func isLinkedGitFile(_ project: ProjectStore.Project) -> Bool {
        guard project.isRepository else { return false }
        let fm = FileManager.default
        let gitURL = project.url.appendingPathComponent(".git")
        if (try? fm.destinationOfSymbolicLink(atPath: gitURL.path)) != nil {
            return false
        }
        return (try? fm.attributesOfItem(atPath: gitURL.path)[.type] as? FileAttributeType) == .typeRegular
    }

    private static func isCommitSHA(_ value: String) -> Bool {
        value.utf8.count == 40 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    private static func readHeadFallback(at url: URL) -> (branch: String?, detached: Bool) {
        let fm = FileManager.default
        let gitURL = url.appendingPathComponent(".git")
        guard (try? fm.destinationOfSymbolicLink(atPath: gitURL.path)) == nil,
              (try? fm.attributesOfItem(atPath: gitURL.path)[.type] as? FileAttributeType) == .typeDirectory else {
            return (nil, false)
        }
        let headURL = gitURL.appendingPathComponent("HEAD")
        guard (try? fm.destinationOfSymbolicLink(atPath: headURL.path)) == nil,
              let text = try? String(contentsOf: headURL, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return (nil, false)
        }
        if text.hasPrefix("ref:") {
            let target = text.dropFirst(4).trimmingCharacters(in: .whitespaces)
            if target.hasPrefix("refs/heads/") {
                return (String(target.dropFirst("refs/heads/".count)), false)
            }
            return (nil, false)
        }
        if isCommitSHA(text.lowercased()) {
            return (nil, true)
        }
        return (nil, false)
    }
}

// MARK: - Worktree Source Resolution, Inspection & Creation

enum ProjectWorktreeSelection {
    static func sourceWorktree(
        for group: SidebarProjectGroup,
        activeFolderID: String?,
        lastSelectedWorktreeByProject: [String: String]
    ) -> SidebarWorktreeNode {
        if let activeFolderID, let active = group.worktree(folderID: activeFolderID) {
            return active
        }
        if let remembered = lastSelectedWorktreeByProject[group.id],
           let match = group.worktree(folderID: remembered) {
            return match
        }
        return group.mainWorktree
    }
}

struct WorktreeSourceInspection: Equatable, Sendable {
    enum Readiness: Equatable, Sendable {
        case ready(branch: String?, headSHA: String, detached: Bool, hasUncommittedChanges: Bool)
        case notGitRepository
        case repositoryBusy(state: String)
        case emptyRepository(unbornBranch: String?)
        case invalid(reason: String)

        var canCreate: Bool {
            if case .ready = self { return true }
            return false
        }

        var branchName: String? {
            switch self {
            case .ready(let branch, _, _, _): return branch
            case .emptyRepository(let branch): return branch
            default: return nil
            }
        }

        var headSHA: String? {
            if case .ready(_, let sha, _, _) = self { return sha }
            return nil
        }

        var isDetached: Bool {
            if case .ready(_, _, let detached, _) = self { return detached }
            return false
        }

        var hasUncommittedChanges: Bool {
            if case .ready(_, _, _, let dirty) = self { return dirty }
            return false
        }

        var issueMessage: String? {
            switch self {
            case .ready:
                return nil
            case .notGitRepository:
                return "该项目不是 Git 仓库，无法创建链接工作树。"
            case .repositoryBusy(let state):
                return "主仓库当前有未完成的 Git 操作（\(state)），请先完成或中止后再创建工作树。"
            case .emptyRepository(let branch):
                let name = branch ?? "main"
                return "来源分支 \(name) 尚无提交（空仓库）。请先在设置中填写 Git 身份并在源代码控制中完成首次提交，再创建工作树。"
            case .invalid(let reason):
                return reason
            }
        }
    }

    let projectID: String
    let sourceWorktree: SidebarWorktreeNode
    let readiness: Readiness
    let existingBranches: Set<String>
    let existingFolderNames: Set<String>
}

enum WorktreeNaming {
    static func suggestBranchName(fromFolderName raw: String, existingBranches: Set<String>) -> String {
        let lowerExisting = Set(existingBranches.map { $0.lowercased() })
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var candidate = sanitizeBranchBase(trimmed)
        if candidate.isEmpty || candidate == "HEAD" {
            candidate = "wt"
        }
        if candidate == "wt" {
            return nextUniqueName(prefix: "wt-", startingAt: 1, existingLower: lowerExisting)
        }
        if !lowerExisting.contains(candidate.lowercased()),
           (try? GitWorktrees.validateBranchName(candidate, label: "新分支名")) != nil {
            return candidate
        }
        return nextUniqueName(prefix: candidate + "-", startingAt: 2, existingLower: lowerExisting)
    }

    static func suggestFolderName(
        projectID: String,
        branchInput: String,
        existingFolders: Set<String>
    ) -> String {
        let lowerExisting = Set(existingFolders.map { $0.lowercased() })
        let trimmedBranch = branchInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBranch.isEmpty {
            let derived = sanitizeFolderBase(trimmedBranch)
            if !derived.isEmpty {
                if !lowerExisting.contains(derived.lowercased()),
                   (try? GitWorktrees.validateFolderName(derived)) != nil {
                    return derived
                }
                let prefixed = sanitizeFolderBase(projectID + "-" + derived)
                if !prefixed.isEmpty,
                   !lowerExisting.contains(prefixed.lowercased()),
                   (try? GitWorktrees.validateFolderName(prefixed)) != nil {
                    return prefixed
                }
                return nextUniqueName(prefix: derived + "-", startingAt: 2, existingLower: lowerExisting)
            }
        }
        let base = sanitizeFolderBase(projectID)
        let prefix = (base.isEmpty ? "worktree" : base) + "-wt-"
        return nextUniqueName(prefix: prefix, startingAt: 1, existingLower: lowerExisting)
    }

    static func resolveFolderName(
        folderInput: String,
        projectID: String,
        existingFolders: Set<String>
    ) throws -> String {
        var allFolders = existingFolders
        allFolders.insert(projectID)
        let lowerFolders = Set(allFolders.map { $0.lowercased() })
        let trimmedFolder = folderInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFolder.isEmpty {
            try GitWorktrees.validateFolderName(trimmedFolder)
            guard trimmedFolder.caseInsensitiveCompare(projectID) != .orderedSame else {
                throw Failure("工作树目录名不能与主项目重名")
            }
            guard !lowerFolders.contains(trimmedFolder.lowercased()) else {
                throw Failure("工作树名称「\(trimmedFolder)」已存在，请换一个名称")
            }
            return trimmedFolder
        }
        let suggested = suggestFolderName(
            projectID: projectID,
            branchInput: "",
            existingFolders: allFolders
        )
        try GitWorktrees.validateFolderName(suggested)
        return suggested
    }

    static func resolveAndValidate(
        folderInput: String,
        branchInput: String,
        projectID: String,
        existingFolders: Set<String>,
        existingBranches: Set<String>
    ) throws -> (folderName: String, branchName: String) {
        var allFolders = existingFolders
        allFolders.insert(projectID)
        let lowerFolders = Set(allFolders.map { $0.lowercased() })
        let lowerBranches = Set(existingBranches.map { $0.lowercased() })

        let trimmedFolder = folderInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBranch = branchInput.trimmingCharacters(in: .whitespacesAndNewlines)

        let resolvedFolder: String
        if !trimmedFolder.isEmpty {
            try GitWorktrees.validateFolderName(trimmedFolder)
            guard trimmedFolder.caseInsensitiveCompare(projectID) != .orderedSame else {
                throw Failure("工作树目录名不能与主项目重名")
            }
            guard !lowerFolders.contains(trimmedFolder.lowercased()) else {
                throw Failure("工作树名称「\(trimmedFolder)」已存在，请换一个名称")
            }
            resolvedFolder = trimmedFolder
        } else {
            resolvedFolder = suggestFolderName(
                projectID: projectID,
                branchInput: trimmedBranch,
                existingFolders: allFolders
            )
            try GitWorktrees.validateFolderName(resolvedFolder)
        }

        let resolvedBranch: String
        if !trimmedBranch.isEmpty {
            try GitWorktrees.validateBranchName(trimmedBranch, label: "新分支名")
            guard !lowerBranches.contains(trimmedBranch.lowercased()) else {
                throw Failure("本地分支「\(trimmedBranch)」已存在，请使用新的分支名")
            }
            resolvedBranch = trimmedBranch
        } else {
            resolvedBranch = suggestBranchName(fromFolderName: resolvedFolder, existingBranches: existingBranches)
            try GitWorktrees.validateBranchName(resolvedBranch, label: "新分支名")
        }

        return (resolvedFolder, resolvedBranch)
    }

    private static func sanitizeBranchBase(_ input: String) -> String {
        guard !input.isEmpty else { return "" }
        var value = input
        if value.hasPrefix("refs/heads/") {
            value = String(value.dropFirst("refs/heads/".count))
        } else if value.hasPrefix("refs/") {
            value = String(value.dropFirst("refs/".count))
        }
        let invalid = CharacterSet(charactersIn: "\\:~^?*[]").union(.controlCharacters).union(.newlines)
        var cleaned = ""
        var prevDash = false
        for scalar in value.unicodeScalars {
            if scalar == "/" {
                if !cleaned.isEmpty && !cleaned.hasSuffix("/") {
                    if cleaned.hasSuffix("-") { cleaned.removeLast() }
                    cleaned.append("/")
                }
                prevDash = false
            } else if CharacterSet.whitespaces.contains(scalar) || invalid.contains(scalar) {
                if !cleaned.isEmpty && !cleaned.hasSuffix("/") && !prevDash {
                    cleaned.append("-")
                    prevDash = true
                }
            } else {
                cleaned.unicodeScalars.append(scalar)
                prevDash = false
            }
        }
        let segments = cleaned
            .split(separator: "/", omittingEmptySubsequences: true)
            .compactMap { rawSeg -> String? in
                var seg = String(rawSeg)
                    .replacingOccurrences(of: "..", with: "-")
                    .replacingOccurrences(of: "@{", with: "-")
                while seg.hasPrefix(".") || seg.hasPrefix("-") { seg.removeFirst() }
                while seg.hasSuffix(".") || seg.hasSuffix("-") { seg.removeLast() }
                if seg.hasSuffix(".lock") {
                    seg = String(seg.dropLast(5))
                    while seg.hasSuffix(".") || seg.hasSuffix("-") { seg.removeLast() }
                }
                return seg.isEmpty ? nil : seg
            }
        var joined = segments.joined(separator: "/")
        if joined.utf8.count > 120 {
            joined = String(joined.prefix(80))
            while joined.hasSuffix("/") || joined.hasSuffix(".") || joined.hasSuffix("-") {
                joined.removeLast()
            }
        }
        return joined
    }

    private static func sanitizeFolderBase(_ input: String) -> String {
        guard !input.isEmpty else { return "" }
        let forbidden = CharacterSet(charactersIn: "/\\:").union(.controlCharacters).union(.newlines)
        var cleaned = ""
        var prevDash = false
        for scalar in input.unicodeScalars {
            if forbidden.contains(scalar) || CharacterSet.whitespaces.contains(scalar) {
                if !cleaned.isEmpty && !prevDash {
                    cleaned.append("-")
                    prevDash = true
                }
            } else {
                cleaned.unicodeScalars.append(scalar)
                prevDash = false
            }
        }
        while cleaned.hasPrefix(".") || cleaned.hasPrefix("-") { cleaned.removeFirst() }
        while cleaned.hasSuffix(".") || cleaned.hasSuffix("-") { cleaned.removeLast() }
        if cleaned.utf8.count > 80 {
            cleaned = String(cleaned.prefix(60))
            while cleaned.hasSuffix(".") || cleaned.hasSuffix("-") { cleaned.removeLast() }
        }
        return cleaned
    }

    private static func nextUniqueName(prefix: String, startingAt start: Int, existingLower: Set<String>) -> String {
        var index = start
        while index < 10_000 {
            let candidate = "\(prefix)\(index)"
            if !existingLower.contains(candidate.lowercased()) {
                return candidate
            }
            index += 1
        }
        return "\(prefix)\(UUID().uuidString.prefix(8).lowercased())"
    }
}

enum WorktreeWorkflow {
    struct Operations: Sendable {
        var repoState: @Sendable (URL) throws -> String
        var headOID: @Sendable (URL) throws -> String
        var currentBranch: @Sendable (URL) throws -> String
        var localBranches: @Sendable (URL) throws -> [String]
        var hasUncommittedChanges: @Sendable (URL) -> Bool
        var baseOID: @Sendable (URL, URL, String?) throws -> String
        var createWorktree: @Sendable (URL, URL, String, String?, String?) throws -> GitWorktrees.Created
        var existingFolderNames: @Sendable (URL) -> Set<String>
    }

    static func liveOperations() -> Operations {
        Operations(
            repoState: { url in
                try GitOperations.run(url, "state").trimmingCharacters(in: .whitespacesAndNewlines)
            },
            headOID: { url in
                #if SAUGER_NATIVE_GIT
                try RepositoryReport.action(url, "head-oid").trimmingCharacters(in: .whitespacesAndNewlines)
                #else
                throw Failure("当前构建未启用 libgit2")
                #endif
            },
            currentBranch: { url in
                try GitOperations.run(url, "current").trimmingCharacters(in: .whitespacesAndNewlines)
            },
            localBranches: { url in
                let raw = try GitOperations.run(url, "branches")
                return parseLocalBranches(raw)
            },
            hasUncommittedChanges: { url in
                #if SAUGER_NATIVE_GIT
                guard let status = try? PanelGitStatus.load(url) else { return false }
                return !status.files.isEmpty
                #else
                return false
                #endif
            },
            baseOID: { repo, root, baseSpec in
                try GitWorktrees.baseOID(repository: repo, projectsRoot: root, baseSpec: baseSpec)
            },
            createWorktree: { repo, root, folderName, branch, baseSpec in
                try GitWorktrees.create(
                    repository: repo,
                    projectsRoot: root,
                    folderName: folderName,
                    branch: branch,
                    baseSpec: baseSpec
                )
            },
            existingFolderNames: { root in
                let items = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
                return Set(items)
            }
        )
    }

    static func parseLocalBranches(_ raw: String) -> [String] {
        raw.split(separator: "\n").compactMap { line -> String? in
            let text = String(line)
            let stripped: String
            if text.hasPrefix("* ") || text.hasPrefix("  ") {
                stripped = String(text.dropFirst(2))
            } else {
                stripped = text.trimmingCharacters(in: .whitespaces)
            }
            guard !stripped.isEmpty,
                  !stripped.hasPrefix("remotes/"),
                  !stripped.hasPrefix("(") else { return nil }
            return stripped
        }
    }

    static func inspect(
        group: SidebarProjectGroup,
        source: SidebarWorktreeNode,
        projectsRoot: URL,
        ops: Operations = liveOperations()
    ) -> WorktreeSourceInspection {
        let folders = ops.existingFolderNames(projectsRoot)
        guard group.mainProject.isRepository,
              source.isRepository,
              ProjectWorktreeGrouper.isMainGitDirectory(group.mainProject) else {
            return WorktreeSourceInspection(
                projectID: group.id,
                sourceWorktree: source,
                readiness: .notGitRepository,
                existingBranches: [],
                existingFolderNames: folders
            )
        }

        let branches = Set((try? ops.localBranches(group.mainProject.url)) ?? [])

        do {
            let state = try ops.repoState(group.mainProject.url)
            if state != "none" {
                return WorktreeSourceInspection(
                    projectID: group.id,
                    sourceWorktree: source,
                    readiness: .repositoryBusy(state: state),
                    existingBranches: branches,
                    existingFolderNames: folders
                )
            }
        } catch {
            return WorktreeSourceInspection(
                projectID: group.id,
                sourceWorktree: source,
                readiness: .invalid(reason: error.localizedDescription),
                existingBranches: branches,
                existingFolderNames: folders
            )
        }

        let sourceOID: String
        do {
            sourceOID = try ops.headOID(source.url)
        } catch {
            return WorktreeSourceInspection(
                projectID: group.id,
                sourceWorktree: source,
                readiness: .invalid(reason: error.localizedDescription),
                existingBranches: branches,
                existingFolderNames: folders
            )
        }

        let sourceBranch = (try? ops.currentBranch(source.url))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }

        if sourceOID.isEmpty {
            return WorktreeSourceInspection(
                projectID: group.id,
                sourceWorktree: source,
                readiness: .emptyRepository(unbornBranch: sourceBranch),
                existingBranches: branches,
                existingFolderNames: folders
            )
        }

        let detached = sourceBranch == nil
        do {
            // Verify the exact commit OID exists in the shared object database of the main repository.
            let verifiedSHA = try ops.baseOID(group.mainProject.url, projectsRoot, sourceOID)
            let dirty = ops.hasUncommittedChanges(source.url)
            var mergedBranches = branches
            if let sourceBranch { mergedBranches.insert(sourceBranch) }
            return WorktreeSourceInspection(
                projectID: group.id,
                sourceWorktree: source,
                readiness: .ready(
                    branch: sourceBranch,
                    headSHA: verifiedSHA,
                    detached: detached,
                    hasUncommittedChanges: dirty
                ),
                existingBranches: mergedBranches,
                existingFolderNames: folders
            )
        } catch {
            return WorktreeSourceInspection(
                projectID: group.id,
                sourceWorktree: source,
                readiness: .invalid(reason: error.localizedDescription),
                existingBranches: branches,
                existingFolderNames: folders
            )
        }
    }

    /// Creates a real linked worktree from the selected worktree's exact current HEAD commit.
    /// Defaults to detached HEAD (`branch: nil`) so no new branch is created, no existing branch
    /// is modified, and creating from a detached worktree works seamlessly.
    static func create(
        group: SidebarProjectGroup,
        source: SidebarWorktreeNode,
        projectsRoot: URL,
        folderInput: String,
        branchInput: String? = nil,
        ops: Operations = liveOperations()
    ) throws -> GitWorktrees.Created {
        let inspection = inspect(group: group, source: source, projectsRoot: projectsRoot, ops: ops)
        guard case .ready(_, let headSHA, _, _) = inspection.readiness else {
            throw Failure(inspection.readiness.issueMessage ?? "无法创建工作树")
        }
        let explicitBranch = branchInput?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let explicitBranch, !explicitBranch.isEmpty {
            let resolved = try WorktreeNaming.resolveAndValidate(
                folderInput: folderInput,
                branchInput: explicitBranch,
                projectID: group.id,
                existingFolders: inspection.existingFolderNames,
                existingBranches: inspection.existingBranches
            )
            return try ops.createWorktree(
                group.mainProject.url,
                projectsRoot,
                resolved.folderName,
                resolved.branchName,
                headSHA
            )
        }
        let resolvedFolder = try WorktreeNaming.resolveFolderName(
            folderInput: folderInput,
            projectID: group.id,
            existingFolders: inspection.existingFolderNames
        )
        return try ops.createWorktree(
            group.mainProject.url,
            projectsRoot,
            resolvedFolder,
            nil,
            headSHA
        )
    }
}

// MARK: - Persistent Project / Worktree Model Defaults & Isolation

enum WorkspaceModelDefaults {
    private static let projectDefaultsKey = "sauger.projectDefaultModel.v1"
    private static let worktreeDefaultsKey = "sauger.worktreeDefaultModel.v1"
    private static let lastWorktreeKey = "sauger.lastSelectedWorktreeByProject.v1"
    private static let parentCacheKey = "sauger.worktreeParentCache.v1"

    static func normalizedEndpoint(_ endpoint: String) -> String {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return (try? Connection.resolve(trimmed).absoluteString) ?? trimmed
    }

    private static func scopedKey(endpoint: String, id: String) -> String {
        normalizedEndpoint(endpoint) + "\n" + id
    }

    private static func cleanModel(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    static func setProjectModel(
        _ modelID: String?,
        projectID: String,
        endpoint: String,
        defaults: UserDefaults = .standard
    ) {
        var map = defaults.dictionary(forKey: projectDefaultsKey) as? [String: String] ?? [:]
        let key = scopedKey(endpoint: endpoint, id: projectID)
        if let clean = cleanModel(modelID) {
            map[key] = clean
        } else {
            map.removeValue(forKey: key)
        }
        defaults.set(map, forKey: projectDefaultsKey)
    }

    static func projectModel(
        projectID: String,
        endpoint: String,
        defaults: UserDefaults = .standard
    ) -> String? {
        let map = defaults.dictionary(forKey: projectDefaultsKey) as? [String: String] ?? [:]
        return cleanModel(map[scopedKey(endpoint: endpoint, id: projectID)])
    }

    static func setWorktreeModel(
        _ modelID: String?,
        folderID: String,
        endpoint: String,
        defaults: UserDefaults = .standard
    ) {
        var map = defaults.dictionary(forKey: worktreeDefaultsKey) as? [String: String] ?? [:]
        let key = scopedKey(endpoint: endpoint, id: folderID)
        if let clean = cleanModel(modelID) {
            map[key] = clean
        } else {
            map.removeValue(forKey: key)
        }
        defaults.set(map, forKey: worktreeDefaultsKey)
    }

    static func worktreeModel(
        folderID: String,
        endpoint: String,
        defaults: UserDefaults = .standard
    ) -> String? {
        let map = defaults.dictionary(forKey: worktreeDefaultsKey) as? [String: String] ?? [:]
        return cleanModel(map[scopedKey(endpoint: endpoint, id: folderID)])
    }

    /// Returns an explicitly configured worktree or project default model (nil if inheriting global).
    static func explicitDefaultModel(
        folderID: String,
        projectID: String,
        endpoint: String,
        defaults: UserDefaults = .standard
    ) -> String? {
        if let wt = worktreeModel(folderID: folderID, endpoint: endpoint, defaults: defaults) {
            return wt
        }
        return projectModel(projectID: projectID, endpoint: endpoint, defaults: defaults)
    }

    /// Resolves default model for a worktree: worktree override -> project override -> global model.
    static func defaultModel(
        folderID: String,
        projectID: String,
        endpoint: String,
        globalModel: String,
        defaults: UserDefaults = .standard
    ) -> String {
        explicitDefaultModel(folderID: folderID, projectID: projectID, endpoint: endpoint, defaults: defaults)
            ?? globalModel
    }

    static func chatModelOverride(chatID: String, defaults: UserDefaults = .standard) -> String? {
        cleanModel(defaults.string(forKey: "chatModel." + chatID))
    }

    static func setChatModelOverride(
        _ modelID: String?,
        chatID: String,
        defaults: UserDefaults = .standard
    ) {
        if let clean = cleanModel(modelID) {
            defaults.set(clean, forKey: "chatModel." + chatID)
        } else {
            defaults.removeObject(forKey: "chatModel." + chatID)
        }
    }

    /// Resolves effective model with strict precedence and Bot isolation:
    /// - Bots: per-chat override -> bot.model -> globalModel (NEVER project/worktree default)
    /// - Ordinary chats: per-chat override -> worktree default -> project default -> globalModel
    static func effectiveModel(
        chatID: String?,
        folderID: String?,
        projectID: String?,
        endpoint: String,
        globalModel: String,
        isBot: Bool,
        botModel: String?,
        defaults: UserDefaults = .standard
    ) -> String {
        if let chatID, let explicitChat = chatModelOverride(chatID: chatID, defaults: defaults) {
            return explicitChat
        }
        if isBot {
            return cleanModel(botModel) ?? globalModel
        }
        if let folderID {
            let resolvedProjectID = projectID ?? cachedParentProject(for: folderID, defaults: defaults) ?? folderID
            return defaultModel(
                folderID: folderID,
                projectID: resolvedProjectID,
                endpoint: endpoint,
                globalModel: globalModel,
                defaults: defaults
            )
        }
        return globalModel
    }

    // MARK: - Last Selected Worktree & Parent Cache

    static func setLastSelectedWorktree(
        _ folderID: String,
        projectID: String,
        defaults: UserDefaults = .standard
    ) {
        var map = defaults.dictionary(forKey: lastWorktreeKey) as? [String: String] ?? [:]
        map[projectID] = folderID
        defaults.set(map, forKey: lastWorktreeKey)
    }

    static func lastSelectedWorktree(
        projectID: String,
        defaults: UserDefaults = .standard
    ) -> String? {
        let map = defaults.dictionary(forKey: lastWorktreeKey) as? [String: String] ?? [:]
        return map[projectID]
    }

    static func allLastSelectedWorktrees(defaults: UserDefaults = .standard) -> [String: String] {
        defaults.dictionary(forKey: lastWorktreeKey) as? [String: String] ?? [:]
    }

    static func setCachedParentProject(
        _ projectID: String,
        for folderID: String,
        defaults: UserDefaults = .standard
    ) {
        var map = defaults.dictionary(forKey: parentCacheKey) as? [String: String] ?? [:]
        map[folderID] = projectID
        defaults.set(map, forKey: parentCacheKey)
    }

    static func cachedParentProject(
        for folderID: String,
        defaults: UserDefaults = .standard
    ) -> String? {
        let map = defaults.dictionary(forKey: parentCacheKey) as? [String: String] ?? [:]
        return map[folderID]
    }

    static func allCachedParentProjects(defaults: UserDefaults = .standard) -> [String: String] {
        defaults.dictionary(forKey: parentCacheKey) as? [String: String] ?? [:]
    }

    static func updateParentCache(
        from groups: [SidebarProjectGroup],
        defaults: UserDefaults = .standard
    ) {
        var map = [String: String]()
        for group in groups {
            for node in group.worktrees {
                map[node.folderID] = group.id
            }
        }
        defaults.set(map, forKey: parentCacheKey)
    }
}

// MARK: - Sidebar Visual Classification Helpers

enum ProjectMonogram {
    static func label(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "PR" }
        let separators = CharacterSet(charactersIn: "-_ . /\\")
        let tokens = trimmed.components(separatedBy: separators).filter { !$0.isEmpty }
        if tokens.count >= 2,
           let first = tokens[0].first,
           let second = tokens[1].first,
           first.isASCII && second.isASCII {
            return String([first, second]).uppercased()
        }
        let chars = Array(trimmed.prefix(2))
        return String(chars).uppercased()
    }

    static func paletteIndex(for name: String, paletteCount: Int = 6) -> Int {
        guard paletteCount > 0 else { return 0 }
        var hash: UInt64 = 14695981039346656037
        for byte in name.lowercased().utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return Int(hash % UInt64(paletteCount))
    }
}

enum ModelIconFamily: Equatable, Sendable {
    case openai
    case gemini
    case claude
    case deepseek
    case qwen
    case generic

    static func classify(_ modelID: String) -> ModelIconFamily {
        let lower = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return .generic }
        if lower.contains("gemini") || lower.contains("gemma") || lower.contains("antigravity") ||
            lower.contains("google/") || lower.hasPrefix("google-") {
            return .gemini
        }
        if lower.contains("claude") || lower.contains("anthropic") ||
            lower.contains("sonnet") || lower.contains("opus") || lower.contains("haiku") {
            return .claude
        }
        if lower.contains("gpt") || lower.contains("codex") || lower.contains("openai") ||
            lower.contains("chatgpt") ||
            lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4") ||
            lower.contains("/o1") || lower.contains("/o3") || lower.contains("/o4") {
            return .openai
        }
        if lower.contains("deepseek") {
            return .deepseek
        }
        if lower.contains("qwen") || lower.contains("qwq") {
            return .qwen
        }
        return .generic
    }
}

enum SidebarRelativeTime {
    static func sinceEnd(_ end: Date?, now: Date = Date()) -> String? {
        guard let end, now.timeIntervalSince(end) >= 60 else { return nil }
        return format(end, relativeTo: now)
    }

    static func format(_ date: Date, relativeTo now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return "刚刚" }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(minutes)分钟" }
        let hours = Int(seconds / 3600)
        if hours < 24 { return "\(hours)小时" }
        let days = Int(seconds / 86_400)
        if days < 30 { return "\(days)天" }
        let months = Int(seconds / (86_400 * 30))
        if months < 12 { return "\(months)个月" }
        let years = Int(seconds / (86_400 * 365))
        return "\(max(1, years))年"
    }
}
