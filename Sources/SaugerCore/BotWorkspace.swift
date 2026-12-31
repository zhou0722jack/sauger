import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#if os(Linux)
// Glibc's Swift overlay lacks statx. Foundation's creationDate on Linux is
// ctime and changes on rename, so use the kernel's birth timestamp instead.
@_silgen_name("statx")
private func workspaceStatx(_ fd: Int32, _ path: UnsafePointer<CChar>, _ flags: Int32,
                            _ mask: UInt32, _ output: UnsafeMutableRawPointer) -> Int32
#endif
#elseif os(Windows)
import WinSDK
#endif

/// Durable optional binding from a Bot to an explicit local project directory
/// (either a main worktree / standalone project folder or a specific linked Git worktree).
struct BotProjectBinding: Codable, Equatable, Sendable {
    /// Exact folder name under `<Documents>/项目/` (main repo folder or linked worktree folder).
    let folderID: String
    /// Parent project group ID (equals `folderID` for main worktree or standalone folder).
    let projectID: String
    /// True when bound to the main worktree or standalone project directory; false for a linked worktree.
    let isMainWorktree: Bool
    /// Verified `.git/worktrees/<adminName>` identifier when bound to a linked worktree.
    let worktreeAdminName: String?
    /// Branch name observed when the binding was saved (display fallback only).
    let branchHint: String?
    /// Pinned filesystem identity of the bound directory to detect same-name replacement.
    let directoryFingerprint: String
    /// Pinned Git metadata identity (`none`, `dir:<fp>`, or `file:<fp>:<content>`) to detect repo/worktree replacement.
    let gitFingerprint: String?
    let boundAt: Date

    var displayLocation: String {
        if isMainWorktree || projectID == folderID {
            return "主工作树 · \(folderID)"
        }
        return "\(projectID) / 工作树 \(folderID)"
    }

    var shortBadge: String {
        if isMainWorktree || projectID == folderID {
            return folderID
        }
        return "\(projectID)/\(folderID)"
    }

    func validated() throws -> Self {
        let validFolder = try ProjectStore.validateNameFormat(folderID)
        let validProject = try ProjectStore.validateNameFormat(projectID)
        guard validFolder == folderID, validProject == projectID else {
            throw Failure("绑定项目标识格式无效")
        }
        let fp = directoryFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fp.isEmpty, fp == directoryFingerprint, fp.utf8.count <= 512,
              fp.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil else {
            throw Failure("绑定目录校验标识无效")
        }
        if let admin = worktreeAdminName {
            guard !admin.isEmpty, admin.utf8.count <= 256,
                  !admin.contains("/"), !admin.contains("\\"), admin != ".", admin != "..",
                  admin.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil else {
                throw Failure("绑定工作树元数据标识无效")
            }
        }
        return self
    }
}

/// Selectable project/worktree target when creating or configuring a Bot binding.
struct BotWorkspaceTarget: Identifiable, Equatable, Sendable {
    let folderID: String
    let projectID: String
    let isMainWorktree: Bool
    let worktreeAdminName: String?
    let branch: String?
    let detached: Bool
    let isRepository: Bool

    var id: String { folderID }

    var displayLocation: String {
        if isMainWorktree || projectID == folderID {
            return isRepository ? "主工作树 · \(folderID)" : "项目目录 · \(folderID)"
        }
        return "\(projectID) / 工作树 \(folderID)"
    }

    init(
        folderID: String,
        projectID: String,
        isMainWorktree: Bool,
        worktreeAdminName: String? = nil,
        branch: String? = nil,
        detached: Bool = false,
        isRepository: Bool = false
    ) {
        self.folderID = folderID
        self.projectID = projectID
        self.isMainWorktree = isMainWorktree
        self.worktreeAdminName = worktreeAdminName
        self.branch = branch
        self.detached = detached
        self.isRepository = isRepository
    }

