import SwiftUI
import WebKit

/// Persistent controller for the embedded right-hand split terminal pane.
/// Owned by `Session` so layout changes, rotation, sidebar toggles, and repeated
/// clicks never destroy transcript output, command drafts, or a running shell.
@MainActor
final class SplitTerminalController: ObservableObject, Identifiable {
    let id = UUID()
    let root: URL
    let directoryFingerprint: String
    let workspaceMode: Workspace.Mode
    let scopeTitle: String
    let ownerBotID: String?

    private let shell: Shell
    @Published var text = ""
    @Published private(set) var transcript: String
    @Published private(set) var sessionID: Int?
    @Published private(set) var waitingForInput = false
    @Published private(set) var stopping = false
    @Published private(set) var runningCommand = false
    @Published private(set) var focusRequestID = UUID()
    @Published private(set) var linuxSessions = [LinuxTerminal.Session]()
    @Published private(set) var services = [URL]()
    var linuxEnabled: Bool { Shell.linuxAvailable && workspaceMode == .project }
    var activeLinux: Bool { sessionID.map(LinuxTerminal.isSession) == true }
    @Published private(set) var pty: LinuxPTY?
    private var parked = [Int: TerminalScreen]()
    private var refreshID = UUID()

    private var runID = UUID()
    private var stopID = UUID()
    private var task: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var closed = false
    private var opened = false

    var isRunning: Bool {
        runningCommand || sessionID != nil || stopping
    }

    var canonicalRootPath: String {
        root.standardizedFileURL.resolvingSymlinksInPath().path
    }

    var rightPaneState: SplitRightPaneState {
        .terminal(
            rootPath: canonicalRootPath,
            fingerprint: directoryFingerprint,
            mode: workspaceMode,
            scopeTitle: scopeTitle,
            running: isRunning
        )
    }

    var quickCommands: [String] {
        if workspaceMode == .botIsolated {
            return ["help", "ls -la", "pwd", "python -c 'print(1+1)'", "js -e 'console.log(42)'", "find . -maxdepth 2"]
        }
        return [
            "help", "git status", "ls -la", "git diff", "git log --oneline",
            "run main.py", "run main.js", "run main.c", "run main.cpp",
            "python -m unittest discover", "cat README.md"
        ]
    }

