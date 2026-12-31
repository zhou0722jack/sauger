import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Read-only discovery of sibling projects stored under `ProjectStore.root`.
/// Returns exact folder-name IDs and optional branch metadata without exposing
/// absolute paths or following symlinks, gitfile pointers, or traversal paths.
enum ProjectDirectoryTools {
    struct Target: Equatable {
        let url: URL
        private let identity: String

        init(_ id: String, in store: ProjectStore) throws {
            let root = try validatedRoot(store)
            guard isValidProjectID(id),
                  let match = try store.projects().first(where:{ $0.id.utf8.elementsEqual(id.utf8) })
            else { throw Failure("目标项目不存在或名称无效") }
            url = try validatedDirectory(match.url,under:root)
            identity = try BotWorkspace.directoryFingerprint(url)
        }
    }

    private static let defaultLimit = 20
    private static let maxLimit = 50
    private static let maxOffset = 100_000
    private static let maxProjectIDBytes = 255
    private static let maxQueryBytes = 160
    private static let maxBranchBytes = 255
    private static let maxHeadBytes = 4096

    private enum ProjectKindFilter: String {
        case all
        case git
        case folder

        func matches(_ entry: ProjectEntry) -> Bool {
            switch self {
            case .all: return true
            case .git: return entry.isRepository
            case .folder: return !entry.isRepository
            }
        }
    }

    private struct ProjectEntry: Equatable {
        let id: String
        let isRepository: Bool
        let isCurrent: Bool
        let branch: String?
        let detached: Bool
    }

    private struct GitInfo {
        let isRepository: Bool
        let branch: String?
        let detached: Bool
    }

    private static let forbiddenDisplay: CharacterSet = {
        var set = CharacterSet.controlCharacters.union(.newlines)
        for value in [0x061C, 0x200E, 0x200F] as [UInt32] {
            if let scalar = Unicode.Scalar(value) { set.insert(scalar) }
        }
        for value in (0x202A...0x202E) {
            if let scalar = Unicode.Scalar(value) { set.insert(scalar) }
        }
        for value in (0x2066...0x2069) {
            if let scalar = Unicode.Scalar(value) { set.insert(scalar) }
        }
        return set
    }()

    private static let forbiddenProjectID = CharacterSet(charactersIn: "/\\:").union(forbiddenDisplay)
    private static let forbiddenBranch = CharacterSet(charactersIn: "\\:~^?*[] ").union(forbiddenDisplay)

    static func specs() -> [Object] {
        [
            Tools.function(
                "project_list",
                "List local projects and Git repositories by exact folder-name ID with paging. Optional kind is all, git, or folder. Never returns absolute paths.",
                ["offset": "integer", "limit": "integer", "kind": "string"],
                optional: ["offset", "limit", "kind"]
            ),
            Tools.function(
                "project_search",
                "Search local projects by folder-name ID (case-insensitive substring) or Git branch name with paging. Optional kind is all, git, or folder. Never returns absolute paths.",
                ["query": "string", "offset": "integer", "limit": "integer", "kind": "string"],
                optional: ["offset", "limit", "kind"]
            ),
            Tools.function(
                "project_show",
                "Show one local project by exact folder-name ID, including local folder vs Git status and current branch if available. Never returns absolute paths.",
                ["id": "string"]
            )
        ]
    }

    static func run(_ name: String, _ args: Object, store: ProjectStore, current: String,
                    review: @escaping (Review) async -> String?) async throws -> String {
        guard let spec = specs().first(where: { $0["name"] as? String == name }) else {
            throw Failure("未知的项目目录工具")
        }
        try Tools.validate(args, against: spec)
        try Task.checkCancellation()

        switch name {
        case "project_show":
            let id = try parseProjectID(args)
            let rootCanonical = try validatedRoot(store)
            let rootID = try directoryID(rootCanonical)
            return try await showProject(id: id, store: store, rootCanonical: rootCanonical,
                                         rootID: rootID, current: current, review: review)
        case "project_list":
            let offset = try parseOffset(args)
            let limit = try parseLimit(args)
            let kind = try parseKind(args)
            let rootCanonical = try validatedRoot(store)
            let rootID = try directoryID(rootCanonical)
            return try await listProjects(query: nil, offset: offset, limit: limit, kind: kind,
                                          store: store, rootCanonical: rootCanonical,
                                          rootID: rootID, current: current, review: review)
        case "project_search":
            let query = try parseQuery(args)
            let offset = try parseOffset(args)
            let limit = try parseLimit(args)
            let kind = try parseKind(args)
            let rootCanonical = try validatedRoot(store)
            let rootID = try directoryID(rootCanonical)
            return try await listProjects(query: query, offset: offset, limit: limit, kind: kind,
                                          store: store, rootCanonical: rootCanonical,
                                          rootID: rootID, current: current, review: review)
        default:
            throw Failure("未知的项目目录工具")
        }
    }

