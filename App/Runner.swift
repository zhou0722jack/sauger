import SwiftUI
import WebKit

struct ProjectRunner: View {
    let folder: URL
    @Environment(\.dismiss) private var dismiss
    @State private var entries = [String]()
    @State private var selected = ""
    @State private var stdin = ""
    @State private var console = ""
    @State private var status: Int32?
    @State private var running: Task<Void,Never>?
    @State private var start = Date()
    @State private var elapsed: TimeInterval?
    @State private var preview: PreviewPage?
    private var web: Bool { ["html","htm"].contains((selected as NSString).pathExtension.lowercased()) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("入口文件",selection:$selected) {
                        Text("选择文件").tag("")
                        ForEach(entries,id:\.self) { path in Text(path).tag(path) }
                    }.disabled(running != nil)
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
                    if entries.isEmpty { Text("请先在此项目中添加 .py、.js、.c、.cpp 或 .html 文件。") }
                    else if web { Text("静态预览支持本地 HTML 和 CSS，禁用脚本及网络加载。") }
                    else { Text("使用项目的只读文本快照。输出仅在本机显示。C/C++ 多文件编译请使用项目终端，复杂头文件会增加时间和内存占用。") }
                }

                Section {
                    if running != nil {
                        HStack {
                            ProgressView()
                            Text("执行中")
                            Spacer()
                            Text(start,style:.timer).monospacedDigit()
                            Button("停止",role:.destructive) { running?.cancel() }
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
            .sheet(item:$preview) { page in
                NavigationStack {
                    LocalPreview(page:page).navigationTitle(page.name).navigationBarTitleDisplayMode(.inline)
                        .toolbar { Button("关闭") { preview = nil } }
                }
            }
        }.onDisappear { running?.cancel() }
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
        running = Task {
            defer { running = nil; elapsed = Date().timeIntervalSince(start) }
            do {
                if web && !tests {
                    preview = try await Task.detached { [folder] in
                        try PreviewPage(folder:folder,name:entry)
                    }.value
                    return
                }
                let result = try await ProgramRequest.runFile(folder:folder,entry:entry,tests:tests,stdin:content)
                try Task.checkCancellation()
                status = result.status
                console = result.text
            } catch {
                status = Task.isCancelled ? 130 : 125
                console = Task.isCancelled ? "已停止" : error.localizedDescription
            }
        }
    }
}

private struct PreviewPage: Identifiable {
    let id = UUID()
    let name: String
    let url: URL
    let resources: [String:String]

    init(folder: URL,name: String) throws {
        self.name = name
        let files = try ProgramRequest.snapshot(Workspace(folder),types:["html","htm","css"])
        guard let html = files[name], let base = URL(string:"sauger-preview://project/") else {
            throw Failure("预览文件不存在")
        }
        url = base.appendingPathComponent(name)
        // Do not grant read access to file:// or to the project's other data.
        var result = files.filter { $0.key.lowercased().hasSuffix(".css") }
        result[name] = """
        <!doctype html><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline' sauger-preview:; img-src data:; base-uri 'none'; form-action 'none'">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        """ + html
        resources = result
    }
}

private struct LocalPreview: UIViewRepresentable {
    let page: PreviewPage

    final class Content: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
        let page: PreviewPage
        init(_ page: PreviewPage) { self.page = page }

        func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
            guard let url = task.request.url, url.host == "project",
                  let item = page.resources[String(url.path.dropFirst())] else {
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            let data = Data(item.utf8)
            let mime = url.pathExtension.lowercased() == "css" ? "text/css" : "text/html"
            task.didReceive(URLResponse(url:url,mimeType:mime,expectedContentLength:data.count,textEncodingName:"utf-8"))
            task.didReceive(data)
            task.didFinish()
        }
        func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.request.url == page.url && action.targetFrame?.isMainFrame == true ? .allow : .cancel)
        }
    }

    func makeCoordinator() -> Content { Content(page) }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(context.coordinator,forURLScheme:"sauger-preview")
        let view = WKWebView(frame:.zero,configuration:config)
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url:page.url))
        return view
    }
    func updateUIView(_ view: WKWebView,context: Context) {}
}
