import SwiftUI

enum ChatPaletteAction: String, CaseIterable, Identifiable {
    case searchHistory
    case newChat
    case terminal
    case simulator
    case browser

    var id: String { rawValue }

    var title: String {
        switch self {
        case .searchHistory: return "搜索聊天历史"
        case .newChat: return "打开新对话"
        case .terminal: return "打开终端"
        case .simulator: return "模拟器"
        case .browser: return "打开内置浏览器"
        }
    }

    var symbol: String {
        switch self {
        case .searchHistory: return "magnifyingglass"
        case .newChat: return "plus.message.fill"
        case .terminal: return "terminal.fill"
        case .simulator: return "apps.iphone"
        case .browser: return "globe"
        }
    }

    var tint: Color {
        switch self {
        case .searchHistory: return mint
        case .newChat: return Color(red: 0.16, green: 0.50, blue: 0.96)
        case .terminal: return Color(red: 0.11, green: 0.66, blue: 0.42)
        case .simulator: return Color(red: 0.44, green: 0.34, blue: 0.90)
        case .browser: return Color(red: 0.92, green: 0.52, blue: 0.12)
        }
    }

    var rowID: String {
        switch self {
        case .searchHistory: return "palette-search-history"
        case .newChat: return "palette-new-chat"
        case .terminal: return "palette-terminal"
        case .simulator: return "palette-simulator"
        case .browser: return "palette-browser"
        }
    }

    var shortcutID: String {
        switch self {
        case .searchHistory: return "palette-shortcut-search-history"
        case .newChat: return "palette-shortcut-new-chat"
        case .terminal: return "palette-shortcut-terminal"
        case .simulator: return "palette-shortcut-simulator"
        case .browser: return "palette-shortcut-browser"
        }
    }

    var keywords: [String] {
        switch self {
        case .searchHistory: return ["搜索", "查找", "历史", "聊天记录", "消息", "引用", "search", "find", "history"]
        case .newChat: return ["新对话", "对话", "聊天", "分屏", "chat", "new", "split"]
        case .terminal: return ["终端", "命令行", "控制台", "shell", "console", "terminal", "cli"]
        case .simulator: return ["模拟器", "预览", "运行", "应用", "swiftui", "uikit", "simulator", "preview", "ios", "ipad", "ipa"]
        case .browser: return ["浏览器", "网页", "网址", "链接", "url", "http", "https", "browser", "web"]
        }
    }