    init(
        root: URL,
        directoryFingerprint: String,
        author: GitAuthor,
        workspaceMode: Workspace.Mode = .project,
        scopeTitle: String,
        ownerBotID: String? = nil
    ) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        self.directoryFingerprint = directoryFingerprint
        self.workspaceMode = workspaceMode
        self.scopeTitle = scopeTitle
        self.ownerBotID = ownerBotID
        self.shell = Shell(root: self.root, author: author, workspaceMode: workspaceMode, userTerminal: true)
        if workspaceMode == .botIsolated {
            self.transcript = "Sauger · Bot 独立工作空间终端\n输入 help 查看命令。仅限当前 Bot 的隔离安全目录，私有配置与凭据已受保护。\n"
            if shell.restrictedLinuxAvailable {
                self.transcript += "受限 Debian ARM64 可用。linux uname -m 或 linux check 文件名。只读单文件，禁网，不保留环境。\n"
            }
        } else {
            self.transcript = "Sauger · 轻量终端 · \(scopeTitle)\n输入 help 查看命令。项目 Git 在这里执行。\n"
            if Shell.linuxAvailable {
                self.transcript += "可恢复已挂起的会话或新建 Linux。/workspace 实时读写当前项目，支持联网。软件包与本项目模型共用，请勿保存凭据。\n"
            } else {
                self.transcript += "Linux 不可用：此构建缺少 Linux 资源，已使用轻量终端。\n"
            }
        }
    }

    // A view may appear repeatedly while the same controller is alive. Keep
    // the user's current PTY or explicit switch back to the lightweight shell.
    func openDefaultSession() {
        guard !opened, !closed else { return }
        opened = true
        if linuxEnabled { run(override: "linux", display: "启动 Debian ARM64…") }
    }

    func requestFocus() {
        focusRequestID = UUID()
    }

    func refreshLinux() async {
        guard linuxEnabled, !closed else { return }
        let current = UUID()
        refreshID = current
        let list = await shell.linuxSessions()
        let urls = await Shell.linuxServiceURLs(root: root)
        guard !closed, current == refreshID else { return }
        if linuxSessions != list {
            linuxSessions = list
            parked = parked.filter { id, _ in list.contains { $0.id == id && ($0.mine || $0.parked) } }
        }
        if services != urls { services = urls }
    }

    func switchLinux(to id: Int?) async {
        guard !closed, task == nil, !runningCommand, !stopping, sessionID == nil || activeLinux else { return }
        let generation = runID
        runningCommand = true
        defer { if generation == runID { runningCommand = false } }
        do {
            if let current = pty {
                await current.drain()
                guard generation == runID, current === pty else { return }
                do { try await shell.releaseLinux(current.id) }
                catch {
                    current.resume()
                    current.notice = error.localizedDescription
                    return
                }
                guard generation == runID else { return }
                refreshID = UUID()
                if !current.model { parked[current.id] = current.screen }
                pty = nil
                sessionID = nil
                waitingForInput = false
            }
            guard !closed, let id else { await refreshLinux(); return }
            guard let item = linuxSessions.first(where: { $0.id == id }) else { return }
            try await shell.takeLinux(id)
            guard generation == runID, !closed else { await shell.stopLinux(id); return }
            attach(id, model: item.model)
        } catch {
            if generation == runID { appendTranscript(error.localizedDescription + "\n") }
        }
        await refreshLinux()
    }

    private func attach(_ id: Int, model: Bool, initial: ShellResult? = nil, singleCommand: Bool = false) {
        let terminal = LinuxPTY(id: id, model: model, shell: shell,
                                screen: parked.removeValue(forKey: id) ?? TerminalScreen())
        terminal.onExit = { [weak self, weak terminal] status in
            guard let self, let terminal, terminal === self.pty else { return }
            self.pty = nil
            self.sessionID = nil
            self.waitingForInput = false
            if singleCommand {
                self.appendTranscript(terminal.screen.plainText + "\n")
            }
            self.appendTranscript("[Linux #\(id) · \(status) · 已返回轻量终端]\n")
        }
        sessionID = id
        pty = terminal
        if let initial { terminal.consume(initial) }
        requestFocus()
    }

    func clearTranscript() {
        guard !isRunning else { return }
        transcript = ""
    }

    func shutdown() {
        closed = true
        stop(silent: true)
    }

    func stop(silent: Bool = false, label: String = "[已停止]") {
        let hadWork = task != nil || sessionID != nil
        runID = UUID()
        pty?.detach()
        pty = nil
        task?.cancel()
        task = nil
        runningCommand = false
        sessionID = nil
        waitingForInput = false
        if !silent && hadWork {
            appendTranscript(label + "\n")
        }
        guard hadWork || !stopping else { return }
        guard stopTask == nil else { return }
        stopping = true
        let currentStop = UUID()
        stopID = currentStop
        let activeShell = shell
        stopTask = Task { @MainActor in
            await activeShell.stopAll()
            guard stopID == currentStop else { return }
            stopping = false
            stopTask = nil
        }
    }

    func sendControl(_ raw: String, display: String) {
        guard task == nil, !stopping, sessionID != nil else { return }
        if let pty { pty.send(raw) }
        else { run(override: raw, display: display, poll: false) }
    }

    func run(override: String? = nil, display: String? = nil, poll: Bool = false) {
        guard !closed, task == nil, !runningCommand, !stopping, sessionID != nil || override != nil || !text.isEmpty else { return }
        guard !activeLinux else { return }
        do {
            let liveFP = try BotWorkspace.directoryFingerprint(root)
            guard liveFP == directoryFingerprint else {
                appendTranscript("[目录已变化或被替换，未执行命令，请关闭并重新打开终端]\n")
                return
            }
        } catch {
            appendTranscript("[目标目录不可用：\(error.localizedDescription)]\n")
            return
        }

        let line = override ?? text
        let shown = display ?? line
        let linux = sessionID == nil && LinuxTerminal.script(line) != nil
        if !poll {
            if override == nil { text = "" }
            appendTranscript((sessionID == nil ? "$ " : "› ") + shown + "\n")
        }
        let currentRun = sessionID == nil ? UUID() : runID
        runID = currentRun
        let activeSession = sessionID
        runningCommand = true
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.runID == currentRun {
                    self.task = nil
                    self.runningCommand = false
                }
            }
            do {
                var result: ShellResult
                if let id = activeSession {
                    let data = (line == "\u{4}" || line == "\u{3}") ? line : line + "\n"
                    result = try await self.shell.poll(id, chars: poll ? "" : data, wait: 800)
                } else {
                    result = try await self.shell.start(line, cwd: self.root, tty: true, wait: linux ? 100 : 800,
                        restrictedLinux: self.workspaceMode == .botIsolated) { [weak self] _ in
                        guard let self else { return false }
                        return self.authorized(currentRun)
                    }
                }
                if let cmd = line.split(whereSeparator: \.isWhitespace).first,
                   activeSession == nil, ProgramRequest.commands.contains(String(cmd)) {
                    while let id = result.sessionID, !result.waiting {
                        try Task.checkCancellation()
                        guard self.runID == currentRun else { return }
                        self.appendChunk(result)
                        result = try await self.shell.poll(id, chars: "", wait: 500)
                    }
                }
                try Task.checkCancellation()
                guard self.runID == currentRun else { return }
                if let id = result.sessionID, LinuxTerminal.isSession(id) {
                    self.attach(id, model: false, initial: result,
                                singleCommand: LinuxTerminal.script(line)?.isEmpty == false)
                    return
                }
                self.sessionID = result.sessionID
                self.waitingForInput = result.sessionID != nil && result.waiting
                if linux && self.linuxEnabled && !result.output.isEmpty {
                    let screen = TerminalScreen()
                    screen.feed(result.output)
                    self.appendTranscript(screen.plainText + "\n")
                    if result.truncated { self.appendTranscript("[输出已截断]\n") }
                } else {
                    self.appendChunk(result)
                }
                if !linux && !result.output.isEmpty && !result.output.hasSuffix("\n") { self.appendTranscript("\n") }
                if let code = result.exitCode, code != 0 { self.appendTranscript("[退出码 \(code)]\n") }
            } catch is CancellationError {
                guard self.runID == currentRun else { return }
                self.sessionID = nil
                self.waitingForInput = false
                self.appendTranscript("[已停止]\n")
            } catch {
                guard self.runID == currentRun else { return }
                self.sessionID = nil
                self.waitingForInput = false
                self.appendTranscript(error.localizedDescription + "\n")
            }
        }
    }

    private func appendChunk(_ result: ShellResult) {
        if !result.output.isEmpty { appendTranscript(result.output) }
        if result.truncated { appendTranscript("[输出已截断]\n") }
    }

    private func appendTranscript(_ fragment: String) {
        transcript += fragment
        if transcript.count > 80_000 {
            transcript = String(transcript.suffix(80_000))
        }
    }

    @MainActor
    private func authorized(_ run: UUID) -> Bool {
        guard runID == run, !closed, !stopping, !Task.isCancelled else { return false }
        guard (try? BotWorkspace.directoryFingerprint(root)) == directoryFingerprint else {
            appendTranscript("[项目目录授权已失效，拒绝写入]\n")
            return false
        }
        return true
    }
}