    private static func showProject(id: String, store: ProjectStore, rootCanonical: URL,
                                    rootID: String, current: String,
                                    review: @escaping (Review) async -> String?) async throws -> String {
        let candidateURL = store.root.appendingPathComponent(id, isDirectory: false)
        if isSymbolicLink(candidateURL) {
            throw Failure("不允许访问符号链接项目")
        }
        let matchesCurrent = isCurrent(id, current: current)
        guard let project = try store.projects().first(where: { $0.id.utf8.elementsEqual(id.utf8) }) else {
            if !matchesCurrent {
                try await approve(
                    title: "将项目查询结果发送给模型？",
                    detail: "即将向当前模型发送项目“\(id)”的查找结果（不含本机绝对路径）。",
                    review: review
                )
                try verifyRootUnchanged(store: store, expectedID: rootID)
            }
            throw Failure("找不到该项目，请刷新项目列表")
        }

        let resolvedURL = try validatedDirectory(project.url, under: rootCanonical)
        let targetID = try directoryID(resolvedURL)
        let entry = readEntry(for: project, rootCanonical: rootCanonical,
                              resolvedURL: resolvedURL, current: current)
        guard !matchesCurrent else {
            try Task.checkCancellation()
            return try json(entryObject(entry))
        }

        let detail = "即将向当前模型发送以下项目信息（不含本机绝对路径）：\n\n" + summaryLine(entry)
        try await approve(title: "将项目信息发送给模型？", detail: detail, review: review)
        let currentRoot = try verifyRootUnchanged(store: store, expectedID: rootID)
        let recheckedURL = try validatedDirectory(project.url, under: currentRoot)
        guard try directoryID(recheckedURL) == targetID else {
            throw Failure("项目目录在确认期间已变化，请刷新项目列表")
        }
        let recheckedEntry = readEntry(for: project, rootCanonical: currentRoot,
                                       resolvedURL: recheckedURL, current: current)
        guard recheckedEntry == entry else {
            throw Failure("项目状态在确认期间已变化，请重试")
        }
        return try json(entryObject(recheckedEntry))
    }

    private static func listProjects(query: String?, offset: Int, limit: Int, kind: ProjectKindFilter,
                                     store: ProjectStore, rootCanonical: URL, rootID: String,
                                     current: String,
                                     review: @escaping (Review) async -> String?) async throws -> String {
        let (allEntries, skipped) = try scanProjects(store: store, rootCanonical: rootCanonical, current: current)
        let hasOtherProjects = allEntries.contains { !$0.isCurrent }
        let matched = allEntries.filter { entry in
            guard kind.matches(entry) else { return false }
            guard let query else { return true }
            if entry.id.range(of: query, options: .caseInsensitive) != nil { return true }
            if let branch = entry.branch, branch.range(of: query, options: .caseInsensitive) != nil { return true }
            return false
        }

        let total = matched.count
        let start = min(offset, total)
        let page = Array(matched[start..<min(start + limit, total)])
        let hasMore = start + page.count < total

        var payload: Object = [
            "projects": page.map(entryObject),
            "offset": offset,
            "limit": limit,
            "total": total,
            "has_more": hasMore
        ]
        if let query { payload["query"] = query }
        if hasMore { payload["next_offset"] = start + page.count }
        if skipped > 0 { payload["skipped"] = skipped }
        if kind != .all { payload["kind"] = kind.rawValue }

        let result = try json(payload)
        if hasOtherProjects || skipped > 0 {
            let title = query == nil ? "将项目列表发送给模型？" : "将项目搜索结果发送给模型？"
            let detail = listDetail(query: query, page: page, total: total,
                                    offset: offset, hasMore: hasMore, skipped: skipped)
            try await approve(title: title, detail: detail, review: review)
            try verifyRootUnchanged(store: store, expectedID: rootID)
        } else {
            try Task.checkCancellation()
        }
        return result
    }

