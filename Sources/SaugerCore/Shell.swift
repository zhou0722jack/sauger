import Foundation
#if canImport(DeviceShell)
import DeviceShell
#endif

struct ShellLaunchError: LocalizedError {
    let stage: String
    let code: Int32
    var errorDescription: String? {
        let hint: String
        switch (stage, code) {
        case ("openpty", _): hint = "无法打开交互终端。可再单独检查非交互 Bash。"
        case ("posix_spawn", 1): hint = "系统拒绝启动 Bash 子进程。文件工具仍可用，Git 状态和差异可在“变更”中查看。"
        case ("posix_spawn", 2): hint = "未找到 Bash。请在设置中检查路径或恢复内置 Bash。"
        case ("posix_spawn", 13): hint = "Bash 无执行权限，请检查安装包与签名。"
        default: hint = "无法启动 Bash。请保留下面的诊断信息。"
        }
        let reason = NSError(domain:NSPOSIXErrorDomain,code:Int(code)).localizedDescription
        return "\(hint)\n\(stage) · errno \(code) · \(reason)"
    }
}

struct ShellResult {
    let sessionID: Int?
    let exitCode: Int32?
    let output: String
    let truncated: Bool

    var text: String {
        let label = sessionID.map { "session_id=\($0)" } ?? "exit_code=\(exitCode ?? -1)"
        return label + (truncated ? " [输出已截断]" : "") + "\n" + output
    }
}

private final class Child {
    let input: FileHandle
    let output: FileHandle
    private let lock = NSLock()
    private var buffer = Data()
    private var truncated = false
    private var code: Int32?
    private var drained = false
    #if canImport(DeviceShell) || os(iOS)
    private var pid: Int32 = 0
    #else
    private let process = Process()
    #endif

    init(bash: String, cwd: URL, command: String, tty: Bool) throws {
        guard !command.contains("\0"), command.utf8.count <= 65536, bash.hasPrefix("/") || bash.contains(":/"),
              !bash.contains("\0") else { throw Failure("Bash 路径或命令无效") }
        #if canImport(DeviceShell) || os(iOS)
        var readFD: Int32 = -1, writeFD: Int32 = -1, child: Int32 = 0
        let bin = URL(fileURLWithPath: bash).deletingLastPathComponent().path
        guard !bin.contains(":") else { throw Failure("Bash 路径不能包含冒号") }
        let runtime = bash == Shell.bundledPath ? Shell.runtime.path : ""
        var stage: UnsafePointer<CChar>?
        let error = sg_spawn(bash, bin + ":/usr/bin:/bin:/usr/sbin:/sbin", runtime, cwd.path, command,
                             tty ? 1 : 0, &writeFD, &readFD, &child, &stage)
        guard error == 0 else { throw ShellLaunchError(stage:stage.map { String(cString:$0) } ?? "unknown",code:error) }
        pid = child
        input = FileHandle(fileDescriptor: writeFD, closeOnDealloc: true)
        output = FileHandle(fileDescriptor: readFD, closeOnDealloc: true)
        #else
        guard !tty else { throw Failure("桌面测试适配器仅支持管道") }
        let stdin = Pipe(), stdout = Pipe()
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stdout
        process.currentDirectoryURL = cwd
        process.executableURL = URL(fileURLWithPath: bash)
        process.arguments = ["--noprofile","--norc","-c",command]
        var env = ProcessInfo.processInfo.environment.filter {
            ["PATH","SYSTEMROOT","COMSPEC","TEMP","TMP","USERPROFILE","HOME","WINDIR","PATHEXT"].contains($0.key.uppercased())
        }
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_PAGER"] = "cat"
        process.environment = env
        try process.run()
        #endif
        DispatchQueue.global().async { [self] in
            while let chunk = try? output.read(upToCount: 8192), !chunk.isEmpty {
                lock.lock()
                let space = 262144 - buffer.count
                buffer.append(chunk.prefix(space))
                if chunk.count > space { truncated = true }
                lock.unlock()
            }
            lock.lock()
            drained = true
            lock.unlock()
        }
        DispatchQueue.global().async { [self] in
            #if canImport(DeviceShell) || os(iOS)
            let status = sg_wait(pid)
            #else
            process.waitUntilExit()
            let status = process.terminationStatus
            #endif
            lock.lock()
            code = status
            lock.unlock()
        }
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        if code == nil {
            #if canImport(DeviceShell) || os(iOS)
            sg_stop(pid)
            #else
            if process.isRunning { process.terminate() }
            #endif
        }
        try? input.close()
    }

    func snapshot(id: Int, timedOut: Bool) -> ShellResult? {
        lock.lock()
        defer { lock.unlock() }
        let finished = code != nil && drained
        guard finished || timedOut else { return nil }
        defer { buffer.removeAll(); truncated = false }
        return ShellResult(sessionID: finished ? nil : id, exitCode: finished ? code : nil,
                           output: String(decoding: buffer, as: UTF8.self), truncated: truncated)
    }
}

actor Shell {
    static let runtime = Bundle.main.bundleURL.appendingPathComponent("Runtime", isDirectory:true)
    static let bundledPath = runtime.appendingPathComponent("bin/bash").path
    #if os(Windows)
    static let defaultPath = "C:/Program Files/Git/bin/bash.exe"
    #elseif os(macOS)
    static let defaultPath = "/bin/bash"
    #else
    static let defaultPath = bundledPath
    #endif
    let bash: String
    private(set) var enabled: Bool
    private var jobs: [Int:Child] = [:]
    private var counter = 0

    init(bash: String = Shell.defaultPath, enabled: Bool = true) {
        self.bash = bash
        self.enabled = enabled
    }

    func noteLaunchFailure(_ error: ShellLaunchError) {
        // A PTY error alone doesn't establish that ordinary pipes are unavailable.
        if error.stage == "posix_spawn" { enabled = false }
    }

    func start(_ command: String, cwd: URL, tty: Bool = false, wait: Int = 1000) async throws -> ShellResult {
        try Task.checkCancellation()
        guard enabled else { throw Failure("本地工具模式下未启用 Bash") }
        guard jobs.count < 4 else { throw Failure("已达到四个命令会话上限") }
        counter += 1
        let id = counter
        let job: Child
        do { job = try Child(bash: bash, cwd: cwd, command: command, tty: tty) }
        catch let error as ShellLaunchError {
            noteLaunchFailure(error)
            throw error
        }
        jobs[id] = job
        return try await poll(id, chars: "", wait: wait)
    }

    func poll(_ id: Int, chars: String, wait: Int) async throws -> ShellResult {
        guard let job = jobs[id], chars.utf8.count <= 4096 else { throw Failure("会话已结束或输入过长") }
        do {
            try Task.checkCancellation()
            if !chars.isEmpty {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void,Error>) in
                    DispatchQueue.global().async { [input = job.input] in
                        do {
                            try input.write(contentsOf: Data(chars.utf8))
                            continuation.resume()
                        } catch { continuation.resume(throwing: error) }
                    }
                }
            }
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(min(30000,max(0,wait))))
            while true {
                try Task.checkCancellation()
                guard jobs[id] != nil else { throw CancellationError() }
                if let result = job.snapshot(id: id, timedOut: .now >= deadline) {
                    if result.sessionID == nil { jobs[id] = nil }
                    return result
                }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
        } catch {
            job.stop()
            jobs[id] = nil
            throw error
        }
    }

    func stopAll() {
        jobs.values.forEach { $0.stop() }
        jobs.removeAll()
    }
}
