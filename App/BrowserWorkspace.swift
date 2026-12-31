#if canImport(WebKit) && os(iOS)
import SwiftUI
import UIKit
import WebKit

@MainActor
final class SaugerBrowser: ObservableObject {
    static let maxTabs = 8

    @Published private(set) var tabs: [BrowserTab] = []
    @Published private(set) var activeTabID: UUID
    @Published var searchEngine: BrowserSearchEngine = .bing
    @Published private(set) var isShutDown = false

    private let dataStore = WKWebsiteDataStore.nonPersistent()
    private var retiredTab: BrowserTab?
    private(set) var componentProjectKey: String?
    private(set) var componentBotID: String?

    func configureComponentScope(projectKey: String?, botID: String?) {
        componentProjectKey = projectKey
        componentBotID = botID
        for tab in tabs {
            tab.componentProjectKey = projectKey
            tab.componentBotID = botID
        }
    }

    init() {
        let placeholder = UUID()
        self.activeTabID = placeholder
        let first = makeTab()
        self.tabs = [first]
        self.activeTabID = first.id
    }

    var activeTab: BrowserTab {
        if let current = tabs.first(where: { $0.id == activeTabID }) {
            return current
        }
        if let first = tabs.first {
            activeTabID = first.id
            return first
        }
        if let retiredTab {
            return retiredTab
        }
        let fallback = makeTab()
        if isShutDown {
            fallback.shutdown()
            retiredTab = fallback
        } else {
            tabs = [fallback]
            activeTabID = fallback.id
        }
        return fallback
    }

    var webView: WKWebView {
        activeTab.webView
    }

    func navigate(_ url: URL) throws {
        guard !isShutDown else { throw Failure("浏览器已关闭") }
        try activeTab.navigate(url)
    }

    func performNavigation(_ name: String, url: URL?) async throws {
        guard !isShutDown else { throw Failure("浏览器已关闭") }
        let tab = activeTab
        try await tab.performNavigation(name, url: url)
        try Task.checkCancellation()
        guard !isShutDown, activeTabID == tab.id else {
            throw Failure("浏览器已关闭或标签页已切换，请重新读取页面。")
        }
    }

    @discardableResult
    func openNewTab(url: URL? = nil, select: Bool = true) -> BrowserTab {
        guard !isShutDown else { return activeTab }
        let target: BrowserTab
        let reusedActive: Bool
        if tabs.count < Self.maxTabs {
            let created = makeTab()
            tabs.append(created)
            target = created
            reusedActive = false
        } else {
            target = activeTab
            reusedActive = true
        }
        if select {
            activeTabID = target.id
        }
        if let url {
            do {
                try target.navigate(url)
                if reusedActive {
                    target.recordNotice("已达 \(Self.maxTabs) 个标签页上限，已在当前标签页打开")
                }
            } catch {
                target.reportInputError(error.localizedDescription)
            }
        } else if reusedActive {
            target.recordNotice("已达 \(Self.maxTabs) 个标签页上限")
        }
        return target
    }

    func selectTab(_ id: UUID) {
        guard !isShutDown, tabs.contains(where: { $0.id == id }) else { return }
        activeTabID = id
    }

    func closeTab(_ id: UUID) {
        guard !isShutDown, let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let removed = tabs.remove(at: index)
        removed.shutdown()
        if tabs.isEmpty {
            let replacement = makeTab()
            tabs = [replacement]
            activeTabID = replacement.id
        } else if activeTabID == id {
            let nextIndex = min(index, tabs.count - 1)
            activeTabID = tabs[nextIndex].id
        }
    }

    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        let active = tabs.first(where: { $0.id == activeTabID }) ?? tabs.first
        for tab in tabs {
            tab.shutdown()
        }
        retiredTab = active
        tabs.removeAll()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        dataStore.removeData(ofTypes: types, modifiedSince: .distantPast) {}
    }

    private func makeTab() -> BrowserTab {
        let tab = BrowserTab(dataStore: dataStore) { [weak self] url in
            guard let self, !self.isShutDown else { return }
            self.openNewTab(url: url, select: true)
        }
        tab.componentProjectKey = componentProjectKey
        tab.componentBotID = componentBotID
        return tab
    }
}

struct BrowserWorkspace: View {
    @ObservedObject var browser: SaugerBrowser
    let close: () -> Void

    init(browser: SaugerBrowser, close: @escaping () -> Void) {
        self.browser = browser
        self.close = close
    }

