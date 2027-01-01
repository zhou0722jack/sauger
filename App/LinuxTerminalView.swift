import SwiftUI
import UIKit

struct LinuxTerminalView: View {
    @ObservedObject var terminal: LinuxPTY
    let focusRequest: UUID
    var theme: LinuxTerminalTheme = .defaultLight
    @State private var selectionOverlay = LinuxTerminalSelectionOverlayState.hidden

    var body: some View {
        VStack(spacing: 0) {
            TerminalViewport(
                terminal: terminal,
                focusRequest: focusRequest,
                theme: theme,
                onSelectionChange: { selectionOverlay = $0 }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: selectionOverlay.overlayAlignment) {
                if selectionOverlay.isVisible {
                    LinuxTerminalSelectionBar(
                        theme: theme,
                        copy: { terminal.surface?.copySelection() },
                        clear: { terminal.surface?.clearSelection() }
                    )
                    .padding(8)
                    .allowsHitTesting(selectionOverlay.allowsHitTesting)
                }
            }
            if let notice = terminal.notice {
                Button { terminal.notice = nil } label: {
                    HStack {
                        Text(verbatim: notice).font(.caption).lineLimit(2)
                        Spacer()
                        Image(systemName: "xmark.circle")
                    }
                    .foregroundStyle(theme.noticeForegroundColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                .background(theme.chromeBackgroundColor)
            }
            Divider().overlay(theme.chromeDividerColor)
            HStack(spacing: 2) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(TerminalKey.allCases, id: \.self) { key in
                            Button {
                                terminal.surface?.clearSelection()
                                terminal.key(key)
                            } label: {
                                Text(verbatim: key.rawValue)
                                    .font(.system(size: 14, weight: .medium, design: .monospaced))
                                    .frame(minWidth: 38, minHeight: 34)
                                    .background(theme.chromeKeyBackgroundColor, in: RoundedRectangle(cornerRadius: 7))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7)
                                            .stroke(theme.chromeKeyBorderColor, lineWidth: 0.75)
                                    )
                                    .frame(height: 44)
                            }
                            .accessibilityIdentifier(identifier(key))
                        }
                    }
                }
                PasteButton(payloadType: String.self) { items in
                    terminal.surface?.clearSelection()
                    if let text = items.first { terminal.paste(text) }
                }
                .labelStyle(.iconOnly)
                .tint(theme.chromeForegroundColor)
                .accessibilityLabel("粘贴")
                .accessibilityIdentifier("linux-paste")
                Button { terminal.surface?.toggleKeyboard() } label: {
                    Image(systemName: "keyboard").frame(width: 42, height: 44)
                }
                .accessibilityLabel("显示或隐藏键盘")
                .accessibilityIdentifier("linux-keyboard")
            }
            .frame(height: 44)
            .buttonStyle(.plain)
            .foregroundStyle(theme.chromeForegroundColor)
            .padding(.leading, 6)
            .background(theme.chromeBackgroundColor)
        }
        .background(theme.backgroundColor, ignoresSafeAreaEdges: .all)
        .preferredColorScheme(theme.preferredColorScheme)
        .id(ObjectIdentifier(terminal))
        .task {
            while !Task.isCancelled {
                terminal.refresh()
                try? await Task.sleep(for: .milliseconds(64))
            }
        }
    }

    private func identifier(_ key: TerminalKey) -> String {
        switch key {
        case .interrupt: return "terminal-interrupt"
        case .eof: return "terminal-eof"
        default: return "linux-key-\(String(describing: key))"
        }
    }
}

private struct TerminalViewport: UIViewRepresentable {
    let terminal: LinuxPTY
    let focusRequest: UUID
    let theme: LinuxTerminalTheme
    let onSelectionChange: (LinuxTerminalSelectionOverlayState) -> Void

    func makeUIView(context: Context) -> LinuxTerminalSurface {
        LinuxTerminalSurface(terminal: terminal, theme: theme, onSelectionChange: onSelectionChange)
    }

    func updateUIView(_ view: LinuxTerminalSurface, context: Context) {
        view.onSelectionChange = onSelectionChange
        view.apply(theme: theme)
        view.focus(focusRequest)
    }

