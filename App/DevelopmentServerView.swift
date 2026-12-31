import SwiftUI
import UIKit
import WebKit

@MainActor
private final class LocalSiteSession: ObservableObject {
    @Published private(set) var url: URL?
    @Published private(set) var messages = [String]()
    @Published var error = ""
    private var server: DevelopmentServer?
    private var generation = UUID()

    func start(root: URL, folder: String, port: String, entry: String) {
        guard server == nil else { return }
        error = ""
        guard let value = UInt16(port.isEmpty ? "0" : port) else {
            error = "端口应为 1024 至 65535，0 表示自动"
            return
        }
        do {
            let base = folder.isEmpty ? "." : folder
            let directory = try Workspace(root).url(base)
            let site = try Workspace(directory)
            guard DevelopmentSite.permitted(entry),
                  ["html","htm"].contains((entry as NSString).pathExtension.lowercased()),
                  let file = try? site.url(entry),
                  (try? FileManager.default.attributesOfItem(atPath:file.path)[.type] as? FileAttributeType) == .typeRegular
            else { throw Failure("找不到入口网页，请核对所选目录和相对路径") }
            let id = UUID()
            generation = id
            let next = try DevelopmentServer(root:root,folder:base,port:value) { [weak self] message in
                Task { @MainActor in
                    guard let self, self.generation == id else { return }
                    self.messages.insert(message,at:0)
                    if self.messages.count > 80 { self.messages.removeLast() }
                }
            }
            server = next
            messages = []
            url = entry == "index.html" ? next.address : next.address.appendingPathComponent(entry)
        } catch { self.error = error.localizedDescription }
    }

    func stop() {
        generation = UUID()
        server?.stop()
        url = nil
        server = nil
        error = ""
    }

    func clear() { messages = [] }
}

@MainActor
struct DevelopmentServerView: View {
    let root: URL
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @StateObject private var site = LocalSiteSession()
    @State private var folder = ""
    @State private var entry = "index.html"
    @State private var port = "0"
    @State private var refresh = UUID()
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Form {
                if let url = site.url {
                    controls(url)
                } else {
                    Section {
                        LabeledContent("项目",value:ProjectLayout.projectID(for: root))
                        LabeledContent("网页目录") {
                            TextField("项目根目录",text:$folder).accessibilityIdentifier("server-root")
                        }
                        LabeledContent("入口文件") {
                            TextField("index.html",text:$entry).accessibilityIdentifier("server-entry")
                        }
                        LabeledContent("端口") {
                            TextField("自动",text:$port).keyboardType(.numberPad).accessibilityIdentifier("server-port")
                        }
                        Button("启动服务器",systemImage:"play.fill") {
                            copied = false
                            site.start(root:root,folder:folder,port:port,entry:entry)
                        }.accessibilityIdentifier("server-start")
                    } header: {
                        Text("静态网页")
                    } footer: {
                        Text("目录留空使用项目根目录，也可填写 dist 等子目录。入口文件相对于该目录。端口 0 自动分配。只提供 HTML、CSS、JavaScript、图片及网页字体，单文件上限 8 MiB。请仅运行可信项目。")
                    }
                    .multilineTextAlignment(.trailing).autocorrectionDisabled().textInputAutocapitalization(.never)
                }
                if !site.error.isEmpty {
                    Text(site.error).foregroundStyle(.orange).textSelection(.enabled)
                }
                if let url = site.url {
                    Section {
                        LocalHTTPPreview(url:url,problem:$site.error).id(refresh)
                            .frame(minHeight:280,idealHeight:340,maxHeight:420)
                            .listRowInsets(EdgeInsets())
                            .accessibilityIdentifier("server-preview")
                    } header: {
                        HStack {
                            Text("网页预览")
                            Spacer()
                            Button("刷新",systemImage:"arrow.clockwise") {
                                site.error = ""
                                refresh = UUID()
                            }.accessibilityIdentifier("server-refresh")
                        }
                    }
                }
                if !site.messages.isEmpty {
                    Section {
                        ForEach(Array(site.messages.enumerated()),id:\.offset) { _, message in
                            Text(verbatim:message).font(.caption.monospaced()).lineLimit(2)
                        }
                    } header: {
                        HStack {
                            Text("最近请求 · \(site.messages.count)")
                            Spacer()
                            Button("清空") { site.clear() }
                        }
                    }
                }
            }
            .navigationTitle("本机 HTTP 服务器").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button("完成") { site.stop(); dismiss() }.accessibilityIdentifier("server-done")
                }
            }
            .onDisappear { site.stop() }
        }
    }

    private func controls(_ url: URL) -> some View {
        Section {
            Label("正在监听 127.0.0.1",systemImage:"dot.radiowaves.left.and.right").foregroundStyle(mint)
            Text(verbatim:url.absoluteString).font(.callout.monospaced()).textSelection(.enabled)
                .accessibilityIdentifier("server-address")
            HStack {
                Button(copied ? "已复制" : "复制地址",systemImage:"doc.on.doc") {
                    UIPasteboard.general.setItems([["public.utf8-plain-text":url.absoluteString]],
                        options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(600)])
                    copied = true
                }.accessibilityIdentifier("server-copy")
                Spacer()
                Button("浏览器打开",systemImage:"safari") { openURL(url) }.accessibilityIdentifier("server-open")
            }.buttonStyle(.borderless)
            Button("停止服务器",systemImage:"stop.fill",role:.destructive) { site.stop() }
                .accessibilityIdentifier("server-stop")
        } footer: {
            Text("仅本机可用，每次启动生成独立地址。请使用相对资源路径。保持应用在前台或分屏显示，切到后台后服务可能暂停。关闭此面板会停止服务。")
        }
    }
}

private struct LocalHTTPPreview: UIViewRepresentable {
    let url: URL
    @Binding var problem: String

    final class Delegate: NSObject, WKNavigationDelegate {
        let root: URL
        let problem: Binding<String>
        init(_ url: URL, _ problem: Binding<String>) {
            root = url
            self.problem = problem
        }
        func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard action.targetFrame?.isMainFrame == true, let target = action.request.url,
                  target.scheme == "http", target.host == "127.0.0.1", target.port == root.port,
                  target.user == nil, target.password == nil, !action.shouldPerformDownload else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
        func webView(_ webView: WKWebView,didFailProvisionalNavigation navigation: WKNavigation!,withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled {
                problem.wrappedValue = "预览加载失败 · " + error.localizedDescription
            }
        }
        func webView(_ web: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if response.isForMainFrame, let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
                problem.wrappedValue = "网页加载失败 · HTTP \(http.statusCode)，请检查网页路径、大小和请求记录"
                decisionHandler(.cancel)
            } else { decisionHandler(.allow) }
        }
    }

    func makeCoordinator() -> Delegate { Delegate(url,$problem) }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let web = WKWebView(frame:.zero,configuration:config)
        web.navigationDelegate = context.coordinator
        web.allowsLinkPreview = false
        web.load(URLRequest(url:url))
        return web
    }
    func updateUIView(_ webView: WKWebView, context: Context) {}
    static func dismantleUIView(_ webView: WKWebView, coordinator: Delegate) {
        webView.navigationDelegate = nil
        webView.stopLoading()
    }
}
