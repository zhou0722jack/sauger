#if canImport(WebKit) && os(iOS)
import Foundation
import WebKit

/// Main-actor entry point for the assistant's real WKWebView browser tools.
/// Navigation delegates to SaugerBrowser.performNavigation, while DOM reads and
/// interactions execute fixed scripts inside BrowserDOM's isolated world.
@MainActor
enum BrowserTools {
    static let names: Set<String> = BrowserCommands.names
    static let guidance: String = BrowserCommands.guidance

    private static var bindings = [ObjectIdentifier: BrowserDOM.Binding]()

    static func specs() -> [Object] {
        BrowserCommands.specs()
    }

    static func run(_ name: String, _ args: Object, browser: SaugerBrowser) async throws -> String {
        try Task.checkCancellation()
        let command = try BrowserCommands.decode(name, args)
        pruneDeadBindings()
        guard !browser.isShutDown else { throw Failure("浏览器已关闭") }
        switch command {
        case .open, .back, .forward, .reload: break
        default:
            guard !browser.activeTab.showHomePage, !browser.webView.isLoading else {
                clearBinding(for:browser)
                throw Failure("请先打开网页并等待加载完成，再用 browser_snapshot 读取。")
            }
        }

        switch command {
        case .open(let url):
            let validated = try BrowserCommands.validatePageURL(url.absoluteString)
            clearBinding(for: browser)
            try await browser.performNavigation("browser_open", url: validated.url)
            try Task.checkCancellation()
            clearBinding(for: browser)
            let webView = browser.webView
            let finalPage = try verifiedPostNavigationPage(webView)
            return try BrowserCommands.formatNavigation(
                action: "browser_open",
                page: finalPage,
                title: webView.title
            )

        case .back:
            let webView = browser.webView
            guard let target = webView.backForwardList.backItem?.url else {
                throw Failure("没有可返回的上一页")
            }
            _ = try BrowserCommands.validatePageURL(target.absoluteString)
            clearBinding(for: browser)
            try await browser.performNavigation("browser_back", url: nil)
            try Task.checkCancellation()
            clearBinding(for: browser)
            let active = browser.webView
            let finalPage = try verifiedPostNavigationPage(active)
            return try BrowserCommands.formatNavigation(
                action: "browser_back",
                page: finalPage,
                title: active.title
            )

        case .forward:
            let webView = browser.webView
            guard let target = webView.backForwardList.forwardItem?.url else {
                throw Failure("没有可前进的下一页")
            }
            _ = try BrowserCommands.validatePageURL(target.absoluteString)
            clearBinding(for: browser)
            try await browser.performNavigation("browser_forward", url: nil)
            try Task.checkCancellation()
            clearBinding(for: browser)
            let active = browser.webView
            let finalPage = try verifiedPostNavigationPage(active)
            return try BrowserCommands.formatNavigation(
                action: "browser_forward",
                page: finalPage,
                title: active.title
            )

        case .reload:
            let webView = browser.webView
            _ = try currentValidatedPage(webView, missingMessage: "当前没有可刷新的网页")
            clearBinding(for: browser)
            try await browser.performNavigation("browser_reload", url: nil)
            try Task.checkCancellation()
            clearBinding(for: browser)
            let active = browser.webView
            let finalPage = try verifiedPostNavigationPage(active)
            return try BrowserCommands.formatNavigation(
                action: "browser_reload",
                page: finalPage,
                title: active.title
            )

        case .snapshot(let offset):
            let webView = browser.webView
            let page = try currentValidatedPage(webView)
            let snapshotID = UUID().uuidString
            let docToken = UUID().uuidString
            clearBinding(for: browser)
            let raw = try await BrowserDOM.snapshot(
                in: webView,
                snapshotID: snapshotID,
                docToken: docToken,
                expectedOrigin: page.origin,
                expectedPath: page.path,
                offset: offset,
                timeout: BrowserCommands.domTimeoutSeconds
            )
            try Task.checkCancellation()
            guard browser.webView === webView else {
                clearBinding(for: browser)
                throw Failure("浏览器标签页已切换，请重新读取 browser_snapshot")
            }
            let currentPage = try currentValidatedPage(webView)
            guard currentPage.origin == page.origin, currentPage.path == page.path else {
                clearBinding(for: browser)
                throw Failure("页面地址已变化，请重新读取 browser_snapshot")
            }
            let output = try BrowserCommands.formatSnapshot(raw, page: currentPage, offset: offset)
            let issuedRefs = Set(raw.elements.map(\.ref).filter { (1...BrowserCommands.maxElements).contains($0) })
            bindings[ObjectIdentifier(browser)] = BrowserDOM.Binding(
                browser: browser,
                webView: webView,
                tabID: ObjectIdentifier(webView),
                snapshotID: snapshotID,
                docToken: docToken,
                origin: currentPage.origin,
                path: currentPage.path,
                issuedRefs: issuedRefs
            )
            return output

        case .click(let ref):
            let webView = browser.webView
            let binding = try validatedBinding(for: browser, webView: webView, ref: ref)
            let outcome = try await BrowserDOM.click(
                in: webView,
                binding: binding,
                ref: ref,
                timeout: BrowserCommands.domTimeoutSeconds
            )
            try Task.checkCancellation()
            return try finishInteraction(
                action: "browser_click",
                browser: browser,
                webView: webView,
                binding: binding,
                navigated: outcome.navigated,
                extra: ["ref": ref]
            )

        case .type(let ref, let text):
            let webView = browser.webView
            let binding = try validatedBinding(for: browser, webView: webView, ref: ref)
            let outcome = try await BrowserDOM.type(
                in: webView,
                binding: binding,
                ref: ref,
                text: text,
                timeout: BrowserCommands.domTimeoutSeconds
            )
            try Task.checkCancellation()
            return try finishInteraction(
                action: "browser_type",
                browser: browser,
                webView: webView,
                binding: binding,
                navigated: outcome.navigated,
                extra: ["ref": ref, "length": text.count]
            )

        case .select(let ref, let value):
            let webView = browser.webView
            let binding = try validatedBinding(for: browser, webView: webView, ref: ref)
            let outcome = try await BrowserDOM.select(
                in: webView,
                binding: binding,
                ref: ref,
                value: value,
                timeout: BrowserCommands.domTimeoutSeconds
            )
            try Task.checkCancellation()
            return try finishInteraction(
                action: "browser_select",
                browser: browser,
                webView: webView,
                binding: binding,
                navigated: outcome.navigated,
                extra: ["ref": ref]
            )

        case .press(let ref, let key):
            let webView = browser.webView
            let binding = try validatedBinding(for: browser, webView: webView, ref: ref)
            let outcome = try await BrowserDOM.press(
                in: webView,
                binding: binding,
                ref: ref,
                key: key,
                timeout: BrowserCommands.domTimeoutSeconds
            )
            try Task.checkCancellation()
            return try finishInteraction(
                action: "browser_press",
                browser: browser,
                webView: webView,
                binding: binding,
                navigated: outcome.navigated,
                extra: ["ref": ref, "key": key]
            )

        case .scroll(let delta):
            let webView = browser.webView
            let page = try currentValidatedPage(webView)
            if let existing = bindings[ObjectIdentifier(browser)],
               existing.browser !== browser ||
               existing.webView !== webView ||
               existing.tabID != ObjectIdentifier(webView) ||
               existing.origin != page.origin ||
               existing.path != page.path {
                clearBinding(for: browser)
            }
            let outcome = try await BrowserDOM.scroll(
                in: webView,
                expectedOrigin: page.origin,
                expectedPath: page.path,
                delta: delta,
                timeout: BrowserCommands.domTimeoutSeconds
            )
            try Task.checkCancellation()
            guard browser.webView === webView else {
                clearBinding(for: browser)
                throw Failure("浏览器标签页已切换，请重新读取 browser_snapshot")
            }
            let currentPage = try? currentValidatedPage(webView)
            if outcome.invalidated || currentPage?.origin != page.origin || currentPage?.path != page.path {
                clearBinding(for: browser)
            }
            var extra: Object = [
                "delta": delta,
                "scroll": [
                    "y": outcome.scrollY,
                    "max_y": outcome.maxScrollY,
                    "viewport_height": outcome.viewportHeight
                ] as Object
            ]
            if outcome.invalidated {
                extra["snapshot_invalidated"] = true
            }
            return try BrowserCommands.formatAction("browser_scroll", page: currentPage, extra: extra)
        }
    }

