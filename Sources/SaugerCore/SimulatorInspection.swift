import Foundation

/// The interpreted project model is the only automation surface. It contains
/// no host views, process handles or imported app data.
struct SimulatorInspection {
    private(set) var labels = [String]()
    private(set) var buttons = [String: String]()
    private(set) var inputs = [String: String]()
    private(set) var secure = false

    init(_ snapshot: SimRenderedSnapshot) {
        switch snapshot {
        case .swiftUI(let root, let title):
            if let title { labels.append(title) }
            visit(root, enabled: true)
        case .uikit(let scene):
            if let title = scene.navigationTitle { labels.append(title) }
            for widget in scene.widgets { visit(widget, enabled: true) }
        }
    }

    private mutating func visit(_ node: SimViewNode, enabled: Bool) {
        guard (node.style.opacity ?? 1) > 0.01 else { return }
        let allowed = enabled && !node.style.disabled
        switch node.kind {
        case .vStack(_,_,let children), .hStack(_,_,let children), .zStack(_,let children),
             .scrollView(_,let children), .list(let children), .form(let children),
             .section(_,_,let children), .navigationStack(_,let children), .group(let children):
            for child in children { visit(child, enabled: allowed) }
        case .tabView(_, let selected, let children):
            if let child = children.first(where: { $0.style.tagValue == selected }) ?? children.first {
                visit(child, enabled: allowed)
            }
        case .text(let title), .label(let title,_), .systemImage(let title):
            labels.append(title)
        case .button(let id, let title, let children):
            let start = labels.count
            for child in children { visit(child, enabled: false) }
            let label = title ?? labels.dropFirst(start).joined(separator: " ")
            if let title { labels.append(title) }
            if allowed { buttons[id] = label }
        case .textField(let placeholder,_,let secret,let key):
            if secret { secure = true }
            if allowed, !secret, let key { inputs[key] = placeholder }
        case .textEditor(_,let key):
            if allowed, let key { inputs[key] = "editor" }
        default: break
        }
    }

    private mutating func visit(_ widget: SimUIKitWidget, enabled: Bool) {
        guard !widget.isHidden, widget.alpha > 0.01 else { return }
        let allowed = enabled && widget.isEnabled
        switch widget.kind {
        case .stackView(_,_,_,let children), .containerView(_,_,let children):
            for child in children { visit(child, enabled: allowed) }
        case .label(let text,_,_,_,_,_): labels.append(text)
        case .button(let title,_,_,_,let id):
            labels.append(title)
            if allowed, let id { buttons[id] = title }
        case .textField(let placeholder,_,let key,_):
            if allowed { inputs[key] = placeholder }
        default: break
        }
    }
}
