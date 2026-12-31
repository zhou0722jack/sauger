import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Authoritative detector and path resolver for Sauger project layouts under
/// `Documents/项目/<项目名>/`.
///
/// Supported layouts (all usable without forcing migration):
/// - `.containerGit`: New visible container layout:
///   `项目/<项目名>/{git/, main/, Builds/, IPA/}` with `main/.git` regular file
///   containing exact relative pointer `gitdir: ../git`.
/// - `.legacyGit`: Legacy repository with `项目/<项目名>/.git/` directory.
/// - `.legacyLinkedWorktree`: Sibling linked worktree with `项目/<工作树名>/.git`
///   regular file pointing into a main repository's `worktrees/<admin>`.
/// - `.plainFolder`: Plain non-Git local folder.
///
/// Strict non-misclassification invariant:
/// A legacy `.git/` repo or plain folder that happens to contain subdirectories
/// named `git`, `main`, `Builds`, or `IPA` is NEVER misclassified as `.containerGit`.
enum ProjectLayout {
    enum Kind: String, Codable, Equatable, Sendable {
        case containerGit
        case legacyGit
        case legacyLinkedWorktree
        case plainFolder

        var displayTitle: String {
            switch self {
            case .containerGit: return "新结构（git / main / Builds / IPA）"
            case .legacyGit: return "旧版 Git 布局（根目录 .git）"
            case .legacyLinkedWorktree: return "链接工作树"
            case .plainFolder: return "本地普通目录"
            }
        }
    }

    struct Descriptor: Equatable, Sendable {
        let id: String
        let layout: Kind
        /// For `.containerGit`, `Documents/项目/<项目名>`. For legacy/plain/worktree, same as `worktreeURL`.
        let containerURL: URL
        /// The active working directory (`Documents/项目/<项目名>/main` for `.containerGit`; `containerURL` otherwise).
        let worktreeURL: URL
        /// Main repository Git metadata directory (`<container>/git` or `<container>/.git`), `nil` for plain or unverified worktree.
        let gitDirURL: URL?
        /// Visible build output directory (`<container>/Builds`) for `.containerGit`, `nil` otherwise.
        let buildsURL: URL?
        /// Visible IPA directory (`<container>/IPA`) for `.containerGit`, `nil` otherwise.
        let ipaURL: URL?
        /// Parent projects directory (`Documents/项目`).
        let projectsRootURL: URL

        var isRepository: Bool {
            switch layout {
            case .containerGit, .legacyGit, .legacyLinkedWorktree: return true
            case .plainFolder: return false
            }
        }

        var isMainRepository: Bool {
            layout == .containerGit || layout == .legacyGit
        }

        var isContainer: Bool {
            layout == .containerGit
        }

        var isLegacyMigratable: Bool {
            layout == .legacyGit
        }
    }

    static let containerMainName = "main"
    static let containerGitName = "git"
    static let containerBuildsName = "Builds"
    static let containerIPAName = "IPA"
    static let containerGitPointer = "gitdir: ../git\n"
    static let signingKeyPrefix = "sauger-project-v2:"

    private static let fm = FileManager.default
    private static let maxPointerBytes = 4096

    // MARK: - Detection

