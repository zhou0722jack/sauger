import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Worktree files only. A turn never archives Git's object store, index, or refs.
/// The initial image is durable before any tools run. On completion only changed
/// files remain, with both versions so undo can detect subsequent user edits.
struct TurnSnapshot: Sendable {
    struct Change: Codable, Sendable, Equatable {
        let path: String
        let before: Data?
        let after: Data?
        let beforeMode: Int?
        let afterMode: Int?
    }

    let id: String
    let created: Date
    let changes: [Change]
    private let root: URL
    private let mode: Workspace.Mode
    private let file: URL
    private static let fm = FileManager.default
    private static let lock = NSLock()
    // Accessed only under lock. A whole-tree diff cannot assign edits to a
    // particular conversation if two captures run against the same root.
    private static var capturing = [String:String]()
    private static var overlapping = Set<String>()
    private static let mib = 1 << 20

    private struct Image: Codable, Equatable {
        let bytes: Data
        let mode: Int?
    }

    private struct Record: Codable {
        let id: String
        let created: Date
        let project: String
        let original: [String: Image]?
        let changes: [Change]?
        var overlapped: Bool? = nil
        // nil means this predates durable ownership checks. It remains
        // readable for diff display, but is not evidence for a file restore.
        var ownershipIntact: Bool? = nil

        func save(to url: URL) throws {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(self)
            guard data.count <= 128 * mib else { throw Failure("快照超过 128 MiB，无法保存") }
            #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: url, options: .atomic)
            #endif
        }

        static func load(_ url: URL) throws -> Record {
            let info = try fm.attributesOfItem(atPath: url.path)
            guard info[.type] as? FileAttributeType == .typeRegular,
                  let size = info[.size] as? NSNumber, size.intValue <= 128 * mib
            else { throw Failure("项目快照损坏") }
            return try PropertyListDecoder().decode(Self.self, from: Data(contentsOf: url))
        }
    }

    // The app container can move across launches. On Apple platforms identify
    // the project directory by inode as well as name, not by container path.
    private static func projectID(_ root: URL) throws -> String {
        let info = try fm.attributesOfItem(atPath: root.path)
        guard root.isFileURL, info[.type] as? FileAttributeType == .typeDirectory,
              (try? fm.destinationOfSymbolicLink(atPath: root.path)) == nil
        else { throw Failure("快照需要本地项目目录") }
        #if canImport(Darwin)
        if let inode = info[.systemFileNumber] as? NSNumber,
           let volume = info[.systemNumber] as? NSNumber {
            return "\(volume):\(inode):\(ProjectLayout.projectID(for: root))"
        }
        #endif
        return root.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func storage(_ base: URL?) throws -> URL {
        let parent = try base ?? fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                        appropriateFor: nil, create: true)
        var folder = parent.appendingPathComponent("TurnSnapshots", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        guard try fm.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType == .typeDirectory
        else { throw Failure("快照目录无效") }
        #if os(iOS)
        var options = URLResourceValues()
        options.isExcludedFromBackup = true
        try folder.setResourceValues(options)
        #endif
        return folder
    }

    private static func prefix(_ conversation: String) throws -> String {
        guard !conversation.isEmpty, conversation.utf8.count <= 80 else { throw Failure("会话标识无效") }
        return conversation.utf8.map { String(format: "%02x", $0) }.joined() + "-"
    }

    private static func archives(in folder: URL) throws -> [URL] {
        // The timestamp and UUID follow the hex-encoded conversation key.
        try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "snapshot" }
            .sorted { $0.lastPathComponent.drop(while: { $0 != "-" }) >
                      $1.lastPathComponent.drop(while: { $0 != "-" }) }
    }

    private static func prune(in folder: URL) throws {
        var total = 0, counts = [String: Int]()
        for url in try archives(in: folder) {
            // A concurrent capture still needs its before image to account
            // for the paths it touched, even when the byte budget is tight.
            if capturing.keys.contains(where:{ url.lastPathComponent.hasSuffix("-" + $0 + ".snapshot") }) { continue }
            let key = String(url.lastPathComponent.prefix { $0 != "-" })
            let info = try fm.attributesOfItem(atPath: url.path)
            guard info[.type] as? FileAttributeType == .typeRegular,
                  let bytes = info[.size] as? NSNumber else { continue }
            if counts[key, default: 0] >= 3 || total + bytes.intValue > 128 * mib {
                try fm.removeItem(at: url)
            } else {
                total += bytes.intValue
                counts[key, default: 0] += 1
            }
        }
    }

    /// Before publishing a new diff, permanently revoke older peer snapshots
    /// that it intersects. The decision lives with the snapshot being guarded,
    /// even if the newer conversation is pruned, cleared or undone later.
    /// This also avoids relying on wall-clock order after a clock adjustment.
    private static func invalidatePeers(of file: URL, project: String, edits: [Change],
                                        overlapped: Bool) throws {
        let key = file.lastPathComponent.prefix { $0 != "-" } + "-"
        let paths = Set(edits.map { $0.path.lowercased() })
        for url in try archives(in:file.deletingLastPathComponent()) {
            guard url != file, overlapped || !url.lastPathComponent.hasPrefix(key) else { continue }
            var peer = try Record.load(url)
            guard peer.project == project, peer.ownershipIntact == true,
                  let changes = peer.changes, changes.contains(where:{ paths.contains($0.path.lowercased()) })
            else { continue }
            peer.ownershipIntact = false
            try peer.save(to:url)
        }
    }