    private static func scanProjects(store: ProjectStore, rootCanonical: URL,
                                     current: String) throws -> (entries: [ProjectEntry], skipped: Int) {
        var entries = [ProjectEntry]()
        var skipped = 0
        for project in try store.projects() {
            try Task.checkCancellation()
            guard isValidProjectID(project.id),
                  let resolvedURL = try? validatedDirectory(project.url, under: rootCanonical) else {
                skipped += 1
                continue
            }
            entries.append(readEntry(for: project, rootCanonical: rootCanonical,
                                     resolvedURL: resolvedURL, current: current))
        }
        return (entries, skipped)
    }

    private static func readEntry(for project: ProjectStore.Project, rootCanonical: URL,
                                  resolvedURL: URL, current: String) -> ProjectEntry {
        let git = readGitInfo(project: project, rootCanonical: rootCanonical, resolvedURL: resolvedURL)
        return ProjectEntry(
            id: project.id,
            isRepository: git.isRepository,
            isCurrent: isCurrent(project.id, current: current),
            branch: git.branch,
            detached: git.detached
        )
    }

    private static func readGitInfo(project: ProjectStore.Project, rootCanonical: URL,
                                    resolvedURL: URL) -> GitInfo {
        if project.layout == .containerGit {
            guard let headData = readHeadBytes(rootCanonical: rootCanonical,
                                               projectID: project.id,
                                               gitSubdir: ProjectLayout.containerGitName,
                                               resolvedContainer: project.containerURL.standardizedFileURL.resolvingSymlinksInPath()) else {
                return GitInfo(isRepository: project.isRepository, branch: nil, detached: false)
            }
            let head = parseHead(headData)
            return GitInfo(isRepository: project.isRepository, branch: head.branch, detached: head.detached)
        }
        let fm = FileManager.default
        let gitURL = resolvedURL.appendingPathComponent(".git", isDirectory: false)
        let gitPath = filePath(gitURL)
        if isSymbolicLink(gitURL) {
            return GitInfo(isRepository: false, branch: nil, detached: false)
        }
        guard let attrs = try? fm.attributesOfItem(atPath: gitPath),
              let type = attrs[.type] as? FileAttributeType else {
            return GitInfo(isRepository: false, branch: nil, detached: false)
        }
        if type == .typeRegular {
            // Do not read or follow gitfile pointers outside the project directory.
            return GitInfo(isRepository: project.isRepository, branch: nil, detached: false)
        }
        guard type == .typeDirectory else {
            return GitInfo(isRepository: false, branch: nil, detached: false)
        }
        guard let headData = readHeadBytes(rootCanonical: rootCanonical,
                                           projectID: project.id,
                                           gitSubdir: ".git",
                                           resolvedContainer: resolvedURL) else {
            return GitInfo(isRepository: project.isRepository, branch: nil, detached: false)
        }
        let head = parseHead(headData)
        return GitInfo(isRepository: project.isRepository, branch: head.branch, detached: head.detached)
    }

    private static func readHeadBytes(rootCanonical: URL, projectID: String, gitSubdir: String, resolvedContainer: URL) -> Data? {
        #if canImport(Darwin)
        let rootFD = Darwin.open(filePath(rootCanonical), O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard rootFD >= 0 else { return nil }
        defer { Darwin.close(rootFD) }

        let projectFD = openat(rootFD, projectID, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard projectFD >= 0 else { return nil }
        defer { Darwin.close(projectFD) }

        let gitFD = openat(projectFD, gitSubdir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard gitFD >= 0 else { return nil }
        defer { Darwin.close(gitFD) }

        let headFD = openat(gitFD, "HEAD", O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard headFD >= 0 else { return nil }
        defer { Darwin.close(headFD) }

        var info = stat()
        guard Darwin.fstat(headFD, &info) == 0,
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_nlink == 1,
              info.st_size >= 1,
              info.st_size <= off_t(maxHeadBytes) else {
            return nil
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: maxHeadBytes + 1)
        while true {
            let remaining = (maxHeadBytes + 1) - data.count
            let count = buffer.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(headFD, base, remaining)
            }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
            if data.count > maxHeadBytes { return nil }
        }
        return data.isEmpty ? nil : data
        #else
        let fm = FileManager.default
        let headURL = resolvedContainer.appendingPathComponent(gitSubdir, isDirectory: true)
            .appendingPathComponent("HEAD", isDirectory: false)
        guard !isSymbolicLink(headURL) else { return nil }
        let headPath = filePath(headURL)
        guard let attrs = try? fm.attributesOfItem(atPath: headPath),
              attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.referenceCount] as? NSNumber)?.intValue ?? 1 == 1,
              let size = (attrs[.size] as? NSNumber)?.intValue,
              (1...maxHeadBytes).contains(size) else {
            return nil
        }
        let resolvedHead = headURL.standardizedFileURL.resolvingSymlinksInPath()
        guard resolvedHead.pathComponents == resolvedContainer.pathComponents + [gitSubdir, "HEAD"],
              let data = try? Data(contentsOf: headURL),
              (1...maxHeadBytes).contains(data.count) else {
            return nil
        }
        return data
        #endif
    }

    private static func parseHead(_ data: Data) -> (branch: String?, detached: Bool) {
        guard data.count <= maxHeadBytes, !data.contains(0),
              var text = String(data: data, encoding: .utf8) else {
            return (nil, false)
        }
        if text.hasSuffix("\r\n") {
            text.removeLast(2)
        } else if text.hasSuffix("\n") {
            text.removeLast(1)
        }
        guard !text.isEmpty, text.rangeOfCharacter(from: forbiddenDisplay) == nil else {
            return (nil, false)
        }
        if text.hasPrefix("ref:") {
            let target = text.dropFirst(4).drop(while: { $0 == " " || $0 == "\t" })
            let prefix = "refs/heads/"
            guard target.hasPrefix(prefix) else { return (nil, false) }
            let branch = String(target.dropFirst(prefix.count))
            return isValidBranch(branch) ? (branch, false) : (nil, false)
        }
        let lowered = text.lowercased()
        if (lowered.utf8.count == 40 || lowered.utf8.count == 64),
           lowered.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
            return (nil, true)
        }
        return (nil, false)
    }

