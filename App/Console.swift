import SwiftUI

// The full-screen and split terminals use the same lifecycle and authorization.
struct Console: View {
    let folder: URL
    @StateObject private var controller: SplitTerminalController
    @Environment(\.dismiss) private var dismiss

    init(folder: URL, author: GitAuthor) {
        self.folder = folder
        _controller = StateObject(wrappedValue: SplitTerminalController(
            root: folder, directoryFingerprint: (try? BotWorkspace.directoryFingerprint(folder)) ?? "",
            author: author, scopeTitle: ProjectLayout.projectID(for: folder)))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: controller.activeLinux ? 0 : 8) {
                if let pty = controller.pty {
                    LinuxTerminalView(terminal: pty, focusRequest: controller.focusRequestID)
                } else {
                    transcript
                }
                if controller.linuxEnabled { LinuxTerminalBar(controller: controller) }
                if !controller.activeLinux { lightweightControls }
            }
            .background(LinuxTerminalTheme.defaultLight.backgroundColor, ignoresSafeAreaEdges: .all)
            .navigationTitle(ProjectLayout.projectID(for: folder))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(LinuxTerminalTheme.defaultLight.backgroundColor, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("完成") { dismiss() }.accessibilityIdentifier("terminal-close") }
                ToolbarItem(placement:.primaryAction) {
                    if controller.runningCommand || controller.sessionID != nil || controller.stopping {
                        Button(controller.stopping ? "停止中" : "停止",role:.destructive) { controller.stop() }
                            .disabled(controller.stopping)
                            .accessibilityIdentifier("terminal-stop")
                    } else { Button("清屏") { controller.clearTranscript() } }
                }
            }
        }
        .preferredColorScheme(LinuxTerminalTheme.defaultLight.preferredColorScheme)
        .onAppear { controller.openDefaultSession() }
        .onDisappear { controller.shutdown() }
    }

    private var transcript: some View {
        ScrollViewReader { reader in
            ScrollView {
                Text(controller.transcript).font(.callout.monospaced()).textSelection(.enabled)
                    .accessibilityIdentifier("transcript")
                    .frame(maxWidth:.infinity,alignment:.leading).padding()
                Color.clear.frame(height:1).id("end")
            }.onChange(of:controller.transcript) { _,_ in reader.scrollTo("end",anchor:.bottom) }
        }
    }

    @ViewBuilder private var lightweightControls: some View {
        if !controller.isRunning {
            ScrollView(.horizontal,showsIndicators:false) {
                HStack {
                    ForEach(["help","run main.py","run main.js","run main.c","run main.cpp","python -m unittest discover","git status","ls -la","git diff","git log --oneline","cat README.md"],id:\.self) { sample in
                        Button(sample) { controller.text = sample }.buttonStyle(.bordered)
                    }
                }.padding(.horizontal)
            }
        }
        if controller.stopping || controller.runningCommand || controller.sessionID != nil {
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:8) {
                    if controller.stopping {
                        ProgressView().controlSize(.small)
                        Text("正在停止…").font(.caption).foregroundStyle(muted)
                    } else if controller.runningCommand {
                        ProgressView().controlSize(.small)
                        Text("运行中").font(.caption).foregroundStyle(muted)
                        Button("^C 中断",role:.destructive) {
                            controller.stop(label:"[已中断 ^C]")
                        }
                            .buttonStyle(.bordered).controlSize(.small)
                            .accessibilityIdentifier("terminal-interrupt")
                    } else if controller.sessionID != nil {
                        Circle().fill(controller.waitingForInput ? Color.orange : mint).frame(width:7,height:7)
                        Text(controller.waitingForInput ? "等待输入" : "交互会话").font(.caption).foregroundStyle(muted)
                        Button("轮询") { controller.run(poll:true) }
                            .buttonStyle(.bordered).controlSize(.small)
                            .accessibilityIdentifier("terminal-poll")
                        Button("^D EOF") { controller.sendControl("\u{4}",display:"^D") }
                            .buttonStyle(.bordered).controlSize(.small)
                            .accessibilityIdentifier("terminal-eof")
                        Button("^C 中断",role:.destructive) {
                            controller.stop(label:"[已中断 ^C]")
                        }
                            .buttonStyle(.bordered).controlSize(.small)
                            .accessibilityIdentifier("terminal-interrupt")
                    }
                }.padding(.horizontal)
            }
        }
        HStack {
            Text(controller.sessionID == nil ? "$" : "›").foregroundStyle(mint)
            TextField(controller.sessionID == nil ? "输入命令" : (controller.waitingForInput ? "等待输入，输入一行后发送" : "输入一行，或点轮询"),text:$controller.text)
                .accessibilityIdentifier("terminal-input")
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .onSubmit { controller.run() }
            Button("执行",systemImage:"return") { controller.run() }.labelStyle(.iconOnly).disabled(controller.runningCommand || controller.stopping)
                .accessibilityIdentifier("terminal-run")
        }.font(.body.monospaced()).padding()
    }
}