    static func begin(root: URL, conversation: String, mode: Workspace.Mode = .project, directory: URL? = nil) throws -> Self {
        lock.lock()
        defer { lock.unlock() }
        let folder = try storage(directory)
        let key = try prefix(conversation)
        let project = try projectID(root)
        guard !folder.resolvingSymlinksInPath().pathComponents.starts(with:
                root.standardizedFileURL.resolvingSymlinksInPath().pathComponents) else {
            throw Failure("快照必须保存在项目之外")
        }
        let created = Date()
        let id = UUID().uuidString
        let stamp = String(format: "%020lld", Int64(created.timeIntervalSince1970 * 1_000_000))
        let file = folder.appendingPathComponent(key + stamp + "-" + id + ".snapshot")
        let original = try capture(root, mode: mode)
        guard try projectID(root) == project else { throw Failure("项目目录已被替换") }
        try prune(in: folder)
        try Record(id: id, created: created, project: project, original: original, changes: nil).save(to: file)
        for (other, key) in capturing where key == project {
            overlapping.formUnion([other,id])
        }
        capturing[id] = project
        return Self(id: id, created: created, changes: [], root: root, mode: mode, file: file)
    }

    /// A save inside the capture window could otherwise look like a model
    /// edit. Serialize it with capture and restore, and mark the range unsafe.
    static func editorSave(root: URL, write: () throws -> Void) rethrows {
        lock.lock()
        defer { lock.unlock() }
        if let project = try? projectID(root) {
            for (id,key) in capturing where key == project { overlapping.insert(id) }
        }
        try write()
    }

    @discardableResult
    func finish() throws -> [Change] {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        Self.capturing[id] = nil
        let overlapped = Self.overlapping.remove(id) != nil
        let record = try Record.load(file)
        guard record.id == id, let before = record.original, try Self.projectID(root) == record.project
        else { throw Failure("项目已更换或快照已完成") }
        let after = try Self.capture(root, mode: mode)
        guard try Self.projectID(root) == record.project else { throw Failure("项目目录已被替换") }
        let edits = Set(before.keys).union(after.keys).sorted().compactMap { path -> Change? in
            let old = before[path], new = after[path]
            guard old != new else { return nil }
            return Change(path: path, before: old?.bytes, after: new?.bytes,
                          beforeMode: old?.mode, afterMode: new?.mode)
        }
        if edits.isEmpty {
            try Self.fm.removeItem(at: file)
        } else {
            try Self.invalidatePeers(of:file,project:record.project,edits:edits,overlapped:overlapped)
            try Record(id: id, created: created, project: record.project, original: nil, changes: edits,
                       overlapped:overlapped,ownershipIntact:!overlapped).save(to: file)
            try Self.prune(in: file.deletingLastPathComponent())
        }
        return edits
    }

    static func fileChange(root: URL, conversation: String, snapshotID: String, path: String,
                           directory: URL? = nil) throws -> Change? {
        lock.lock()
        defer { lock.unlock() }
        guard UUID(uuidString:snapshotID) != nil else { return nil }
        let key = try prefix(conversation)
        let folder = try storage(directory)
        let project = try projectID(root)
        for url in try archives(in:folder) where url.lastPathComponent.hasPrefix(key)
            && url.lastPathComponent.hasSuffix("-" + snapshotID + ".snapshot") {
            let record = try Record.load(url)
            guard record.id == snapshotID, record.project == project else { return nil }
            return record.changes?.first { $0.path == path }
        }
        return nil
    }

    static func latest(root: URL, conversation: String, directory: URL? = nil) throws -> Self? {
        lock.lock()
        defer { lock.unlock() }
        let folder = try storage(directory)
        let key = try prefix(conversation)
        let project = try projectID(root)
        for file in try archives(in: folder) where file.lastPathComponent.hasPrefix(key) {
            let record = try Record.load(file)
            guard record.project == project else { continue }
            // A crash or failed capture has no trustworthy post-turn baseline.
            // Do not mislabel an older turn as the one the user just requested.
            guard let changes = record.changes else {
                throw Failure("上轮快照未完成，无法安全撤销。请检查项目变更。")
            }
            return Self(id: record.id, created: record.created, changes: changes, root: root, mode: .project, file: file)
        }
        return nil
    }