/// Embedded right-hand split terminal pane aligned with `SplitChatPane`
/// (flat white surface, 48pt header, Divider, no floating card, no shadow, no sheet).
struct SplitTerminalPane: View {
    @ObservedObject var controller: SplitTerminalController
    let close: () -> Void

    @State private var paneSize: CGSize = .zero
    @FocusState private var inputFocused: Bool

    private var compact: Bool {
        paneSize.width > 0 && paneSize.width < 310
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            terminalBody
        }
        .background(Color.white)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: SplitTerminalSizeKey.self, value: proxy.size)
            }
        }
        .onPreferenceChange(SplitTerminalSizeKey.self) { next in
            if abs(paneSize.width - next.width) > 0.5 || abs(paneSize.height - next.height) > 0.5 {
                paneSize = next
            }
        }
        .onChange(of: controller.id, initial: true) { _, _ in
            controller.openDefaultSession()
            scheduleInputFocus()
        }
        .onChange(of: controller.focusRequestID) { _, _ in
            scheduleInputFocus()
        }
        .accessibilityIdentifier("split-terminal-pane")
    }

    private var header: some View {
        ZStack {
            HStack(spacing: 0) {
                menuButton
                Spacer()
                if controller.isRunning {
                    Button { controller.stop() } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.orange)
                            .frame(width: 34, height: 42)
                    }
                    .disabled(controller.stopping)
                    .accessibilityLabel("停止终端命令")
                    .accessibilityIdentifier("terminal-stop")
                }
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 40, height: 44)
                }
                .accessibilityLabel("关闭分屏终端")
                .accessibilityIdentifier("terminal-close")
            }

            VStack(spacing: 2) {
                HStack(spacing: 5) {
                    if controller.isRunning {
                        ProgressView().controlSize(.mini).tint(.orange)
                    } else {
                        Image(systemName: "terminal")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(mint)
                    }
                    Text("终端")
                        .fontWeight(.semibold)
                        .lineLimit(1)
                }
                .font(.system(size: 14.5))
                HStack(spacing: 4) {
                    Text("分屏")
                        .fontWeight(.medium)
                        .foregroundStyle(mint)
                    Text("·")
                    Text(verbatim: controller.scopeTitle)
                }
                .font(.system(size: 11.5))
                .foregroundStyle(muted)
                .lineLimit(1)
                .truncationMode(.middle)
            }
            .padding(.horizontal, controller.isRunning ? 80 : 48)
            .allowsHitTesting(false)
        }
        .frame(height: 48)
        .padding(.horizontal, 4)
        .buttonStyle(.plain)
        .background(Color.white)
    }

    private var menuButton: some View {
        Menu {
            Button("聚焦命令行", systemImage: "keyboard") {
                if controller.activeLinux { controller.requestFocus() }
                else { inputFocused = true }
            }
            if controller.isRunning {
                Button("中断当前命令 (^C)", systemImage: "stop.fill", role: .destructive) {
                    if let pty = controller.pty { pty.key(.interrupt) }
                    else { controller.stop(label: "[已中断 ^C]") }
                }
                .disabled(controller.stopping)
            } else {
                Button("清屏", systemImage: "trash") {
                    controller.clearTranscript()
                }
                .accessibilityIdentifier("terminal-clear")
            }
            if !controller.isRunning {
                Divider()
                ForEach(controller.quickCommands.prefix(6), id: \.self) { cmd in
                    Button(cmd) {
                        controller.text = cmd
                        inputFocused = true
                    }
                }
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 36, height: 42)
        }
        .accessibilityLabel("分屏终端操作")
        .accessibilityIdentifier("split-terminal-actions")
    }

    private var terminalBody: some View {
        VStack(spacing: 0) {
            if let pty = controller.pty {
                LinuxTerminalView(terminal: pty, focusRequest: controller.focusRequestID)
            } else {
                transcript
            }
            if controller.linuxEnabled { LinuxTerminalBar(controller: controller) }
            if !controller.activeLinux { lightweightControls }
        }
        .background(Color.white)
    }

    private var transcript: some View {
        ScrollViewReader { reader in
            ScrollView {
                Text(verbatim: controller.transcript)
                    .font(.system(size: compact ? 12.5 : 13.5, design: .monospaced))
                    .foregroundStyle(Color.primary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("transcript")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, compact ? 10 : 14)
                    .padding(.vertical, compact ? 10 : 12)
                Color.clear.frame(height: 1).id("terminal-end")
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: controller.transcript) { _, _ in
                reader.scrollTo("terminal-end", anchor: .bottom)
            }
            .onChange(of: paneSize) { _, _ in
                reader.scrollTo("terminal-end", anchor: .bottom)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var lightweightControls: some View {
        VStack(spacing: 0) {
            if !controller.isRunning {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: compact ? 5 : 7) {
                        ForEach(controller.quickCommands, id: \.self) { sample in
                            Button(sample) {
                                controller.text = sample
                                inputFocused = true
                            }
                            .font(.system(size: compact ? 11.5 : 12.5, design: .monospaced))
                            .foregroundStyle(Color.primary)
                            .padding(.horizontal, compact ? 8 : 10)
                            .padding(.vertical, 5)
                            .background(surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, compact ? 8 : 12)
                    .padding(.vertical, 6)
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if controller.stopping {
                            ProgressView().controlSize(.small)
                            Text("正在停止…").font(.caption).foregroundStyle(muted)
                        } else if controller.runningCommand {
                            ProgressView().controlSize(.small)
                            Text("运行中").font(.caption).foregroundStyle(muted)
                            Button("^C 中断", role: .destructive) {
                                controller.stop(label: "[已中断 ^C]")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityIdentifier("terminal-interrupt")
                        } else if controller.sessionID != nil {
                            Circle()
                                .fill(controller.waitingForInput ? Color.orange : mint)
                                .frame(width: 7, height: 7)
                            Text(controller.waitingForInput ? "等待输入" : "交互会话")
                                .font(.caption)
                                .foregroundStyle(muted)
                            Button("轮询") { controller.run(poll: true) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .accessibilityIdentifier("terminal-poll")
                            Button("^D EOF") { controller.sendControl("\u{4}", display: "^D") }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .accessibilityIdentifier("terminal-eof")
                            Button("^C 中断", role: .destructive) {
                                controller.stop(label: "[已中断 ^C]")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityIdentifier("terminal-interrupt")
                        }
                    }
                    .padding(.horizontal, compact ? 8 : 12)
                    .padding(.vertical, 6)
                }
            }

            Divider().opacity(0.6)

            HStack(spacing: compact ? 6 : 8) {
                Text(controller.sessionID == nil ? "$" : "›")
                    .font(.system(size: compact ? 13.5 : 15, weight: .semibold, design: .monospaced))
                    .foregroundStyle(mint)
                TextField(
                    controller.sessionID == nil
                        ? "输入命令"
                        : (controller.waitingForInput ? "等待输入，发送一行" : "输入一行或点轮询"),
                    text: $controller.text
                )
                .font(.system(size: compact ? 13 : 14.5, design: .monospaced))
                .focused($inputFocused)
                .accessibilityIdentifier("terminal-input")
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.send)
                .onSubmit { controller.run() }

                Button {
                    controller.run()
                } label: {
                    Image(systemName: "return")
                        .font(.system(size: compact ? 13 : 14, weight: .semibold))
                        .foregroundStyle(controller.runningCommand || controller.stopping ? muted : Color.white)
                        .frame(width: compact ? 30 : 32, height: compact ? 30 : 32)
                        .background(
                            controller.runningCommand || controller.stopping ? surface : Color(white: 0.09),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .disabled(controller.runningCommand || controller.stopping)
                .accessibilityLabel("执行")
                .accessibilityIdentifier("terminal-run")
            }
            .padding(.horizontal, compact ? 8 : 12)
            .padding(.vertical, compact ? 8 : 10)
            .background(Color.white)
            .contentShape(Rectangle())
            .onTapGesture {
                inputFocused = true
            }
        }
        .background(Color.white)
    }

    private func scheduleInputFocus() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(80))
            if !controller.activeLinux { inputFocused = true }
        }
    }
}

private struct SplitTerminalSizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0 && next.height > 0 { value = next }
    }
}