    init(node: SidebarWorktreeNode, fallbackBranch: String? = nil) {
        self.folderID = node.folderID
        self.projectID = node.projectID
        self.isMainWorktree = node.isMain
        self.worktreeAdminName = node.adminName
        self.branch = node.actualBranch ?? fallbackBranch
        self.detached = node.detached
        self.isRepository = node.isRepository
    }
}

/// Resolved runtime workspace state for a Bot. Fail-closed: broken bindings
/// (`.missing` / `.replaced` / `.unavailable`) never silently fall back to
/// the standalone directory or an unrelated project.
enum BotWorkspaceResolution: Equatable, Sendable {
    case standalone(root: URL, botID: String)
    case bound(binding: BotProjectBinding, root: URL)
    case missing(binding: BotProjectBinding, reason: String)
    case replaced(binding: BotProjectBinding, currentURL: URL, reason: String)
    case unavailable(binding: BotProjectBinding?, reason: String)

    var executionRoot: URL? {
        switch self {
        case .standalone(let root, _): return root
        case .bound(_, let root): return root
        case .missing, .replaced, .unavailable: return nil
        }
    }

    var boundProjectRoot: URL? {
        if case .bound(_, let root) = self { return root }
        return nil
    }

    var binding: BotProjectBinding? {
        switch self {
        case .standalone: return nil
        case .bound(let b, _), .missing(let b, _), .replaced(let b, _, _): return b
        case .unavailable(let b, _): return b
        }
    }

    var workspaceMode: Workspace.Mode {
        switch self {
        case .standalone: return .botIsolated
        case .bound, .missing, .replaced, .unavailable: return .project
        }
    }

    var isStandalone: Bool {
        if case .standalone = self { return true }
        return false
    }

    var isBoundHealthy: Bool {
        if case .bound = self { return true }
        return false
    }

    var isBrokenBinding: Bool {
        switch self {
        case .missing, .replaced, .unavailable: return true
        case .standalone, .bound: return false
        }
    }

    var isHealthy: Bool {
        executionRoot != nil
    }

    var issueMessage: String? {
        switch self {
        case .standalone, .bound: return nil
        case .missing(_, let reason), .replaced(_, _, let reason), .unavailable(_, let reason):
            return reason
        }
    }

    /// Stable scope identifier used by BotRuntime, BotWorkers, BotRunBinding, BotSchedules, etc.
    /// Distinct from all real project folder names when standalone; nil when binding is broken.
    var scopeProjectID: String? {
        switch self {
        case .standalone(_, let botID):
            return BotWorkspace.standaloneScopeID(botID: botID)
        case .bound(let binding, _):
            return binding.folderID
        case .missing, .replaced, .unavailable:
            return nil
        }
    }

    var displayLocation: String {
        switch self {
        case .standalone:
            return "独立工作空间（Bot 专属目录）"
        case .bound(let binding, _):
            return binding.displayLocation
        case .missing(let binding, _):
            return "绑定目录丢失 · \(binding.folderID)"
        case .replaced(let binding, _, _):
            return "绑定目录已同名替换 · \(binding.folderID)"
        case .unavailable(let binding, _):
            if let binding { return "工作空间不可用 · \(binding.folderID)" }
            return "工作空间不可用"
        }
    }

    var shortLocationBadge: String {
        switch self {
        case .standalone:
            return "独立空间"
        case .bound(let binding, _):
            return binding.shortBadge
        case .missing(let binding, _):
            return "丢失 · \(binding.folderID)"
        case .replaced(let binding, _, _):
            return "已替换 · \(binding.folderID)"
        case .unavailable:
            return "不可用"
        }
    }

    func matches(expectedBinding: BotProjectBinding?, root: URL) -> Bool {
        guard let activeRoot = executionRoot else { return false }
        return binding == expectedBinding &&
            activeRoot.standardizedFileURL.resolvingSymlinksInPath().path ==
            root.standardizedFileURL.resolvingSymlinksInPath().path
    }
}

