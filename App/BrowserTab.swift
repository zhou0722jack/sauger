#if canImport(WebKit) && os(iOS)
import Foundation
import Combine
import WebKit

enum BrowserSearchEngine: String, CaseIterable, Identifiable {
    case bing
    case duckDuckGo
    case wikipedia

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bing: return "Bing"
        case .duckDuckGo: return "DuckDuckGo"
        case .wikipedia: return "维基百科"
        }
    }

    var symbol: String {
        switch self {
        case .bing: return "magnifyingglass"
        case .duckDuckGo: return "shield"
        case .wikipedia: return "book.closed"
        }
    }

    func searchURL(for query: String) throws -> URL {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 512,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil,
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { throw Failure("请输入 1 至 512 字节的有效搜索词") }

        let raw: String
        switch self {
        case .bing:
            raw = "https://www.bing.com/search?q=\(encoded)"
        case .duckDuckGo:
            raw = "https://duckduckgo.com/?q=\(encoded)"
        case .wikipedia:
            let hasHan = trimmed.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) }
            let host = hasHan ? "zh.wikipedia.org" : "en.wikipedia.org"
            raw = "https://\(host)/w/index.php?search=\(encoded)"
        }
        return try PublicWebRequest(raw).url
    }
}

enum BrowserAddressInput {
    struct QuickLink: Identifiable {
        let title: String
        let subtitle: String
        let symbol: String
        let rawURL: String
        var id: String { rawURL }
    }

    static let quickLinks: [QuickLink] = [
        QuickLink(title: "维基百科", subtitle: "zh.wikipedia.org", symbol: "book.closed", rawURL: "https://zh.wikipedia.org/"),
        QuickLink(title: "Apple 文档", subtitle: "developer.apple.com", symbol: "swift", rawURL: "https://developer.apple.com/documentation/"),
        QuickLink(title: "Swift.org", subtitle: "www.swift.org", symbol: "chevron.left.forwardslash.chevron.right", rawURL: "https://www.swift.org/"),
        QuickLink(title: "GitHub", subtitle: "github.com", symbol: "arrow.triangle.branch", rawURL: "https://github.com/"),
        QuickLink(title: "MDN 文档", subtitle: "developer.mozilla.org", symbol: "doc.text", rawURL: "https://developer.mozilla.org/zh-CN/"),
        QuickLink(title: "DuckDuckGo", subtitle: "duckduckgo.com", symbol: "shield", rawURL: "https://duckduckgo.com/")
    ]

    private static let blockedSchemePrefixes = [
        "http:", "file:", "javascript:", "data:", "blob:", "vbscript:",
        "about:", "mailto:", "tel:", "sms:", "ftp:", "ws:", "wss:",
        "itms:", "itms-apps:", "shortcuts:", "x-safari-https:"
    ]

    static func isValidPublicHTTPS(_ url: URL) -> Bool {
        (try? PublicWebRequest(url.absoluteString)) != nil
    }

    static func displayHost(for url: URL?) -> String {
        guard let url, let host = url.host?.lowercased(), !host.isEmpty else { return "" }
        return host
    }

    static func resolve(_ raw: String, engine: BrowserSearchEngine) throws -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Failure("地址或搜索词包含无效控制字符")
        }

        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("https://") {
            let normalized = "https://" + trimmed.dropFirst(8)
            return try PublicWebRequest(normalized).url
        }

        if trimmed.contains("://") || blockedSchemePrefixes.contains(where: { lowered.hasPrefix($0) }) {
            return try PublicWebRequest(trimmed).url
        }

        let hasWhitespace = trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil
        if !hasWhitespace, looksLikeHostOrURL(trimmed) {
            return try PublicWebRequest("https://" + trimmed).url
        }

        return try engine.searchURL(for: trimmed)
    }

    private static func looksLikeHostOrURL(_ candidate: String) -> Bool {
        if candidate.contains("@") || candidate.hasPrefix("[") || candidate.hasPrefix("//") {
            return true
        }
        let authority = candidate.prefix { !"/?#".contains($0) }
        let hostPart = authority.prefix { $0 != ":" }.lowercased()
        if hostPart == "localhost" { return true }
        let labels = hostPart.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        if labels.count == 4 && labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) {
            return true
        }
        if authority.contains(":"), labels.allSatisfy({ !$0.isEmpty }) {
            return true
        }
        guard let tld = labels.last, tld.count >= 2, tld.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            return false
        }
        return labels.allSatisfy { label in
            !label.isEmpty && label.utf8.allSatisfy {
                (97...122).contains($0) || (48...57).contains($0) || $0 == 45
            }
        }
    }
}