    private static func currentValidatedPage(
        _ webView: WKWebView,
        missingMessage: String = "当前没有可访问的公开 HTTPS 页面"
    ) throws -> BrowserCommands.ValidatedPage {
        guard let url = webView.url else {
            throw Failure(missingMessage)
        }
        return try BrowserCommands.validatePageURL(url.absoluteString)
    }

    private static func verifiedPostNavigationPage(_ webView: WKWebView) throws -> BrowserCommands.ValidatedPage {
        guard let url = webView.url else {
            throw Failure("页面未加载有效的公开 HTTPS 地址")
        }
        do {
            return try BrowserCommands.validatePageURL(url.absoluteString)
        } catch {
            webView.stopLoading()
            throw Failure("页面跳转到非公开 HTTPS 地址，已停止访问")
        }
    }

    private static func validatedBinding(
        for browser: SaugerBrowser,
        webView: WKWebView,
        ref: Int
    ) throws -> BrowserDOM.Binding {
        let page = try currentValidatedPage(webView)
        guard let binding = bindings[ObjectIdentifier(browser)],
              binding.browser === browser,
              binding.webView === webView,
              binding.tabID == ObjectIdentifier(webView),
              binding.origin == page.origin,
              binding.path == page.path else {
            clearBinding(for: browser)
            throw Failure("页面或标签页已变化，请先重新读取 browser_snapshot")
        }
        guard binding.issuedRefs.contains(ref) else {
            throw Failure("元素编号不在当前快照中，请重新读取 browser_snapshot")
        }
        return binding
    }

    private static func finishInteraction(
        action: String,
        browser: SaugerBrowser,
        webView: WKWebView,
        binding: BrowserDOM.Binding,
        navigated: Bool,
        extra: Object
    ) throws -> String {
        guard browser.webView === webView else {
            clearBinding(for: browser)
            var payload = extra
            payload["tab_changed"] = true
            payload["snapshot_invalidated"] = true
            return try BrowserCommands.formatAction(action, page: nil, extra: payload)
        }
        let currentPage = try? currentValidatedPage(webView)
        let changed = navigated ||
            currentPage == nil ||
            currentPage?.origin != binding.origin ||
            currentPage?.path != binding.path
        var payload = extra
        if changed {
            clearBinding(for: browser)
            payload["navigated"] = true
            payload["snapshot_invalidated"] = true
        }
        if currentPage == nil {
            payload["page_warning"] = "页面地址已变化或不再是公开 HTTPS 页面"
        }
        return try BrowserCommands.formatAction(action, page: currentPage, extra: payload)
    }

    private static func clearBinding(for browser: SaugerBrowser) {
        bindings.removeValue(forKey: ObjectIdentifier(browser))
    }

    private static func pruneDeadBindings() {
        bindings = bindings.filter { $0.value.browser != nil && $0.value.webView != nil }
    }
}
#endif
