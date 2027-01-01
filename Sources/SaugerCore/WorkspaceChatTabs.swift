import Foundation

/// Tabs are a view over history. Only Session owns the selected conversations.
struct WorkspaceChatTabs {
    enum Pane: String { case primary, secondary }

    struct Snapshot: Equatable {
        let scope: String
        let ids: [String]
        let primary: String?
        let secondary: String?
        var secondaryScope: String? = nil
        var secondaryIDs: [String] = []

        var rightScope: String { secondaryScope ?? scope }
    }

    private var hidden: [String: Set<String>] = [:]
    private var order: [String: [String]] = [:]
    private var right: Set<String> = []
    private var retainedRightScope: String?
    private var previous: Snapshot?
    private(set) var focused: Pane = .primary

    private mutating func reconcile(_ rows: [String], scope: String) {
        let ids = Set(rows)
        // Keep existing tabs stationary when a turn or a pin reorders history.
        right.subtract((order[scope] ?? []).filter { !ids.contains($0) })
        var kept = (order[scope] ?? []).filter { ids.contains($0) }
        let existing = Set(kept)
        kept += rows.reversed().filter { !existing.contains($0) }
        order[scope] = kept
        hidden[scope]?.formIntersection(ids)
    }

    mutating func update(_ next: Snapshot) {
        reconcile(next.ids, scope: next.scope)
        if next.secondary != nil, next.rightScope != next.scope {
            // If only the left pane moved, keep the right pane's existing
            // assignments. Do not expose old left tabs from the shared list.
            if previous?.scope == next.rightScope, previous?.secondary == next.secondary {
                retainedRightScope = next.rightScope
            } else if previous?.rightScope != next.rightScope {
                retainedRightScope = nil
            }
            reconcile(next.secondaryIDs, scope: next.rightScope)
        } else {
            retainedRightScope = nil
        }
        if let primary = next.primary {
            hidden[next.scope]?.remove(primary)
            right.remove(primary)
            if primary != previous?.primary { focused = .primary }
        }
        if let secondary = next.secondary {
            hidden[next.rightScope]?.remove(secondary)
            right.insert(secondary)
            if secondary != previous?.secondary { focused = .secondary }
        } else {
            right = []
            focused = .primary
        }
        previous = next
    }

    mutating func focus(_ pane: Pane) {
        if pane == .primary || previous?.secondary != nil { focused = pane }
    }

    mutating func hide(_ id: String, scope: String) {
        hidden[scope, default: []].insert(id)
    }

    func visible(in pane: Pane, scope: String) -> [String] {
        guard let previous, (pane == .primary ? previous.scope : previous.rightScope) == scope,
              pane == .primary || previous.secondary != nil else { return [] }
        let removed = hidden[scope] ?? []
        let partitioned = previous.secondary != nil &&
            (previous.scope == previous.rightScope || retainedRightScope == scope)
        return (order[scope] ?? []).filter {
            !removed.contains($0) && (!partitioned || right.contains($0) == (pane == .secondary))
        }
    }

    func neighbor(of id: String, in pane: Pane, scope: String, excluding blocked: Set<String>) -> String? {
        let tabs = visible(in: pane, scope: scope)
        guard let index = tabs.firstIndex(of: id) else { return nil }
        return tabs.dropFirst(index + 1).first { !blocked.contains($0) }
            ?? tabs.prefix(index).last { !blocked.contains($0) }
    }
}

struct ChatTabTitle: Equatable {
    let text: String
    let fades: Bool

    /// Keep one extra grapheme for the fade, never the full draft or attachments.
    static func preview(_ userText: String) -> String {
        var body = ""
        for raw in userText.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if !body.isEmpty { body += " " }
            body += line.prefix(11)
            if body.count > 10 { break }
        }
        return String(body.prefix(11))
    }

    // Old entries contain only the rendered prompt. Require a multi-line
    // wrapper in the order produced by Item.prompt, composePrompt and display.
    private static func legacyPreview(_ prompt: String) -> String {
        let normalized = prompt.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.components(separatedBy: "\n")[...]
        if lines.count > 1, lines.last?.hasPrefix("📎 ") == true {
            lines.removeLast()
            if lines.count == 1, lines.first == "请分析所附文件。" { return "" }
        }
        if lines.count > 1, let tags = lines.first, tags.hasPrefix("$"),
           tags.split(separator: " ").allSatisfy({ $0.count > 1 && $0.first == "$" }) {
            lines.removeFirst()
        }
        return preview(String(legacyQueueBody(in: lines.joined(separator: "\n"))))
    }

    // Legacy queue text has not yet received the project tags or file footer.
    // Only generated built-in and quote blocks can precede its user body.
    static func legacyQueueBody(in text: String) -> Substring {
        guard text.hasPrefix("[已选内置技能：") || text.hasPrefix(">") else { return text[...] }
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)[...]
        if let header = lines.first, header.hasPrefix("[已选内置技能："), header.hasSuffix("]") {
            lines.removeFirst()
            if lines.first == "请说明在当前会话权限下可协助完成的操作并等待具体指令。" { return text[text.endIndex...] }
        }
        while let first = lines.first, first == ">" || first.hasPrefix("> ") {
            let quoted = lines.prefix { $0 == ">" || $0.hasPrefix("> ") }
            let rest = lines.dropFirst(quoted.count)
            guard rest.count > 1, rest.first == "" else { break }
            lines = rest.dropFirst()
            if lines.first == ChatQuoteComposer.defaultQuoteOnlyInstruction[...] { return text[text.endIndex...] }
        }
        return text[(lines.first?.startIndex ?? text.endIndex)...]
    }

    init?(firstMessage: String, userPreview: String? = nil) {
        let body = userPreview ?? Self.legacyPreview(firstMessage)
        guard !body.isEmpty else { return nil }
        text = String(body.prefix(10))
        fades = body.count > 10
    }

    static func placeholder(model: String) -> String {
        switch ModelIconFamily.classify(model) {
        case .openai: return "Codex Chat"
        case .claude: return "Claude Chat"
        case .gemini: return "Gemini Chat"
        case .deepseek: return "DeepSeek Chat"
        case .qwen: return "Qwen Chat"
        case .generic: return model.isEmpty ? "Sauger Chat" : model + " Chat"
        }
    }
}

enum ChatSplitLayout {
    static let divider = 1.0
    // Two 44pt buttons and the 50pt queue button share one row. The
    // separate model row needs 128pt plus its own 4pt padding on both sides.
    static let minimumPane = max(44.0 + 44 + 50, 128 + 8) + 8
        + 2 * Double(ComposerLayout(width: 0, busy: true).inset)

    static func ratio(width: Double, initial: Double, translation: Double) -> Double {
        let available = width - divider
        guard available.isFinite, available > 0, initial.isFinite, translation.isFinite else { return 0.5 }
        // Clamp both the saved ratio and the live drag as the window resizes.
        let minimum = min(0.5, max(minimumPane / available, min(280 / available, 0.42)))
        return min(1 - minimum, max(minimum, initial + translation / available))
    }
}
