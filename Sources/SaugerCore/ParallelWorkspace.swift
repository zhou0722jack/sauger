import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// A child only gets this temporary directory. Its parent must stop the
/// child's shell before requesting a preview, and approve that exact plan.
final class ParallelWorkspace: Sendable {
    struct Plan: Sendable {
        fileprivate let owner: UUID
        fileprivate let edits: [Workspace.Change]
        let summary: String
        var paths: [String] { edits.map(\.path) }
        var summaries: [PatchSummary] {
            edits.map { edit in
                PatchSummary.from(.init(path:edit.path,before:edit.before.map { Data($0.utf8) },
                                        after:edit.after.map { Data($0.utf8) },beforeMode:nil,afterMode:nil))
            }
        }
        var isEmpty: Bool { edits.isEmpty }
    }

    let root: URL
    private let project: Workspace
    private let identity: String
    private let id = UUID()
    private let original: [String:String]
    private static let fm = FileManager.default
    private static let gate = NSRecursiveLock()
    private static let mib = 1_048_576

    /// Only synchronous local edits belong in this critical section. Never
    /// wait for the user, another worker or a network response inside it.
    static func serialized<T>(_ edit: () throws -> T) throws -> T {
        gate.lock()
        defer { gate.unlock() }
        try Task.checkCancellation()
        return try GitOperations.withLock(edit)
    }

    init(root projectURL: URL) throws {
        let project = try Workspace(projectURL)
        let identity = try Self.directoryID(projectURL)
        let temp = Self.fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("SaugerWorker-" + id.uuidString, isDirectory:true)
        guard !temp.pathComponents.starts(with:project.root.pathComponents) else {
            throw Failure("子任务目录不能位于项目内")
        }
        try Self.fm.createDirectory(at:temp,withIntermediateDirectories:false,
                                    attributes:[.posixPermissions:0o700])
        do {
            let replica = try Workspace(temp)
            let image = try Self.scan(project,copyTo:replica)
            guard try Self.directoryID(project.root) == identity else { throw Failure("项目目录已改变") }
            self.root = replica.root
            self.project = project
            self.identity = identity
            self.original = image
        } catch {
            try? Self.fm.removeItem(at:temp)
            throw error
        }
    }

    func cleanup() { try? Self.fm.removeItem(at:root) }
    deinit { cleanup() }

    private static func directoryID(_ url: URL) throws -> String {
        let info = try fm.attributesOfItem(atPath:url.path)
        guard url.isFileURL, info[.type] as? FileAttributeType == .typeDirectory,
              (try? fm.destinationOfSymbolicLink(atPath:url.path)) == nil else {
            throw Failure("需要未链接的项目目录")
        }
        return "\(info[.systemNumber] ?? ""):\(info[.systemFileNumber] ?? "")"
    }

    private static func allowed(_ name: String) -> Bool {
        let key = name.lowercased()
        if key.hasPrefix(".") { return [".gitignore",".github",".gitattributes",".editorconfig"].contains(key) }
        guard !["venv","node_modules","deriveddata","pods","__pycache__","carthage","build","target",
                "dist","coverage","vendor","cache","secrets","private_keys","credentials.ini",
                "credentials.toml","credentials.yml","credentials.yaml","secrets.toml","local.properties"].contains(key),
              ![".sqlite",".sqlite3",".db",".db3",".ipa",".zip",".keystore",".xcuserstate",
                ".db-wal",".db-shm",".sqlite-wal",".sqlite-shm"].contains(where:key.hasSuffix)
        else { return false }
        return (try? ChatAttachment.checkName(name)) != nil
    }