    /// Inspects a top-level entry directly under `Documents/项目/<id>`.
    /// Never follows a leaf symlink on `<container>` or its Git metadata entries.
    static func inspectContainer(_ rawContainerURL: URL) -> Descriptor {
        let container = normalizePreservingLeaf(rawContainerURL, isDirectory: true)
        let id = container.lastPathComponent
        let projectsRoot = container.deletingLastPathComponent()

        func plain() -> Descriptor {
            Descriptor(
                id: id,
                layout: .plainFolder,
                containerURL: container,
                worktreeURL: container,
                gitDirURL: nil,
                buildsURL: nil,
                ipaURL: nil,
                projectsRootURL: projectsRoot
            )
        }

        guard !isSymbolicLink(container), isDirectory(container) else {
            return plain()
        }

        let rootGit = container.appendingPathComponent(".git", isDirectory: false)
        if entryExists(rootGit) {
            if isSymbolicLink(rootGit) {
                return plain()
            }
            if isDirectory(rootGit) {
                let head = rootGit.appendingPathComponent("HEAD", isDirectory: false)
                if !isSymbolicLink(head), isRegularSingleLinkFile(head, maxBytes: maxPointerBytes) {
                    return Descriptor(
                        id: id,
                        layout: .legacyGit,
                        containerURL: container,
                        worktreeURL: container,
                        gitDirURL: rootGit,
                        buildsURL: nil,
                        ipaURL: nil,
                        projectsRootURL: projectsRoot
                    )
                }
                return plain()
            }
            if isRegularFile(rootGit) {
                return Descriptor(
                    id: id,
                    layout: .legacyLinkedWorktree,
                    containerURL: container,
                    worktreeURL: container,
                    gitDirURL: nil,
                    buildsURL: nil,
                    ipaURL: nil,
                    projectsRootURL: projectsRoot
                )
            }
            return plain()
        }

        // Only consider `.containerGit` when `<container>/.git` does NOT exist.
        let gitDir = container.appendingPathComponent(containerGitName, isDirectory: true)
        let mainDir = container.appendingPathComponent(containerMainName, isDirectory: true)
        let mainGit = mainDir.appendingPathComponent(".git", isDirectory: false)

        if isValidContainerGitMetadata(gitDir: gitDir, mainDir: mainDir, mainGitFile: mainGit) {
            return Descriptor(
                id: id,
                layout: .containerGit,
                containerURL: container,
                worktreeURL: mainDir,
                gitDirURL: gitDir,
                buildsURL: container.appendingPathComponent(containerBuildsName, isDirectory: true),
                ipaURL: container.appendingPathComponent(containerIPAName, isDirectory: true),
                projectsRootURL: projectsRoot
            )
        }

        return plain()
    }

    /// Resolves a layout descriptor given either a working-tree URL (e.g. `项目/Alpha/main`,
    /// `项目/Legacy`, `项目/Alpha-wt`) or a container URL (`项目/Alpha`).
    static func descriptor(for url: URL) -> Descriptor {
        let normalized = normalizePreservingLeaf(url, isDirectory: true)
        if normalized.lastPathComponent == containerMainName, !isSymbolicLink(normalized) {
            let parent = normalized.deletingLastPathComponent()
            if !isSymbolicLink(parent) {
                let candidate = inspectContainer(parent)
                if candidate.layout == .containerGit {
                    return candidate
                }
            }
        }
        return inspectContainer(normalized)
    }

    /// Stable project identifier for any workspace/worktree/container URL.
    /// Never returns `"main"` for `.containerGit` projects (`项目/Alpha/main` -> `"Alpha"`),
    /// while still returning `"main"` if a legacy project is literally named `项目/main`.
    static func projectID(for url: URL) -> String {
        descriptor(for: url).id
    }

    /// Returns the `Documents/项目` parent directory for either a container worktree
    /// (`项目/<id>/main` -> `项目`) or a legacy/plain/linked-worktree directory (`项目/<id>` -> `项目`).
    static func projectsRoot(for url: URL) -> URL {
        descriptor(for: url).projectsRootURL
    }