    static func dismantleUIView(_ view: LinuxTerminalSurface, coordinator: ()) {
        view.disconnect()
    }
}

/// Only the viewport is rasterized. The scroll view supplies momentum, scroll
/// indicators and a stable position when new output arrives below the viewport.
final class LinuxTerminalSurface: UIScrollView, UIScrollViewDelegate {
    private let terminal: LinuxPTY
    private var theme: LinuxTerminalTheme
    private let canvas: TerminalCanvas
    private let keyboard: TerminalKeyboard
    private var lastFocus: UUID?
    private var lastBounds = CGSize.zero
    private var following = true
    private var dropped = 0
    private var selection: TerminalSelection?
    private var longPressAnchor: TerminalSelection.Position?
    private var didDragSelection = false
    private var isDraggingSelection = false
    private var lastPublishedOverlay = LinuxTerminalSelectionOverlayState.hidden
    var onSelectionChange: ((LinuxTerminalSelectionOverlayState) -> Void)?

    init(
        terminal: LinuxPTY,
        theme: LinuxTerminalTheme = .defaultLight,
        onSelectionChange: ((LinuxTerminalSelectionOverlayState) -> Void)? = nil
    ) {
        self.terminal = terminal
        self.theme = theme
        self.onSelectionChange = onSelectionChange
        canvas = TerminalCanvas(screen: terminal.screen, theme: theme)
        keyboard = TerminalKeyboard(terminal: terminal, theme: theme)
        super.init(frame: .zero)
        isOpaque = true
        backgroundColor = theme.scrollBackgroundUIColor
        overrideUserInterfaceStyle = theme.userInterfaceStyle
        contentInsetAdjustmentBehavior = .never
        indicatorStyle = theme.scrollIndicatorStyle
        alwaysBounceVertical = true
        delegate = self
        addSubview(canvas)
        addSubview(keyboard)
        keyboard.onInput = { [weak self] in self?.clearSelection() }
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.35
        tap.require(toFail: longPress)
        addGestureRecognizer(tap)
        addGestureRecognizer(longPress)
        terminal.surface = self
    }

    required init?(coder: NSCoder) { nil }

    func apply(theme: LinuxTerminalTheme) {
        guard self.theme != theme else { return }
        self.theme = theme
        backgroundColor = theme.scrollBackgroundUIColor
        overrideUserInterfaceStyle = theme.userInterfaceStyle
        indicatorStyle = theme.scrollIndicatorStyle
        canvas.apply(theme: theme)
        keyboard.apply(theme: theme)
    }

    func disconnect() {
        panGestureRecognizer.isEnabled = true
        isDraggingSelection = false
        longPressAnchor = nil
        onSelectionChange = nil
        if terminal.surface === self { terminal.surface = nil }
        keyboard.resignFirstResponder()
    }

    func focus(_ token: UUID) {
        guard lastFocus != token else { return }
        lastFocus = token
        DispatchQueue.main.async { [weak self] in self?.showKeyboard() }
    }

