import SwiftUI
import UIKit

struct LinuxTerminalView: View {
    @ObservedObject var terminal: LinuxPTY
    let focusRequest: UUID

    var body: some View {
        VStack(spacing: 0) {
            TerminalViewport(terminal: terminal, focusRequest: focusRequest)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let notice = terminal.notice {
                Button { terminal.notice = nil } label: {
                    HStack {
                        Text(verbatim: notice).font(.caption).lineLimit(2)
                        Spacer()
                        Image(systemName: "xmark.circle")
                    }.foregroundStyle(.orange).padding(.horizontal, 10)
                }
            }
            HStack(spacing: 2) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(TerminalKey.allCases, id: \.self) { key in
                            Button { terminal.key(key) } label: {
                                Text(verbatim: key.rawValue)
                                    .font(.system(size: 14, weight: .medium, design: .monospaced))
                                    .frame(minWidth: 38, minHeight: 34)
                                    .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
                                    .frame(height: 44)
                            }
                            .accessibilityIdentifier(identifier(key))
                        }
                    }
                }
                PasteButton(payloadType: String.self) { items in
                    if let text = items.first { terminal.paste(text) }
                }
                .labelStyle(.iconOnly)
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
            .foregroundStyle(.white)
            .padding(.leading, 6)
            .background(Color(white: 0.14))
        }
        .background(Color(uiColor: TerminalCanvas.background))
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

    func makeUIView(context: Context) -> LinuxTerminalSurface {
        LinuxTerminalSurface(terminal: terminal)
    }

    func updateUIView(_ view: LinuxTerminalSurface, context: Context) {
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
    private let canvas: TerminalCanvas
    private let keyboard: TerminalKeyboard
    private var lastFocus: UUID?
    private var lastBounds = CGSize.zero
    private var following = true
    private var dropped = 0

    init(terminal: LinuxPTY) {
        self.terminal = terminal
        canvas = TerminalCanvas(screen: terminal.screen)
        keyboard = TerminalKeyboard(terminal: terminal)
        super.init(frame: .zero)
        backgroundColor = TerminalCanvas.background
        contentInsetAdjustmentBehavior = .never
        indicatorStyle = .white
        alwaysBounceVertical = true
        delegate = self
        addSubview(canvas)
        addSubview(keyboard)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(showKeyboard)))
        terminal.surface = self
    }

    required init?(coder: NSCoder) { nil }

    func disconnect() {
        if terminal.surface === self { terminal.surface = nil }
        keyboard.resignFirstResponder()
    }

    func focus(_ token: UUID) {
        guard lastFocus != token else { return }
        lastFocus = token
        DispatchQueue.main.async { [weak self] in self?.showKeyboard() }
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
        if lastBounds != bounds.size {
            lastBounds = bounds.size
            canvas.setFont(size: bounds.width < 350 ? 12 : 14)
            let cols = Int((bounds.width - 12) / canvas.cell.width)
            let rows = Int((bounds.height - 8) / canvas.cell.height)
            if cols != terminal.screen.columns || rows != terminal.screen.rows || contentSize == .zero {
                terminal.resize(columns: cols, rows: rows)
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
        let offset = contentOffset.y - CGFloat(screen.discardedLines - dropped) * canvas.cell.height
        dropped = screen.discardedLines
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
    static let background = UIColor(red: 0.065, green: 0.08, blue: 0.11, alpha: 1)
    private static let foreground = UIColor(white: 0.92, alpha: 1)
    private static let palette = [
        0x161821, 0xe76a75, 0x92ca79, 0xe5c07b, 0x629bed, 0xc678dd, 0x56b6c2, 0xd5d8df,
        0x737986, 0xff8892, 0xb1ea8c, 0xffdc96, 0x91baff, 0xeea0ff, 0x86e4ed, 0xffffff
    ]
    private let screen: TerminalScreen
    private var normal = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
    private var bold = UIFont.monospacedSystemFont(ofSize: 14, weight: .bold)
    private(set) var cell = CGSize(width: 9, height: 18)
    var offset: CGFloat = 0 {
        didSet { if oldValue != offset { setNeedsDisplay() } }
    }

    init(screen: TerminalScreen) {
        self.screen = screen
        super.init(frame: .zero)
        isOpaque = true
        backgroundColor = Self.background
        isAccessibilityElement = true
        accessibilityIdentifier = "linux-screen"
        accessibilityLabel = "Linux 终端"
        accessibilityTraits = .staticText
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { nil }

    func setFont(size: CGFloat) {
        normal = .monospacedSystemFont(ofSize: size, weight: .regular)
        bold = .monospacedSystemFont(ofSize: size, weight: .bold)
        cell = CGSize(width: ("M" as NSString).size(withAttributes: [.font: normal]).width,
                      height: ceil(normal.lineHeight) + 2)
    }

    private func color(_ value: Int?, default fallback: UIColor) -> UIColor {
        guard let value else { return fallback }
        let rgb: Int
        switch value {
        case 0...15: rgb = Self.palette[value]
        case 16...231:
            let n = value - 16
            let levels = [0, 95, 135, 175, 215, 255]
            rgb = levels[n / 36] << 16 | levels[n / 6 % 6] << 8 | levels[n % 6]
        case 232...255: rgb = (8 + (value - 232) * 10) * 0x010101
        default: rgb = value
        }
        return UIColor(red: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    override func draw(_ rect: CGRect) {
        Self.background.setFill()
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
                let style = item.style
                if !cursor && item.text == " " && style.paper == nil && !style.inverse && !style.underline { continue }
                let box = CGRect(x: 6 + CGFloat(col) * cell.width, y: y,
                                 width: CGFloat(item.width) * cell.width, height: cell.height)
                var ink = color(style.ink, default: Self.foreground)
                var paper = color(style.paper, default: Self.background)
                if style.inverse { swap(&ink, &paper) }
                if cursor { paper = .systemMint; ink = Self.background }
                if cursor || style.inverse || style.paper != nil {
                    paper.setFill()
                    UIRectFill(box)
                }
                let font = style.bold ? bold : normal
                (item.text as NSString).draw(at: CGPoint(x: box.minX, y: box.minY + 1),
                                              withAttributes: [.font: font, .foregroundColor: ink])
                if style.underline {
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
    private var resetting = false
    private var marking = false

    init(terminal: LinuxPTY) {
        self.terminal = terminal
        super.init(frame: .zero, textContainer: nil)
        delegate = self
        backgroundColor = .clear
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        textColor = .white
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

    override func deleteBackward() {
        if markedTextRange != nil || !text.isEmpty { super.deleteBackward() }
        else { terminal?.send("\u{7f}") }
    }

    override func paste(_ sender: Any?) {
        if let source = UIPasteboard.general.string { terminal?.paste(source) }
    }

    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        // UIKit may notify the delegate before markedTextRange is updated.
        marking = true
        super.setMarkedText(markedText, selectedRange: selectedRange)
        marking = false
        flush()
    }

    override func unmarkText() {
        super.unmarkText()
        flush()
    }

    func textViewDidChange(_ textView: UITextView) { flush() }

    private func flush() {
        guard !resetting, !marking, markedTextRange == nil, !text.isEmpty else { return }
        resetting = true
        let value = text ?? ""
        text = ""
        resetting = false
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
        if command.modifierFlags.contains(.control), let code = input.utf8.first {
            terminal?.send(String(Unicode.Scalar(code & 31)))
        } else if let key = Self.keys[input] { terminal?.key(key) }
    }
}