    func matches(_ query: String, isURL: Bool) -> Bool {
        if query.isEmpty { return true }
        if isURL && self == .browser { return true }
        if title.localizedCaseInsensitiveContains(query) { return true }
        return keywords.contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

struct ChatActionPalette: View {
    static let background = Color.white
    private static let separator = Color.black.opacity(0.08)

    var canSearchHistory: Bool = true
    let canNewChat: Bool
    let canOpenTerminal: Bool
    let canOpenSimulator: Bool
    let canOpenBrowser: Bool
    let select: (ChatPaletteAction, URL?) -> Void

    @State private var query = ""
    @State private var didTrigger = false

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var parsedURL: URL? {
        Self.parseURL(trimmedQuery)
    }

    private var filteredActions: [ChatPaletteAction] {
        let q = trimmedQuery
        let hasURL = parsedURL != nil
        return ChatPaletteAction.allCases.filter { $0.matches(q, isURL: hasURL) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            searchField
            divider
            shortcutRow
            divider
            actionList
        }
        .background(Self.background)
        .frame(minWidth: 240, idealWidth: 390, maxWidth: 390, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .preferredColorScheme(.light)
        .buttonStyle(.plain)
        .onAppear { didTrigger = false }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-action-palette")
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            TextField(
                "",
                text: $query,
                prompt: Text("搜索操作或输入 URL").foregroundStyle(muted.opacity(0.75))
            )
            .font(.system(size: 15.5, weight: .regular))
            .foregroundStyle(Color.primary)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.go)
            .onSubmit(submitQuery)
            .accessibilityLabel("搜索操作或输入 URL")
            .accessibilityIdentifier("palette-search")

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(muted.opacity(0.72))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("清除搜索")
                .accessibilityIdentifier("palette-search-clear")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, query.isEmpty ? 16 : 6)
        .padding(.vertical, 2)
        .frame(minHeight: 48)
    }

    private var divider: some View {
        Rectangle()
            .fill(Self.separator)
            .frame(height: 0.75)
            .accessibilityHidden(true)
    }

    private var shortcutRow: some View {
        HStack(spacing: 4) {
            ForEach(ChatPaletteAction.allCases) { action in
                let enabled = isEnabled(action)
                Button {
                    trigger(action)
                } label: {
                    icon(for: action, size: 18)
                        .frame(width: 44, height: 44)
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(PaletteHighlightButtonStyle(cornerRadius: 8))
                .disabled(!enabled)
                .opacity(enabled ? 1 : 0.35)
                .accessibilityLabel(action.title + "（快捷方式）")
                .accessibilityIdentifier(action.shortcutID)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
    }

    private var actionList: some View {
        VStack(alignment: .leading, spacing: 0) {
            if filteredActions.isEmpty {
                Text("没有匹配的操作")
                    .font(.system(size: 14))
                    .foregroundStyle(muted)
                    .padding(.horizontal, 16)
                    .frame(height: 48, alignment: .leading)
                    .accessibilityIdentifier("palette-empty")
            } else {
                ForEach(filteredActions) { action in
                    let enabled = isEnabled(action)
                    Button {
                        trigger(action)
                    } label: {
                        HStack(spacing: 12) {
                            icon(for: action, size: 18)
                                .frame(width: 24, alignment: .center)
                            Text(action.title)
                                .font(.system(size: 15.5, weight: .semibold))
                                .foregroundStyle(Color.primary)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            if action == .browser, let url = parsedURL {
                                Text(verbatim: url.host ?? url.absoluteString)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(muted)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .layoutPriority(-1)
                            }
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(muted.opacity(0.7))
                        }
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity, minHeight: 48, maxHeight: 48, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PaletteHighlightButtonStyle(cornerRadius: 0))
                    .disabled(!enabled)
                    .opacity(enabled ? 1 : 0.38)
                    .accessibilityLabel(action.title)
                    .accessibilityIdentifier(action.rowID)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func icon(for action: ChatPaletteAction, size: CGFloat) -> some View {
        Image(systemName: action.symbol)
            .font(.system(size: action == .browser ? size + 1 : size, weight: .medium))
            .foregroundStyle(action.tint)
            .accessibilityHidden(true)
    }

    private func isEnabled(_ action: ChatPaletteAction) -> Bool {
        switch action {
        case .searchHistory: return canSearchHistory
        case .newChat: return canNewChat
        case .terminal: return canOpenTerminal
        case .simulator: return canOpenSimulator
        case .browser: return canOpenBrowser
        }
    }

    private func trigger(_ action: ChatPaletteAction) {
        guard !didTrigger, isEnabled(action) else { return }
        didTrigger = true
        select(action, action == .browser ? parsedURL : nil)
    }

    private func submitQuery() {
        if parsedURL != nil, isEnabled(.browser) {
            trigger(.browser)
        } else if filteredActions.count == 1, let only = filteredActions.first, isEnabled(only) {
            trigger(only)
        }
    }

    static func parseURL(_ raw: String) -> URL? {
        guard !raw.isEmpty,
              raw.utf8.count <= 4096,
              !raw.contains("\\"),
              raw.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              raw.rangeOfCharacter(from: .controlCharacters) == nil
        else { return nil }

        if raw.contains("://") {
            if case .web(let url) = ChatMarkdown.destination(raw) { return url }
            return nil
        }

        // Reject explicit non-http(s) schemes like javascript:, file:, data:, mailto:, etc.
        if let colon = raw.firstIndex(of: ":") {
            let beforeColon = raw[..<colon]
            let afterColon = raw[raw.index(after: colon)...]
            let slashIndex = raw.firstIndex(of: "/")
            let queryIndex = raw.firstIndex(of: "?")
            let firstDelim = [slashIndex, queryIndex].compactMap { $0 }.min()
            if firstDelim == nil || colon < firstDelim! {
                let portPart = afterColon.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
                let isPort = !portPart.isEmpty && portPart.allSatisfy(\.isNumber)
                if !isPort || beforeColon.isEmpty { return nil }
            }
        }

        let authority = String(raw.prefix { $0 != "/" && $0 != "?" && $0 != "#" })
        guard !authority.isEmpty, !authority.contains("@") else { return nil }

        let host: String
        let portString: Substring?
        if let colon = authority.lastIndex(of: ":") {
            host = String(authority[..<colon])
            portString = authority[authority.index(after: colon)...]
            guard let port = Int(portString ?? ""), (1...65535).contains(port) else { return nil }
        } else {
            host = authority
            portString = nil
        }

        let lowerHost = host.lowercased()
        let isLocalhost = lowerHost == "localhost"
        let isIPv4: Bool = {
            let parts = lowerHost.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 4 else { return false }
            return parts.allSatisfy { part in
                guard !part.isEmpty, part.allSatisfy(\.isNumber), let n = Int(part) else { return false }
                return (0...255).contains(n)
            }
        }()
        let isDomain: Bool = {
            guard lowerHost.contains("."), !lowerHost.hasPrefix("."), !lowerHost.hasSuffix(".") else { return false }
            let labels = lowerHost.split(separator: ".", omittingEmptySubsequences: false)
            guard labels.count >= 2, let tld = labels.last, tld.count >= 2, tld.allSatisfy({ $0.isASCII && $0.isLetter }) else {
                return false
            }
            return labels.allSatisfy { label in
                !label.isEmpty && !label.hasPrefix("-") && !label.hasSuffix("-") &&
                label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            }
        }()

        guard isLocalhost || isIPv4 || isDomain else { return nil }
        let scheme = (isLocalhost || isIPv4 || portString != nil) && !isDomain ? "http://" : "https://"
        if case .web(let url) = ChatMarkdown.destination(scheme + raw) { return url }
        return nil
    }
}

private struct PaletteHighlightButtonStyle: ButtonStyle {
    let cornerRadius: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(configuration.isPressed ? Color.black.opacity(0.06) : Color.clear)
            )
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