    var body: some View {
        Group {
            if browser.isShutDown {
                VStack(spacing: 12) {
                    Image(systemName: "globe")
                        .font(.system(size: 28))
                        .foregroundStyle(muted)
                    Text("浏览器已关闭")
                        .font(.subheadline.weight(.medium))
                    Button("隐藏面板", action: close)
                        .font(.subheadline)
                        .foregroundStyle(mint)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                BrowserWorkspaceContent(browser: browser, tab: browser.activeTab, close: close)
            }
        }
        .background(Color.white)
    }
}

private struct BrowserWorkspaceContent: View {
    @ObservedObject var browser: SaugerBrowser
    @ObservedObject var tab: BrowserTab
    let close: () -> Void

    @State private var addressText = ""
    @State private var showTabSwitcher = false
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            BrowserTopBar(
                tab: tab,
                tabCount: browser.tabs.count,
                addressText: $addressText,
                addressFocused: $addressFocused,
                showingTabs: showTabSwitcher,
                close: close,
                submit: { submitAddress(on: tab) },
                toggleTabs: {
                    addressFocused = false
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showTabSwitcher.toggle()
                    }
                }
            )

            BrowserProgressLine(tab: tab)

            if !tab.showHomePage {
                BrowserAINoticeStrip()
            }

            if browser.tabs.count > 1 && !showTabSwitcher {
                BrowserTabStrip(
                    tabs: browser.tabs,
                    activeTabID: browser.activeTabID,
                    canAdd: browser.tabs.count < SaugerBrowser.maxTabs,
                    select: { id in
                        addressFocused = false
                        browser.selectTab(id)
                    },
                    closeTab: { browser.closeTab($0) },
                    addTab: {
                        addressFocused = false
                        browser.openNewTab()
                    }
                )
            }

            ZStack {
                BrowserTabBody(
                    browser: browser,
                    tab: tab,
                    dismissKeyboard: { addressFocused = false }
                )

                if showTabSwitcher {
                    BrowserTabSwitcherOverlay(
                        browser: browser,
                        dismiss: {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                showTabSwitcher = false
                            }
                        }
                    )
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            BrowserBottomBar(
                tab: tab,
                canAddTab: browser.tabs.count < SaugerBrowser.maxTabs,
                addTab: {
                    addressFocused = false
                    showTabSwitcher = false
                    browser.openNewTab()
                },
                onHome: {
                    addressFocused = false
                    showTabSwitcher = false
                    tab.showHome()
                }
            )
        }
        .onAppear { syncAddress(from: tab) }
        .onChange(of: browser.activeTabID) { _, _ in
            addressFocused = false
            syncAddress(from: browser.activeTab)
        }
        .onChange(of: tab.currentURL) { _, _ in
            if !addressFocused { syncAddress(from: tab) }
        }
        .onChange(of: tab.lastRequestedURL) { _, _ in
            if !addressFocused { syncAddress(from: tab) }
        }
        .onChange(of: tab.showHomePage) { _, _ in
            if !addressFocused { syncAddress(from: tab) }
        }
        .onChange(of: addressFocused) { _, focused in
            if focused {
                let active = browser.activeTab
                addressText = active.showHomePage ? "" : (active.currentURL?.absoluteString ?? active.lastRequestedURL?.absoluteString ?? "")
            } else {
                syncAddress(from: browser.activeTab)
            }
        }
    }

    private func syncAddress(from tab: BrowserTab) {
        addressText = tab.displayAddress
    }

    private func submitAddress(on tab: BrowserTab) {
        let input = addressText
        addressFocused = false
        showTabSwitcher = false
        do {
            guard let destination = try BrowserAddressInput.resolve(input, engine: browser.searchEngine) else {
                syncAddress(from: tab)
                return
            }
            try tab.navigate(destination)
            addressText = BrowserAddressInput.displayHost(for: destination)
        } catch {
            tab.reportInputError(error.localizedDescription)
        }
    }
}