@MainActor
final class BrowserTab: ObservableObject, Identifiable {
    let id = UUID()
    let webView: WKWebView

    @Published private(set) var title = ""
    @Published private(set) var currentURL: URL?
    @Published private(set) var estimatedProgress: Double = 0
    @Published private(set) var isLoading = false
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var noticeMessage: String?
    @Published private(set) var showHomePage = true
    @Published private(set) var lastRequestedURL: URL?
    @Published private(set) var canRetry = false
    @Published private(set) var isShutDown = false

    private static let navigationTimeoutSeconds: UInt64 = 25

    private let delegateProxy: NavigationDelegateProxy
    private var onOpenNewTab: (@MainActor (URL) -> Void)?
    private var observations: [NSKeyValueObservation] = []
    private var pendingWaiter: NavigationWaiter?
    private var activeMainNavigation: WKNavigation?
    private var blockedReason: String?
    private var stoppedByUser = false
    private var followUpCheckTask: Task<Void, Never>?
    var componentProjectKey: String?
    var componentBotID: String?

    private struct NavigationWaiter {
        let token: UUID
        let targetURL: URL?
        var navigation: WKNavigation?
        var awaitingFollowUp = false
        let timeoutTask: Task<Void, Never>
        let completion: (Result<Void, Error>) -> Void
    }