    private static func approve(title: String, detail: String,
                                review: @escaping (Review) async -> String?) async throws {
        try Task.checkCancellation()
        guard await review(Review(title: title, detail: detail)) != nil else {
            throw Failure("用户拒绝了本次操作，请勿重试")
        }
        try Task.checkCancellation()
    }

    @discardableResult
    private static func verifyRootUnchanged(store: ProjectStore, expectedID: String) throws -> URL {
        let currentRoot = try validatedRoot(store)
        guard try directoryID(currentRoot) == expectedID else {
            throw Failure("项目目录已变化，请刷新项目列表")
        }
        return currentRoot
    }

    private static func validatedRoot(_ store: ProjectStore) throws -> URL {
        let fm = FileManager.default
        let root = store.root
        guard root.isFileURL else { throw Failure("文稿中的“项目”必须是本地目录") }
        guard !isSymbolicLink(root) else { throw Failure("文稿中的“项目”不能是符号链接") }
        let attrs = try fm.attributesOfItem(atPath: filePath(root))
        guard attrs[.type] as? FileAttributeType == .typeDirectory else {
            throw Failure("文稿中的“项目”必须是本地目录")
        }
        return root.standardizedFileURL.resolvingSymlinksInPath()
    }

    private static func validatedDirectory(_ url: URL, under rootCanonical: URL) throws -> URL {
        let fm = FileManager.default
        guard !isSymbolicLink(url) else { throw Failure("不允许访问符号链接项目") }
        let attrs = try fm.attributesOfItem(atPath: filePath(url))
        guard attrs[.type] as? FileAttributeType == .typeDirectory else {
            throw Failure("项目必须是本地目录")
        }
        let desc = ProjectLayout.descriptor(for: url)
        guard !isSymbolicLink(desc.containerURL) else {
            throw Failure("不允许访问符号链接项目")
        }
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        let rootParts = rootCanonical.pathComponents
        let childParts = resolved.pathComponents
        if desc.layout == .containerGit {
            guard childParts == rootParts + [desc.id, ProjectLayout.containerMainName] else {
                throw Failure("项目路径超出“项目”目录")
            }
        } else {
            guard childParts == rootParts + [url.lastPathComponent] else {
                throw Failure("项目路径超出“项目”目录")
            }
        }
        return resolved
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        let path = filePath(url)
        let fm = FileManager.default
        if (try? fm.destinationOfSymbolicLink(atPath: path)) != nil {
            return true
        }
        return (try? fm.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    private static func filePath(_ url: URL) -> String {
        var path = url.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    private static func directoryID(_ url: URL) throws -> String {
        let attrs = try FileManager.default.attributesOfItem(atPath: filePath(url))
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

    private static func parseProjectID(_ args: Object) throws -> String {
        guard let id = args["id"] as? String, isValidProjectID(id) else {
            throw Failure("无效的项目 ID：不能包含路径分隔符、冒号、控制字符或以点开头和结尾")
        }
        return id
    }

    private static func parseQuery(_ args: Object) throws -> String {
        guard let raw = args["query"] as? String,
              raw.rangeOfCharacter(from: forbiddenDisplay) == nil,
              raw.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:")) == nil,
              !raw.contains("..") else {
            throw Failure("搜索关键词不能包含路径分隔符、冒号、.. 或控制字符")
        }
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.utf8.count <= maxQueryBytes else {
            throw Failure("请输入 1 至 160 字节的搜索关键词")
        }
        return query
    }

    private static func parseOffset(_ args: Object) throws -> Int {
        let offset = args["offset"] as? Int ?? 0
        guard (0...maxOffset).contains(offset) else {
            throw Failure("分页偏移无效，范围需在 0 到 \(maxOffset) 之间")
        }
        return offset
    }

    private static func parseLimit(_ args: Object) throws -> Int {
        let limit = args["limit"] as? Int ?? defaultLimit
        guard (1...maxLimit).contains(limit) else {
            throw Failure("每页条数需在 1 到 \(maxLimit) 之间")
        }
        return limit
    }

    private static func parseKind(_ args: Object) throws -> ProjectKindFilter {
        guard let raw = args["kind"] as? String else { return .all }
        guard let filter = ProjectKindFilter(rawValue: raw) else {
            throw Failure("项目类型筛选仅支持 all、git 或 folder")
        }
        return filter
    }

    private static func isValidProjectID(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= maxProjectIDBytes,
              id == id.trimmingCharacters(in: .whitespacesAndNewlines),
              id != ".", id != "..", !id.hasPrefix("."), !id.hasSuffix("."),
              id.rangeOfCharacter(from: forbiddenProjectID) == nil else {
            return false
        }
        return true
    }

    private static func isValidBranch(_ branch: String) -> Bool {
        guard !branch.isEmpty, branch.utf8.count <= maxBranchBytes,
              !branch.hasPrefix("/"), !branch.hasSuffix("/"), !branch.hasPrefix("-"),
              !branch.contains(".."), !branch.contains("@{"), !branch.contains("//"),
              branch.rangeOfCharacter(from: forbiddenBranch) == nil else {
            return false
        }
        return branch.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { segment in
            !segment.isEmpty && !segment.hasPrefix(".") && !segment.hasSuffix(".") && !segment.hasSuffix(".lock")
        }
    }

    private static func isCurrent(_ id: String, current: String) -> Bool {
        !current.isEmpty && id.utf8.elementsEqual(current.utf8)
    }

    private static func entryObject(_ entry: ProjectEntry) -> Object {
        var item: Object = [
            "id": entry.id,
            "kind": entry.isRepository ? "git" : "folder",
            "is_git": entry.isRepository,
            "current": entry.isCurrent
        ]
        if let branch = entry.branch {
            item["branch"] = branch
        }
        if entry.detached {
            item["detached"] = true
        }
        return item
    }

    private static func summaryLine(_ entry: ProjectEntry) -> String {
        var parts = [entry.id, entry.isRepository ? "Git 仓库" : "本地文件夹"]
        if let branch = entry.branch {
            parts.append("分支 \(branch)")
        } else if entry.detached {
            parts.append("分离头指针")
        }
        if entry.isCurrent {
            parts.append("当前")
        }
        return "- " + parts.joined(separator: " · ")
    }

    private static func listDetail(query: String?, page: [ProjectEntry], total: Int,
                                   offset: Int, hasMore: Bool, skipped: Int) -> String {
        var sections = [String]()
        if let query {
            sections.append("搜索词：\(query)")
        }
        let hasOtherInPage = page.contains { !$0.isCurrent }
        if hasOtherInPage {
            sections.append("即将向当前模型发送以下项目名称与元数据（不含本机绝对路径）：")
            sections.append(page.map(summaryLine).joined(separator: "\n"))
        } else {
            let header = query == nil
                ? "即将向当前模型发送项目列表统计信息（不含其他项目名称或本机绝对路径）："
                : "即将向当前模型发送搜索结果（不含其他项目名称或本机绝对路径）："
            sections.append(header)
            if !page.isEmpty {
                sections.append(page.map(summaryLine).joined(separator: "\n"))
            }
        }
        var footer = "本页共 \(page.count) 项（总计 \(total) 项，偏移 \(offset)，\(hasMore ? "仍有更多" : "已到末尾")）"
        if skipped > 0 {
            footer += "\n已跳过 \(skipped) 个不可安全展示的目录"
        }
        sections.append(footer)
        return sections.joined(separator: "\n\n")
    }
}