private struct BrowserTopBar: View {
    @ObservedObject var tab: BrowserTab
    let tabCount: Int
    @Binding var addressText: String
    var addressFocused: FocusState<Bool>.Binding
    let showingTabs: Bool
    let close: () -> Void
    let submit: () -> Void
    let toggleTabs: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color(white: 0.14))
                    .frame(width: 30, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("browser-hide")
            .accessibilityLabel("隐藏浏览器")
            .accessibilityHint("保留所有标签页并隐藏浏览器面板")

            HStack(spacing: 5) {
                leadingIcon
                TextField("搜索或输入 HTTPS 网址", text: $addressText)
                    .font(.system(size: 13.5))
                    .foregroundStyle(Color.primary)
                    .keyboardType(.webSearch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused(addressFocused)
                    .onSubmit(submit)
                    .accessibilityIdentifier("browser-address")
                    .accessibilityLabel("地址或搜索栏")

                if addressFocused.wrappedValue && !addressText.isEmpty {
                    Button {
                        addressText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(muted)
                            .frame(width: 24, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空输入")
                }
            }
            .padding(.leading, 9)
            .padding(.trailing, 5)
            .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34)
            .background(surface, in: Capsule())
            .overlay(
                Capsule().stroke(
                    addressFocused.wrappedValue ? mint.opacity(0.6) : Color.black.opacity(0.06),
                    lineWidth: addressFocused.wrappedValue ? 1.2 : 0.8
                )
            )

            if addressFocused.wrappedValue {
                Button("取消") {
                    addressFocused.wrappedValue = false
                }
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(mint)
                .buttonStyle(.plain)
                .fixedSize()
                .frame(height: 34)
            } else {
                Button(action: toggleTabs) {
                    Text("\(tabCount)")
                        .font(.system(size: 11, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(showingTabs ? mint : Color(white: 0.14))
                        .padding(.horizontal, 4)
                        .frame(minWidth: 20, minHeight: 20)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(showingTabs ? mint : Color(white: 0.14), lineWidth: 1.6)
                        )
                        .frame(width: 32, height: 34)
                        .background(showingTabs ? mint.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 9))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("browser-tabs-button")
                .accessibilityLabel("标签页，共 \(tabCount) 个")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 46)
        .background(Color.white)
    }

    @ViewBuilder private var leadingIcon: some View {
        if tab.errorMessage != nil && !tab.showHomePage {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
        } else if !tab.showHomePage && tab.displayAddress != "" {
            Image(systemName: "lock.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(mint)
        } else {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5))
                .foregroundStyle(muted)
        }
    }
}

private struct BrowserProgressLine: View {
    @ObservedObject var tab: BrowserTab

    var body: some View {
        ZStack(alignment: .leading) {
            Rectangle()
                .fill(Color.black.opacity(0.08))
                .frame(height: tab.isLoading ? 2 : 0.5)
            if tab.isLoading {
                GeometryReader { proxy in
                    Rectangle()
                        .fill(mint)
                        .frame(width: proxy.size.width * max(0.06, min(1.0, tab.estimatedProgress)), height: 2)
                        .animation(.easeOut(duration: 0.16), value: tab.estimatedProgress)
                }
                .frame(height: 2)
            }
        }
        .frame(height: tab.isLoading ? 2 : 0.5)
        .accessibilityHidden(true)
    }
}

private struct BrowserAINoticeStrip: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: 9.5))
                .foregroundStyle(mint)
            Text("AI 可访问当前页并将可见信息发给模型 · 无痕隔离")
                .font(.system(size: 10.5))
                .foregroundStyle(muted)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22)
        .background(Color(white: 0.975))
        .overlay(alignment: .bottom) { Divider().opacity(0.6) }
        .accessibilityIdentifier("browser-ai-notice")
    }
}

private struct BrowserTabStrip: View {
    let tabs: [BrowserTab]
    let activeTabID: UUID
    let canAdd: Bool
    let select: (UUID) -> Void
    let closeTab: (UUID) -> Void
    let addTab: () -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(tabs) { tab in
                        BrowserTabChip(
                            tab: tab,
                            active: tab.id == activeTabID,
                            select: { select(tab.id) },
                            close: { closeTab(tab.id) }
                        )
                        .id(tab.id)
                    }
                    if canAdd {
                        Button(action: addTab) {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(muted)
                                .frame(width: 26, height: 24)
                                .background(surface, in: RoundedRectangle(cornerRadius: 7))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("新建标签页")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
            .background(Color.white)
            .overlay(alignment: .bottom) { Divider().opacity(0.7) }
            .onChange(of: activeTabID) { _, id in
                withAnimation(.easeInOut(duration: 0.16)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
        }
    }
}

private struct BrowserTabChip: View {
    @ObservedObject var tab: BrowserTab
    let active: Bool
    let select: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 3) {
            Button(action: select) {
                HStack(spacing: 4) {
                    if tab.isLoading {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.65)
                            .frame(width: 11, height: 11)
                    } else {
                        Image(systemName: tab.showHomePage ? "house" : "globe")
                            .font(.system(size: 10))
                            .foregroundStyle(active ? mint : muted)
                    }
                    Text(verbatim: tab.displayTitle)
                        .font(.system(size: 11.5, weight: active ? .semibold : .regular))
                        .foregroundStyle(active ? Color.primary : muted)
                        .lineLimit(1)
                        .frame(maxWidth: 110, alignment: .leading)
                }
                .padding(.leading, 8)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(muted)
                    .frame(width: 20, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭标签页 \(tab.displayTitle)")
        }
        .background(active ? Color(white: 0.90) : surface, in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(active ? Color.black.opacity(0.08) : .clear, lineWidth: 0.7)
        )
    }
}

private struct BrowserTabBody: View {
    @ObservedObject var browser: SaugerBrowser
    @ObservedObject var tab: BrowserTab
    let dismissKeyboard: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let notice = tab.noticeMessage {
                BrowserNoticeBanner(text: notice) { tab.dismissNotice() }
            }