    /// Stable signing configuration key that survives both iOS sandbox container UUID
    /// prefix changes and legacy -> container migration for projects under `项目/`.
    /// For ad-hoc directories outside `项目/` (such as isolated unit-test fixtures),
    /// falls back to the canonical path to preserve fixture isolation.
    static func stableSigningKey(for workspaceRoot: URL) -> String {
        let desc = descriptor(for: workspaceRoot)
        if desc.projectsRootURL.lastPathComponent == "项目" {
            return signingKeyPrefix + desc.id
        }
        return workspaceRoot.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Candidate historical keys to check when reading legacy signing preferences for a workspace.
    static func legacySigningKeys(for workspaceRoot: URL) -> [String] {
        let canonicalWorktree = workspaceRoot.standardizedFileURL.resolvingSymlinksInPath().path
        let desc = descriptor(for: workspaceRoot)
        let canonicalContainer = desc.containerURL.standardizedFileURL.resolvingSymlinksInPath().path
        var keys = [String]()
        let stable = stableSigningKey(for: workspaceRoot)
        keys.append(stable)
        if !keys.contains(canonicalWorktree) { keys.append(canonicalWorktree) }
        if !keys.contains(canonicalContainer) { keys.append(canonicalContainer) }
        return keys
    }

    /// Returns true if `gitDir` + `mainDir` + `mainGitFile` form an exact, un-symlinked
    /// Sauger split container repository.
    static func isValidContainerGitMetadata(gitDir: URL, mainDir: URL, mainGitFile: URL) -> Bool {
        guard !isSymbolicLink(gitDir), isDirectory(gitDir),
              !isSymbolicLink(mainDir), isDirectory(mainDir),
              !isSymbolicLink(mainGitFile) else {
            return false
        }
        // Main git directory must never be a linked worktree admin dir.
        let commondir = gitDir.appendingPathComponent("commondir", isDirectory: false)
        if entryExists(commondir) {
            return false
        }
        let head = gitDir.appendingPathComponent("HEAD", isDirectory: false)
        guard !isSymbolicLink(head), isRegularSingleLinkFile(head, maxBytes: maxPointerBytes) else {
            return false
        }
        let config = gitDir.appendingPathComponent("config", isDirectory: false)
        let objects = gitDir.appendingPathComponent("objects", isDirectory: true)
        let hasConfig = isRegularSingleLinkFile(config, maxBytes: Int.max)
        let hasObjects = isDirectory(objects)
        guard hasConfig || hasObjects, !entryExists(config) || hasConfig,
              !entryExists(objects) || hasObjects else {
            return false
        }
        guard let pointer = readSmallUTF8File(mainGitFile, maxBytes: maxPointerBytes) else {
            return false
        }
        let trimmed = stripTrailingNewlines(pointer)
        return trimmed == "gitdir: ../git" || trimmed == "gitdir: ../git/"
    }

    /// Safely reads `HEAD` (symbolic local branch or detached 40/64-hex SHA) from a verified
    /// main Git directory without following symlinks or reading oversized/hardlinked files.
    static func readMainHead(gitDir: URL) -> (branch: String?, detached: Bool) {
        guard !isSymbolicLink(gitDir), isDirectory(gitDir) else {
            return (nil, false)
        }
        let headURL = gitDir.appendingPathComponent("HEAD", isDirectory: false)
        guard let raw = readSmallUTF8File(headURL, maxBytes: maxPointerBytes) else {
            return (nil, false)
        }
        let text = stripTrailingNewlines(raw)
        guard !text.isEmpty, text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            return (nil, false)
        }
        if text.hasPrefix("ref:") {
            let target = text.dropFirst(4).trimmingCharacters(in: .whitespaces)
            if target.hasPrefix("refs/heads/") {
                let branch = String(target.dropFirst("refs/heads/".count))
                return branch.isEmpty ? (nil, false) : (branch, false)
            }
            return (nil, false)
        }
        let lower = text.lowercased()
        if (lower.utf8.count == 40 || lower.utf8.count == 64),
           lower.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
            return (nil, true)
        }
        return (nil, false)
    }

    // MARK: - Low-Level Safe Filesystem Helpers

    static func cleanPath(_ url: URL) -> String {
        var path = url.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    static func normalizePreservingLeaf(_ url: URL, isDirectory: Bool) -> URL {
        let std = url.standardizedFileURL
        let parent = std.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        let leaf = std.lastPathComponent
        if leaf.isEmpty || leaf == "/" {
            return std.resolvingSymlinksInPath()
        }
        return parent.appendingPathComponent(leaf, isDirectory: isDirectory)
    }

    static func isSymbolicLink(_ url: URL) -> Bool {
        let path = cleanPath(url)
        if (try? fm.destinationOfSymbolicLink(atPath: path)) != nil {
            return true
        }
        return (try? fm.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    static func entryExists(_ url: URL) -> Bool {
        let path = cleanPath(url)
        if (try? fm.destinationOfSymbolicLink(atPath: path)) != nil {
            return true
        }
        return fm.fileExists(atPath: path)
    }

    static func isDirectory(_ url: URL) -> Bool {
        let path = cleanPath(url)
        guard !isSymbolicLink(url) else { return false }
        return (try? fm.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeDirectory
    }

    static func isRegularFile(_ url: URL) -> Bool {
        let path = cleanPath(url)
        guard !isSymbolicLink(url) else { return false }
        return (try? fm.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeRegular
    }

    static func isRegularSingleLinkFile(_ url: URL, maxBytes: Int) -> Bool {
        let path = cleanPath(url)
        guard !isSymbolicLink(url),
              let attrs = try? fm.attributesOfItem(atPath: path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.intValue,
              (1...maxBytes).contains(size) else {
            return false
        }
        #if os(Windows)
        let refOK = (attrs[.referenceCount] as? NSNumber)?.intValue ?? 1 == 1
        #else
        let refOK = (attrs[.referenceCount] as? NSNumber)?.intValue == 1
        #endif
        return refOK
    }

    static func readSmallUTF8File(_ url: URL, maxBytes: Int = 4096) -> String? {
        guard let data = readSmallFileData(url, maxBytes: maxBytes),
              !data.contains(0),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }

    static func readSmallFileData(_ url: URL, maxBytes: Int = 4096) -> Data? {
        let path = cleanPath(url)
        #if canImport(Darwin) || canImport(Glibc)
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_nlink == 1,
              st.st_size >= 1,
              st.st_size <= off_t(maxBytes) else {
            return nil
        }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: min(64 << 10, maxBytes + 1))
        while true {
            let remaining = min(buf.count, (maxBytes + 1) - data.count)
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return read(fd, base, remaining)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            data.append(contentsOf: buf.prefix(n))
            if data.count > maxBytes { return nil }
        }
        return data.isEmpty ? nil : data
        #else
        guard isRegularSingleLinkFile(url, maxBytes: maxBytes),
              let data = try? Data(contentsOf: url),
              (1...maxBytes).contains(data.count) else {
            return nil
        }
        return data
        #endif
    }

    static func stripTrailingNewlines(_ value: String) -> String {
        var s = value
        while s.hasSuffix("\n") || s.hasSuffix("\r") {
            s.removeLast()
        }
        return s
    }

    /// Strips any `worktree = ...` entry inside `[core]` of a Git config file while preserving
    /// all other sections, remotes, branches, and formatting verbatim.
    static func stripCoreWorktree(from configText: String) -> String {
        let lineEnding = configText.contains("\r\n") ? "\r\n" : "\n"
        let lines = configText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        var inCore = false
        var kept = [String]()
        kept.reserveCapacity(lines.count)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                inCore = trimmed.lowercased() == "[core]"
                kept.append(line)
                continue
            }
            if inCore {
                let lower = trimmed.lowercased()
                if lower.hasPrefix("worktree") {
                    let after = lower.dropFirst("worktree".count).trimmingCharacters(in: .whitespaces)
                    if after.hasPrefix("=") {
                        continue
                    }
                }
            }
            kept.append(line)
        }
        return kept.joined(separator: lineEnding)
    }

    /// Reads any configured `core.worktree` value from a Git config file, or `nil` if unset.
    static func readCoreWorktree(from configText: String) -> String? {
        let lines = configText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        var inCore = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                inCore = trimmed.lowercased() == "[core]"
                continue
            }
            if inCore {
                let lower = trimmed.lowercased()
                if lower.hasPrefix("worktree") {
                    let rest = trimmed.dropFirst("worktree".count).trimmingCharacters(in: .whitespaces)
                    if rest.hasPrefix("=") {
                        let val = rest.dropFirst().trimmingCharacters(in: .whitespaces)
                        if !val.isEmpty {
                            return val
                        }
                    }
                }
            }
        }
        return nil
    }
}