    @objc private func handleTap() {
        if selection != nil {
            clearSelection()
            return
        }
        showKeyboard()
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: canvas)
        guard let pos = cellPosition(for: point) else {
            if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
                finishLongPressDrag()
            }
            return
        }
        switch gesture.state {
        case .began:
            longPressAnchor = pos
            didDragSelection = false
            isDraggingSelection = true
            panGestureRecognizer.isEnabled = false
            setSelection(TerminalSelection.wordSelection(in: terminal.screen, at: pos) ??
                         TerminalSelection(anchor: pos, head: pos))
        case .changed:
            guard let anchor = longPressAnchor else { return }
            if pos != anchor { didDragSelection = true }
            if didDragSelection {
                setSelection(TerminalSelection(anchor: anchor, head: pos))
            }
        case .ended:
            if let anchor = longPressAnchor, didDragSelection {
                setSelection(TerminalSelection(anchor: anchor, head: pos))
            }
            finishLongPressDrag()
        case .cancelled, .failed:
            finishLongPressDrag()
        default:
            break
        }
    }

    private func finishLongPressDrag() {
        longPressAnchor = nil
        isDraggingSelection = false
        panGestureRecognizer.isEnabled = true
        publishOverlayState()
    }

    private func cellPosition(for point: CGPoint) -> TerminalSelection.Position? {
        let screen = terminal.screen
        guard screen.lineCount > 0, screen.columns > 0,
              canvas.cell.width > 0, canvas.cell.height > 0 else { return nil }
        let col = max(0, min(screen.columns - 1, Int(floor((point.x - 6) / canvas.cell.width))))
        let row = max(0, min(screen.lineCount - 1, Int(floor((point.y + canvas.offset - 4) / canvas.cell.height))))
        return TerminalSelection.Position(row: row, col: col)
    }

    private func setSelection(_ next: TerminalSelection?) {
        selection = next
        canvas.selection = next
        publishOverlayState()
    }

    private func publishOverlayState() {
        let next = LinuxTerminalSelectionOverlayState.resolve(
            selection: selection,
            isDragging: isDraggingSelection,
            viewportOffsetY: Double(contentOffset.y),
            viewportHeight: Double(bounds.height),
            cellHeight: Double(canvas.cell.height)
        )
        guard next != lastPublishedOverlay else { return }
        lastPublishedOverlay = next
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lastPublishedOverlay == next else { return }
            self.onSelectionChange?(next)
        }
    }

    func clearSelection() {
        longPressAnchor = nil
        didDragSelection = false
        isDraggingSelection = false
        panGestureRecognizer.isEnabled = true
        guard selection != nil || lastPublishedOverlay.isVisible else { return }
        setSelection(nil)
    }

    func copySelection() {
        guard let selection else { return }
        let text = selection.extractText(from: terminal.screen)
        if !text.isEmpty {
            UIPasteboard.general.string = text
        }
        clearSelection()
    }

    @objc private func showKeyboard() {
        guard window != nil, terminal.surface === self else { return }
        keyboard.becomeFirstResponder()
    }

    func toggleKeyboard() {
        if keyboard.isFirstResponder { keyboard.resignFirstResponder() }
        else { showKeyboard() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 30, bounds.height > 20 else { return }
        let boundsChanged = abs(lastBounds.width - bounds.width) > 0.5 ||
            abs(lastBounds.height - bounds.height) > 0.5
        if boundsChanged {
            lastBounds = bounds.size
            let fontSize: CGFloat = bounds.width < 350 ? 12 : 14
            canvas.setFont(size: fontSize)
            keyboard.setFont(size: fontSize)
            let grid = LinuxTerminalViewportGrid.compute(
                viewportWidth: Double(bounds.width),
                viewportHeight: Double(bounds.height),
                cellWidth: Double(canvas.cell.width),
                cellHeight: Double(canvas.cell.height)
            )
            let gridChanged = grid.shouldResetSelection(
                previousColumns: terminal.screen.columns,
                previousRows: terminal.screen.rows
            )
            if gridChanged {
                clearSelection()
            }
            if gridChanged || contentSize == .zero {
                terminal.resize(columns: grid.columns, rows: grid.rows)
            }
            redisplay()
        } else { positionCanvas() }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if isDragging || isDecelerating || isTracking {
            following = contentOffset.y >= contentSize.height - bounds.height - 2
        }
        positionCanvas()
    }

    func followOutput() {
        following = true
        if contentOffset.y < contentSize.height - bounds.height {
            setContentOffset(CGPoint(x: 0, y: contentSize.height - bounds.height), animated: false)
        }
    }

    func redisplay() {
        let screen = terminal.screen
        let height = CGFloat(screen.lineCount - screen.rows) * canvas.cell.height + bounds.height
        let discardedDelta = screen.discardedLines - dropped
        let offset = contentOffset.y - CGFloat(discardedDelta) * canvas.cell.height
        dropped = screen.discardedLines
        if discardedDelta > 0, let current = selection {
            setSelection(current.shifted(by: -discardedDelta, maxRows: screen.lineCount))
        }
        contentSize = CGSize(width: bounds.width, height: height)
        if !isDragging && !isDecelerating {
            contentOffset = CGPoint(x: 0, y: following ? height - bounds.height : max(0, min(offset, height - bounds.height)))
        }
        positionCanvas()
        canvas.setNeedsDisplay()
    }

    private func positionCanvas() {
        canvas.frame = bounds
        canvas.offset = contentOffset.y
        if selection != nil {
            publishOverlayState()
        }
        let screen = terminal.screen
        let x = 6 + CGFloat(screen.x) * canvas.cell.width
        let y = 4 + CGFloat(screen.cursorLine) * canvas.cell.height
        // The IME candidate anchor follows the real cursor. Marked composition
        // stays local until confirmed, even in programs with echo disabled.
        let start = min(x, max(0, bounds.width - 90))
        keyboard.frame = CGRect(x: start, y: y, width: min(150, bounds.width - start), height: canvas.cell.height + 4)
    }
}