            if tab.showHomePage {
                if let error = tab.errorMessage {
                    BrowserInlineErrorBanner(
                        message: error,
                        canRetry: tab.canRetry,
                        retry: { tab.reloadOrRetry() },
                        dismiss: { tab.dismissError() }
                    )
                }
                BrowserHomeView(browser: browser, tab: tab, dismissKeyboard: dismissKeyboard)
            } else if tab.currentURL == nil && tab.errorMessage != nil && !tab.isLoading {
                BrowserFullErrorView(
                    message: tab.errorMessage ?? "网页加载失败",
                    canRetry: tab.canRetry,
                    retry: { tab.reloadOrRetry() },
                    home: { tab.showHome() }
                )
            } else {
                if let error = tab.errorMessage {
                    BrowserInlineErrorBanner(
                        message: error,
                        canRetry: tab.canRetry,
                        retry: { tab.reloadOrRetry() },
                        dismiss: { tab.dismissError() }
                    )
                }
                BrowserWebContainer(tab: tab)
                    .accessibilityIdentifier("browser-webview")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct BrowserNoticeBanner: View {
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(muted)
            Text(verbatim: text)
                .font(.system(size: 11.5))
                .foregroundStyle(Color(white: 0.20))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(muted)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(white: 0.955))
        .overlay(alignment: .bottom) { Divider().opacity(0.7) }
    }
}

private struct BrowserInlineErrorBanner: View {
    let message: String
    let canRetry: Bool
    let retry: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.orange)
            Text(verbatim: message)
                .font(.system(size: 11.5))
                .foregroundStyle(Color(white: 0.16))
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            if canRetry {
                Button("重试", action: retry)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(mint)
                    .buttonStyle(.plain)
                    .fixedSize()
            }
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(muted)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭错误提示")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(red: 1.0, green: 0.965, blue: 0.92))
        .overlay(alignment: .bottom) { Divider().opacity(0.7) }
        .accessibilityIdentifier("browser-error")
    }
}

private struct BrowserFullErrorView: View {
    let message: String
    let canRetry: Bool
    let retry: () -> Void
    let home: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(muted)
            Text("无法打开此网页")
                .font(.system(size: 16, weight: .semibold))
            Text(verbatim: message)
                .font(.system(size: 13))
                .foregroundStyle(muted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            HStack(spacing: 10) {
                if canRetry {
                    Button("重试", action: retry)
                        .font(.system(size: 14, weight: .medium))
                        .padding(.horizontal, 16)
                        .frame(height: 36)
                        .foregroundStyle(.white)
                        .background(Color(white: 0.09), in: Capsule())
                        .buttonStyle(.plain)
                }
                Button("返回主页", action: home)
                    .font(.system(size: 14, weight: .medium))
                    .padding(.horizontal, 16)
                    .frame(height: 36)
                    .foregroundStyle(Color(white: 0.14))
                    .background(surface, in: Capsule())
                    .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.white)
        .accessibilityIdentifier("browser-error")
    }
}

private struct BrowserHomeView: View {
    @ObservedObject var browser: SaugerBrowser
    @ObservedObject var tab: BrowserTab
    let dismissKeyboard: () -> Void

    @State private var query = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(spacing: 8) {
                    ZStack {
                        Circle()
                            .fill(mint.opacity(0.10))
                            .frame(width: 48, height: 48)
                        Image(systemName: "globe")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(mint)
                    }
                    Text("内置浏览器")
                        .font(.system(size: 18, weight: .semibold))
                    Text("公开 HTTPS · 与当前会话 AI 共享页面")
                        .font(.system(size: 12))
                        .foregroundStyle(muted)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 12)

                VStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: browser.searchEngine.symbol)
                            .font(.system(size: 14))
                            .foregroundStyle(muted)
                        TextField("搜索 \(browser.searchEngine.title) 或输入 HTTPS 网址", text: $query)
                            .font(.system(size: 14))
                            .keyboardType(.webSearch)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.go)
                            .focused($searchFocused)
                            .onSubmit(submitSearch)
                            .accessibilityIdentifier("browser-home-search")
                        if !query.isEmpty {
                            Button(action: submitSearch) {
                                Image(systemName: "arrow.right.circle.fill")
                                    .font(.system(size: 19))
                                    .foregroundStyle(mint)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("前往")
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 42)
                    .background(surface, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(searchFocused ? mint.opacity(0.55) : Color.black.opacity(0.06), lineWidth: 1)
                    )

                    HStack(spacing: 6) {
                        ForEach(BrowserSearchEngine.allCases) { engine in
                            let selected = browser.searchEngine == engine
                            Button {
                                browser.searchEngine = engine
                            } label: {
                                Text(engine.title)
                                    .font(.system(size: 12, weight: selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? .white : Color(white: 0.25))
                                    .padding(.horizontal, 10)
                                    .frame(height: 28)
                                    .background(selected ? Color(white: 0.09) : surface, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer(minLength: 0)
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("常用站点")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(muted)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), spacing: 10)], spacing: 10) {
                        ForEach(BrowserAddressInput.quickLinks) { link in
                            Button {
                                openQuickLink(link.rawURL)
                            } label: {
                                HStack(spacing: 9) {
                                    Image(systemName: link.symbol)
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(mint)
                                        .frame(width: 26, height: 26)
                                        .background(Color.white, in: RoundedRectangle(cornerRadius: 7))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(link.title)
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(Color.primary)
                                        Text(verbatim: link.subtitle)
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(muted)
                                            .minimumScaleFactor(0.85)
                                    }
                                    .lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 9)
                                .background(surface, in: RoundedRectangle(cornerRadius: 11))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.system(size: 13))
                        .foregroundStyle(mint)
                        .padding(.top, 1)
                    Text("AI 可访问此页面并将可见信息发送给当前模型。所有标签页使用独立无痕存储，不与 Safari、PAT 或 GitHub 登录状态共享，且仅允许公开 HTTPS 访问。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(white: 0.975), in: RoundedRectangle(cornerRadius: 11))
                .overlay(
                    RoundedRectangle(cornerRadius: 11)
                        .stroke(Color.black.opacity(0.05), lineWidth: 0.8)
                )
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 20)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color.white)
    }

    private func submitSearch() {
        let input = query
        searchFocused = false
        dismissKeyboard()
        do {
            guard let destination = try BrowserAddressInput.resolve(input, engine: browser.searchEngine) else {
                return
            }
            try tab.navigate(destination)
            query = ""
        } catch {
            tab.reportInputError(error.localizedDescription)
        }
    }

    private func openQuickLink(_ rawURL: String) {
        searchFocused = false
        dismissKeyboard()
        do {
            let request = try PublicWebRequest(rawURL)
            try tab.navigate(request.url)
        } catch {
            tab.reportInputError(error.localizedDescription)
        }
    }
}

private struct BrowserTabSwitcherOverlay: View {
    @ObservedObject var browser: SaugerBrowser
    let dismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("标签页 · \(browser.tabs.count)/\(SaugerBrowser.maxTabs)")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button("完成", action: dismiss)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(mint)
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .frame(height: 42)
            .background(surface)
            Divider()

            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(browser.tabs) { tab in
                        BrowserTabSwitcherRow(
                            tab: tab,
                            active: tab.id == browser.activeTabID,
                            select: {
                                browser.selectTab(tab.id)
                                dismiss()
                            },
                            close: {
                                browser.closeTab(tab.id)
                            }
                        )
                    }
                }
                .padding(12)
            }

            Divider()
            HStack {
                Text("关闭面板不会关闭标签页")
                    .font(.system(size: 11.5))
                    .foregroundStyle(muted)
                Spacer()
                Button {
                    browser.openNewTab()
                    dismiss()
                } label: {
                    Label("新标签页", systemImage: "plus")
                        .font(.system(size: 13.5, weight: .medium))
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .foregroundStyle(.white)
                        .background(Color(white: 0.09), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(browser.tabs.count >= SaugerBrowser.maxTabs)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.white)
        }
        .background(Color(white: 0.965))
        .accessibilityIdentifier("browser-tab-switcher")
    }
}