/// Safe artifact path resolver bridging `.containerGit` (`Builds/`, `IPA/`) and legacy
/// `NativeBuild-*` outputs while keeping `Workspace.url(_:)` strictly confined to `main/`
/// and never exposing `git/` or `.git`.
enum ProjectArtifacts {
    struct ResolvedArtifact: Equatable, Sendable {
        let url: URL
        let anchorRoot: URL
        let relativePath: String
        let relativeToAnchor: String
    }

    private static let fm = FileManager.default

    /// Returns the publishing directory and relative artifact prefix for `NativeBuild`.
    /// - `.containerGit`: `<container>/IPA` (for `.ipa`) or `<container>/Builds` (for compile/link).
    /// - Legacy/plain/worktree: `<workspace.root>` (preserving existing `NativeBuild-<UUID>` layout).
    static func publishTarget(
        for workspace: Workspace,
        buildFolderName: String,
        isIPA: Bool
    ) throws -> (baseDir: URL, relativePrefix: String) {
        guard buildFolderName.hasPrefix("NativeBuild-"),
              !buildFolderName.contains("/"), !buildFolderName.contains("\\"),
              !buildFolderName.contains("..") else {
            throw Failure("构建输出目录名无效")
        }
        let desc = ProjectLayout.descriptor(for: workspace.root)
        guard desc.layout == .containerGit else {
            return (workspace.root, buildFolderName)
        }
        guard !ProjectLayout.isSymbolicLink(desc.containerURL),
              ProjectLayout.isDirectory(desc.containerURL) else {
            throw Failure("项目容器目录不可用或包含符号链接")
        }
        let subName = isIPA ? ProjectLayout.containerIPAName : ProjectLayout.containerBuildsName
        let subDir = desc.containerURL.appendingPathComponent(subName, isDirectory: true)
        if !ProjectLayout.entryExists(subDir) {
            try fm.createDirectory(at: subDir, withIntermediateDirectories: false)
        }
        guard !ProjectLayout.isSymbolicLink(subDir), ProjectLayout.isDirectory(subDir) else {
            throw Failure("项目产物目录 \(subName) 不可用或包含符号链接")
        }
        let canonical = subDir.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalContainer = desc.containerURL.standardizedFileURL.resolvingSymlinksInPath()
        guard canonical.pathComponents == canonicalContainer.pathComponents + [subName] else {
            throw Failure("项目产物目录 \(subName) 超出项目范围")
        }
        return (canonical, "\(subName)/\(buildFolderName)")
    }

