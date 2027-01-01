import Foundation

struct ShellResult {
    let sessionID: Int?
    let exitCode: Int32?
    let output: String
    let truncated: Bool
    var waiting = false

    var text: String {
        let label = sessionID.map { "session_id=\($0)" } ?? "exit_code=\(exitCode ?? -1)"
        return label + (truncated ? " [输出已截断]" : "") + "\n" + (waiting ? "[waiting_for_input]\n" : "") + output
    }
}

struct GitAuthor: Equatable, Sendable {
    var name = ""
    var email = ""

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    var isValid: Bool {
        let combined = trimmedName + trimmedEmail
        return !trimmedName.isEmpty &&
            trimmedEmail.contains("@") &&
            !combined.utf8.contains(0) &&
            combined.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }

    var normalized: GitAuthor {
        GitAuthor(name: trimmedName, email: trimmedEmail)
    }
}

// One interpreter per command. Each has its own input queue and output cursor.
// No changes to the application's working directory, environment or stdio.
private actor CommandIO {
    private var input = ""
    private var output = ""
    private var truncated = false
    private var code: Int32?
    private var reader: CheckedContinuation<String, Error>?

    func append(_ value: String) {
        let room = 262144 - output.utf8.count
        if value.utf8.count > room {
            truncated = true
            if room > 4 { output += String(decoding:value.utf8.prefix(room-3),as:UTF8.self) }
        } else { output += value }
    }

    func finish(_ status: Int32) {
        guard code == nil else { return }
        code = status
        reader?.resume(throwing:CancellationError())
        reader = nil
    }

    private func takeLine() -> String? {
        guard let index = input.firstIndex(of:"\n") else { return nil }
        let line = String(input[..<index])
        input.removeSubrange(...index)
        return line
    }

    func send(_ chars: String) throws {
        guard !chars.isEmpty else { return }
        guard code == nil else { throw Failure("会话已结束") }
        guard chars.utf8.count <= 4096, input.utf8.count + chars.utf8.count <= 65536,
              !chars.contains("\0") else { throw Failure("输入无效或过长") }
        input += chars.replacingOccurrences(of:"\r\n",with:"\n").replacingOccurrences(of:"\r",with:"\n")
        if let reader, let line = takeLine() {
            self.reader = nil
            reader.resume(returning:line)
        }
    }

    func readLine() async throws -> String {
        try Task.checkCancellation()
        guard code == nil else { throw CancellationError() }
        if let line = takeLine() { return line }
        return try await withCheckedThrowingContinuation { reader = $0 }
    }

    func snapshot(_ id: Int, _ expired: Bool) -> ShellResult? {
        guard expired || code != nil || reader != nil else { return nil }
        defer { output = ""; truncated = false }
        return ShellResult(sessionID:code == nil ? id : nil,exitCode:code,output:output,truncated:truncated,waiting:reader != nil)
    }
}

