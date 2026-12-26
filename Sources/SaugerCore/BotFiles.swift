import Foundation

/// Per-bot isolated document & workspace directory storage.
/// Root files include canonical SOUL.md / MEMORY.md (backed by BotDocuments),
/// read-only bot.json metadata, and custom files/folders confined strictly to
/// `<ApplicationSupport>/BotWorkspaces/<botUUID>/`.
struct BotFiles: Sendable {
    struct Item: Identifiable, Equatable, Sendable {
        enum Origin: Equatable, Sendable {
            case soulDocument
            case memoryDocument
            case identityMetadata
            case workspaceFile
            case workspaceFolder
        }

        let path: String
        let name: String
        let isDirectory: Bool
        let size: Int
        let modified: Date?
        let readOnly: Bool
        let origin: Origin

        var id: String { path }
    }

    struct FileContent: Equatable, Sendable {
        let path: String
        let text: String
        let readOnly: Bool
        let origin: Item.Origin
    }

    static let maxFileBytes = 256 * 1024
    static let maxWorkspaceBytes = 8 * 1024 * 1024
    static let maxEntryCount = 256
    static let reservedRootFiles: Set<String> = ["SOUL.md", "MEMORY.md", "bot.json"]

    private static let lock = NSLock()
    private static let fm = FileManager.default

    let botID: String
    private let baseDirectory: URL?
    let root: URL

    init(botID: String, directory: URL? = nil) throws {
        guard let uuid = UUID(uuidString: botID) else { throw Failure("无效的 Bot 标识") }
        let support = try directory ?? Self.fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        guard support.isFileURL else { throw Failure("Bot 文件需要本机目录") }
        self.botID = uuid.uuidString
        self.baseDirectory = directory
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureDirectory(support, create: true)
        var workspaces = support.appendingPathComponent("BotWorkspaces", isDirectory: true)
        try Self.ensureDirectory(workspaces, create: true)
        #if os(iOS)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try workspaces.setResourceValues(values)
        #endif
        let botRoot = workspaces.appendingPathComponent(uuid.uuidString, isDirectory: true)
        try Self.ensureDirectory(botRoot, create: true)
        for standardDir in ["memory", "skills"] {
            let sub = botRoot.appendingPathComponent(standardDir, isDirectory: true)
            if !Self.fm.fileExists(atPath: sub.path) {
                try Self.ensureDirectory(sub, create: true)
            }
        }
        self.root = botRoot
    }