    /// Resolves an artifact path produced by `NativeBuild` or stored in a project while
    /// enforcing symlink rejection and containment. Never resolves `git/` or `.git`.
    static func resolveArtifact(_ relativePath: String, for workspace: Workspace) throws -> ResolvedArtifact {
        guard !relativePath.isEmpty,
              relativePath.utf8.count <= 512,
              !relativePath.hasPrefix("/"),
              !relativePath.contains("\\"),
              !relativePath.contains(":"),
              !relativePath.contains("\0"),
              relativePath.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw Failure("仅接受有效的项目产物相对路径")
        }
        let parts = relativePath.components(separatedBy: "/")
        guard parts.allSatisfy({ part in
            let lower = part.lowercased()
            return !lower.isEmpty && lower != "." && lower != ".." &&
                lower != ".git" && !lower.hasSuffix(" ") && !lower.hasSuffix(".")
        }) else {
            throw Failure("不允许访问该产物路径")
        }

        let desc = ProjectLayout.descriptor(for: workspace.root)
        if desc.layout == .containerGit,
           parts.count >= 2,
           parts[0] == ProjectLayout.containerBuildsName || parts[0] == ProjectLayout.containerIPAName {
            let bucket = parts[0]
            let subParts = Array(parts.dropFirst())
            guard subParts.first?.hasPrefix("NativeBuild-") == true,
                  let uuidPart = subParts.first.map({ String($0.dropFirst("NativeBuild-".count)) }),
                  UUID(uuidString: uuidPart) != nil else {
                throw Failure("仅支持访问本项目构建产物目录中的文件")
            }
            guard !ProjectLayout.isSymbolicLink(desc.containerURL),
                  ProjectLayout.isDirectory(desc.containerURL) else {
                throw Failure("项目容器目录不可用或包含符号链接")
            }
            let bucketURL = desc.containerURL.appendingPathComponent(bucket, isDirectory: true)
            guard !ProjectLayout.isSymbolicLink(bucketURL),
                  ProjectLayout.isDirectory(bucketURL) else {
                throw Failure("项目 \(bucket) 目录不可用或包含符号链接")
            }
            let canonicalBucket = bucketURL.standardizedFileURL.resolvingSymlinksInPath()
            let canonicalContainer = desc.containerURL.standardizedFileURL.resolvingSymlinksInPath()
            guard canonicalBucket.pathComponents == canonicalContainer.pathComponents + [bucket] else {
                throw Failure("项目 \(bucket) 目录超出项目范围")
            }
            var cursor = canonicalBucket
            for part in subParts {
                cursor.appendPathComponent(part)
                if ProjectLayout.isSymbolicLink(cursor) {
                    throw Failure("不允许通过符号链接访问构建产物")
                }
            }
            let resolved = cursor.standardizedFileURL.resolvingSymlinksInPath()
            guard resolved.pathComponents.starts(with: canonicalBucket.pathComponents),
                  resolved.pathComponents.count == canonicalBucket.pathComponents.count + subParts.count else {
                throw Failure("产物路径超出项目 \(bucket) 目录")
            }
            return ResolvedArtifact(
                url: resolved,
                anchorRoot: canonicalBucket,
                relativePath: relativePath,
                relativeToAnchor: subParts.joined(separator: "/")
            )
        }

