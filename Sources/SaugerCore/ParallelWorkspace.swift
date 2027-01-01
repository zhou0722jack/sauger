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

    struct AutoCommitProvenance: Codable, Equatable, Sendable {
        let replicaID: UUID
        let replicaIdentity: String
        let repoRootPath: String
        let repoDirectoryFingerprint: String
        let gitMetadataFingerprint: String?
        let baselineBranch: String?
        let baselineHeadOID: String?
        let touchedPaths: [String]
        /// SHA-256 hex digest of each touched path's post-merge UTF-8 bytes, or `nil` if deleted by the subagent.
        let expectedAfterDigests: [String: String?]
        var unsafeBaseline: Bool? = nil
    }

    let root: URL
    private let projectRoot: URL
    private let mode: Workspace.Mode
    // Project identity must match the host's authorization, including the
    // filesystem-specific prefix. Replica leases keep their own v1 format.
    private let projectFingerprint: String
    private let checkout: Checkout?
    private let replicaIdentity: String
    private let id = UUID()
    private let original: [String:String]
    private let modes: [String:Int]
    private final class RetainFlag: @unchecked Sendable {
        var retained = false
        var unsafeBaseline = false
    }
    private let retainFlag = RetainFlag()
    private static let fm = FileManager.default
    private static let gate = NSRecursiveLock()
    private static let mib = 1_048_576

    // Compare the symbolic reference as bytes too: two branches can have
    // identical tips and the same branch can move while edits are reviewed.
    private struct Checkout: Equatable, Sendable {
        let metadata: String
        let fingerprint: String
        let reference: Data
        let tip: String

        static func read(_ root: URL) throws -> Checkout? {
            let git = root.appendingPathComponent(".git")
            if (try? fm.destinationOfSymbolicLink(atPath:git.path)) != nil {
                throw Failure("不支持链接的 Git 元数据")
            }
            guard fm.fileExists(atPath:git.path) else { return nil }
            let location = try GitWorktrees.metadata(root)
            let metadata = try directoryID(location)
            let fingerprint = try BotWorkspace.gitFingerprint(root)
            let url = location.appendingPathComponent("HEAD")
            guard (try? fm.destinationOfSymbolicLink(atPath:url.path)) == nil else {
                throw Failure("Git HEAD 无法安全读取")
            }
            guard fm.fileExists(atPath:url.path) else {
                return Checkout(metadata:metadata,fingerprint:fingerprint,reference:Data(),tip:"")
            }
            let attrs = try fm.attributesOfItem(atPath:url.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  (attrs[.referenceCount] as? NSNumber)?.intValue ?? 1 == 1,
                  let size = attrs[.size] as? NSNumber, (1...4096).contains(size.intValue)
            else { throw Failure("Git HEAD 格式无效") }
            let reference = try Data(contentsOf:url)
            #if SAUGER_NATIVE_GIT
            guard try GitOperations.run(root,"state") == "none" else {
                throw Failure("请先完成或取消当前 Git 操作")
            }
            let tip = try RepositoryReport.action(root,"head-oid")
            #else
            // Without libgit2, no symbolic tip can be validated. An isolated
            // write to a real checkout must fail closed in this build.
            guard !reference.starts(with:"ref:".utf8) else { throw Failure("当前构建无法核对 Git 分支") }
            let tip = ""
            #endif
            return Checkout(metadata:metadata,fingerprint:fingerprint,reference:reference,tip:tip)
        }
    }

    // A sibling lease stays outside the worker's accessible directory.
    // No caller can supply a directory to the sweeper.
    // All accesses are guarded by gate. The iOS app runs in a single process.
    private final class LiveCopies: @unchecked Sendable { var ids = Set<UUID>() }
    private static let active = LiveCopies()

    private static func storage() throws -> URL {
        let temp = fm.temporaryDirectory.resolvingSymlinksInPath()
        let base = temp.appendingPathComponent("SaugerWorkerCopies-v1",isDirectory:true)
        if !fm.fileExists(atPath:base.path) {
            try fm.createDirectory(at:base,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        }
        _ = try directoryID(base)
        return base
    }

    private static func marker(_ id: UUID, identity: String) -> Data {
        Data("SaugerWorker-v1\n\(id.uuidString)\n\(identity)".utf8)
    }

    private static func removeReplica(_ id: UUID, identity: String? = nil) throws {
        let base = try storage()
        let replica = base.appendingPathComponent(id.uuidString,isDirectory:true)
        let lease = base.appendingPathComponent(id.uuidString + ".lease")
        let info = try fm.attributesOfItem(atPath:lease.path)
        guard info[.type] as? FileAttributeType == .typeRegular,
              (info[.referenceCount] as? NSNumber)?.intValue ?? 1 == 1,
              let bytes = info[.size] as? NSNumber, bytes.intValue < 512 else { return }
        let current = try directoryID(replica)
        guard identity == nil || current == identity,
              try Data(contentsOf:lease) == marker(id,identity:current) else { return }
        try fm.removeItem(at:replica)
        try fm.removeItem(at:lease)
    }

    static func cleanupAbandoned(protectedReplicaIDs: Set<UUID> = []) {
        gate.lock()
        defer { gate.unlock() }
        guard let base = try? storage(), let names = try? fm.contentsOfDirectory(atPath:base.path) else { return }
        for name in names {
            guard let id = UUID(uuidString:name), id.uuidString == name,
                  !active.ids.contains(id), !protectedReplicaIDs.contains(id) else { continue }
            try? removeReplica(id)
        }
    }

    /// Safely deletes ONLY one retained worker's exclusive temporary replica after verified commit/no-change.
    /// Never touches project directories, branches, or any unrelated path.
    @discardableResult
    static func releaseRetainedReplica(id: UUID, expectedIdentity: String) throws -> Bool {
        gate.lock()
        defer { gate.unlock() }
        guard !active.ids.contains(id) else {
            throw Failure("子代理副本仍在使用中，拒绝释放")
        }
        let base = try storage()
        let replica = base.appendingPathComponent(id.uuidString, isDirectory: true)
        let lease = base.appendingPathComponent(id.uuidString + ".lease")
        if !fm.fileExists(atPath: replica.path) && !fm.fileExists(atPath: lease.path) {
            return false
        }
        try removeReplica(id, identity: expectedIdentity)
        return !fm.fileExists(atPath: replica.path)
    }

    static func retainedReplicaExists(id: UUID) -> Bool {
        gate.lock()
        defer { gate.unlock() }
        guard let base = try? storage() else { return false }
        let replica = base.appendingPathComponent(id.uuidString, isDirectory: true)
        return fm.fileExists(atPath: replica.path)
    }

    /// Only synchronous local edits belong in this critical section. Never
    /// wait for the user, another worker or a network response inside it.
    static func serialized<T>(_ edit: () throws -> T) throws -> T {
        gate.lock()
        defer { gate.unlock() }
        try Task.checkCancellation()
        return try GitOperations.withLock(edit)
    }

    init(root projectURL: URL, mode: Workspace.Mode = .project) throws {
        let project = try Workspace(projectURL, mode: mode)
        let identity = try BotWorkspace.directoryFingerprint(projectURL)
        Self.gate.lock()
        defer { Self.gate.unlock() }
        let base = try Self.storage()
        let temp = base.appendingPathComponent(id.uuidString, isDirectory:true)
        guard !temp.pathComponents.starts(with:project.root.pathComponents) else {
            throw Failure("子任务目录不能位于项目内")
        }
        try Self.fm.createDirectory(at:temp,withIntermediateDirectories:false,
                                    attributes:[.posixPermissions:0o700])
        let owner = try Self.directoryID(temp)
        do {
            try Self.marker(id,identity:owner).write(to:base.appendingPathComponent(id.uuidString + ".lease"),
                                                   options:.withoutOverwriting)
            let replica = try Workspace(temp, mode: mode)
            var modes = [String:Int]()
            let checkout = try GitOperations.withLock { try Checkout.read(project.root) }
            let image = try Self.scan(project,copyTo:replica,modes:&modes)
            guard try BotWorkspace.directoryFingerprint(project.root) == identity,
                  try GitOperations.withLock({ try Checkout.read(project.root) }) == checkout
            else { throw Failure("复制期间项目目录、分支或提交已变化") }
            self.root = replica.root
            self.projectRoot = project.root
            self.mode = mode
            self.projectFingerprint = identity
            self.replicaIdentity = owner
            self.checkout = checkout
            self.original = image
            self.modes = modes
            Self.active.ids.insert(id)
        } catch {
            try? Self.removeReplica(id,identity:owner)
            throw error
        }
    }

    /// Transfers ownership of this exclusive temporary replica to the Bot 120s auto-commit
    /// ledger so `cleanup()` / `deinit` does not prematurely destroy it before verified commit & cleanup.
    func retainForBotAutoCommit(plan: Plan) throws -> AutoCommitProvenance {
        guard plan.owner == id else { throw Failure("此合并计划属于另一子任务") }
        Self.gate.lock()
        defer { Self.gate.unlock() }
        guard Self.active.ids.contains(id), try Self.directoryID(root) == replicaIdentity else {
            throw Failure("副本已关闭或替换，无法移交自动提交保留期")
        }
        retainFlag.retained = true
        Self.active.ids.remove(id)
        var digests = [String: String?]()
        for edit in plan.edits {
            if let after = edit.after {
                digests[edit.path] = NativeZip.digest(Data(after.utf8))
            } else {
                digests[edit.path] = nil
            }
        }
        let branch: String? = {
            guard let refData = checkout?.reference,
                  let text = String(data: refData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  text.hasPrefix("ref: refs/heads/") else { return nil }
            return String(text.dropFirst("ref: refs/heads/".count))
        }()
        return AutoCommitProvenance(
            replicaID: id,
            replicaIdentity: replicaIdentity,
            repoRootPath: projectRoot.standardizedFileURL.resolvingSymlinksInPath().path,
            repoDirectoryFingerprint: projectFingerprint,
            gitMetadataFingerprint: checkout?.fingerprint,
            baselineBranch: branch,
            baselineHeadOID: checkout?.tip.isEmpty == true ? nil : checkout?.tip,
            touchedPaths: plan.paths,
            expectedAfterDigests: digests,
            unsafeBaseline: retainFlag.unsafeBaseline
        )
    }

    func cleanup() {
        Self.gate.lock()
        defer { Self.gate.unlock() }
        if retainFlag.retained { return }
        guard Self.active.ids.remove(id) != nil else { return }
        try? Self.removeReplica(id,identity:replicaIdentity)
    }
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
    private static func scan(_ workspace: Workspace, copyTo replica: Workspace? = nil, modes: inout [String:Int]) throws -> [String:String] {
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
                if let mode = info[.posixPermissions] as? NSNumber { modes[key] = mode.intValue }
                image[key] = text
                if let replica { try data.write(to:replica.url(key),options:.withoutOverwriting) }
            }
        }
        return image
    }

    func preview() throws -> Plan {
        try checkReplica()
        var ignored = [String:Int]()
        let updated = try Self.scan(Workspace(root, mode: mode),modes:&ignored)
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

    private func checkReplica() throws {
        Self.gate.lock()
        defer { Self.gate.unlock() }
        guard Self.active.ids.contains(id), try Self.directoryID(root) == replicaIdentity else {
            throw Failure("副本已关闭或替换，无法继续")
        }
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

    func merge(_ plan: Plan, validate: (() throws -> Void)? = nil) throws {
        guard plan.owner == id else { throw Failure("此审阅属于另一子任务") }
        try Self.serialized {
            try checkReplica()
            guard try BotWorkspace.directoryFingerprint(projectRoot) == projectFingerprint else { throw Failure("项目目录已替换，无法合并") }
            let project = try Workspace(projectRoot, mode: mode)
            guard try Checkout.read(project.root) == checkout else { throw Failure("Git 分支或提交已变化，请重新派发任务") }
            for edit in plan.edits {
                let url = try project.url(edit.path)
                if let before = edit.before {
                    guard let info = try? Self.fm.attributesOfItem(atPath:url.path),
                          (info[.referenceCount] as? NSNumber)?.intValue ?? 1 == 1,
                          let current = try? project.read(edit.path),
                          current.utf8.elementsEqual(before.utf8) else {
                        throw Failure("子任务合并冲突，原文件已改变 · \(edit.path)")
                    }
                    #if canImport(Darwin)
                    guard let mode = modes[edit.path], mode == (info[.posixPermissions] as? NSNumber)?.intValue,
                          mode & 0o200 != 0, mode & 0o7000 == 0 else {
                        throw Failure("子任务合并冲突，文件只读、权限已变或含特殊权限 · \(edit.path)")
                    }
                    #endif
                } else if Self.fm.fileExists(atPath:url.path) {
                    throw Failure("子任务合并冲突，目标已存在 · \(edit.path)")
                }
            }
            // Only the immutable, reviewed payload can be applied. A later
            // edit to the private directory cannot change a pending review.
            #if SAUGER_NATIVE_GIT
            // A path-only commit would otherwise also publish pre-existing
            // edits in a file touched by this worker. Preserve the approved
            // merge, but withhold automatic submission if ownership is unclear.
            if checkout != nil, !plan.isEmpty {
                let paths = Set(plan.paths)
                let before = try? PanelGitStatus.load(project.root)
                retainFlag.unsafeBaseline = before?.files.contains { paths.contains($0.path) } ?? true
            }
            #endif
            do {
                if let validate {
                    try BotStore.shared.transaction {
                        try validate()
                        try project.commit(plan.edits)
                    }
                } else { try project.commit(plan.edits) }
            } catch {
                #if canImport(Darwin)
                // Workspace rolls back content using atomic replacement.
                try restorePermissions(project,edits:plan.edits,rolledBack:true)
                #endif
                throw error
            }
            #if canImport(Darwin)
            try restorePermissions(project,edits:plan.edits,rolledBack:false)
            #endif
        }
    }

    #if canImport(Darwin)
    // Atomic file replacement may lose the executable bit. Never grant the
    // permissions of one file to a different file that appeared concurrently.
    private func restorePermissions(_ project: Workspace, edits:[Workspace.Change], rolledBack: Bool) throws {
        let directory = open(project.root.path,O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard directory >= 0 else { throw Failure("无法验证合并后的目录权限") }
        defer { close(directory) }
        for edit in edits {
            guard let mode = modes[edit.path], let text = rolledBack ? edit.before : edit.after else { continue }
            let fd = openat(directory,edit.path,O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard fd >= 0 else { throw Failure("无法验证文件权限 · \(edit.path)") }
            let reader = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
            defer { try? reader.close() }
            var st = stat()
            guard fstat(fd,&st) == 0, st.st_nlink == 1, (st.st_mode & 0o170000) == 0o100000,
                  (try reader.read(upToCount:text.utf8.count+1) ?? Data()) == Data(text.utf8),
                  fchmod(fd,mode_t(mode & 0o777)) == 0 else {
                throw Failure("合并后无法恢复原始文件权限 · \(edit.path)")
            }
        }
    }
    #endif
}