/// Manages per-Bot persistent workspaces, optional project/worktree bindings,
/// filesystem identity pinning (for missing / same-name replacement detection),
/// active-work guards, and legacy chat migration tracking.
enum BotWorkspace {
    static let standaloneScopePrefix = "bot-workspace-"
    private static let bindingKeyPrefix = "binding-"
    private static let legacyMigratedKeyPrefix = "legacy-migrated-"

    static func standaloneScopeID(botID: String) -> String {
        standaloneScopePrefix + botID
    }

    static func isStandaloneScopeID(_ value: String) -> Bool {
        guard value.hasPrefix(standaloneScopePrefix) else { return false }
        let suffix = String(value.dropFirst(standaloneScopePrefix.count))
        return UUID(uuidString: suffix) != nil
    }

    private static func bindingKey(_ botID: String) -> String {
        bindingKeyPrefix + botID
    }

    private static func migratedKey(_ botID: String) -> String {
        legacyMigratedKeyPrefix + botID
    }

    static func loadBinding(botID: String, store: BotStore = .shared) throws -> BotProjectBinding? {
        guard UUID(uuidString: botID) != nil else { throw Failure("无效的 Bot 标识") }
        guard let saved = try store.load(bindingKey(botID), as: BotProjectBinding.self) else {
            return nil
        }
        return try saved.validated()
    }

    /// Returns true if this Bot has any in-flight DAG dispatches or running workers in `BotStore`.
    static func hasActiveWork(botID: String, store: BotStore = .shared) throws -> Bool {
        guard UUID(uuidString: botID) != nil else { return false }
        let runs = try BotRuns(store: store).list(botID: botID)
        if runs.contains(where: { BotRunBinding.isBusy($0) }) {
            return true
        }
        let workers = try BotWorkers(botID: botID, project: "", endpoint: "", store: store).list(allScopes: true)
        if workers.contains(where: { $0.status == .running }) {
            return true
        }
        return false
    }

    /// Binds a Bot to a verified project directory or linked worktree under `projectStore`,
    /// pinning its directory and Git metadata fingerprints. Refuses if the Bot has active work.
    @discardableResult
    static func bind(
        botID: String,
        target: BotWorkspaceTarget,
        projectStore: ProjectStore,
        store: BotStore = .shared,
        allowWhileBusy: Bool = false
    ) throws -> BotProjectBinding {
        guard UUID(uuidString: botID) != nil else { throw Failure("无效的 Bot 标识") }
        return try store.transaction {
            guard try store.bots().contains(where: { $0.id == botID }) else {
                throw Failure("Bot 不存在或已移除，无法绑定项目")
            }
            if !allowWhileBusy, try hasActiveWork(botID: botID, store: store) {
                throw Failure("该 Bot 有正在执行的任务或子代理，请等待完成后再切换项目绑定")
            }
            let url = try validatedProjectDirectory(folderID: target.folderID, in: projectStore)
            let dirFP = try directoryFingerprint(url)
            let gitFP = try gitFingerprint(url)
            let binding = try BotProjectBinding(
                folderID: target.folderID,
                projectID: target.projectID,
                isMainWorktree: target.isMainWorktree,
                worktreeAdminName: target.worktreeAdminName,
                branchHint: target.branch,
                directoryFingerprint: dirFP,
                gitFingerprint: gitFP,
                boundAt: Date()
            ).validated()
            try store.save(binding, for: bindingKey(botID))
            return binding
        }
    }