        // Legacy `NativeBuild-*` or explicit `.ipa` artifact strictly inside `workspace.root`.
        if desc.layout == .containerGit,
           parts.first?.lowercased() == ProjectLayout.containerGitName {
            throw Failure("不允许通过产物接口访问 Git 元数据")
        }
        let isLegacyNativeBuild = parts.count >= 2 &&
            parts[0].hasPrefix("NativeBuild-") &&
            UUID(uuidString: String(parts[0].dropFirst("NativeBuild-".count))) != nil
        let isWorkspaceIPA = parts.last?.lowercased().hasSuffix(".ipa") == true
        guard isLegacyNativeBuild || isWorkspaceIPA else {
            throw Failure("仅支持访问本项目构建产物目录中的文件")
        }
        let resolved = try workspace.url(relativePath)
        return ResolvedArtifact(
            url: resolved,
            anchorRoot: workspace.root,
            relativePath: relativePath,
            relativeToAnchor: relativePath
        )
    }

    /// Lists all `NativeBuild-<UUID>` directories and their `.ipa` children across:
    /// - `<container>/IPA/NativeBuild-*` (new packaged IPAs)
    /// - `<container>/Builds/NativeBuild-*` (if any `.ipa` exists there)
    /// - `<workspace.root>/NativeBuild-*` (legacy or post-migration retained builds)
    static func discoverIPABuildArtifacts(in workspace: Workspace) throws -> [(relativePath: String, url: URL, modified: Date)] {
        let desc = ProjectLayout.descriptor(for: workspace.root)
        var results = [(relativePath: String, url: URL, modified: Date)]()
        var seen = Set<String>()

        func scanBucket(dir: URL, prefix: String?) {
            guard !ProjectLayout.isSymbolicLink(dir), ProjectLayout.isDirectory(dir),
                  let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
            let canonicalDir = dir.standardizedFileURL.resolvingSymlinksInPath()
            for name in names where name.hasPrefix("NativeBuild-") {
                guard UUID(uuidString: String(name.dropFirst("NativeBuild-".count))) != nil else { continue }
                let buildDir = canonicalDir.appendingPathComponent(name, isDirectory: true)
                guard !ProjectLayout.isSymbolicLink(buildDir), ProjectLayout.isDirectory(buildDir),
                      let children = try? fm.contentsOfDirectory(atPath: buildDir.path) else { continue }
                for child in children where child.lowercased().hasSuffix(".ipa") {
                    let rel = prefix.map { "\($0)/\(name)/\(child)" } ?? "\(name)/\(child)"
                    guard seen.insert(rel).inserted,
                          let resolved = try? resolveArtifact(rel, for: workspace),
                          let attrs = try? fm.attributesOfItem(atPath: resolved.url.path),
                          attrs[.type] as? FileAttributeType == .typeRegular else { continue }
                    let modified = attrs[.modificationDate] as? Date ?? .distantPast
                    results.append((rel, resolved.url, modified))
                }
            }
        }

        if desc.layout == .containerGit {
            if let ipaDir = desc.ipaURL { scanBucket(dir: ipaDir, prefix: ProjectLayout.containerIPAName) }
            if let buildsDir = desc.buildsURL { scanBucket(dir: buildsDir, prefix: ProjectLayout.containerBuildsName) }
        }
        scanBucket(dir: workspace.root, prefix: nil)
        return results.sorted { $0.modified > $1.modified }
    }
}