actor Shell {
    private struct Job {
        let io: CommandIO
        let program: ProgramIO
        let task: Task<Void,Never>
    }
    private var jobs = [Int:Job]()
    private var counter = 0
    let enabled: Bool
    let author: GitAuthor
    let workspaceMode: Workspace.Mode
    private let project: URL?
    private let linuxOwner = UUID()
    private let authorizedDirectory: String?
    private let userTerminal: Bool
    nonisolated let restrictedLinuxAvailable: Bool
    private var linuxGeneration = 0

    init(root: URL? = nil, author: GitAuthor = GitAuthor(), enabled: Bool = true,
         workspaceMode: Workspace.Mode = .project, userTerminal: Bool = false,
         workerCopy: ParallelWorkspace? = nil) {
        self.project = root
        self.author = author
        self.enabled = enabled
        self.workspaceMode = workspaceMode
        self.userTerminal = userTerminal
        self.authorizedDirectory = root.flatMap { try? BotWorkspace.directoryFingerprint($0) }
        self.restrictedLinuxAvailable = enabled && Self.linuxAvailable &&
            RestrictedLinux.isAuthorized(root: root, mode: workspaceMode, copy: workerCopy)
    }

    static var linuxAvailable: Bool { LinuxTerminal.available }

    nonisolated func supportsProjectLinux(in workspace: Workspace) -> Bool {
        enabled && Self.linuxAvailable && workspaceMode == .project && workspace.mode == .project &&
        project?.standardizedFileURL.resolvingSymlinksInPath().path == workspace.root.path &&
        !restrictedLinuxAvailable && !workspace.root.pathComponents.contains("BotWorkspaces") &&
        !workspace.root.pathComponents.contains("SaugerWorkerCopies-v1")
    }

    static func linuxServiceURLs(root: URL) async -> [URL] {
        await LinuxTerminal.shared.services(root: root)
    }

    func linuxSessions() async -> [LinuxTerminal.Session] {
        guard userTerminal, enabled, !restrictedLinuxAvailable, workspaceMode == .project, let project,
              let authorizedDirectory, (try? BotWorkspace.directoryFingerprint(project)) == authorizedDirectory else { return [] }
        return await LinuxTerminal.shared.list(root: project, owner: linuxOwner)
    }

    func takeLinux(_ id: Int) async throws {
        guard userTerminal, enabled, !restrictedLinuxAvailable, workspaceMode == .project, let project,
              let authorizedDirectory, try BotWorkspace.directoryFingerprint(project) == authorizedDirectory
        else { throw Failure("无接管权限") }
        try await LinuxTerminal.shared.take(id, root: project, owner: linuxOwner)
    }

    func releaseLinux(_ id: Int) async throws {
        guard userTerminal else { throw Failure("无释放权限") }
        try await LinuxTerminal.shared.release(id, owner: linuxOwner)
    }

    func stopLinux(_ id: Int) async {
        await LinuxTerminal.shared.stop(owner: linuxOwner, id: id)
    }

    func resizeLinux(_ id: Int, columns: Int, rows: Int) async throws {
        try await LinuxTerminal.shared.resize(id, owner: linuxOwner, columns: columns, rows: rows)
    }

    func writeLinux(_ id: Int, chars: String) async throws {
        try await LinuxTerminal.shared.write(id, owner: linuxOwner, chars: chars)
    }

    func start(_ command: String, cwd: URL, tty: Bool = false, wait: Int = 1000,
               stdin: String? = nil, liveRoot: URL? = nil, allowLinux: Bool = true, restrictedLinux: Bool = false,
               confirm: ((String) async -> Bool)? = nil) async throws -> ShellResult {
        try Task.checkCancellation()
        guard enabled else { throw Failure("未启用本地命令") }
        guard jobs.count < 4 else { throw Failure("已达到四个会话上限") }
        let workspace = try Workspace(project ?? cwd, mode: workspaceMode)
        let components = cwd.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard components.starts(with:workspace.root.pathComponents) else { throw Failure("超出项目目录") }
        let relative = components.dropFirst(workspace.root.pathComponents.count).joined(separator:"/")
        var state = CommandState(workspace:workspace,folder:relative.isEmpty ? "." : relative,author:author)
        try state.requireDirectory(state.folder)
        if let script = LinuxTerminal.script(command) {
            if restrictedLinux {
                guard restrictedLinuxAvailable, liveRoot == nil, stdin == nil,
                      let authorizedDirectory, let project,
                      try BotWorkspace.directoryFingerprint(project) == authorizedDirectory else {
                    throw Failure("当前目录未授权受限 Linux")
                }
                let request = try RestrictedLinux(command, workspace: workspace, folder: state.folder)
                return try await LinuxTerminal.shared.runRestricted(request, owner: linuxOwner)
            }
            guard allowLinux, workspaceMode == .project, project != nil, liveRoot == nil,
                  !restrictedLinuxAvailable, !workspace.root.pathComponents.contains("BotWorkspaces"),
                  !workspace.root.pathComponents.contains("SaugerWorkerCopies-v1") else {
                throw Failure("此工作空间未授权 Linux，仍可使用轻量命令")
            }
            guard Self.linuxAvailable else { throw Failure("此构建未包含 iSH 和 Alpine，请使用轻量命令") }
            guard let authorizedDirectory, let project,
                  try BotWorkspace.directoryFingerprint(project) == authorizedDirectory else {
                throw Failure("授权目录已变化，无法启动 Linux")
            }
            let generation = linuxGeneration
            let id: Int
            do {
                id = try await LinuxTerminal.shared.start(root: workspace.root, cwd: cwd,
                    script: script, owner: linuxOwner, user: userTerminal)
            } catch is CancellationError { throw CancellationError() }
            catch {
                let fallback = userTerminal ? "已返回轻量终端，输入 help 查看命令" : "可用 lite <轻量命令>，例如 lite help"
                throw Failure("Linux 启动失败：\(error.localizedDescription)。\(fallback)")
            }
            guard generation == linuxGeneration else {
                await stopLinux(id)
                throw CancellationError()
            }
            return try await poll(id, chars: stdin ?? "", wait: wait)
        }
        let plan: CommandLine
        do { plan = try CommandLine(command) }
        catch { return ShellResult(sessionID:nil,exitCode:2,output:error.localizedDescription+"\n",truncated:false) }
        #if SAUGER_NATIVE_GIT
        if plan.steps.count == 1, let step = plan.steps.first, step.pipeline.count == 1,
           let cmd = step.pipeline.first, cmd.output == nil, cmd.input == nil,
           cmd.words.count == 4, cmd.words[0].constant == "git",
           cmd.words[1].constant == "commit", cmd.words[2].constant == "-m" {
            let words = try state.arguments(cmd.words,status:0)
            if words.count == 4 && words.prefix(3).elementsEqual(["git","commit","-m"]) {
                let diff = try RepositoryReport.action(workspace.root,"cached")
                guard !diff.isEmpty else { throw Failure("没有已暂存的更改") }
                guard !diff.hasSuffix("[输出已截断]\n") else { throw Failure("暂存内容过大，无法完整预览") }
                guard !author.name.isEmpty, author.email.contains("@") else { throw Failure("请先在设置中填写 Git 作者姓名和邮箱") }
                guard let confirm, await confirm("\(author.name) <\(author.email)>\n\n\(words[3])\n\n\(diff)") else {
                    throw Failure("未批准提交，暂存区未变")
                }
                try Task.checkCancellation()
                state.approvedDiff = diff
            }
        }
        #endif
        counter += 1
        let id = counter
        let io = CommandIO()
        let program = ProgramIO(liveRoot:liveRoot,confirm:confirm)
        state.programIO = program
        let job = Task {
            var code: Int32 = 0
            do {
                for step in plan.steps {
                    if step.gate == "&&" && code != 0 || step.gate == "||" && code == 0 { continue }
                    var pipe: String? = stdin
                    for (index, cmd) in step.pipeline.enumerated() {
                        try Task.checkCancellation()
                        do {
                            let args = try state.arguments(cmd.words, status:code)
                            await program.setStreaming(index == step.pipeline.count-1 && cmd.output == nil && ProgramRequest.commands.contains(args.first ?? ""))
                            let incoming = try cmd.input.map { try state.read($0.expand(state.vars)) } ?? pipe
                            let result: CommandOutput
                            if args.first == "read" {
                                let name = try state.readVariable(args)
                                guard let line = try await Self.line(from:incoming,io:io) else { code = 1; break }
                                state.vars[name] = line
                                result = CommandOutput()
                            } else {
                                result = try await state.execute(args, input:incoming)
                            }
                            try Task.checkCancellation()
                            code = result.status
                            if let target = cmd.output {
                                try state.write(result.text,to:target.expand(state.vars),append:cmd.append)
                            } else if index == step.pipeline.count-1 {
                                await io.append(result.text)
                            } else {
                                guard result.text.utf8.count <= 1_048_576 else { throw Failure("管道输出超过 1 MiB") }
                                pipe = result.text
                            }
                            if args.first == "exit" { await io.finish(code); return }
                        } catch is CancellationError { throw CancellationError() }
                        catch {
                            code = error is UnsupportedCommand ? 127 : 2
                            await io.append(error.localizedDescription + "\n")
                            break
                        }
                    }
                }
                await io.finish(code)
            } catch { await io.finish(130) }
        }
        jobs[id] = Job(io:io,program:program,task:job)
        return try await poll(id,chars:"",wait:wait)
    }

    private static func line(from input: String?, io: CommandIO) async throws -> String? {
        if let input { return input.isEmpty ? nil : String(input.prefix(while:{ $0 != "\n" })) }
        return try await io.readLine()
    }

    func poll(_ id: Int, chars: String, wait: Int) async throws -> ShellResult {
        if LinuxTerminal.isSession(id) {
            return try await LinuxTerminal.shared.poll(id, owner: linuxOwner, chars: chars, wait: wait)
        }
        guard let job = jobs[id] else { throw Failure("会话已结束") }
        do {
            try Task.checkCancellation()
            if chars == "\u{3}" {
                job.task.cancel()
                await job.program.stop()
                await job.io.finish(130)
            } else if !chars.isEmpty {
                let update = try await job.program.poll(chars)
                if !update.output.isEmpty { await job.io.append(update.output) }
                if !update.consumed { try await job.io.send(chars) }
            }
            let deadline = ContinuousClock.now.advanced(by:.milliseconds(min(30000,max(0,wait))))
            while true {
                try Task.checkCancellation()
                guard jobs[id] != nil else { throw CancellationError() }
                let update = try await job.program.poll()
                if !update.output.isEmpty { await job.io.append(update.output) }
                if var result = await job.io.snapshot(id,.now >= deadline || update.waiting) {
                    if result.sessionID != nil && update.waiting { result.waiting = true }
                    if result.sessionID == nil { jobs[id] = nil }
                    return result
                }
                try await Task.sleep(nanoseconds:10_000_000)
            }
        } catch {
            jobs[id] = nil
            job.task.cancel()
            await job.program.stop()
            await job.io.finish(130)
            throw error
        }
    }

    func stopAll() async {
        linuxGeneration += 1
        await LinuxTerminal.shared.stop(owner: linuxOwner, id: nil)
        let pending = jobs
        jobs.removeAll()
        for job in pending.values {
            job.task.cancel()
            await job.program.stop()
            await job.io.finish(130)
        }
        for job in pending.values { await job.task.value }
    }

    deinit {
        let owner = linuxOwner
        Task { await LinuxTerminal.shared.stop(owner: owner, id: nil) }
    }
}