private final class TerminalCanvas: UIView {
    private let screen: TerminalScreen
    private var theme: LinuxTerminalTheme
    private var normal = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
    private var bold = UIFont.monospacedSystemFont(ofSize: 14, weight: .bold)
    private(set) var cell = CGSize(width: 9, height: 18)
    var offset: CGFloat = 0 {
        didSet { if oldValue != offset { setNeedsDisplay() } }
    }
    var selection: TerminalSelection? {
        didSet { if oldValue != selection { setNeedsDisplay() } }
    }

    init(screen: TerminalScreen, theme: LinuxTerminalTheme) {
        self.screen = screen
        self.theme = theme
        super.init(frame: .zero)
        isOpaque = true
        backgroundColor = theme.blankAreaBackgroundUIColor
        overrideUserInterfaceStyle = theme.userInterfaceStyle
        isAccessibilityElement = true
        accessibilityIdentifier = "linux-screen"
        accessibilityLabel = "Linux 终端"
        accessibilityTraits = .staticText
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { nil }

    func apply(theme: LinuxTerminalTheme) {
        self.theme = theme
        backgroundColor = theme.blankAreaBackgroundUIColor
        overrideUserInterfaceStyle = theme.userInterfaceStyle
        setNeedsDisplay()
    }

    func setFont(size: CGFloat) {
        normal = .monospacedSystemFont(ofSize: size, weight: .regular)
        bold = .monospacedSystemFont(ofSize: size, weight: .bold)
        cell = CGSize(width: ("M" as NSString).size(withAttributes: [.font: normal]).width,
                      height: ceil(normal.lineHeight) + 2)
    }

    override func draw(_ rect: CGRect) {
        theme.backgroundUIColor.setFill()
        UIRectFill(rect)
        let first = max(0, Int(floor((offset - 4) / cell.height)))
        let end = min(screen.lineCount, Int(ceil((offset + bounds.height) / cell.height)))
        guard first < end else { return }
        var visible = [String]()
        for row in first..<end {
            let line = screen.line(row)
            visible.append(line.text)
            let y = 4 + CGFloat(row) * cell.height - offset
            for (col, item) in line.cells.enumerated() where item.width > 0 {
                let cursor = screen.cursorVisible && row == screen.cursorLine &&
                    (col == screen.x || (item.width == 2 && col + 1 == screen.x))
                let selected = selection?.contains(row: row, col: col, width: item.width) ?? false
                let style = item.style
                if !cursor && !selected && item.text == " " && style.paper == nil && !style.inverse && !style.underline { continue }
                let box = CGRect(x: 6 + CGFloat(col) * cell.width, y: y,
                                 width: CGFloat(item.width) * cell.width, height: cell.height)
                let paint = theme.resolveCell(style: style, isCursor: cursor, isSelected: selected)
                let ink = paint.ink.uiColor
                if paint.fillsBackground {
                    paint.paper.uiColor.setFill()
                    UIRectFill(box)
                }
                let font = paint.bold ? bold : normal
                (item.text as NSString).draw(at: CGPoint(x: box.minX, y: box.minY + 1),
                                              withAttributes: [.font: font, .foregroundColor: ink])
                if paint.underline {
                    ink.setFill()
                    UIRectFill(CGRect(x: box.minX, y: box.maxY - 2, width: box.width, height: 1))
                }
            }
        }
        accessibilityValue = visible.joined(separator: "\n")
    }
}

/// UITextView supplies the system keyboard, marked-text protocol and dictation.
/// Its backing text never contains the transcript or previously sent input.
private final class TerminalKeyboard: UITextView, UITextViewDelegate {
    private weak var terminal: LinuxPTY?
    private var theme: LinuxTerminalTheme
    private var resetting = false
    private var marking = false
    var onInput: (() -> Void)?

