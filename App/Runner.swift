import SwiftUI

struct ProjectRunner: View {
    let folder: URL
    @Environment(\.dismiss) private var dismiss
    @State private var entries = [String]()
    @State private var selected = ""
    @State private var stdin = ""
    @State private var console = ""
    @State private var status: Int32?
    @State private var waiting = false
    @State private var response = ""
    @State private var incoming: String?
    @State private var review: String?
    @State private var approval: CheckedContinuation<Bool,Never>?
    @State private var shell: Shell?
    @State private var running: Task<Void,Never>?
    @State private var start = Date()
    @State private var elapsed: TimeInterval?
    @State private var preview: PreviewPage?
    @State private var toolchains = false
    private var web: Bool { ["html","htm"].contains((selected as NSString).pathExtension.lowercased()) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("入口文件",selection:$selected) {
                        Text("选择文件").tag("")
                        ForEach(entries,id:\.self) { path in Text(path).tag(path) }
                    }.disabled(running != nil)
                    if ["swift","m","mm","rs"].contains((selected as NSString).pathExtension.lowercased()) {
                        Button("下载与管理工具链",systemImage:"arrow.down.circle") { toolchains = true }
                            .disabled(running != nil)
                    }
                    if !web {
                        TextField("标准输入（可选，按行填写）",text:$stdin,axis:.vertical)
                            .lineLimit(1...6).font(.body.monospaced()).autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .disabled(running != nil)
                    }
                    Button {
                        execute(tests:false)
                    } label: {
                        Label(web ? "预览 HTML" : "运行文件",systemImage:web ? "safari" : "play.fill")
                    }.disabled(running != nil || selected.isEmpty).accessibilityIdentifier("run-source")
                    Button("运行 Python 单元测试",systemImage:"checklist") { execute(tests:true) }
                        .disabled(running != nil)
                } header: { Text(folder.lastPathComponent) }
                footer: {
                    if entries.isEmpty { Text("请先添加 Python、JavaScript、C/C++、Go、Rust、Swift、Objective-C 或 HTML 文件。") }
                    else if web { Text("预览会运行本地 JavaScript，并加载入口目录下的样式和图片。请只运行可信项目。") }
                    else { Text("程序使用项目文本快照，成功后可确认保存修改。Swift 和 C++ 编译可能耗时较长并占用较多内存。") }
                }

                Section {
                    if running != nil {
                        HStack {
                            ProgressView()
                            Text(waiting ? "等待输入" : "执行中")
                            Spacer()
                            Text(start,style:.timer).monospacedDigit()
                            Button("停止",role:.destructive) { stop() }
                        }
                        if waiting {
                            TextField("输入一行",text:$response)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .onSubmit { sendInput(false) }
                            Button("发送输入") { sendInput(false) }
                            Button("结束输入（EOF）") { sendInput(true) }
                        }
                    } else if let status {
                        HStack {
                            Label("退出码 \(status)",systemImage:status == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle")
                                .foregroundStyle(status == 0 ? Color.mint : .orange)
                            Spacer()
                            if let elapsed { Text(String(format:"%.2f 秒",elapsed)).monospacedDigit() }
                        }
                    }
                    Text(console.isEmpty ? (status == nil ? "运行后将在这里显示结果" : "无输出") : console)
                        .font(.callout.monospaced()).textSelection(.enabled)
                        .frame(maxWidth:.infinity,alignment:.leading)
                        .accessibilityLabel(console.trimmingCharacters(in:.whitespacesAndNewlines))
                        .accessibilityIdentifier("runner-output")
                } header: { Text("输出与诊断") }
            }
            .navigationTitle("运行与测试").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("完成") { dismiss() } }
                ToolbarItem(placement:.primaryAction) {
                    Button("刷新",systemImage:"arrow.clockwise") { refresh() }.disabled(running != nil)
                }
            }
            .onAppear { refresh() }
            .sheet(isPresented:$toolchains) { ToolchainView() }
            .sheet(item:$preview) { page in
                WebPreview(folder:folder, initial:page)
            }
            .sheet(isPresented:Binding(get:{review != nil},set:{ if !$0 { decide(false) } })) {
                NavigationStack {
                    ScrollView {
                        Text(review ?? "").font(.callout.monospaced()).textSelection(.enabled)
                            .frame(maxWidth:.infinity,alignment:.leading).padding()
                    }.navigationTitle("保存程序生成的文件？").navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement:.cancellationAction) { Button("放弃") { decide(false) } }
                            ToolbarItem(placement:.confirmationAction) { Button("写入项目") { decide(true) } }
                        }
                }.interactiveDismissDisabled()
            }
        }.onDisappear { stop() }
    }

    private func stop() {
        running?.cancel()
        decide(false)
        if let shell { Task { await shell.stopAll() } }
    }

    private func sendInput(_ eof: Bool) {
        incoming = eof ? "\u{4}" : response + "\n"
        response = ""
        waiting = false
    }

    private func decide(_ value: Bool) {
        let pending = approval
        approval = nil
        review = nil
        pending?.resume(returning:value)
    }

    @MainActor
    private func confirm(_ changes: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        return await withCheckedContinuation { approval = $0; review = changes }

    }

    private func refresh() {
        let previous = selected
        Task {
            do {
                let available = try await Task.detached(priority:.userInitiated) { [folder] in
                    try ProgramRequest.snapshot(Workspace(folder),types:Set(ProgramRequest.sourceTypes+["html","htm"])).keys.sorted()
                }.value
                entries = available
                selected = available.contains(previous) ? previous : available.first ?? ""
            } catch { console = error.localizedDescription }
        }
    }

    private func execute(tests: Bool) {
        guard running == nil else { return }
        let entry = selected, content = stdin
        start = Date()
        elapsed = nil
        console = ""
        status = nil
        incoming = nil
        response = ""
        running = Task { @MainActor in
            defer { running = nil; waiting = false; shell = nil; elapsed = Date().timeIntervalSince(start) }
            do {
                if web && !tests {
                    preview = try await Task.detached { [folder] in
                        try PreviewPage(folder:folder,name:entry)
                    }.value
                    return
                }
                let runtime = Shell(root:folder)
                shell = runtime
                let command = tests ? "test-python" : "run '" + entry.replacingOccurrences(of:"'",with:"'\\''") + "'"
                var result = try await runtime.start(command,cwd:folder,wait:300,
                    stdin:content.isEmpty ? nil : content) { detail in await confirm(detail) }
                while true {
                    try Task.checkCancellation()
                    console += result.output
                    if result.truncated { console += "\n[输出已截断]\n" }
                    guard let id = result.sessionID else { status = result.exitCode; break }
                    if result.waiting && incoming == nil {
                        waiting = true
                        try await Task.sleep(for:.milliseconds(120))
                    }
                    let chars = incoming ?? ""
                    incoming = nil
                    result = try await runtime.poll(id,chars:chars,wait:250)
                    waiting = result.waiting
                }
                await runtime.stopAll()
            } catch {
                status = Task.isCancelled ? 130 : 125
                console = Task.isCancelled ? "已停止" : error.localizedDescription
            }
        }
    }
}
