import SwiftUI

// Separate from the model session. Output stays on the device.
struct Console: View {
    let folder: URL
    @State private var shell: Shell
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var transcript = "Sauger · 本地运行\n输入 help 查看命令。每条新命令从项目根目录开始。\n"
    @State private var sessionID: Int?
    @State private var task: Task<Void,Never>?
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
                if task == nil && sessionID == nil {
                    ScrollView(.horizontal,showsIndicators:false) {
                        HStack {
                            ForEach(["help","run main.py","run main.js","run main.c","run main.cpp","python -m unittest discover","git status","ls -la","git diff","git log --oneline","cat README.md"],id:\.self) { sample in
                                Button(sample) { text = sample }.buttonStyle(.bordered)
                            }
                        }.padding(.horizontal)
                    }
                }
                HStack {
                    Text(sessionID == nil ? "$" : "›").foregroundStyle(.mint)
                    TextField(sessionID == nil ? "输入命令" : "输入一行，或点轮询",text:$text)
                        .accessibilityIdentifier("terminal-input")
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onSubmit { run() }
                    if sessionID != nil { Button("EOF") { text = "\u{4}"; run() }.disabled(task != nil); Button("轮询") { run(poll:true) }.disabled(task != nil) }
                    Button("执行",systemImage:"return") { run() }.labelStyle(.iconOnly).disabled(task != nil)
                        .accessibilityIdentifier("terminal-run")
                }.font(.body.monospaced()).padding()
            }
            .background(Color.black)
            .navigationTitle(folder.lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("完成") { dismiss() }.accessibilityIdentifier("terminal-close") }
                ToolbarItem(placement:.primaryAction) {
                    if task != nil || sessionID != nil {
                        Button("停止",role:.destructive) { stop() }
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
                            ToolbarItem(placement:.confirmationAction) { Button("确认提交") { decide(true) } }
                        }
                }.interactiveDismissDisabled()
            }
        }.onDisappear { stop() }
    }

    private func decide(_ ok: Bool) {
        let callback = pending
        pending = nil
        review = nil
        callback?.resume(returning:ok)
    }

    private func stop() {
        task?.cancel()
        decide(false)
        sessionID = nil
        Task { await shell.stopAll() }
    }

    private func run(poll: Bool = false) {
        guard task == nil, sessionID != nil || !text.isEmpty else { return }
        let line = text
        if !poll {
            text = ""
            transcript += (sessionID == nil ? "$ " : "› ") + line + "\n"
        }
        task = Task { @MainActor in
            defer { task = nil }
            do {
                var result: ShellResult
                if let id = sessionID {
                    result = try await shell.poll(id,chars:poll ? "" : (line == "\u{4}" ? line : line+"\n"),wait:800)
                } else {
                    result = try await shell.start(line,cwd:folder,tty:true,wait:800) { changes in
                        await confirm(changes)
                    }
                }
                if let cmd = line.split(whereSeparator:\.isWhitespace).first,
                   sessionID == nil, ProgramRequest.commands.contains(String(cmd)) {
                    while let id = result.sessionID, !result.waiting {
                        try Task.checkCancellation()
                        transcript += result.output
                        result = try await shell.poll(id,chars:"",wait:500)
                    }
                }
                try Task.checkCancellation()
                sessionID = result.sessionID
                transcript += result.output
                if !result.output.isEmpty && !result.output.hasSuffix("\n") { transcript += "\n" }
                if result.truncated { transcript += "[输出已截断]\n" }
                if let code = result.exitCode, code != 0 { transcript += "[退出码 \(code)]\n" }
            } catch {
                sessionID = nil
                transcript += error.localizedDescription + "\n"
            }
            transcript = String(transcript.suffix(80000))
        }
    }

    @MainActor
    private func confirm(_ changes: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        return await withCheckedContinuation { pending = $0; review = changes }
    }
}