    init(terminal: LinuxPTY, theme: LinuxTerminalTheme) {
        self.terminal = terminal
        self.theme = theme
        super.init(frame: .zero, textContainer: nil)
        delegate = self
        backgroundColor = .clear
        overrideUserInterfaceStyle = theme.userInterfaceStyle
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        textColor = theme.foregroundUIColor
        tintColor = .clear
        font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartDashesType = .no
        smartQuotesType = .no
        smartInsertDeleteType = .no
        inlinePredictionType = .no
        isScrollEnabled = false
        accessibilityIdentifier = "linux-input"
        accessibilityLabel = "Linux 键盘输入"
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
    }

    required init?(coder: NSCoder) { nil }
    override var hasText: Bool { true }
    override var undoManager: UndoManager? { nil }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        // Keep long-press and tap gestures on the cursor row routed to
        // LinuxTerminalSurface unless active IME marked text is being edited.
        markedTextRange != nil && super.point(inside: point, with: event)
    }

    func apply(theme: LinuxTerminalTheme) {
        self.theme = theme
        overrideUserInterfaceStyle = theme.userInterfaceStyle
        textColor = theme.foregroundUIColor
        syncCompositionBackdrop()
    }

    func setFont(size: CGFloat) {
        font = .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    private func syncCompositionBackdrop() {
        let active = markedTextRange != nil || !(text ?? "").isEmpty
        backgroundColor = active ? theme.backgroundUIColor : .clear
    }

    override func deleteBackward() {
        if markedTextRange != nil || !text.isEmpty {
            super.deleteBackward()
            syncCompositionBackdrop()
        } else {
            onInput?()
            terminal?.send("\u{7f}")
        }
    }

    override func paste(_ sender: Any?) {
        onInput?()
        if let source = UIPasteboard.general.string { terminal?.paste(source) }
    }

    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        // UIKit may notify the delegate before markedTextRange is updated.
        marking = true
        super.setMarkedText(markedText, selectedRange: selectedRange)
        marking = false
        syncCompositionBackdrop()
        flush()
    }

    override func unmarkText() {
        super.unmarkText()
        flush()
        syncCompositionBackdrop()
    }

    func textViewDidChange(_ textView: UITextView) {
        syncCompositionBackdrop()
        flush()
    }

    private func flush() {
        guard !resetting, !marking, markedTextRange == nil, !text.isEmpty else { return }
        resetting = true
        let value = text ?? ""
        text = ""
        resetting = false
        syncCompositionBackdrop()
        onInput?()
        terminal?.send(value.replacingOccurrences(of: "\n", with: "\r"))
    }

    private static let keys: [String: TerminalKey] = [
        UIKeyCommand.inputEscape: .escape, "\t": .tab,
        UIKeyCommand.inputUpArrow: .up, UIKeyCommand.inputDownArrow: .down,
        UIKeyCommand.inputLeftArrow: .left, UIKeyCommand.inputRightArrow: .right
    ]

    override var keyCommands: [UIKeyCommand]? {
        guard markedTextRange == nil else { return super.keyCommands }
        let keys = Self.keys.keys.map { ($0, UIKeyModifierFlags()) } +
            "abcdefghijklmnopqrstuvwxyz".map { (String($0), UIKeyModifierFlags.control) }
        return keys.map { input, flags in
            let cmd = UIKeyCommand(input: input, modifierFlags: flags, action: #selector(handleKey(_:)))
            cmd.wantsPriorityOverSystemBehavior = true
            return cmd
        }
    }

    @objc private func handleKey(_ command: UIKeyCommand) {
        guard let input = command.input, markedTextRange == nil else { return }
        onInput?()
        if command.modifierFlags.contains(.control), let code = input.utf8.first {
            terminal?.send(String(Unicode.Scalar(code & 31)))
        } else if let key = Self.keys[input] { terminal?.key(key) }
    }
}
