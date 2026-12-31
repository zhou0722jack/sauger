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
    @StateObject private var background = BackgroundRun()
    @State private var direct = false
    @State private var native = false
    @State private var authorize = false
    @State private var pendingTests = false
    private var javascript: Bool { ["js","cjs","mjs"].contains((selected as NSString).pathExtension.lowercased()) }
    private var useNode: Bool { javascript && native && !ComponentCore.isLiteBuild }
    private var web: Bool { ["html","htm"].contains((selected as NSString).pathExtension.lowercased()) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("入口文件",selection:$selected) {
                        Text("选择文件").tag("")
                        ForEach(entries,id:\.self) { path in Text(path).tag(path) }
                    }.disabled(running != nil)
                    if ["swift","m","mm","rs"].contains((selected as NSString).pathExtension.lowercased()) || selected.hasSuffix("Cargo.toml") {
                        Button("下载与管理工具链",systemImage:"arrow.down.circle") { toolchains = true }
                            .disabled(running != nil)
                    }
                    if !web {
                        if javascript {
                            Toggle("原生 Node.js 18 · 仅可信项目",isOn:$native)
                                .accessibilityIdentifier("runner-native-node")
                                .disabled(running != nil || ComponentCore.isLiteBuild)
                            if ComponentCore.isLiteBuild {
                                Text("当前轻量化构建未内置 NodeMobile 运行时；请导入 QuickJS 运行时组件运行 node / js 命令，或使用全量版 Sauger。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if !useNode {
                            Toggle("实时读写项目文件",isOn:$direct)
                                .accessibilityIdentifier("runner-direct").disabled(running != nil)
                        }
                        TextField("标准输入（可选，按行填写）",text:$stdin,axis:.vertical)
                            .lineLimit(1...6).font(.body.monospaced()).autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .disabled(running != nil)
                    }
                    Button {
                        requestRun(tests:false)
                    } label: {
                        Label(web ? "预览 HTML / Vite" : "运行文件",systemImage:web ? "safari" : "play.fill")
                    }.disabled(running != nil || selected.isEmpty).accessibilityIdentifier("run-source")
                    Button("运行 Python 单元测试",systemImage:"checklist") { requestRun(tests:true) }
                        .disabled(running != nil)
                } header: { Text(ProjectLayout.projectID(for: folder)) }
                footer: {
                    if entries.isEmpty { Text("请先添加 Python、JavaScript、C/C++、Go、Rust、Swift、Objective-C 或 HTML 文件。") }
                    else if web { Text("预览会运行本地 JavaScript，并加载入口目录下的样式和图片。请只运行可信项目。") }
                    else if useNode { Text("原生 Node.js 可访问应用数据和网络，直接写入文件。只运行你信任的代码及依赖。").foregroundStyle(.orange) }
                    else if direct { Text("程序可直接写入当前项目。运行失败或停止后，已写入的文件仍会保留。").foregroundStyle(.orange) }
                    else { Text("程序使用项目文本快照，成功后可确认保存修改。可选择 Cargo.toml、go.mod 或 Package.swift 运行本地项目。") }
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
                if !web { BackgroundRunControl(run:background,running:running != nil) }
            }
            .navigationTitle("运行与测试").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button("完成") { dismiss() }.disabled(running != nil).accessibilityIdentifier("runner-done")
                }
                ToolbarItem(placement:.primaryAction) {
                    Button("刷新",systemImage:"arrow.clockwise") { refresh() }.disabled(running != nil)
                }
            }
            .onAppear { refresh() }
            .onChange(of:selected) { _,_ in direct = false; native = false }
            .alert(useNode && !pendingTests ? "允许原生 Node.js 执行？" : "允许这次直接写入？",isPresented:$authorize) {
                Button("取消",role:.cancel) {}
                Button("信任并运行",role:.destructive) { execute(tests:pendingTests) }
            } message: {
                let label = pendingTests ? "Python 测试" : selected
                let details = useNode && !pendingTests
                    ? "代码及依赖可访问应用容器内的其他项目、聊天记录和网络。请只运行已审查的可信代码。"
                    : "程序可直接修改项目文件，不再逐项确认。"
                Text("\(ProjectLayout.projectID(for: folder)) · \(label)\n\(details)失败或停止不会回滚文件。")
            }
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
        }.interactiveDismissDisabled(running != nil).onDisappear { stop() }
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
                    let types = Set(ProgramRequest.sourceTypes+["html","htm"])
                    let workspace = try Workspace(folder)
                    var pending = ["."], files = [String](), count = 0
                    while let dir = pending.popLast() {
                        for path in try workspace.list(dir) {
                            count += 1
                            guard count <= 8000 else { throw Failure("项目过大，请从终端选择子目录运行") }
                            let name = (path as NSString).lastPathComponent
                            if name.hasPrefix(".") || ["__pycache__","venv","Pods","DerivedData"].contains(name) { continue }
                            if path.hasSuffix("/") { pending.append(String(path.dropLast())) }
                            else if types.contains((name as NSString).pathExtension.lowercased()) ||
                                LanguageProject.manifests[name] != nil { files.append(path) }
                        }
                    }
                    return files.sorted()
                }.value
                entries = available
                selected = available.contains(previous) ? previous : available.first ?? ""
            } catch { console = error.localizedDescription }
        }
    }

    private func requestRun(tests: Bool) {
        if !web && (useNode && !tests || direct && !useNode) {
            pendingTests = tests
            authorize = true
        } else { execute(tests:tests) }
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
                background.begin(tests:tests) { stop() }
                defer { background.finish(success:status == 0 && !Task.isCancelled) }
                if useNode && !tests {
                    status = try await NativeNode.shared.run(folder:folder,entry:entry,input:content) { text in
                        console = text
                        background.update(waiting:false,outputBytes:text.utf8.count)
                    }
                    return
                }
                let runtime = Shell(root:folder)
                shell = runtime
                let command = tests ? "test-python" : "run '" + entry.replacingOccurrences(of:"'",with:"'\\''") + "'"
                var result = try await runtime.start(command,cwd:folder,wait:300,
                    stdin:content.isEmpty ? nil : content,liveRoot:direct && !useNode && !web ? folder : nil) { detail in await confirm(detail) }
                while true {
                    try Task.checkCancellation()
                    console += result.output
                    background.update(waiting:result.waiting,outputBytes:console.utf8.count)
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
                console += (console.isEmpty ? "" : "\n") + (Task.isCancelled ? "已停止" : error.localizedDescription)
                await shell?.stopAll()
            }
        }
    }
}
