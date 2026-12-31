import SwiftUI

// Separate from the model session. Output stays on the device.
struct Console: View {
    let folder: URL
    @State private var shell: Shell
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var transcript = "Sauger · 本地运行\n输入 help 查看命令。每条新命令从项目根目录开始。\n"
    @State private var sessionID: Int?
    @State private var waitingForInput = false
    @State private var stopping = false
    @State private var runID = UUID()
    @State private var stopID = UUID()
    @State private var task: Task<Void,Never>?
    @State private var stopTask: Task<Void,Never>?
    @State private var review: String?
    @State private var pending: CheckedContinuation<Bool,Never>?

    init(folder: URL, author: GitAuthor) {
        self.folder = folder
        _shell = State(initialValue:Shell(root:folder,author:author))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing:8) {
                ScrollViewReader { reader in
                    ScrollView {
                        Text(transcript).font(.callout.monospaced()).textSelection(.enabled)
                            .accessibilityIdentifier("transcript")
                            .frame(maxWidth:.infinity,alignment:.leading).padding()
                        Color.clear.frame(height:1).id("end")
                    }.onChange(of:transcript) { _,_ in reader.scrollTo("end",anchor:.bottom) }
                }
                if task == nil && sessionID == nil && !stopping {
                    ScrollView(.horizontal,showsIndicators:false) {
                        HStack {
                            ForEach(["help","run main.py","run main.js","run main.c","run main.cpp","python -m unittest discover","git status","ls -la","git diff","git log --oneline","cat README.md"],id:\.self) { sample in
                                Button(sample) { text = sample }.buttonStyle(.bordered)
                            }
                        }.padding(.horizontal)
                    }
                }
                if stopping || task != nil || sessionID != nil {
                    ScrollView(.horizontal,showsIndicators:false) {
                        HStack(spacing:8) {
                            if stopping {
                                ProgressView().controlSize(.small)
                                Text("正在停止…").font(.caption).foregroundStyle(muted)
                            } else if task != nil {
                                ProgressView().controlSize(.small)
                                Text("运行中").font(.caption).foregroundStyle(muted)
                                Button("^C 中断",role:.destructive) { stop(label:"[已中断 ^C]") }
                                    .buttonStyle(.bordered).controlSize(.small)
                                    .accessibilityIdentifier("terminal-interrupt")
                            } else if sessionID != nil {
                                Circle().fill(waitingForInput ? Color.orange : mint).frame(width:7,height:7)
                                Text(waitingForInput ? "等待输入" : "交互会话").font(.caption).foregroundStyle(muted)
                                Button("轮询") { run(poll:true) }
                                    .buttonStyle(.bordered).controlSize(.small)
                                    .accessibilityIdentifier("terminal-poll")
                                Button("^D EOF") { sendControl("\u{4}",display:"^D") }
                                    .buttonStyle(.bordered).controlSize(.small)
                                    .accessibilityIdentifier("terminal-eof")
                                Button("^C 中断",role:.destructive) { stop(label:"[已中断 ^C]") }
                                    .buttonStyle(.bordered).controlSize(.small)
                                    .accessibilityIdentifier("terminal-interrupt")
                            }
                        }.padding(.horizontal)
                    }
                }
                HStack {
                    Text(sessionID == nil ? "$" : "›").foregroundStyle(mint)
                    TextField(sessionID == nil ? "输入命令" : (waitingForInput ? "等待输入，输入一行后发送" : "输入一行，或点轮询"),text:$text)
                        .accessibilityIdentifier("terminal-input")
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onSubmit { run() }
                    Button("执行",systemImage:"return") { run() }.labelStyle(.iconOnly).disabled(task != nil || stopping)
                        .accessibilityIdentifier("terminal-run")
                }.font(.body.monospaced()).padding()
            }
            .background(ink)
            .navigationTitle(ProjectLayout.projectID(for: folder))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("完成") { dismiss() }.accessibilityIdentifier("terminal-close") }
                ToolbarItem(placement:.primaryAction) {
                    if task != nil || sessionID != nil || stopping {
                        Button(stopping ? "停止中" : "停止",role:.destructive) { stop() }
                            .disabled(stopping)
                            .accessibilityIdentifier("terminal-stop")
                    } else { Button("清屏") { transcript = "" } }
                }
            }
            .sheet(isPresented:Binding(get:{review != nil},set:{ if !$0 { decide(false) } })) {
                NavigationStack {
                    ScrollView {
                        Text(review ?? "").font(.callout.monospaced()).textSelection(.enabled)
                            .frame(maxWidth:.infinity,alignment:.leading).padding()
                    }.navigationTitle("确认本次更改？").navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement:.cancellationAction) { Button("取消") { decide(false) } }
                            ToolbarItem(placement:.confirmationAction) { Button("确认执行") { decide(true) } }
                        }
                }.interactiveDismissDisabled()
            }
        }.onDisappear { stop(silent:true) }
    }

    private func decide(_ ok: Bool) {
        let callback = pending
        pending = nil
        review = nil
        callback?.resume(returning:ok)
    }

    private func stop(silent: Bool = false, label: String = "[已停止]") {
        let hadWork = task != nil || sessionID != nil || pending != nil
        runID = UUID()
        task?.cancel()
        task = nil
        decide(false)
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

    private func sendControl(_ raw: String, display: String) {
        guard task == nil, !stopping, sessionID != nil else { return }
        run(override:raw,display:display,poll:false)
    }

    private func run(override: String? = nil, display: String? = nil, poll: Bool = false) {
        guard task == nil, !stopping, sessionID != nil || override != nil || !text.isEmpty else { return }
        let line = override ?? text
        let shown = display ?? line
        if !poll {
            if override == nil { text = "" }
            appendTranscript((sessionID == nil ? "$ " : "› ") + shown + "\n")
        }
        let currentRun = UUID()
        runID = currentRun
        let activeSession = sessionID
        task = Task { @MainActor in
            defer {
                if runID == currentRun { task = nil }
            }
            do {
                var result: ShellResult
                if let id = activeSession {
                    result = try await shell.poll(id,chars:poll ? "" : (line == "\u{4}" ? line : line+"\n"),wait:800)
                } else {
                    result = try await shell.start(line,cwd:folder,tty:true,wait:800) { changes in
                        await confirm(changes)
                    }
                }
                if let cmd = line.split(whereSeparator:\.isWhitespace).first,
                   activeSession == nil, ProgramRequest.commands.contains(String(cmd)) {
                    while let id = result.sessionID, !result.waiting {
                        try Task.checkCancellation()
                        guard runID == currentRun else { return }
                        appendChunk(result)
                        result = try await shell.poll(id,chars:"",wait:500)
                    }
                }
                try Task.checkCancellation()
                guard runID == currentRun else { return }
                sessionID = result.sessionID
                waitingForInput = result.sessionID != nil && result.waiting
                appendChunk(result)
                if !result.output.isEmpty && !result.output.hasSuffix("\n") { appendTranscript("\n") }
                if let code = result.exitCode, code != 0 { appendTranscript("[退出码 \(code)]\n") }
            } catch is CancellationError {
                guard runID == currentRun else { return }
                sessionID = nil
                waitingForInput = false
                appendTranscript("[已停止]\n")
            } catch {
                guard runID == currentRun else { return }
                sessionID = nil
                waitingForInput = false
                appendTranscript(error.localizedDescription + "\n")
            }
        }
    }

    private func appendChunk(_ result: ShellResult) {
        if !result.output.isEmpty { appendTranscript(result.output) }
        if result.truncated { appendTranscript("[输出已截断]\n") }
    }

    private func appendTranscript(_ text: String) {
        transcript += text
        if transcript.count > 80000 {
            transcript = String(transcript.suffix(80000))
        }
    }

    @MainActor
    private func confirm(_ changes: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        return await withCheckedContinuation { pending = $0; review = changes }
    }
}