    func discard() throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        Self.capturing[id] = nil
        Self.overlapping.remove(id)
        try Self.fm.removeItem(at: file)
    }

    /// Read an exact chronological suffix. The same lock fences new captures
    /// between the final validation and the completion of a file rewind.
    static func withRange<T>(root: URL, conversation: String, ids: [String], directory: URL?,
                             consume: Bool, _ work: (TurnSnapshot) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        let key = try prefix(conversation), project = try projectID(root)
        guard !ids.isEmpty, ids.count <= 3, Set(ids).count == ids.count,
              !capturing.values.contains(project) else { throw Failure("快照不足或项目仍有任务正在执行。") }
        let all = try archives(in:storage(directory))
        let files = all.filter { $0.lastPathComponent.hasPrefix(key) }.prefix(ids.count).reversed()
        guard files.count == ids.count, let latest = files.last else { throw Failure("部分快照已过期。") }
        var merged = [String:Change]()
        var start: Date?
        for (url,id) in zip(files,ids) {
            let record = try Record.load(url)
            guard record.project == project, record.id == id, let changes = record.changes,
                  record.overlapped == false, record.ownershipIntact == true else {
                throw Failure("快照缺失、已变化或无法排除编辑器及其他会话的改动。")
            }
            if start == nil { start = record.created }
            for change in changes {
                if let prior = merged[change.path] {
                    guard prior.after == change.before, prior.afterMode == change.beforeMode else {
                        throw Failure("轮次之间文件被其他操作改动 · " + change.path)
                    }
                    merged[change.path] = Change(path:change.path,before:prior.before,after:change.after,
                                                beforeMode:prior.beforeMode,afterMode:change.afterMode)
                } else { merged[change.path] = change }
            }
        }
        guard let start, let last = ids.last else { throw Failure("缺少快照。") }
        let paths = Set(merged.keys.map { $0.lowercased() })
        for url in all where !url.lastPathComponent.hasPrefix(key) {
            let record = try Record.load(url)
            guard record.project == project, record.created >= start else { continue }
            guard let changes = record.changes else { throw Failure("项目中有未完成的快照。") }
            if let path = changes.first(where:{ paths.contains($0.path.lowercased()) })?.path {
                throw Failure("另一会话也修改过此文件 · " + path)
            }
        }
        let edits = merged.values.filter { $0.before != $0.after || $0.beforeMode != $0.afterMode }
            .sorted { $0.path < $1.path }
        let result = try work(Self(id:last,created:start,changes:edits,root:root,mode:.project,file:latest))
        if consume { for file in files { try? fm.removeItem(at:file) } }
        return result
    }

    static func clear(conversation: String, directory: URL? = nil) throws {
        lock.lock()
        defer { lock.unlock() }
        let folder = try storage(directory)
        let key = try prefix(conversation)
        for file in try archives(in: folder) where file.lastPathComponent.hasPrefix(key) {
            try fm.removeItem(at: file)
        }
    }

    private static func capture(_ root: URL, mode: Workspace.Mode = .project) throws -> [String: Image] {
        let workspace = try Workspace(root, mode: mode)
        #if canImport(Darwin)
        // Foundation may represent /private/var as /var. Anchor relative reads
        // to the actual directory so the system alias is outside NOFOLLOW_ANY.
        let directory = open(workspace.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard directory >= 0 else { throw Failure("无法打开快照项目目录") }
        defer { close(directory) }
        #endif
        var images = [String: Image]()
        var folders = ["."], entries = 0, total = 0
        while let path = folders.popLast() {
            let dir = try workspace.url(path)
            for name in try fm.contentsOfDirectory(atPath: dir.path) {
                let key = path == "." ? name : path + "/" + name
                // Apply exactly the same path policy as the Agent, including
                // protected credentials, .git, node_modules and symlinks.
                guard let url = try? workspace.url(key) else { continue }
                entries += 1
                guard entries <= 4096 else { throw Failure("项目超过 4096 项，无法完整创建快照") }
                let attrs = try fm.attributesOfItem(atPath: url.path)
                switch attrs[.type] as? FileAttributeType {
                case .typeDirectory:
                    folders.append(key)
                case .typeRegular:
                    guard let size = attrs[.size] as? NSNumber, size.intValue <= 16 * mib
                    else { throw Failure("文件超过快照单文件上限 16 MiB · \(key)") }
                    total += size.intValue
                    guard total <= 48 * mib else { throw Failure("项目超过 48 MiB，无法完整创建快照") }
                    #if canImport(Darwin)
                    guard (attrs[.referenceCount] as? NSNumber)?.intValue == 1 else {
                        throw Failure("不支持硬链接文件快照 · \(key)")
                    }
                    let mode = (attrs[.posixPermissions] as? NSNumber).map { $0.intValue & 0o777 }
                    let fd = openat(directory, key, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
                    guard fd >= 0 else { throw Failure("无法安全读取快照文件 · \(key)") }
                    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    #else
                    let mode: Int? = nil
                    let handle = try FileHandle(forReadingFrom: url)
                    #endif
                    defer { try? handle.close() }
                    let bytes = try handle.read(upToCount: size.intValue + 1) ?? Data()
                    guard bytes.count == size.intValue, images[key] == nil else {
                        throw Failure("文件在快照期间发生变化或路径重复 · \(key)")
                    }
                    images[key] = Image(bytes: bytes, mode: mode)
                case .typeSymbolicLink: continue
                default: throw Failure("不支持该文件类型的快照 · \(key)")
                }
            }
        }
        return images
    }
}
