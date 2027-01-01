import Foundation
#if SAUGER_ARM64
import DeviceShell
#if canImport(CryptoKit)
import CryptoKit
#endif
#endif

/// The PTY owner is a capability held by a Shell, never the numeric ID sent to
/// a model. Only a user terminal may enumerate, claim, park or release PTYs.
actor LinuxTerminal {
    static let shared = LinuxTerminal()
    static func isSession(_ id: Int) -> Bool { id >= 1_000_000 }
    static func script(_ input: String) -> String? {
        let text = input.drop(while: \.isWhitespace)
        let verb = text.prefix(while: { !$0.isWhitespace })
        guard verb == "linux" else { return nil }
        return String(text.dropFirst(verb.count).drop(while: \.isWhitespace))
    }

    struct Session: Identifiable, Equatable {
        let id: Int
        let mine: Bool
        let model: Bool
        let parked: Bool
    }

    #if SAUGER_ARM64
    private final class Job {
        let handle: OpaquePointer
        let root: URL
        let fingerprint: String
        var owner: UUID?
        var model: UUID?
        var remainder = Data()
        var epoch = 0
        var polling = false

        init(_ handle: OpaquePointer, root: URL, fingerprint: String, owner: UUID, user: Bool) {
            self.handle = handle
            self.root = root
            self.fingerprint = fingerprint
            self.owner = owner
            self.model = user ? nil : owner
        }

        var valid: Bool { (try? BotWorkspace.directoryFingerprint(root)) == fingerprint }
        var ports: [UInt16] {
            var values = [UInt16](repeating: 0, count: 32)
            let count = sg_linux_ports(handle, &values, 32)
            return Array(values.prefix(Int(count)))
        }
    }

    private var jobs = [Int: Job]()
    private struct RestrictedJob {
        let id = UUID()
        let handle: OpaquePointer
    }
    private var restrictedJobs = [UUID: RestrictedJob]()
    private var checkingDirectories = false
    private var counter = 1_000_000
    private static let resources: URL? = {
        #if os(Linux)
        // Only present in the explicitly opted-in SwiftPM integration harness.
        return ProcessInfo.processInfo.environment["SAUGER_ARM64_TEST_ROOT"].map { URL(fileURLWithPath: $0) }
        #else
        return Bundle.main.resourceURL
        #endif
    }()
    private static func bundled(_ name: String) -> Bool {
        guard let resources else { return false }
        return [name + ".gz", name + ".sha256"].allSatisfy {
            FileManager.default.fileExists(atPath: resources.appendingPathComponent($0).path)
        }
    }
    static let available = bundled("Debian")

    private static func digest(_ bytes: Data) -> String {
        #if canImport(CryptoKit)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #else
        return PureSHA256.hex(bytes)
        #endif
    }

    private func install(_ fingerprint: String) throws -> URL {
        guard let resources = Self.resources else { throw Failure("未找到 Linux 资源") }
        let fm = FileManager.default
        #if os(Linux)
        let support = resources.appendingPathComponent("test-roots")
        #else
        let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                 appropriateFor: nil, create: true)
        #endif
        let base = support.appendingPathComponent("SaugerDebian-arm64-v1", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        let root = base.appendingPathComponent(Self.digest(Data(fingerprint.utf8)), isDirectory: true)
        if fm.fileExists(atPath: root.path) {
            guard (try fm.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType) == .typeDirectory,
                  (try fm.attributesOfItem(atPath: root.appendingPathComponent("data").path)[.type] as? FileAttributeType) == .typeDirectory,
                  (try fm.attributesOfItem(atPath: root.appendingPathComponent("meta.db").path)[.type] as? FileAttributeType) == .typeRegular
            else { throw Failure("Linux 根目录不完整，未覆盖已安装环境") }
            return root
        }
        let stage = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: stage) }
        try unpack(in: stage)
        try fm.moveItem(at: stage, to: root)
        return root
    }

    private func unpack(in stage: URL) throws {
        guard let resources = Self.resources else { throw Failure("未找到 Linux 资源") }
        let name = "Debian"
        let seed = resources.appendingPathComponent(name + ".gz")
        let expected = try String(contentsOf: resources.appendingPathComponent(name + ".sha256"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.digest(try Data(contentsOf: seed)) == expected else { throw Failure("\(name) SHA-256 校验失败") }
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let status = sg_debian_install(seed.path, stage.path)
        guard status == 0 else { throw Failure("\(name) 部署失败，请检查可用空间") }
        try Task.checkCancellation()
    }

    func runRestricted(_ request: RestrictedLinux, owner: UUID) async throws -> ShellResult {
        try Task.checkCancellation()
        guard restrictedJobs.count < 4, restrictedJobs[owner] == nil else { throw Failure("受限 Linux 正忙") }
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.resolvingSymlinksInPath()
        let stage = temp.appendingPathComponent("SaugerLinuxTask-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let storage = stage.appendingPathComponent("root", isDirectory: true)
        let projection = stage.appendingPathComponent("files", isDirectory: true)
        try unpack(in: storage)
        try fm.createDirectory(at: projection, withIntermediateDirectories: false)
        try request.input?.write(to: projection.appendingPathComponent("input"), options: .withoutOverwriting)
        let socket = temp.appendingPathComponent("sgarm").path
        var ptr: OpaquePointer?
        let err = sg_linux_open(storage.path, projection.path, "/workspace", request.script,
                                socket, Int32(SG_LINUX_RESTRICTED), &ptr)
        guard err == 0, let handle = ptr else { throw Failure("受限 Linux 启动失败（\(err)）") }
        let job = RestrictedJob(handle: handle)
        restrictedJobs[owner] = job
        defer {
            if restrictedJobs[owner]?.id == job.id {
                restrictedJobs[owner] = nil
                sg_linux_close(handle)
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        var out = Data()
        var bytes = [UInt8](repeating: 0, count: 8192)
        while restrictedJobs[owner]?.id == job.id {
            try Task.checkCancellation()
            var status: Int32 = 0, waiting: Int32 = 0, truncated: Int32 = 0
            let n = sg_linux_read(handle, &bytes, 8192, &status, &waiting, &truncated)
            out.append(contentsOf: bytes.prefix(Int(n)))
            guard out.count <= 65536, truncated == 0 else { throw Failure("受限 Linux 输出过长") }
            if status >= 0 {
                return ShellResult(sessionID: nil, exitCode: status,
                    output: String(decoding: out, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n"),
                    truncated: false)
            }
            guard ContinuousClock.now < deadline else { throw Failure("受限 Linux 运行超时") }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CancellationError()
    }

    func start(root: URL, cwd: URL, script: String, owner: UUID, user: Bool) throws -> Int {
        try Task.checkCancellation()
        guard jobs.count < 16, jobs.values.filter({ $0.owner == owner }).count < 4 else {
            throw Failure("Linux 会话已达上限，请先停止闲置会话")
        }
        guard !script.utf8.contains(0), script.utf8.count <= 32768 else { throw Failure("Linux 命令无效或过长") }
        let project = ProjectLayout.descriptor(for: root).worktreeURL.standardizedFileURL.resolvingSymlinksInPath()
        let fingerprint = try BotWorkspace.directoryFingerprint(project)
        let path = cwd.standardizedFileURL.resolvingSymlinksInPath()
        let parts = path == root && project != root ? project.pathComponents : path.pathComponents
        guard parts.starts(with: project.pathComponents) else { throw Failure("Linux 只能访问当前工作树") }
        let relative = parts.dropFirst(project.pathComponents.count).joined(separator: "/")
        let identity = ProjectLayout.projectID(for: project) + "\0" + fingerprint
        let storage = try install(identity).resolvingSymlinksInPath()
        guard try BotWorkspace.directoryFingerprint(project) == fingerprint else { throw Failure("目录已替换") }
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("sgarm").path
        var handle: OpaquePointer?
        let err = sg_linux_open(storage.path, project.path, "/workspace/" + relative, script, socket,
                                Int32(user ? SG_LINUX_USER : SG_LINUX_MODEL), &handle)
        if err == -5 {
            let name = "Debian ARM64"
            throw Failure("\(name) 无法读写 Linux 根目录或验证 meta.db（\(err)），已保留原环境，未重试命令")
        }
        guard err == 0, let handle else { throw Failure("Linux 启动失败（\(err)），请检查工作目录和 /bin/sh") }
        counter += 1
        jobs[counter] = Job(handle, root: project, fingerprint: fingerprint, owner: owner, user: user)
        if !checkingDirectories {
            checkingDirectories = true
            Task.detached { await self.checkDirectories() }
        }
        return counter
    }

    // A parked session can outlive the view that normally polls it. Retire it
    // if the project is moved, replaced, or removed while it runs.
    private func checkDirectories() async {
        defer { checkingDirectories = false }
        while !jobs.isEmpty {
            try? await Task.sleep(for: .seconds(2))
            for (id, job) in jobs where !job.valid { finish(id) }
        }
    }

    private func matching(_ root: URL) -> [Int: Job] {
        let worktree = ProjectLayout.descriptor(for: root).worktreeURL.standardizedFileURL.resolvingSymlinksInPath()
        return jobs.filter { $0.value.root.path == worktree.path && $0.value.valid }
    }

    func list(root: URL, owner: UUID) -> [Session] {
        matching(root).map { id, job in
            Session(id: id, mine: owner == job.owner, model: job.model != nil, parked: job.owner == nil)
        }.sorted { $0.id < $1.id }
    }

    func services(root: URL) -> [URL] {
        Set(matching(root).values.flatMap(\.ports)).sorted().compactMap { URL(string: "http://127.0.0.1:\($0)/") }
    }

    func take(_ id: Int, root: URL, owner: UUID) throws {
        guard let job = matching(root)[id], job.owner == nil || job.owner == job.model else {
            throw Failure("会话已结束或由其他用户终端控制")
        }
        job.epoch += 1
        job.polling = false
        job.owner = owner
    }

    func release(_ id: Int, owner: UUID) throws {
        guard let job = jobs[id], job.owner == owner, job.owner != job.model else { throw Failure("无法释放会话") }
        job.epoch += 1
        job.polling = false
        if job.model != nil {
            // Do not replay user-side buffered output to the model.
            var bytes = [UInt8](repeating: 0, count: 262144)
            var status: Int32 = 0, waiting: Int32 = 0, truncated: Int32 = 0
            _ = sg_linux_read(job.handle, &bytes, 262144, &status, &waiting, &truncated)
            job.remainder.removeAll()
        }
        job.owner = job.model
    }

    private func finish(_ id: Int) {
        if let job = jobs.removeValue(forKey: id) { sg_linux_close(job.handle) }
    }

    func stop(owner: UUID, id: Int?) {
        if id == nil, let job = restrictedJobs.removeValue(forKey: owner) { sg_linux_close(job.handle) }
        for (key, job) in jobs where id == nil || id == key {
            if job.owner == owner { finish(key) }
            else if job.model == owner { job.model = nil }
        }
    }

    func resize(_ id: Int, owner: UUID, columns: Int, rows: Int) throws {
        guard let job = jobs[id], job.owner == owner, job.valid else { throw Failure("无权操作 Linux 会话") }
        sg_linux_resize(job.handle, UInt16(clamping: max(1, columns)), UInt16(clamping: max(1, rows)))
    }

    func write(_ id: Int, owner: UUID, chars: String) throws {
        guard let job = jobs[id], job.owner == owner, job.valid else { throw Failure("无权操作 Linux 会话") }
        let input = Data(chars.utf8)
        guard input.count <= 4095 else { throw Failure("单次 PTY 输入限制 4095 字节") }
        let n = input.withUnsafeBytes { sg_linux_write(job.handle, $0.baseAddress, $0.count) }
        guard n == input.count else { throw Failure("PTY 已接收 \(max(n, 0)) 字节，输入队列已满") }
    }

    func poll(_ id: Int, owner: UUID, chars: String, wait: Int) async throws -> ShellResult {
        guard let job = jobs[id], job.owner == owner else { throw Failure("Linux 会话已结束、已接管或无权访问") }
        guard !job.polling else { throw Failure("Linux 会话正在读取") }
        let epoch = job.epoch
        job.polling = true
        defer { if job.epoch == epoch { job.polling = false } }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(min(30000, max(0, wait))))
        do {
            try Task.checkCancellation()
            guard job.valid else { finish(id); throw Failure("工作目录已替换，会话已停止") }
            if !chars.isEmpty { try write(id, owner: owner, chars: chars) }
            // Bash can still be registered in poll(2) for the input just sent.
            // Let the guest consume it before treating a wait as a new prompt.
            var justWrote = !chars.isEmpty
            var bytes = [UInt8](repeating: 0, count: 65536)
            while true {
                try Task.checkCancellation()
                guard jobs[id] === job, job.owner == owner, job.epoch == epoch else {
                    throw Failure("Linux 会话控制权已变更")
                }
                var status: Int32 = 0, waiting: Int32 = 0, truncated: Int32 = 0
                let count = sg_linux_read(job.handle, &bytes, 65536, &status, &waiting, &truncated)
                if justWrote && count == 0 { waiting = 0 }
                justWrote = false
                if count > 0 || waiting != 0 || truncated != 0 || status >= 0 || .now >= deadline {
                    let text = ProgramIO.decodeTerminal(bytes.prefix(Int(count)), remainder: &job.remainder,
                                                        final: status >= 0 || truncated != 0, raw: job.model != owner)
                    if status >= 0 { finish(id) }
                    return ShellResult(sessionID: status < 0 ? id : nil, exitCode: status < 0 ? nil : status,
                                       output: text, truncated: truncated != 0, waiting: status < 0 && waiting != 0)
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        } catch is CancellationError {
            if job.owner == owner, job.epoch == epoch { finish(id) }
            throw CancellationError()
        }
    }
    #else
    static let available = false
    func runRestricted(_ request: RestrictedLinux, owner: UUID) async throws -> ShellResult { throw Failure("未编入 Debian ARM64") }
    func resize(_ id: Int, owner: UUID, columns: Int, rows: Int) throws { throw Failure("未编入 Debian ARM64") }
    func write(_ id: Int, owner: UUID, chars: String) throws { throw Failure("未编入 Debian ARM64") }
    func start(root: URL, cwd: URL, script: String, owner: UUID, user: Bool) throws -> Int { throw Failure("未编入 Debian ARM64") }
    func list(root: URL, owner: UUID) -> [Session] { [] }
    func services(root: URL) -> [URL] { [] }
    func take(_ id: Int, root: URL, owner: UUID) throws { throw Failure("未编入 Debian ARM64") }
    func release(_ id: Int, owner: UUID) throws { throw Failure("未编入 Debian ARM64") }
    func stop(owner: UUID, id: Int?) {}
    func poll(_ id: Int, owner: UUID, chars: String, wait: Int) throws -> ShellResult { throw Failure("未编入 Debian ARM64") }
    #endif
}
