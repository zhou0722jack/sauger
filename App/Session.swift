import SwiftUI

@MainActor
final class Session: ObservableObject {
    @Published var endpoint = UserDefaults.standard.string(forKey:"endpoint") ?? ""
    @Published var model = UserDefaults.standard.string(forKey:"model") ?? ""
    @Published var authorName = UserDefaults.standard.string(forKey:"authorName") ?? ""
    @Published var authorEmail = UserDefaults.standard.string(forKey:"authorEmail") ?? ""
    var author: GitAuthor { GitAuthor(name:authorName,email:authorEmail) }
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
                let created = try await store.create(name)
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

    func saveAuthor(_ name: String, _ email: String) throws {
        let name = name.trimmingCharacters(in:.whitespacesAndNewlines)
        let email = email.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !busy, !name.isEmpty, email.contains("@"),
              (name+email).rangeOfCharacter(from:.controlCharacters) == nil else { throw Failure("请填写 Git 姓名和邮箱") }
        authorName = name
        authorEmail = email
        UserDefaults.standard.set(name,forKey:"authorName")
        UserDefaults.standard.set(email,forKey:"authorEmail")
    }

    func configure(_ config: Connection) throws {
        guard !busy else { throw Failure("请先停止当前任务") }
        try Vault.save(config.key,for:config.endpoint)
        endpoint = config.endpoint.absoluteString
        model = config.model
        customPatch = config.customPatch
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
        let shell = Shell(root:folder)
        activeShell = shell
        task = Task {
            defer { task = nil; activeShell = nil }
            diagnostics = "正在自检…"
            do {
                let pipe = try await shell.start("printf 'sauger\\n' | grep -q sauger && echo PIPE_OK",cwd:folder)
                guard pipe.exitCode == 0, pipe.output == "PIPE_OK\n" else { throw Failure(pipe.text) }
                let read = try await shell.start("read -r value && echo \"$value\"",cwd:folder)
                guard let id = read.sessionID else { throw Failure(read.text) }
                let output = try await shell.poll(id,chars:"INPUT_OK\n",wait:1000)
                guard output.output == "INPUT_OK\n" && output.exitCode == 0 else { throw Failure(output.text) }
                diagnostics = "✓ 管道与条件执行\n✓ 交互输入\n✓ 全程在应用进程内执行"
            } catch { diagnostics = error.localizedDescription }
            await shell.stopAll()
        }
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
        let shell = Shell(root:folder,author:author)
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
        }
    }
}