    /// Use the same bytes for the private replica and the conflict baseline.
    /// Existing binary files are omitted. A non-text replacement in the
    /// replica must fail review rather than masquerade as a deletion.
    private static func scan(_ workspace: Workspace, copyTo replica: Workspace? = nil) throws -> [String:String] {
        var image = [String:String]()
        var pending = ["."], size = 0, count = 0
        #if canImport(Darwin)
        let directory = open(workspace.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard directory >= 0 else { throw Failure("无法打开子任务工作区") }
        defer { close(directory) }
        #endif
        while let dir = pending.popLast() {
            for name in try fm.contentsOfDirectory(atPath:workspace.url(dir).path) {
                try Task.checkCancellation()
                let key = dir == "." ? name : dir + "/" + name
                guard allowed(name), let url = try? workspace.url(key) else {
                    if replica == nil { throw Failure("子任务写入了不支持的路径 · \(key)") }
                    continue
                }
                count += 1
                guard count <= 4096 else { throw Failure("子任务工作区超过 4096 项") }
                let info = try fm.attributesOfItem(atPath:url.path)
                if info[.type] as? FileAttributeType == .typeDirectory {
                    if let replica {
                        try fm.createDirectory(at:replica.url(key),withIntermediateDirectories:false)
                    }
                    pending.append(key)
                    continue
                }
                guard info[.type] as? FileAttributeType == .typeRegular,
                      (info[.referenceCount] as? NSNumber)?.intValue ?? 1 == 1,
                      let bytes = info[.size] as? NSNumber, bytes.intValue <= mib else {
                    if replica == nil { throw Failure("子任务仅能合并 1 MiB 内的普通文本文件 · \(key)") }
                    continue
                }
                #if canImport(Darwin)
                let fd = openat(directory,key,O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
                guard fd >= 0 else { throw Failure("无法安全读取子任务文件 · \(key)") }
                let reader = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
                #else
                let reader = try FileHandle(forReadingFrom:url)
                #endif
                defer { try? reader.close() }
                let data = try reader.read(upToCount:bytes.intValue + 1) ?? Data()
                guard data.count == bytes.intValue, image[key] == nil else { throw Failure("工作区文件已改变或重名 · \(key)") }
                guard !data.contains(0), let text = String(data:data,encoding:.utf8),
                      !(text.contains("-----BEGIN ") && text.contains("PRIVATE KEY-----")) else {
                    if replica == nil { throw Failure("子任务文件含二进制数据或私钥 · \(key)") }
                    continue
                }
                size += data.count
                guard size <= 16 * mib else { throw Failure("子任务文本快照超过 16 MiB") }
                image[key] = text
                if let replica { try data.write(to:replica.url(key),options:.withoutOverwriting) }
            }
        }
        return image
    }

    func preview() throws -> Plan {
        _ = try Self.directoryID(root)
        let updated = try Self.scan(Workspace(root))
        var edits = [Workspace.Change]()
        var seen = Set<String>(), summary = ""
        for key in Set(original.keys).union(updated.keys).sorted() {
            try Task.checkCancellation()
            let old = original[key], new = updated[key]
            if let old, let new, old.utf8.elementsEqual(new.utf8) { continue }
            guard edits.count < 32, seen.insert(key.lowercased()).inserted else {
                throw Failure("子任务修改超过 32 个文件或存在重名文件")
            }
            let change = Workspace.Change(path:key,before:old,after:new)
            edits.append(change)
            summary += try Self.diff(change)
            guard summary.utf8.count <= 128 * 1024 else { throw Failure("子任务差异过长，请拆分任务后再合并") }
        }
        return Plan(owner:id,edits:edits,summary:summary)
    }

    private static func diff(_ edit: Workspace.Change) throws -> String {
        let label = edit.before == nil ? "新增" : edit.after == nil ? "删除" : "修改"
        let old = edit.before.map { $0.components(separatedBy:"\n") } ?? []
        let new = edit.after.map { $0.components(separatedBy:"\n") } ?? []
        let limit = min(old.count,new.count)
        var prefix = 0, suffix = 0
        while prefix < limit && old[prefix].utf8.elementsEqual(new[prefix].utf8) { prefix += 1 }
        while suffix < limit - prefix &&
            old[old.count-1-suffix].utf8.elementsEqual(new[new.count-1-suffix].utf8) { suffix += 1 }
        var lines = ["\(label) · \(edit.path) · 从第 \(prefix+1) 行开始"]
        var bytes = 0
        for (sign,values) in [("-",old),("+",new)] {
            for value in values[prefix..<(values.count-suffix)] {
                bytes += value.utf8.count + 2
                guard bytes <= 128 * 1024 else { throw Failure("子任务差异过长 · \(edit.path)") }
                lines.append(sign+value)
            }
        }
        return lines.joined(separator:"\n") + "\n\n"
    }

    func merge(_ plan: Plan) throws {
        guard plan.owner == id else { throw Failure("此审阅属于另一子任务") }
        try Self.serialized {
            guard try Self.directoryID(project.root) == identity else { throw Failure("项目目录已替换，无法合并") }
            _ = try Self.directoryID(root)
            for edit in plan.edits {
                let url = try project.url(edit.path)
                if let before = edit.before {
                    guard let info = try? Self.fm.attributesOfItem(atPath:url.path),
                          (info[.referenceCount] as? NSNumber)?.intValue ?? 1 == 1,
                          let current = try? project.read(edit.path),
                          current.utf8.elementsEqual(before.utf8) else {
                        throw Failure("子任务合并冲突，原文件已改变 · \(edit.path)")
                    }
                } else if Self.fm.fileExists(atPath:url.path) {
                    throw Failure("子任务合并冲突，目标已存在 · \(edit.path)")
                }
            }
            // Only the immutable, reviewed payload can be applied. A later
            // edit to the private directory cannot change a pending review.
            try project.commit(plan.edits)
        }
    }
}
