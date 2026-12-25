import SwiftUI
import WebKit

struct WebPreview: View {
    let folder: URL
    @Environment(\.dismiss) private var dismiss
    @State private var page: PreviewPage
    @State private var scripts = true
    @State private var logs: [String] = []
    @State private var expanded = false
    @State private var refreshing = false

    init(folder: URL, initial: PreviewPage) {
        self.folder = folder
        _page = State(initialValue:initial)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing:0) {
                LocalPreview(page:page,scripts:scripts) { text in
                    if logs.count >= 100 { logs.removeFirst() }
                    logs.append(String(text.prefix(1200)))
                    if text.hasPrefix("错误") { expanded = true }
                }.id(page.id.uuidString + String(scripts))
                Divider()
                HStack {
                    Button {
                        expanded.toggle()
                    } label: {
                        Label("控制台 · \(logs.count)",systemImage:"terminal")
                    }.accessibilityIdentifier("web-console")
                    Spacer()
                    Toggle("JavaScript",isOn:$scripts).fixedSize().controlSize(.small)
                        .onChange(of:scripts) { _,_ in logs = []; expanded = false }
                }.font(.subheadline).padding(.horizontal,14).padding(.vertical,10)
                if expanded {
                    ScrollView {
                        Text(logs.isEmpty ? "暂无日志" : logs.joined(separator:"\n"))
                            .font(.caption.monospaced()).textSelection(.enabled)
                            .frame(maxWidth:.infinity,alignment:.leading).padding(12)
                            .accessibilityIdentifier("web-logs")
                    }.frame(maxHeight:160).background(Color.black)
                }
            }
            .navigationTitle(page.name).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("关闭") { dismiss() }.accessibilityIdentifier("web-done") }
                ToolbarItem(placement:.primaryAction) {
                    Button("刷新",systemImage:"arrow.clockwise") { reload() }
                        .disabled(refreshing).accessibilityIdentifier("web-reload")
                }
            }
        }.presentationDetents([.large])
    }

    private func reload() {
        guard !refreshing else { return }
        refreshing = true
        let name = page.name
        Task {
            defer { refreshing = false }
            do {
                let next = try await Task.detached(priority:.userInitiated) { [folder] in
                    try PreviewPage(folder:folder,name:name)
                }.value
                logs = []
                expanded = false
                page = next
            } catch {
                logs = ["错误 · " + error.localizedDescription]
                expanded = true
            }
        }
    }
}

private struct LocalPreview: UIViewRepresentable {
    let page: PreviewPage
    let scripts: Bool
    let log: (String) -> Void

    // The only bridge is a bounded, one-way log sink. No native commands or file APIs.
    static let monitor = #"""
    (() => {
        const send = window.webkit.messageHandlers.saugerLog.postMessage.bind(window.webkit.messageHandlers.saugerLog);
        let remaining = 100;
        function report(kind, value) {
            if (remaining-- <= 0) return;
            try { send(kind + ' · ' + String(value).slice(0, 1180)); } catch (_) {}
        }
        for (const name of ['log','warn','error','info']) {
            const prev = console[name].bind(console);
            console[name] = (...args) => {
                prev(...args);
                report(name === 'error' ? '错误' : name, args.map(x => {
                    try { return typeof x === 'object' ? JSON.stringify(x) : String(x); }
                    catch (_) { return '[object]'; }
                }).join(' '));
            };
        }
        addEventListener('error', e => report('错误', e.message ?
            e.message + ' ' + e.filename + ':' + e.lineno :
            '资源无法加载 ' + (e.target.src || e.target.href || '')),true);
        addEventListener('unhandledrejection', e => report('错误',e.reason));
        addEventListener('securitypolicyviolation', e => report('已阻止', e.violatedDirective));
        for (const name of ['RTCPeerConnection','webkitRTCPeerConnection','WebTransport']) {
            try { Object.defineProperty(window,name,{ value:undefined,configurable:false }); } catch (_) {}
        }
    })();
    """#

    final class Content: NSObject, WKURLSchemeHandler, WKNavigationDelegate, WKScriptMessageHandler {
        let page: PreviewPage
        let log: (String) -> Void
        private var budget = 100
        init(page: PreviewPage, log: @escaping (String) -> Void) { self.page = page; self.log = log }
        func userContentController(_ controller: WKUserContentController,didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let text = message.body as? String, budget > 0 else { return }
            budget -= 1
            log(String(text.prefix(1200)))
        }
        func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
            guard task.request.httpMethod == "GET", let url = task.request.url, let resource = page.asset(url) else {
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            var headers = ["Content-Type":resource.mime,"Cache-Control":"no-store",
                           "Access-Control-Allow-Origin":"*","X-Content-Type-Options":"nosniff"]
            if resource.mime == "text/html" { headers["Content-Security-Policy"] = PreviewPage.policy }
            guard let response = HTTPURLResponse(url:url,statusCode:200,httpVersion:"HTTP/1.1",headerFields:headers) else {
                task.didFailWithError(URLError(.badServerResponse))
                return
            }
            task.didReceive(response)
            task.didReceive(resource.data)
            task.didFinish()
        }
        func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let allowed = action.targetFrame?.isMainFrame == true &&
                action.request.url.flatMap(page.asset)?.mime == "text/html" && !action.shouldPerformDownload
            decisionHandler(allowed ? .allow : .cancel)
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            log("错误 · 网页进程已退出，请刷新或关闭 JavaScript")
        }
        func webView(_ webView: WKWebView,didFailProvisionalNavigation navigation: WKNavigation!,withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { log("错误 · " + error.localizedDescription) }
        }
    }

    func makeCoordinator() -> Content { Content(page:page,log:log) }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = scripts
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.setURLSchemeHandler(context.coordinator,forURLScheme:PreviewPage.scheme)
        if scripts {
            config.userContentController.add(context.coordinator,name:"saugerLog")
            config.userContentController.addUserScript(WKUserScript(source:Self.monitor,injectionTime:.atDocumentStart,forMainFrameOnly:true))
        }
        let view = WKWebView(frame:.zero,configuration:config)
        view.navigationDelegate = context.coordinator
        view.allowsLinkPreview = false
        let rules = "[" + ["http","https","ws","wss","ftp","file"].map { scheme in
            #"{"trigger":{"url-filter":"^\#(scheme):"},"action":{"type":"block"}}"#
        }.joined(separator:",") + "]"
        let target = page.url
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier:"SaugerOfflineV1",encodedContentRuleList:rules) {
            [weak view, weak handler = context.coordinator] list,_ in
            guard let view,let handler,view.navigationDelegate != nil else { return }
            guard let list else { handler.log("错误 · 无法启用离线规则，已停止预览"); return }
            view.configuration.userContentController.add(list)
            view.load(URLRequest(url:target))
        }
        return view
    }
    func updateUIView(_ view: WKWebView,context: Context) {}
    static func dismantleUIView(_ view: WKWebView, coordinator: Content) {
        view.navigationDelegate = nil
        view.stopLoading()
        view.configuration.userContentController.removeScriptMessageHandler(forName:"saugerLog")
    }
}