    /// Explicitly rebinds a `.replaced` Bot binding to the current directory at the same folder name
    /// after the user confirms the replacement. Never invoked silently.
    @discardableResult
    static func rebindReplaced(
        botID: String,
        projectStore: ProjectStore,
        store: BotStore = .shared
    ) throws -> BotProjectBinding {
        guard UUID(uuidString: botID) != nil else { throw Failure("无效的 Bot 标识") }
        return try store.transaction {
            guard let existing = try loadBinding(botID: botID, store: store) else {
                throw Failure("该 Bot 当前未绑定项目")
            }
            if try hasActiveWork(botID: botID, store: store) {
                throw Failure("该 Bot 有正在执行的任务或子代理，请等待完成后再重新绑定")
            }
            let url = try validatedProjectDirectory(folderID: existing.folderID, in: projectStore)
            let dirFP = try directoryFingerprint(url)
            let gitFP = try gitFingerprint(url)
            let isLinkedFile = ProjectLayout.descriptor(for: url).layout == .legacyLinkedWorktree
            let updated = try BotProjectBinding(
                folderID: existing.folderID,
                projectID: isLinkedFile ? existing.projectID : existing.folderID,
                isMainWorktree: !isLinkedFile,
                worktreeAdminName: isLinkedFile ? existing.worktreeAdminName : nil,
                branchHint: existing.branchHint,
                directoryFingerprint: dirFP,
                gitFingerprint: gitFP,
                boundAt: Date()
            ).validated()
            try store.save(updated, for: bindingKey(botID))
            return updated
        }
    }

    /// Only change fingerprints on a binding that still matches the pre-migration snapshot.
    /// A replaced or rebound workspace must never be silently adopted by a migration.
    static func setMigrationBinding(botID: String, from expected: BotProjectBinding,
                                    to replacement: BotProjectBinding, store: BotStore) throws {
        try store.transaction {
            guard UUID(uuidString: botID) != nil, expected.folderID == replacement.folderID,
                  let current = try loadBinding(botID: botID, store: store) else {
                throw Failure("迁移时 Bot 绑定已移除")
            }
            if current == replacement { return }
            guard current == expected, try !hasActiveWork(botID: botID, store: store) else {
                throw Failure("迁移时 Bot 绑定已变更或正在执行任务")
            }
            try store.save(try replacement.validated(), for: bindingKey(botID))
            guard try loadBinding(botID: botID, store: store) == replacement else {
                throw Failure("Bot 绑定写入校验失败")
            }
        }
    }

    /// Removes the Bot's project binding so it returns to its own isolated standalone workspace.
    /// Existing runs, workers, schedules, groups, and legacy chats retain their original scopes.
    static func unbind(botID: String, store: BotStore = .shared) throws {
        guard UUID(uuidString: botID) != nil else { throw Failure("无效的 Bot 标识") }
        try store.transaction {
            if try hasActiveWork(botID: botID, store: store) {
                throw Failure("该 Bot 有正在执行的任务或子代理，请等待完成后再解除项目绑定")
            }
            try store.remove(bindingKey(botID))
        }
    }

    /// Resolves a Bot's real working directory fail-closed.
    /// - Unbound -> `.standalone(root: BotFiles.root, botID: botID)` (works even with zero projects!)
    /// - Bound & verified -> `.bound(binding, root)`
    /// - Bound & deleted/moved -> `.missing(binding, reason)` (NO fallback!)
    /// - Bound & replaced by another directory/symlink/repo at same name -> `.replaced(binding, currentURL, reason)` (NO fallback!)
    static func resolve(
        botID: String,
        store: BotStore = .shared,
        projectStore: ProjectStore?,
        filesDirectory: URL? = nil
    ) -> BotWorkspaceResolution {
        guard UUID(uuidString: botID) != nil else {
            return .unavailable(binding: nil, reason: "无效的 Bot 标识")
        }
        let savedBinding: BotProjectBinding?
        do {
            savedBinding = try loadBinding(botID: botID, store: store)
        } catch {
            return .unavailable(binding: nil, reason: "读取 Bot 项目绑定失败：\(error.localizedDescription)")
        }

        guard let binding = savedBinding else {
            do {
                let files = try BotFiles(botID: botID, directory: filesDirectory)
                return .standalone(root: files.root, botID: files.botID)
            } catch {
                return .unavailable(binding: nil, reason: "无法初始化 Bot 独立工作空间：\(error.localizedDescription)")
            }
        }

        guard let projectStore else {
            return .unavailable(
                binding: binding,
                reason: "项目目录不可用，无法验证已绑定的「\(binding.displayLocation)」。系统不会静默回落到其他目录。"
            )
        }

        let candidate = projectStore.root.appendingPathComponent(binding.folderID, isDirectory: true)
        let fm = FileManager.default

        if isSymbolicLink(candidate) {
            return .replaced(
                binding: binding,
                currentURL: candidate,
                reason: "已绑定的「\(binding.displayLocation)」已变为符号链接，已阻止访问且未静默回落。请在 Bot 设置中重新选择项目或解除绑定。"
            )
        }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: candidate.path, isDirectory: &isDir) else {
            return .missing(
                binding: binding,
                reason: "已绑定的「\(binding.displayLocation)」已移动、重命名或删除。系统不会静默回落到独立空间或其他项目，请在 Bot 设置中重新绑定或解除绑定。"
            )
        }
        guard isDir.boolValue else {
            return .replaced(
                binding: binding,
                currentURL: candidate,
                reason: "已绑定的「\(binding.displayLocation)」位置已不再是文件夹，已阻止访问且未静默回落。请重新绑定或解除绑定。"
            )
        }