    private static func ensureDirectory(_ url: URL, create: Bool = false) throws {
        guard (try? fm.destinationOfSymbolicLink(atPath: url.path)) == nil else {
            throw Failure("不允许通过符号链接访问 Bot 文件")
        }
        if create && !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        guard try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw Failure("Bot 文件目录不可用")
        }
    }

    private func normalizedRelativePath(_ raw: String, allowRoot: Bool) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "." {
            guard allowRoot else { throw Failure("路径不能为空") }
            return "."
        }
        guard !trimmed.hasPrefix("/"), !trimmed.contains("\\"), !trimmed.contains("\0"),
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil,
              trimmed.utf8.count <= 512 else {
            throw Failure("文件路径无效")
        }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty else { throw Failure("文件路径无效") }
        for part in parts {
            guard !part.isEmpty, part != ".", part != "..", !part.contains(":") else {
                throw Failure("不允许访问该 Bot 目录之外的路径")
            }
        }
        return parts.joined(separator: "/")
    }

    private func resolveConfined(_ relative: String, allowRoot: Bool = false) throws -> URL {
        let clean = try normalizedRelativePath(relative, allowRoot: allowRoot)
        let canonicalRoot = root.resolvingSymlinksInPath()
        guard (try? Self.fm.destinationOfSymbolicLink(atPath: root.path)) == nil else {
            throw Failure("Bot 目录安全检查失败")
        }
        if clean == "." { return canonicalRoot }
        var cursor = canonicalRoot
        for component in clean.split(separator: "/").map(String.init) {
            cursor = cursor.appendingPathComponent(component)
            if Self.fm.fileExists(atPath: cursor.path) || (try? Self.fm.destinationOfSymbolicLink(atPath: cursor.path)) != nil {
                guard (try? Self.fm.destinationOfSymbolicLink(atPath: cursor.path)) == nil else {
                    throw Failure("不允许在 Bot 文件中使用符号链接")
                }
            }
        }
        let resolved = cursor.resolvingSymlinksInPath()
        let rootParts = canonicalRoot.pathComponents
        let targetParts = resolved.pathComponents
        guard targetParts.starts(with: rootParts) else {
            throw Failure("文件路径超出该 Bot 的安全范围")
        }
        return resolved
    }

    private func validateNewEntryName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == name,
              trimmed.count <= 100, trimmed.utf8.count <= 200,
              !trimmed.contains("/"), !trimmed.contains("\\"), !trimmed.contains(":"),
              trimmed != ".", trimmed != "..",
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Failure("请输入 1 至 100 个字符的有效名称，不能包含路径分隔符")
        }
        return trimmed
    }

    private func metadataJSON(for bot: BotIdentity?) throws -> String {
        let payload: [String: Any] = [
            "id": bot?.id ?? botID,
            "name": bot?.name ?? "",
            "avatar": bot?.avatar ?? "",
            "avatarColor": bot?.avatarColor ?? BotAvatar.defaultColorHex,
            "purpose": bot?.purpose ?? "",
            "model": bot?.model ?? "",
            "effort": bot?.effort.rawValue ?? ReasoningEffort.automatic.rawValue,
            "enabled": bot?.enabled ?? true
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func workspaceStats() throws -> (count: Int, bytes: Int) {
        var count = 0
        var bytes = 0
        guard let enumerator = Self.fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        ) else { return (0, 0) }
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
            if values.isSymbolicLink == true {
                throw Failure("检测到非法符号链接，已阻止操作")
            }
            count += 1
            if values.isDirectory != true {
                bytes += values.fileSize ?? 0
            }
        }
        return (count, bytes)
    }

    func list(in relativePath: String = ".", search: String = "", bot: BotIdentity? = nil) throws -> [Item] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            return try searchAll(query: query, bot: bot)
        }
        let cleanParent = try normalizedRelativePath(relativePath, allowRoot: true)
        let dirURL = try resolveConfined(cleanParent, allowRoot: true)
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureDirectory(dirURL)

        var items = [Item]()
        let entries = try Self.fm.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        )
        for url in entries {
            let name = url.lastPathComponent
            if name == ".DS_Store" { continue }
            if cleanParent == "." && Self.reservedRootFiles.contains(name) { continue }
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
            if values.isSymbolicLink == true { continue }
            let isDir = values.isDirectory == true
            let itemPath = cleanParent == "." ? name : "\(cleanParent)/\(name)"
            items.append(Item(
                path: itemPath,
                name: name,
                isDirectory: isDir,
                size: isDir ? 0 : (values.fileSize ?? 0),
                modified: values.contentModificationDate,
                readOnly: false,
                origin: isDir ? .workspaceFolder : .workspaceFile
            ))
        }

        if cleanParent == "." {
            let docs = try BotDocuments(botID: botID, directory: baseDirectory).read()
            let meta = try metadataJSON(for: bot)
            items.append(Item(
                path: "SOUL.md",
                name: "SOUL.md",
                isDirectory: false,
                size: docs.soul.utf8.count,
                modified: nil,
                readOnly: false,
                origin: .soulDocument
            ))
            items.append(Item(
                path: "MEMORY.md",
                name: "MEMORY.md",
                isDirectory: false,
                size: docs.memory.utf8.count,
                modified: nil,
                readOnly: false,
                origin: .memoryDocument
            ))
            items.append(Item(
                path: "bot.json",
                name: "bot.json",
                isDirectory: false,
                size: meta.utf8.count,
                modified: nil,
                readOnly: true,
                origin: .identityMetadata
            ))
        }

        return items.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private func searchAll(query: String, bot: BotIdentity?) throws -> [Item] {
        var results = [Item]()
        var queue = ["."]
        var visited = 0
        while let dir = queue.popLast() {
            visited += 1
            guard visited <= Self.maxEntryCount else { break }
            let entries = try list(in: dir, search: "", bot: bot)
            for item in entries {
                if item.name.localizedCaseInsensitiveContains(query) ||
                    item.path.localizedCaseInsensitiveContains(query) {
                    results.append(item)
                }
                if item.isDirectory {
                    queue.append(item.path)
                }
            }
        }
        return results.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
        }
    }

    func readFile(_ relativePath: String, bot: BotIdentity? = nil) throws -> FileContent {
        let clean = try normalizedRelativePath(relativePath, allowRoot: false)
        if clean == "SOUL.md" {
            let content = try BotDocuments(botID: botID, directory: baseDirectory).read()
            return FileContent(path: clean, text: content.soul, readOnly: false, origin: .soulDocument)
        }
        if clean == "MEMORY.md" {
            let content = try BotDocuments(botID: botID, directory: baseDirectory).read()
            return FileContent(path: clean, text: content.memory, readOnly: false, origin: .memoryDocument)
        }
        if clean == "bot.json" {
            let jsonText = try metadataJSON(for: bot)
            return FileContent(path: clean, text: jsonText, readOnly: true, origin: .identityMetadata)
        }
        let target = try resolveConfined(clean)
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let attrs = try Self.fm.attributesOfItem(atPath: target.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.referenceCount] as? NSNumber)?.intValue ?? 1 == 1,
              let size = attrs[.size] as? NSNumber, size.intValue <= Self.maxFileBytes else {
            throw Failure("文件不可读、类型不支持或超过 256 KiB 限制")
        }
        let data = try Data(contentsOf: target)
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
            throw Failure("仅支持查看和编辑 UTF-8 文本文件")
        }
        return FileContent(path: clean, text: text, readOnly: false, origin: .workspaceFile)
    }

    func writeFile(_ relativePath: String, text: String) throws {
        let clean = try normalizedRelativePath(relativePath, allowRoot: false)
        guard !text.contains("\0") else { throw Failure("文件内容不能包含空字符") }
        if clean == "bot.json" {
            throw Failure("bot.json 由系统自动生成，请在设置中修改 Bot 信息")
        }
        if clean == "SOUL.md" || clean == "MEMORY.md" {
            let docs = try BotDocuments(botID: botID, directory: baseDirectory)
            let current = try docs.read()
            if clean == "SOUL.md" {
                _ = try docs.save(soul: text, memory: current.memory, replacing: current)
            } else {
                _ = try docs.save(soul: current.soul, memory: text, replacing: current)
            }
            return
        }
        let data = Data(text.utf8)
        guard data.count <= Self.maxFileBytes else {
            throw Failure("单个文件不能超过 256 KiB")
        }
        let target = try resolveConfined(clean)
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let stats = try workspaceStats()
        let oldSize = (try? Self.fm.attributesOfItem(atPath: target.path)[.size] as? NSNumber)?.intValue ?? 0
        guard stats.bytes - oldSize + data.count <= Self.maxWorkspaceBytes else {
            throw Failure("该 Bot 文件总容量超过 8 MiB 上限")
        }
        try Self.ensureDirectory(target.deletingLastPathComponent())
        #if os(iOS)
        try data.write(to: target, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: target, options: .atomic)
        #endif
    }

    @discardableResult
    func createFile(_ name: String, in parent: String = ".", initialContent: String = "") throws -> String {
        let cleanName = try validateNewEntryName(name)
        let cleanParent = try normalizedRelativePath(parent, allowRoot: true)
        if cleanParent == "." && Self.reservedRootFiles.contains(cleanName) {
            throw Failure("\(cleanName) 为系统保留文档，请直接打开编辑")
        }
        let relative = cleanParent == "." ? cleanName : "\(cleanParent)/\(cleanName)"
        let target = try resolveConfined(relative)
        let data = Data(initialContent.utf8)
        guard !initialContent.contains("\0"), data.count <= Self.maxFileBytes else {
            throw Failure("初始内容无效或超过 256 KiB")
        }
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let stats = try workspaceStats()
        guard stats.count < Self.maxEntryCount, stats.bytes + data.count <= Self.maxWorkspaceBytes else {
            throw Failure("该 Bot 文件数量或总容量已达上限")
        }
        guard !Self.fm.fileExists(atPath: target.path) else {
            throw Failure("已存在同名文件或目录")
        }
        try Self.ensureDirectory(target.deletingLastPathComponent())
        #if os(iOS)
        try data.write(to: target, options: [.withoutOverwriting, .completeFileProtection])
        #else
        try data.write(to: target, options: .withoutOverwriting)
        #endif
        return relative
    }

    @discardableResult
    func createFolder(_ name: String, in parent: String = ".") throws -> String {
        let cleanName = try validateNewEntryName(name)
        let cleanParent = try normalizedRelativePath(parent, allowRoot: true)
        if cleanParent == "." && Self.reservedRootFiles.contains(cleanName) {
            throw Failure("不能使用保留文件名作为目录名")
        }
        let relative = cleanParent == "." ? cleanName : "\(cleanParent)/\(cleanName)"
        let target = try resolveConfined(relative)
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let stats = try workspaceStats()
        guard stats.count < Self.maxEntryCount else {
            throw Failure("该 Bot 文件或目录数量已达上限")
        }
        guard !Self.fm.fileExists(atPath: target.path) else {
            throw Failure("已存在同名文件或目录")
        }
        try Self.ensureDirectory(target.deletingLastPathComponent())
        try Self.fm.createDirectory(at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return relative
    }

    func delete(_ relativePath: String) throws {
        let clean = try normalizedRelativePath(relativePath, allowRoot: false)
        guard !Self.reservedRootFiles.contains(clean), clean != "memory", clean != "skills" else {
            throw Failure("系统内置文件与目录不可删除")
        }
        let target = try resolveConfined(clean)
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard Self.fm.fileExists(atPath: target.path) else {
            throw Failure("文件不存在")
        }
        try Self.fm.removeItem(at: target)
    }

    func memoryFileCount() throws -> Int {
        let memoryDocs = try list(in: "memory", search: "").filter { !$0.isDirectory }.count
        return 1 + memoryDocs
    }

    func skillFileCount() throws -> Int {
        try list(in: "skills", search: "").filter { !$0.isDirectory }.count
    }

    func erase() throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard (try? Self.fm.destinationOfSymbolicLink(atPath: root.path)) == nil else {
            throw Failure("不允许删除符号链接目录")
        }
        if Self.fm.fileExists(atPath: root.path) {
            try Self.fm.removeItem(at: root)
        }
    }
}
