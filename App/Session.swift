import SwiftUI

@MainActor
final class Session: ObservableObject {
    @Published var endpoint = UserDefaults.standard.string(forKey:"endpoint") ?? ""
    @Published var model = UserDefaults.standard.string(forKey:"model") ?? ""
    @Published var bash = UserDefaults.standard.string(forKey:"customBash") ?? Shell.defaultPath
    @Published var customPatch = UserDefaults.standard.bool(forKey:"custom")
    @Published var folder: URL?
    @Published var projects: [ProjectStore.Project] = []
    @Published var creationReport = ""
    @Published var entries: [Entry] = []
    @Published var draft = ""
    @Published var live = ""
    @Published var task: Task<Void,Never>?
    @Published var review: Review?
    @Published var error: String?
    @Published var changes = ""
    @Published var diagnostics = ""
    @Published private(set) var shellEnabled = false
    @Published private(set) var shellDiagnostic = ""
    @Published var probe = ""
    @Published var tab = 0
    private var reply: CheckedContinuation<String?,Never>?
    private var history: [Object] = []
    private var journal: Journal?
    private var activeShell: Shell?
    private var store: ProjectStore?
    private var consent = false
    private var turnID = UUID()
    var busy: Bool { task != nil }
    var scope: String { [folder?.lastPathComponent ?? "",endpoint,model].joined(separator:"\n") }

    init() {
        do { journal = try Journal() } catch { self.error = error.localizedDescription }
        refreshProjects()
        if folder == nil { tab = 1 }
    }