    private final class NavigationCancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        func cancel() {
            lock.lock()
            value = true
            lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock()
            let current = value
            lock.unlock()
            return current
        }
    }

    var hasLoadedPage: Bool {
        currentURL != nil && !showHomePage
    }

    var effectiveCanGoBack: Bool {
        if showHomePage { return currentURL != nil }
        return canGoBack
    }

    var displayAddress: String {
        if showHomePage { return "" }
        let target = currentURL ?? lastRequestedURL
        return BrowserAddressInput.displayHost(for: target)
    }

    var displayTitle: String {
        if showHomePage { return "新标签页" }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let host = BrowserAddressInput.displayHost(for: currentURL ?? lastRequestedURL)
        return host.isEmpty ? "新标签页" : host
    }

    init(dataStore: WKWebsiteDataStore, onOpenNewTab: @escaping @MainActor (URL) -> Void) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.preferences.isFraudulentWebsiteWarningEnabled = true
        config.allowsAirPlayForMediaPlayback = false
        config.allowsPictureInPictureMediaPlayback = false
        config.mediaTypesRequiringUserActionForPlayback = .all

        let view = WKWebView(frame: .zero, configuration: config)
        view.allowsLinkPreview = false
        view.allowsBackForwardNavigationGestures = true
        view.isInspectable = false
        view.backgroundColor = .white
        view.scrollView.backgroundColor = .white

        let proxy = NavigationDelegateProxy()
        self.webView = view
        self.delegateProxy = proxy
        self.onOpenNewTab = onOpenNewTab

        proxy.owner = self
        view.navigationDelegate = proxy
        view.uiDelegate = proxy

        installObservers()
    }

    private func installObservers() {
        observations = [
            observeOnMain(\.estimatedProgress) { tab, value in
                tab.estimatedProgress = max(0, min(1, value))
            },
            observeOnMain(\.isLoading) { tab, value in
                tab.isLoading = value
            },
            observeOnMain(\.canGoBack) { tab, value in
                tab.canGoBack = value
            },
            observeOnMain(\.canGoForward) { tab, value in
                tab.canGoForward = value
            },
            observeOnMain(\.title) { tab, value in
                tab.title = value ?? ""
            },
            observeOnMain(\.url) { tab, value in
                tab.currentURL = value
            }
        ]
    }

    private func observeOnMain<Value: Sendable>(
        _ keyPath: KeyPath<WKWebView, Value>,
        handler: @escaping @MainActor (BrowserTab, Value) -> Void
    ) -> NSKeyValueObservation {
        webView.observe(keyPath, options: [.initial, .new]) { [weak self] _, change in
            guard let value = change.newValue else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self, !self.isShutDown else { return }
                    handler(self, value)
                }
            } else {
                Task { @MainActor [weak self] in
                    guard let self, !self.isShutDown else { return }
                    handler(self, value)
                }
            }
        }
    }

    func navigate(_ url: URL) throws {
        guard !isShutDown else { throw Failure("浏览器已关闭") }
        let request = try PublicWebRequest(url.absoluteString)
        beginFreshNavigation(targetURL: request.url, supersededMessage: "已被新的导航请求替代")
        activeMainNavigation = webView.load(URLRequest(url: request.url))
    }

    func performNavigation(_ name: String, url: URL?) async throws {
        try Task.checkCancellation()
        guard !isShutDown else { throw Failure("浏览器已关闭") }

        enum PendingOperation {
            case open(URL)
            case back(URL)
            case forward(URL)
            case reload(URL, useReload: Bool)

            var targetURL: URL {
                switch self {
                case .open(let url), .back(let url), .forward(let url), .reload(let url, _):
                    return url
                }
            }

            var allowImmediateSettle: Bool {
                switch self {
                case .back, .forward: return true
                case .open, .reload: return false
                }
            }
        }

        let operation: PendingOperation
        switch name {
        case "browser_open":
            guard let url else { throw Failure("缺少要打开的公开 HTTPS 地址") }
            operation = .open(try PublicWebRequest(url.absoluteString).url)

        case "browser_back":
            guard webView.canGoBack, let backURL = webView.backForwardList.backItem?.url else {
                throw Failure("没有可返回的上一页")
            }
            operation = .back(try PublicWebRequest(backURL.absoluteString).url)

        case "browser_forward":
            guard webView.canGoForward, let forwardURL = webView.backForwardList.forwardItem?.url else {
                throw Failure("没有可前进的下一页")
            }
            operation = .forward(try PublicWebRequest(forwardURL.absoluteString).url)

        case "browser_reload":
            let rawCurrent = webView.url ?? lastRequestedURL
            guard let rawCurrent else { throw Failure("当前标签页尚未打开网页") }
            operation = .reload(try PublicWebRequest(rawCurrent.absoluteString).url, useReload: webView.url != nil)

        default:
            throw Failure("不支持的浏览器导航操作：\(name)")
        }

        try Task.checkCancellation()
        guard !isShutDown else { throw Failure("浏览器已关闭") }

        let targetURL = operation.targetURL
        let allowImmediateSettle = operation.allowImmediateSettle
        let token = UUID()
        let cancelFlag = NavigationCancelFlag()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if cancelFlag.isCancelled || Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if isShutDown {
                    continuation.resume(throwing: Failure("浏览器已关闭"))
                    return
                }

                beginFreshNavigation(targetURL: targetURL, supersededMessage: "已被新的导航请求替代")
                let nav: WKNavigation?
                switch operation {
                case .open(let destination):
                    nav = webView.load(URLRequest(url: destination))
                case .back:
                    nav = webView.goBack()
                case .forward:
                    nav = webView.goForward()
                case .reload(let destination, let useReload):
                    nav = useReload ? webView.reload() : webView.load(URLRequest(url: destination))
                }
                activeMainNavigation = nav

                if cancelFlag.isCancelled || Task.isCancelled {
                    if webView.isLoading { webView.stopLoading() }
                    continuation.resume(throwing: CancellationError())
                    return
                }

                if nav == nil && !webView.isLoading {
                    if allowImmediateSettle, webView.url == targetURL {
                        continuation.resume()
                        return
                    }
                    if let reason = blockedReason {
                        continuation.resume(throwing: Failure(reason))
                        return
                    }
                }

                let timeoutTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: Self.navigationTimeoutSeconds * 1_000_000_000)
                    } catch {
                        return
                    }
                    self?.timeoutWaiter(token: token)
                }

                pendingWaiter = NavigationWaiter(
                    token: token,
                    targetURL: targetURL,
                    navigation: nav,
                    awaitingFollowUp: false,
                    timeoutTask: timeoutTask,
                    completion: { result in
                        continuation.resume(with: result)
                    }
                )

                if nav == nil {
                    scheduleFollowUpCheck(token: token, delayNanoseconds: 500_000_000, succeedIfSettledOnTarget: allowImmediateSettle)
                }
            }
        } onCancel: {
            cancelFlag.cancel()
            Task { @MainActor [weak self] in
                self?.cancelWaiter(token: token, stopLoading: true)
            }
        }
    }

    func goBack() {
        guard !isShutDown else { return }
        if showHomePage, currentURL != nil {
            errorMessage = nil
            canRetry = false
            showHomePage = false
            return
        }
        guard webView.canGoBack, let backURL = webView.backForwardList.backItem?.url else { return }
        do {
            let request = try PublicWebRequest(backURL.absoluteString)
            beginFreshNavigation(targetURL: request.url, supersededMessage: "已被新的导航请求替代")
            activeMainNavigation = webView.goBack()
        } catch {
            recordNotice("已阻止返回不安全地址：" + error.localizedDescription)
        }
    }

    func goForward() {
        guard !isShutDown, webView.canGoForward, let forwardURL = webView.backForwardList.forwardItem?.url else { return }
        do {
            let request = try PublicWebRequest(forwardURL.absoluteString)
            beginFreshNavigation(targetURL: request.url, supersededMessage: "已被新的导航请求替代")
            activeMainNavigation = webView.goForward()
        } catch {
            recordNotice("已阻止前进至不安全地址：" + error.localizedDescription)
        }
    }

    func reloadOrRetry() {
        guard !isShutDown else { return }
        let candidate = webView.url ?? lastRequestedURL
        guard let candidate else { return }
        do {
            let request = try PublicWebRequest(candidate.absoluteString)
            let shouldReload = webView.url != nil && !showHomePage
            beginFreshNavigation(targetURL: request.url, supersededMessage: "已被新的导航请求替代")
            activeMainNavigation = shouldReload ? webView.reload() : webView.load(URLRequest(url: request.url))
        } catch {
            reportInputError(error.localizedDescription)
        }
    }

    func stopLoading() {
        guard !isShutDown else { return }
        stoppedByUser = true
        followUpCheckTask?.cancel()
        followUpCheckTask = nil
        webView.stopLoading()
        isLoading = false
        resolveWaiter(with: .failure(Failure("网页加载已停止")))
    }

    func showHome() {
        guard !isShutDown else { return }
        if webView.isLoading {
            stopLoading()
        } else {
            resolveWaiter(with: .failure(Failure("已切换至新标签页")))
        }
        errorMessage = nil
        noticeMessage = nil
        canRetry = false
        showHomePage = true
    }

    func reportInputError(_ message: String) {
        errorMessage = message
        canRetry = false
    }

    func dismissError() {
        errorMessage = nil
        canRetry = false
    }

    func dismissNotice() {
        noticeMessage = nil
    }

    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        followUpCheckTask?.cancel()
        followUpCheckTask = nil
        resolveWaiter(with: .failure(Failure("浏览器已关闭")))
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        delegateProxy.owner = nil
        onOpenNewTab = nil
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.stopLoading()
        activeMainNavigation = nil
        isLoading = false
        estimatedProgress = 0
        canGoBack = false
        canGoForward = false
        errorMessage = nil
        noticeMessage = nil
        canRetry = false
    }

    private func beginFreshNavigation(targetURL: URL, supersededMessage: String) {
        followUpCheckTask?.cancel()
        followUpCheckTask = nil
        resolveWaiter(with: .failure(Failure(supersededMessage)))
        if webView.isLoading {
            webView.stopLoading()
        }
        blockedReason = nil
        stoppedByUser = false
        errorMessage = nil
        noticeMessage = nil
        canRetry = false
        showHomePage = false
        lastRequestedURL = targetURL
        estimatedProgress = 0.08
    }

    private func resolveWaiter(with result: Result<Void, Error>, matching token: UUID? = nil) {
        guard let waiter = pendingWaiter else { return }
        if let token, waiter.token != token { return }
        pendingWaiter = nil
        followUpCheckTask?.cancel()
        followUpCheckTask = nil
        waiter.timeoutTask.cancel()
        waiter.completion(result)
    }

    private func cancelWaiter(token: UUID, stopLoading: Bool) {
        guard pendingWaiter?.token == token else { return }
        if stopLoading && !isShutDown {
            stoppedByUser = true
            webView.stopLoading()
            isLoading = false
        }
        resolveWaiter(with: .failure(CancellationError()), matching: token)
    }

    private func timeoutWaiter(token: UUID) {
        guard pendingWaiter?.token == token else { return }
        if !isShutDown {
            webView.stopLoading()
            isLoading = false
        }
        let message = "网页加载超时（\(Self.navigationTimeoutSeconds) 秒）"
        errorMessage = message
        canRetry = lastRequestedURL.map(BrowserAddressInput.isValidPublicHTTPS) ?? false
        resolveWaiter(with: .failure(Failure(message)), matching: token)
    }

    private func scheduleFollowUpCheck(token: UUID, delayNanoseconds: UInt64, succeedIfSettledOnTarget: Bool) {
        followUpCheckTask?.cancel()
        followUpCheckTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: delayNanoseconds)
            } catch {
                return
            }
            guard let self, let waiter = self.pendingWaiter, waiter.token == token else { return }
            guard !self.webView.isLoading else { return }
            if succeedIfSettledOnTarget, let target = waiter.targetURL, self.webView.url == target {
                self.resolveWaiter(with: .success(()), matching: token)
            } else if let reason = self.blockedReason {
                self.resolveWaiter(with: .failure(Failure(reason)), matching: token)
            } else if self.stoppedByUser {
                self.resolveWaiter(with: .failure(Failure("网页加载已停止")), matching: token)
            } else {
                self.resolveWaiter(with: .failure(Failure("网页加载已取消")), matching: token)
            }
        }
    }

    func recordNotice(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        noticeMessage = String(trimmed.prefix(120))
    }

    private func handleBlockedMainNavigation(_ reason: String) {
        blockedReason = reason
        errorMessage = reason
        canRetry = false
        if pendingWaiter != nil {
            resolveWaiter(with: .failure(Failure(reason)))
        }
    }

    private func handlePopupURL(_ rawURL: URL?, shouldDownload: Bool) {
        if shouldDownload {
            recordNotice("已阻止新窗口下载")
            return
        }
        guard let rawURL else {
            recordNotice("已阻止未提供地址的新窗口")
            return
        }
        do {
            let request = try PublicWebRequest(rawURL.absoluteString)
            let target = request.url
            Task { @MainActor [weak self] in
                guard let self, !self.isShutDown else { return }
                self.onOpenNewTab?(target)
            }
        } catch {
            recordNotice("已阻止不安全的新窗口：" + error.localizedDescription)
        }
    }

    // MARK: - Delegate Handlers (MainActor)

    private func decideAction(_ action: WKNavigationAction) -> WKNavigationActionPolicy {
        guard !isShutDown else { return .cancel }

        let targetFrame = action.targetFrame
        let isMainFrame = targetFrame?.isMainFrame == true
        let isNewWindow = targetFrame == nil

        if action.shouldPerformDownload {
            if isMainFrame || isNewWindow {
                recordNotice("已阻止文件下载，内置浏览器仅支持浏览网页")
            }
            if isMainFrame {
                blockedReason = "已阻止文件下载"
                resolveWaiter(with: .failure(Failure("已阻止文件下载")))
            }
            return .cancel
        }

        if isNewWindow {
            handlePopupURL(action.request.url, shouldDownload: false)
            return .cancel
        }

        guard let targetURL = action.request.url else {
            if isMainFrame {
                handleBlockedMainNavigation("已阻止无效的网页地址")
            }
            return .cancel
        }

        if !isMainFrame {
            let scheme = targetURL.scheme?.lowercased() ?? ""
            if targetURL.absoluteString == "about:blank" || targetURL.absoluteString == "about:srcdoc" {
                return .allow
            }
            if scheme != "https" || !BrowserAddressInput.isValidPublicHTTPS(targetURL) {
                return .cancel
            }
            return .allow
        }

        do {
            let request = try PublicWebRequest(targetURL.absoluteString)
            blockedReason = nil
            lastRequestedURL = request.url
            showHomePage = false
            return .allow
        } catch {
            let reason = "已阻止跳转：" + error.localizedDescription
            if currentURL != nil && !isLoading && pendingWaiter == nil {
                recordNotice(reason)
            } else {
                handleBlockedMainNavigation(reason)
            }
            return .cancel
        }
    }

    private func decideResponse(_ response: WKNavigationResponse) -> WKNavigationResponsePolicy {
        guard !isShutDown else { return .cancel }
        guard response.isForMainFrame else { return .allow }

        if let url = response.response.url, !BrowserAddressInput.isValidPublicHTTPS(url) {
            handleBlockedMainNavigation("已阻止非公开 HTTPS 响应")
            return .cancel
        }
        if let http = response.response as? HTTPURLResponse,
           let disposition = http.value(forHTTPHeaderField: "Content-Disposition")?.trimmingCharacters(in: .whitespaces).lowercased(),
           disposition.hasPrefix("attachment") {
            handleBlockedMainNavigation("已阻止文件下载，内置浏览器仅支持浏览网页")
            return .cancel
        }
        if !response.canShowMIMEType {
            handleBlockedMainNavigation("已阻止下载或不支持的网页内容类型")
            return .cancel
        }
        if let http = response.response as? HTTPURLResponse {
            if (300..<400).contains(http.statusCode) {
                return .allow
            }
            if http.statusCode >= 400 {
                let message = "网页加载失败 · HTTP \(http.statusCode)"
                blockedReason = message
                errorMessage = message
                canRetry = lastRequestedURL.map(BrowserAddressInput.isValidPublicHTTPS) ?? false
                resolveWaiter(with: .failure(Failure(message)))
                return .cancel
            }
        }
        return .allow
    }

    private func didStart(_ navigation: WKNavigation!) {
        guard !isShutDown else { return }
        activeMainNavigation = navigation
        isLoading = true
        if var waiter = pendingWaiter, waiter.navigation == nil || waiter.awaitingFollowUp {
            waiter.navigation = navigation
            waiter.awaitingFollowUp = false
            pendingWaiter = waiter
            followUpCheckTask?.cancel()
            followUpCheckTask = nil
        }
    }

    private func didRedirect(_ navigation: WKNavigation!) {
        guard !isShutDown else { return }
        if let current = webView.url, !BrowserAddressInput.isValidPublicHTTPS(current) {
            webView.stopLoading()
            isLoading = false
            handleBlockedMainNavigation("已阻止跳转至非公开 HTTPS 地址")
        }
    }

    private func didCommit(_ navigation: WKNavigation!) {
        guard !isShutDown else { return }
        if let current = webView.url, BrowserAddressInput.isValidPublicHTTPS(current) {
            currentURL = current
            lastRequestedURL = current
            showHomePage = false
            injectComponentUserscripts(for: current, runAt: .documentStart)
        }
    }

    private func didFinish(_ navigation: WKNavigation!) {
        guard !isShutDown else { return }
        isLoading = false
        estimatedProgress = 1.0
        errorMessage = nil
        canRetry = false
        blockedReason = nil
        stoppedByUser = false
        if let current = webView.url, BrowserAddressInput.isValidPublicHTTPS(current) {
            currentURL = current
            lastRequestedURL = current
            showHomePage = false
            injectComponentUserscripts(for: current, runAt: .documentEnd)
        }
        if let waiter = pendingWaiter, waiter.navigation == nil || waiter.navigation === navigation {
            resolveWaiter(with: .success(()), matching: waiter.token)
        }
    }

    private func injectComponentUserscripts(for url: URL, runAt: ComponentWorkspaceBridge.ResolvedBrowserUserscript.RunAt) {
        guard !isShutDown, let page = try? BrowserCommands.validatePageURL(url.absoluteString) else {
            return
        }
        let scripts = ComponentWorkspaceBridge.browserUserscripts(
            matching: page.url,
            runAt: runAt,
            projectKey: componentProjectKey,
            botID: componentBotID
        )
        guard !scripts.isEmpty else { return }
        let targetOrigin = page.origin
        let targetPath = page.path
        Task { @MainActor [weak self] in
            guard let self, !self.isShutDown else { return }
            for item in scripts {
                guard !self.isShutDown,
                      let liveURL = self.webView.url,
                      let livePage = try? BrowserCommands.validatePageURL(liveURL.absoluteString),
                      livePage.origin == targetOrigin,
                      livePage.path == targetPath,
                      item.matches(url: livePage.url) else {
                    break
                }
                await BrowserDOM.runComponentUserscript(
                    item.script,
                    expectedOrigin: livePage.origin,
                    expectedPath: livePage.path,
                    in: self.webView
                )
            }
        }
    }

    private func didFail(_ navigation: WKNavigation!, error: Error) {
        guard !isShutDown else { return }
        let nsError = error as NSError
        let matchesWaiter = pendingWaiter.map { $0.navigation == nil || $0.navigation === navigation } ?? false

        if nsError.code == NSURLErrorCancelled || (nsError.domain == "WebKitErrorDomain" && nsError.code == 102) {
            if let reason = blockedReason {
                isLoading = false
                if matchesWaiter {
                    resolveWaiter(with: .failure(Failure(reason)))
                }
                return
            }
            if stoppedByUser {
                isLoading = false
                if matchesWaiter {
                    resolveWaiter(with: .failure(Failure("网页加载已停止")))
                }
                return
            }
            if matchesWaiter, var waiter = pendingWaiter {
                if webView.isLoading {
                    waiter.awaitingFollowUp = true
                    pendingWaiter = waiter
                    scheduleFollowUpCheck(token: waiter.token, delayNanoseconds: 250_000_000, succeedIfSettledOnTarget: false)
                } else {
                    isLoading = false
                    resolveWaiter(with: .failure(Failure("网页加载已取消")), matching: waiter.token)
                }
            }
            return
        }

        isLoading = false
        let message = "网页加载失败：" + error.localizedDescription
        errorMessage = message
        canRetry = lastRequestedURL.map(BrowserAddressInput.isValidPublicHTTPS) ?? false
        if matchesWaiter {
            resolveWaiter(with: .failure(Failure(message)))
        }
    }

    private func didTerminateRenderer() {
        guard !isShutDown else { return }
        isLoading = false
        let message = "网页渲染异常退出，请点击刷新重试"
        errorMessage = message
        canRetry = lastRequestedURL.map(BrowserAddressInput.isValidPublicHTTPS) ?? false
        resolveWaiter(with: .failure(Failure(message)))
    }

    // MARK: - Weak-owner Delegate Proxy

    private final class NavigationDelegateProxy: NSObject, WKNavigationDelegate, WKUIDelegate {
        weak var owner: BrowserTab?

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let owner else { decisionHandler(.cancel); return }
            let policy = MainActor.assumeIsolated { owner.decideAction(navigationAction) }
            decisionHandler(policy)
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            guard let owner else { decisionHandler(.cancel); return }
            let policy = MainActor.assumeIsolated { owner.decideResponse(navigationResponse) }
            decisionHandler(policy)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            guard let owner else { return }
            MainActor.assumeIsolated { owner.didStart(navigation) }
        }

        func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
            guard let owner else { return }
            MainActor.assumeIsolated { owner.didRedirect(navigation) }
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            guard let owner else { return }
            MainActor.assumeIsolated { owner.didCommit(navigation) }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let owner else { return }
            MainActor.assumeIsolated { owner.didFinish(navigation) }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            guard let owner else { return }
            MainActor.assumeIsolated { owner.didFail(navigation, error: error) }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            guard let owner else { return }
            MainActor.assumeIsolated { owner.didFail(navigation, error: error) }
        }

        func webView(_ webView: WKWebView,
                     didReceive challenge: URLAuthenticationChallenge,
                     completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
                completionHandler(.performDefaultHandling, nil)
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard let owner else { return }
            MainActor.assumeIsolated { owner.didTerminateRenderer() }
        }

        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let owner {
                MainActor.assumeIsolated {
                    owner.handlePopupURL(navigationAction.request.url, shouldDownload: navigationAction.shouldPerformDownload)
                }
            }
            return nil
        }

        func webView(_ webView: WKWebView,
                     runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping () -> Void) {
            completionHandler()
            guard let owner else { return }
            let preview = String(message.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
            Task { @MainActor [weak owner] in
                owner?.recordNotice(preview.isEmpty ? "已自动关闭网页弹窗" : "已自动关闭网页弹窗：\(preview)")
            }
        }

        func webView(_ webView: WKWebView,
                     runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (Bool) -> Void) {
            completionHandler(false)
            guard let owner else { return }
            Task { @MainActor [weak owner] in
                owner?.recordNotice("已自动取消网页确认框")
            }
        }

        func webView(_ webView: WKWebView,
                     runJavaScriptTextInputPanelWithPrompt prompt: String,
                     defaultText: String?,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (String?) -> Void) {
            completionHandler(nil)
            guard let owner else { return }
            Task { @MainActor [weak owner] in
                owner?.recordNotice("已自动取消网页输入框")
            }
        }

        func webView(_ webView: WKWebView,
                     requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo,
                     type: WKMediaCaptureType,
                     decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            decisionHandler(.deny)
        }

        func webView(_ webView: WKWebView,
                     requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo,
                     decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            decisionHandler(.deny)
        }
    }
}
#endif