private struct BrowserTabSwitcherRow: View {
    @ObservedObject var tab: BrowserTab
    let active: Bool
    let select: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: select) {
                HStack(spacing: 10) {
                    Group {
                        if tab.isLoading {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: tab.showHomePage ? "house" : "globe")
                                .font(.system(size: 15))
                                .foregroundStyle(active ? mint : muted)
                        }
                    }
                    .frame(width: 24, height: 24)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: tab.displayTitle)
                            .font(.system(size: 14, weight: active ? .semibold : .medium))
                            .foregroundStyle(Color.primary)
                        Text(verbatim: tab.showHomePage ? "搜索与常用站点" : (tab.displayAddress.isEmpty ? "等待加载" : tab.displayAddress))
                            .font(.system(size: 11.5))
                            .foregroundStyle(muted)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.leading, 12)
                .padding(.vertical, 11)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(muted)
                    .frame(width: 38, height: 42)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭标签页 \(tab.displayTitle)")
        }
        .background(Color.white, in: RoundedRectangle(cornerRadius: 11))
        .overlay(
            RoundedRectangle(cornerRadius: 11)
                .stroke(active ? mint : Color.black.opacity(0.06), lineWidth: active ? 1.4 : 0.8)
        )
    }
}

private struct BrowserBottomBar: View {
    @ObservedObject var tab: BrowserTab
    let canAddTab: Bool
    let addTab: () -> Void
    let onHome: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            navButton("chevron.left", label: "后退", id: "browser-back", enabled: tab.effectiveCanGoBack) {
                tab.goBack()
            }
            navButton("chevron.right", label: "前进", id: "browser-forward", enabled: tab.canGoForward) {
                tab.goForward()
            }
            if tab.isLoading {
                navButton("xmark", label: "停止加载", id: "browser-reload", enabled: true) {
                    tab.stopLoading()
                }
            } else {
                navButton("arrow.clockwise", label: "刷新", id: "browser-reload", enabled: tab.currentURL != nil || tab.lastRequestedURL != nil) {
                    tab.reloadOrRetry()
                }
            }
            navButton("house", label: "主页", id: "browser-home", enabled: !tab.showHomePage) {
                onHome()
            }
            navButton("plus", label: "新建标签页", id: "browser-new-tab", enabled: canAddTab) {
                addTab()
            }
        }
        .frame(height: 42)
        .padding(.horizontal, 4)
        .background(Color.white)
    }

    private func navButton(
        _ symbol: String,
        label: String,
        id: String,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(enabled ? Color(white: 0.14) : Color(white: 0.72))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityIdentifier(id)
        .accessibilityLabel(label)
    }
}

private struct BrowserWebContainer: UIViewRepresentable {
    @ObservedObject var tab: BrowserTab

    final class HostView: UIView {
        weak var mountedWebView: WKWebView?

        func mount(_ webView: WKWebView) {
            if mountedWebView === webView, webView.superview === self {
                return
            }
            if let existing = mountedWebView, existing !== webView {
                if existing.superview === self {
                    existing.removeFromSuperview()
                }
                mountedWebView = nil
            }
            if webView.superview !== self {
                webView.removeFromSuperview()
                webView.translatesAutoresizingMaskIntoConstraints = false
                addSubview(webView)
                NSLayoutConstraint.activate([
                    webView.leadingAnchor.constraint(equalTo: leadingAnchor),
                    webView.trailingAnchor.constraint(equalTo: trailingAnchor),
                    webView.topAnchor.constraint(equalTo: topAnchor),
                    webView.bottomAnchor.constraint(equalTo: bottomAnchor)
                ])
            }
            mountedWebView = webView
        }

        func unmount() {
            if let existing = mountedWebView, existing.superview === self {
                existing.removeFromSuperview()
            }
            mountedWebView = nil
        }
    }

    func makeUIView(context: Context) -> HostView {
        let host = HostView()
        host.backgroundColor = .white
        host.mount(tab.webView)
        return host
    }

    func updateUIView(_ uiView: HostView, context: Context) {
        uiView.mount(tab.webView)
    }

    static func dismantleUIView(_ uiView: HostView, coordinator: ()) {
        // Keep WKWebView alive with its tabs, delegates, and history on hide/reopen.
        uiView.unmount()
    }
}
#endif