        do {
            let verifiedURL = try validatedProjectDirectory(folderID: binding.folderID, in: projectStore)
            let currentDirFP = try directoryFingerprint(verifiedURL)
            let currentGitFP = try gitFingerprint(verifiedURL)
            if currentDirFP != binding.directoryFingerprint {
                return .replaced(
                    binding: binding,
                    currentURL: verifiedURL,
                    reason: "已绑定的「\(binding.displayLocation)」已被同名新目录替换。为避免上下文错位或误操作，已阻止自动访问且未静默回落。请确认重新绑定、切换项目或解除绑定。"
                )
            }
            if let expectedGitFP = binding.gitFingerprint, currentGitFP != expectedGitFP {
                return .replaced(
                    binding: binding,
                    currentURL: verifiedURL,
                    reason: "已绑定的「\(binding.displayLocation)」的 Git 仓库或工作树结构已变化。已阻止自动访问且未静默回落，请确认重新绑定、切换项目或解除绑定。"
                )
            }
            return .bound(binding: binding, root: verifiedURL)
        } catch {
            return .unavailable(
                binding: binding,
                reason: "无法校验已绑定的「\(binding.displayLocation)」：\(error.localizedDescription)"
            )
        }
    }

    // MARK: - Legacy Chat Migration Tracking

    static func migratedLegacyChatIDs(botID: String, store: BotStore = .shared) -> Set<String> {
        guard UUID(uuidString: botID) != nil else { return [] }
        let list = (try? store.load(migratedKey(botID), as: [String].self)) ?? []
        return Set(list)
    }

    static func markLegacyChatMigrated(botID: String, legacyChatID: String, store: BotStore = .shared) throws {
        guard UUID(uuidString: botID) != nil, !legacyChatID.isEmpty else { return }
        try store.transaction {
            var list = (try? store.load(migratedKey(botID), as: [String].self)) ?? []
            if !list.contains(legacyChatID) {
                list.append(legacyChatID)
                try store.save(list, for: migratedKey(botID))
            }
        }
    }

    // MARK: - Directory Validation & Fingerprinting

    static func validatedProjectDirectory(folderID: String, in projectStore: ProjectStore) throws -> URL {
        _ = try ProjectStore.validateNameFormat(folderID)
        let rootCanonical = projectStore.root.standardizedFileURL.resolvingSymlinksInPath()
        let containerCandidate = projectStore.root.appendingPathComponent(folderID, isDirectory: true)
        guard !isSymbolicLink(containerCandidate) else {
            throw Failure("不允许绑定符号链接目录")
        }
        let project = try projectStore.project(named: folderID)
        guard !isSymbolicLink(project.containerURL), !isSymbolicLink(project.url) else {
            throw Failure("不允许绑定符号链接目录")
        }
        let resolved = project.url.standardizedFileURL.resolvingSymlinksInPath()
        let rootParts = rootCanonical.pathComponents
        let childParts = resolved.pathComponents
        if project.layout == .containerGit {
            guard childParts == rootParts + [folderID, ProjectLayout.containerMainName] else {
                throw Failure("绑定目标超出项目根目录")
            }
        } else {
            guard childParts == rootParts + [folderID] else {
                throw Failure("绑定目标超出项目根目录")
            }
        }
        return resolved
    }

    static func isSymbolicLink(_ url: URL) -> Bool {
        let path = cleanFilePath(url)
        let fm = FileManager.default
        if (try? fm.destinationOfSymbolicLink(atPath: path)) != nil {
            return true
        }
        return (try? fm.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    private static func cleanFilePath(_ url: URL) -> String {
        var path = url.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    /// Returns a stable per-directory filesystem identity that changes if a directory
    /// is deleted and recreated with the exact same folder name.
    static func directoryFingerprint(_ url: URL, forMigration: Bool = false) throws -> String {
        guard url.isFileURL else { throw Failure("工作目录必须是本地文件目录") }
        guard !isSymbolicLink(url) else { throw Failure("不允许使用符号链接作为工作目录") }
        #if canImport(Darwin)
        var st = stat()
        let rc = cleanFilePath(url).withCString { lstat($0, &st) }
        guard rc == 0 else { throw Failure("无法读取目录标识") }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { throw Failure("目标不是本地文件夹") }
        let id = "darwin:\(st.st_dev):\(st.st_ino)"
        // Keep existing persisted Bot fingerprints readable. New transaction
        // records additionally pin birth time to guard against inode reuse.
        return forMigration ? "\(id):\(st.st_birthtimespec.tv_sec):\(st.st_birthtimespec.tv_nsec)" : id
        #elseif canImport(Glibc)
        var st = stat()
        let rc = cleanFilePath(url).withCString { lstat($0, &st) }
        guard rc == 0 else { throw Failure("无法读取目录标识") }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { throw Failure("目标不是本地文件夹") }
        return "linux:\(st.st_dev):\(st.st_ino)" + birthTimeSuffix(url)
        #elseif os(Windows)
        return try windowsEntryFingerprint(url, expectDirectory: true)
        #else
        let attrs = try FileManager.default.attributesOfItem(atPath: cleanFilePath(url))
        guard attrs[.type] as? FileAttributeType == .typeDirectory else {
            throw Failure("目标不是本地文件夹")
        }
        let created = (attrs[.creationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "fallback:\(url.standardizedFileURL.resolvingSymlinksInPath().path):\(created)"
        #endif
    }

    #if canImport(Glibc)
    private static func birthTimeSuffix(_ url: URL) -> String {
        #if os(Linux)
        // Linux UAPI struct statx is 256 bytes. stx_mask is at 0x00,
        // stx_btime (seconds, nanoseconds) at 0x50, 0x58.
        let birthTime: UInt32 = 0x800
        return withUnsafeTemporaryAllocation(of: UInt64.self, capacity: 32) { buffer in
            let raw = UnsafeMutableRawBufferPointer(buffer)
            guard cleanFilePath(url).withCString({
                workspaceStatx(AT_FDCWD, $0, AT_SYMLINK_NOFOLLOW, birthTime, raw.baseAddress!)
            }) == 0, raw.load(as: UInt32.self) & birthTime != 0 else { return "" }
            return ":\(raw.load(fromByteOffset: 0x50, as: Int64.self)):\(raw.load(fromByteOffset: 0x58, as: UInt32.self))"
        }
        #else
        return ""
        #endif
    }
    #endif

    static func regularFileFingerprint(_ url: URL, forMigration: Bool = false) throws -> String {
        guard url.isFileURL, !isSymbolicLink(url) else { throw Failure("无效的 Git 元数据文件") }
        #if canImport(Darwin)
        var st = stat()
        let rc = cleanFilePath(url).withCString { lstat($0, &st) }
        guard rc == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1 else {
            throw Failure("无效的 Git 元数据文件")
        }
        let id = "darwin:\(st.st_dev):\(st.st_ino)"
        return forMigration ? "\(id):\(st.st_birthtimespec.tv_sec):\(st.st_birthtimespec.tv_nsec)" : id
        #elseif canImport(Glibc)
        var st = stat()
        let rc = cleanFilePath(url).withCString { lstat($0, &st) }
        guard rc == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1 else {
            throw Failure("无效的 Git 元数据文件")
        }
        return "linux:\(st.st_dev):\(st.st_ino)" + birthTimeSuffix(url)
        #elseif os(Windows)
        return try windowsEntryFingerprint(url, expectDirectory: false)
        #else
        let attrs = try FileManager.default.attributesOfItem(atPath: cleanFilePath(url))
        guard attrs[.type] as? FileAttributeType == .typeRegular else {
            throw Failure("无效的 Git 元数据文件")
        }
        let created = (attrs[.creationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "fallback:\(url.standardizedFileURL.resolvingSymlinksInPath().path):\(created)"
        #endif
    }

    #if os(Windows)
    private static func windowsEntryFingerprint(_ url: URL, expectDirectory: Bool) throws -> String {
        let nativePath: String = url.withUnsafeFileSystemRepresentation { ptr in
            guard let ptr else { return "" }
            return String(cString: ptr)
        }
        guard !nativePath.isEmpty else { throw Failure("无法解析本地路径") }
        let wide = Array(nativePath.utf16) + [0]
        let handle = wide.withUnsafeBufferPointer { buf in
            CreateFileW(
                buf.baseAddress,
                0,
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil,
                DWORD(OPEN_EXISTING),
                DWORD(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT),
                nil
            )
        }
        guard handle != INVALID_HANDLE_VALUE, let handle else {
            throw Failure("无法访问目标路径")
        }
        defer { CloseHandle(handle) }
        var info = BY_HANDLE_FILE_INFORMATION()
        guard GetFileInformationByHandle(handle, &info) else {
            throw Failure("无法读取文件系统标识")
        }
        if (info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT)) != 0 {
            throw Failure("不允许访问符号链接或重解析点")
        }
        let isDir = (info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY)) != 0
        guard isDir == expectDirectory else {
            throw Failure(expectDirectory ? "目标不是本地文件夹" : "目标不是普通文件")
        }
        return "win:\(info.dwVolumeSerialNumber):\(info.nFileIndexHigh):\(info.nFileIndexLow)"
    }
    #endif

    static func gitFingerprint(_ url: URL) throws -> String {
        let gitURL = url.appendingPathComponent(".git", isDirectory: false)
        if isSymbolicLink(gitURL) {
            throw Failure("不允许绑定包含符号链接 .git 的目录")
        }
        let desc = ProjectLayout.descriptor(for: url)
        if desc.layout == .containerGit, let gitDir = desc.gitDirURL {
            if isSymbolicLink(gitDir) {
                throw Failure("不允许绑定包含符号链接 Git 元数据的目录")
            }
            let mainGitFP = try regularFileFingerprint(gitURL)
            let gitDirFP = try directoryFingerprint(gitDir)
            return "container:\(mainGitFP):\(gitDirFP):gitdir: ../git"
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: cleanFilePath(gitURL)) else {
            return "none"
        }
        let attrs = try fm.attributesOfItem(atPath: cleanFilePath(gitURL))
        guard let kind = attrs[.type] as? FileAttributeType else {
            throw Failure("无法识别目录中的 .git 类型")
        }
        if kind == .typeDirectory {
            return "dir:" + (try directoryFingerprint(gitURL))
        }
        if kind == .typeRegular {
            let fp = try regularFileFingerprint(gitURL)
            let data = try Data(contentsOf: gitURL)
            guard data.count <= 4096, let raw = String(data: data, encoding: .utf8) else {
                throw Failure("无效的链接工作树 .git 文件")
            }
            let pointer = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return "file:\(fp):\(pointer)"
        }
        throw Failure("不支持的 .git 文件类型")
    }
}