    func refreshProjects() {
        guard !busy else { return }
        do {
            let documents = try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
            let catalog = try ProjectStore(documents:documents)
            store = catalog
            projects = try catalog.projects()
            let saved = UserDefaults.standard.string(forKey:"selectedProject")
            let selected = projects.first { $0.id == saved }?.url
            if selected != folder {
                folder = selected
                changes = ""
                diagnostics = ""
                creationReport = ""
                reset()
            }
            if selected == nil { UserDefaults.standard.removeObject(forKey:"selectedProject") }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func createProject(_ name: String) {
        guard !busy, let store else { return }
        creationReport = ""
        task = Task {
            defer { task = nil; refreshProjects() }
            do {
                let created = try await store.create(name,bash:nil)
                try select(created.url.lastPathComponent,openChat:false)
                creationReport = created.report
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func select(_ name: String, openChat: Bool = true) throws {
        guard let store else { throw Failure("项目目录不可用") }
        let url = try store.open(name)
        UserDefaults.standard.set(name,forKey:"selectedProject")
        if folder != url {
            folder = url
            changes = ""
            diagnostics = ""
            creationReport = ""
            reset()
        }
        if openChat { tab = 0 }
    }

    private func activeProject() -> URL? {
        guard let folder, let store else { tab = 1; return nil }
        do {
            return try store.open(folder.lastPathComponent)
        } catch {
            refreshProjects()
            tab = 1
            self.error = error.localizedDescription
            return nil
        }
    }

    func reset() {
        history.removeAll()
        draft = ""
        live = ""
        entries.removeAll()
        consent = false
        do {
            if let saved = try journal?.load(scope), !saved.isEmpty {
                entries = saved + [Entry("本地历史","以下为新上下文，旧记录不会自动发送。")]
            }
        } catch { self.error = error.localizedDescription }
    }

    func clear() {
        do { try journal?.clear(scope); reset() }
        catch { self.error = error.localizedDescription }
    }

    func saveBash(_ path: String) throws {
        guard !busy, path.hasPrefix("/"), !path.contains("\n") else { throw Failure("请在任务结束后填写 Bash 绝对路径") }
        if bash != path {
            shellEnabled = false
            shellDiagnostic = ""
        }
        bash = path
        if path == Shell.defaultPath { UserDefaults.standard.removeObject(forKey:"customBash") }
        else { UserDefaults.standard.set(path,forKey:"customBash") }
        diagnostics = ""
    }

    func configure(_ config: Connection, path: String) throws {
        guard !busy else { throw Failure("请先停止当前任务") }
        guard path.hasPrefix("/"), !path.contains("\n") else { throw Failure("请输入 Bash 的绝对路径") }
        try Vault.save(config.key,for:config.endpoint)
        endpoint = config.endpoint.absoluteString
        model = config.model
        customPatch = config.customPatch
        try saveBash(path)
        let defaults = UserDefaults.standard
        defaults.set(endpoint,forKey:"endpoint")
        defaults.set(model,forKey:"model")
        defaults.set(customPatch,forKey:"custom")
        diagnostics = ""
        probe = ""
        reset()
    }

    func connection() throws -> Connection {
        let url = try Connection.resolve(endpoint)
        return try Connection(endpoint,model:model,key:Vault.read(url),customPatch:customPatch)
    }

    private func append(_ entry: Entry) {
        entries.append(entry)
        do { try journal?.write(entry,scope:scope) }
        catch { self.error = error.localizedDescription }
    }

    private func ask(_ item: Review) async -> String? {
        guard !Task.isCancelled else { return nil }
        return await withCheckedContinuation { pending in
            reply = pending
            review = item
        }
    }

    func answer(_ value: String?) {
        review = nil
        let continuation = reply
        reply = nil
        continuation?.resume(returning:value)
    }

    func stop() {
        task?.cancel()
        answer(nil)
        if let shell = activeShell { Task { await shell.stopAll() } }
    }

    func checkRelay() {
        guard !busy else { return }
        probe = "正在验证模型和工具回传…"
        task = Task {
            defer { task = nil }
            do { probe = try await Agent(connection:connection()).probe() }
            catch { probe = Task.isCancelled ? "已停止" : error.localizedDescription }
        }
    }

    func local(_ kind: String) {
        guard !busy, let folder = activeProject() else { return }
        if kind == "git" || kind == "native" {
            let diff = kind == "git"
            if diff { changes = "正在读取本地仓库…" }
            else { diagnostics = "正在检查本地 Git…" }
            task = Task {
                defer { task = nil }
                do {
                    let report = try await RepositoryReport.read(folder,includeDiff:diff)
                    if diff { changes = report }
                    else { diagnostics = "本地 Git 读取正常 · 无需 Bash\n" + report }
                } catch {
                    if diff { changes = error.localizedDescription }
                    else { diagnostics = error.localizedDescription }
                }
            }
            return
        }
        let tty = kind == "pty"
        let command = tty
            ? #"test -t 0 && read -r line && test "$line" = sauger && printf 'PTY_OK\n'"#
            : "printf 'Shell OK\\n' && command -v git && git --version && git --exec-path"
        let shell = Shell(bash:bash)
        activeShell = shell
        task = Task {
            defer { task = nil; activeShell = nil }
            do {
                let note = tty ? "仅测试终端输入输出。" : "检查通过后，本次启动期间可逐次批准 Agent 的命令请求。"
                guard await ask(Review(title:tty ? "测试交互终端" : "检查并启用 Bash",detail:command + "\n\n" + note + "诊断结果不会发送给中转站。")) != nil else { return }
                var result = try await shell.start(command,cwd:folder,tty:tty,wait:tty ? 200 : 10000)
                var text = result.text
                if tty, let id = result.sessionID {
                    result = try await shell.poll(id,chars:"sauger\n",wait:5000)
                    text += "\n" + result.text
                }
                if result.sessionID != nil { text += "\n已超时，停止进程。" }
                if !tty {
                    shellEnabled = result.exitCode == 0 && result.output.contains("Shell OK")
                    shellDiagnostic = text
                } else { diagnostics = text }
            } catch {
                if !Task.isCancelled {
                    if !tty || (error as? ShellLaunchError)?.stage == "posix_spawn" {
                        shellEnabled = false
                        shellDiagnostic = error.localizedDescription
                        do {
                            let report = try await RepositoryReport.read(folder,includeDiff:false)
                            diagnostics = "本地 Git 读取正常\n" + report
                        } catch { diagnostics = error.localizedDescription }
                    } else { diagnostics = error.localizedDescription }
                }
            }
            await shell.stopAll()
        }
    }

    func useNativeTools() {
        guard !busy else { return }
        shellEnabled = false
        shellDiagnostic = ""
    }

    private func receive(_ event: Activity, id: UUID) {
        guard id == turnID, task?.isCancelled == false else { return }
        switch event {
        case .delta(let fragment): live += fragment
        case .message(let text): live = ""; append(Entry("Sauger",text))
        case .tool(let name,let detail): append(Entry(name,detail))
        case .plan(let text): append(Entry("计划",text))
        }
    }

    func send() {
        let prompt = draft.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !busy, !prompt.isEmpty else { return }
        guard let folder = activeProject() else { return }
        let config: Connection
        do { config = try connection() }
        catch { tab = 3; self.error = error.localizedDescription; return }
        let id = UUID()
        turnID = id
        let shell = Shell(bash:bash,enabled:shellEnabled)
        activeShell = shell
        task = Task {
            defer { live = ""; task = nil; activeShell = nil }
            if !consent {
                let details = """
                \(folder.lastPathComponent) → \(config.endpoint.absoluteString)

                将发送你的消息、项目指令、模型读取的代码、图片及命令结果。仅对可信项目和中转站继续。记录保存在本机，可随时清除。
                """
                guard await ask(Review(title:"允许本次会话共享源码？",detail:details)) != nil else { return }
                consent = true
            }
            draft = ""
            append(Entry("你",prompt))
            changes = ""
            let events = AsyncStream<Activity>.makeStream()
            let renderer = Task {
                for await event in events.stream { receive(event,id:id) }
            }
            do {
                let tools = LocalTools(workspace:try Workspace(folder),shell:shell,
                    review:{ item in await self.ask(item) },
                    emit:{ event in events.continuation.yield(event) })
                history = try await Agent(connection:config).turn(prompt,history:history,tools:tools)
                events.continuation.finish()
                await renderer.value
            } catch {
                events.continuation.finish()
                await renderer.value
                history = []
                append(Entry("已停止", (Task.isCancelled ? "用户取消" : error.localizedDescription) + "。下次任务会重新读取项目，已完成的文件更改仍保留。"))
            }
            if shellEnabled, !(await shell.enabled) {
                shellEnabled = false
                shellDiagnostic = "Bash 启动失败，已恢复本地工具模式。详情见会话工具记录。"
            }
        }
    }
}