struct LinuxTerminalBar: View {
    @ObservedObject var controller: SplitTerminalController
    @State private var preview: URL?
    @State private var confirmReturn = false
    @State private var returnID: Int?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if controller.activeLinux, let id = controller.sessionID {
                    Text("Linux #\(id)").font(.caption.monospaced())
                    if controller.pty?.model == true {
                        Button("交还模型") { returnID = id; confirmReturn = true }
                            .accessibilityIdentifier("linux-return")
                    } else {
                        Button("切换轻量终端 · Git") {
                            Task {
                                guard controller.sessionID == id, controller.pty?.model == false else { return }
                                await controller.switchLinux(to: nil)
                            }
                        }
                            .accessibilityIdentifier("linux-park")
                            .accessibilityHint("挂起当前 Linux 会话，可稍后恢复。在轻量终端执行项目 Git 命令。")
                    }
                } else if !controller.isRunning {
                    Button("新建 Linux", systemImage: "plus") { controller.run(override: "linux") }
                        .accessibilityIdentifier("linux-new")
                    ForEach(controller.linuxSessions) { item in
                        if item.parked || item.model {
                            Button(item.parked ? "恢复 #\(item.id)" : "接管模型 #\(item.id)") {
                                Task { await controller.switchLinux(to: item.id) }
                            }.accessibilityIdentifier("linux-attach-\(item.id)")
                        }
                    }
                }
                ForEach(controller.services, id: \.self) { url in
                    Button("预览 :\(url.port ?? 0)", systemImage: "globe") { preview = url }
                }
            }
            .padding(.horizontal, 10)
            .buttonStyle(.bordered).controlSize(.small)
        }
        .padding(.vertical, 3)
        .task {
            while !Task.isCancelled {
                await controller.refreshLinux()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .confirmationDialog("交还后，模型可继续输入并读取后续输出。请先退出含敏感信息的程序。",
                            isPresented: $confirmReturn, titleVisibility: .visible) {
            Button("交还模型") {
                Task {
                    guard controller.pty?.model == true, returnID == controller.sessionID else { return }
                    await controller.switchLinux(to: nil)
                }
            }
            Button("取消", role: .cancel) {}
        }
        .sheet(isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil } })) {
            if let url = preview {
                NavigationStack {
                    LinuxLocalBrowser(url: url, root: controller.root)
                        .navigationTitle(url.absoluteString).navigationBarTitleDisplayMode(.inline)
                        .toolbar { Button("完成") { preview = nil } }
                }
            }
        }
        .onChange(of: controller.services) { _, urls in
            if let preview, !urls.contains(preview) { self.preview = nil }
        }
    }
}

// Private local tab. Keep the public web browser's HTTPS-only policy and
// storage separate. A printed URL alone never authorizes navigation.
private struct LinuxLocalBrowser: UIViewRepresentable {
    let url: URL
    let root: URL

    final class Delegate: NSObject, WKNavigationDelegate {
        let url: URL
        let root: URL
        init(url: URL, root: URL) { self.url = url; self.root = root }

        func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let target = action.request.url, action.targetFrame?.isMainFrame == true,
                  target.scheme == "http", target.host == "127.0.0.1", target.port == url.port,
                  target.user == nil, target.password == nil, !action.shouldPerformDownload,
                  await Shell.linuxServiceURLs(root: root).contains(url) else { return .cancel }
            return .allow
        }
    }

    func makeCoordinator() -> Delegate { Delegate(url: url, root: root) }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.allowsLinkPreview = false
        web.load(URLRequest(url: url))
        return web
    }
    func updateUIView(_ web: WKWebView, context: Context) {}
    static func dismantleUIView(_ web: WKWebView, coordinator: Delegate) {
        web.stopLoading()
        web.navigationDelegate = nil
    }
}
