import Foundation

/// Default pure-white light appearance, WCAG-checked ANSI color resolver, and
/// cell-grid text selection model shared by the standalone and split Linux
/// terminal entries.
struct LinuxTerminalTheme: Equatable, Sendable {
    struct RGB: Equatable, Hashable, Sendable {
        let red: UInt8
        let green: UInt8
        let blue: UInt8

        init(_ hex: UInt32) {
            self.red = UInt8((hex >> 16) & 0xFF)
            self.green = UInt8((hex >> 8) & 0xFF)
            self.blue = UInt8(hex & 0xFF)
        }

        init(red: UInt8, green: UInt8, blue: UInt8) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        var hex: UInt32 {
            (UInt32(red) << 16) | (UInt32(green) << 8) | UInt32(blue)
        }

        var hexString: String {
            String(format: "#%06X", hex)
        }

        var isPureWhite: Bool {
            red == 255 && green == 255 && blue == 255
        }

        /// Relative luminance per WCAG 2.1.
        var relativeLuminance: Double {
            func channel(_ byte: UInt8) -> Double {
                let c = Double(byte) / 255.0
                return c <= 0.04045 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(red) + 0.7152 * channel(green) + 0.0722 * channel(blue)
        }

        /// WCAG 2.1 contrast ratio in [1.0, 21.0].
        func contrastRatio(against other: RGB) -> Double {
            let lighter = max(relativeLuminance, other.relativeLuminance)
            let darker = min(relativeLuminance, other.relativeLuminance)
            return (lighter + 0.05) / (darker + 0.05)
        }
    }

    struct CellPaint: Equatable, Sendable {
        let ink: RGB
        let paper: RGB
        let fillsBackground: Bool
        let bold: Bool
        let underline: Bool
    }

    let background: RGB
    let scrollBackground: RGB
    let blankAreaBackground: RGB
    let foreground: RGB
    let inverseForeground: RGB
    let cursorBackground: RGB
    let cursorForeground: RGB
    let selectionBackground: RGB
    let selectionForeground: RGB
    let chromeBackground: RGB
    let chromeDivider: RGB
    let chromeForeground: RGB
    let chromeKeyBackground: RGB
    let chromeKeyBorder: RGB
    let noticeForeground: RGB
    let ansiPalette: [RGB]
    let ansiWhiteOnDefaultBackground: RGB
    let ansiBrightWhiteOnDefaultBackground: RGB
    let usesDarkScrollIndicator: Bool
    let prefersLightAppearance: Bool

    /// Minimum WCAG AA contrast ratio preserved for text inside a user selection.
    static let minimumSelectionTextContrast = 4.5

    /// Pure-white light terminal theme matching Sauger's standalone and split
    /// terminal surfaces. All 16 ANSI foreground slots achieve >= 4.5:1 contrast
    /// on pure white while preserving explicit backgrounds, 256-color indices
    /// (16...255), and 24-bit truecolor RGB values.
    static let defaultLight = LinuxTerminalTheme(
        background: RGB(0xFFFFFF),
        scrollBackground: RGB(0xFFFFFF),
        blankAreaBackground: RGB(0xFFFFFF),
        foreground: RGB(0x181A1F),
        inverseForeground: RGB(0xFFFFFF),
        cursorBackground: RGB(0x11614F),
        cursorForeground: RGB(0xFFFFFF),
        selectionBackground: RGB(0xC2DCFF),
        selectionForeground: RGB(0x0B1F3A),
        chromeBackground: RGB(0xFFFFFF),
        chromeDivider: RGB(0xE5E7EB),
        chromeForeground: RGB(0x181A1F),
        chromeKeyBackground: RGB(0xF2F4F7),
        chromeKeyBorder: RGB(0xD8DEE6),
        noticeForeground: RGB(0xB45309),
        ansiPalette: [
            RGB(0x181A1F), // 0: black
            RGB(0xB91C1C), // 1: red
            RGB(0x146C34), // 2: green
            RGB(0x8F5700), // 3: yellow / amber
            RGB(0x1D4ED8), // 4: blue
            RGB(0x86198F), // 5: magenta
            RGB(0x0E6B84), // 6: cyan
            RGB(0xE2E8F0), // 7: white / light gray surface
            RGB(0x57606A), // 8: bright black (muted gray)
            RGB(0xDC2626), // 9: bright red
            RGB(0x15803D), // 10: bright green
            RGB(0xA16207), // 11: bright yellow
            RGB(0x2563EB), // 12: bright blue
            RGB(0xA21CAF), // 13: bright magenta
            RGB(0x087890), // 14: bright cyan
            RGB(0xFFFFFF)  // 15: bright white surface
        ],
        ansiWhiteOnDefaultBackground: RGB(0x525B66),
        ansiBrightWhiteOnDefaultBackground: RGB(0x24292F),
        usesDarkScrollIndicator: true,
        prefersLightAppearance: true
    )

    /// Resolve a `TerminalScreen.Style` color integer (0...15 ANSI palette,
    /// 16...255 xterm-256 cube/grayscale, or tagged 24-bit RGB `0x01RRGGBB`).
    func resolveColor(_ value: Int, isForegroundOnDefaultBackground: Bool = false) -> RGB {
        switch value {
        case 0...15:
            if isForegroundOnDefaultBackground {
                if value == 7 { return ansiWhiteOnDefaultBackground }
                if value == 15 { return ansiBrightWhiteOnDefaultBackground }
            }
            return ansiPalette[value]
        case 16...231:
            let n = value - 16
            let levels: [UInt8] = [0, 95, 135, 175, 215, 255]
            return RGB(red: levels[n / 36], green: levels[(n / 6) % 6], blue: levels[n % 6])
        case 232...255:
            let gray = UInt8(8 + (value - 232) * 10)
            return RGB(red: gray, green: gray, blue: gray)
        default:
            return RGB(
                red: UInt8((value >> 16) & 0xFF),
                green: UInt8((value >> 8) & 0xFF),
                blue: UInt8(value & 0xFF)
            )
        }
    }

    /// Resolve final cell foreground and background colors while preserving
    /// explicitly configured program colors and guaranteeing readability for
    /// default text, ANSI colors, inverse video, selection, and cursor.
    func resolveCell(
        style: TerminalScreen.Style,
        isCursor: Bool = false,
        isSelected: Bool = false
    ) -> CellPaint {
        let hasExplicitPaper = style.paper != nil
        var paper = style.paper.map { resolveColor($0, isForegroundOnDefaultBackground: false) } ?? background
        var ink: RGB
        if let inkCode = style.ink {
            ink = resolveColor(inkCode, isForegroundOnDefaultBackground: !hasExplicitPaper)
        } else if hasExplicitPaper {
            let darkContrast = foreground.contrastRatio(against: paper)
            let lightContrast = inverseForeground.contrastRatio(against: paper)
            ink = lightContrast > darkContrast ? inverseForeground : foreground
        } else {
            ink = foreground
        }

        if style.inverse {
            swap(&ink, &paper)
        }

        if isCursor {
            paper = cursorBackground
            ink = cursorForeground
        } else if isSelected {
            paper = selectionBackground
            if ink.contrastRatio(against: selectionBackground) < Self.minimumSelectionTextContrast {
                ink = selectionForeground
            }
        }

        let fillsBackground = isCursor || isSelected || paper != background
        return CellPaint(
            ink: ink,
            paper: paper,
            fillsBackground: fillsBackground,
            bold: style.bold,
            underline: style.underline
        )
    }
}

/// Cell-grid text selection across a `TerminalScreen` (including scrollback).
struct TerminalSelection: Equatable, Sendable {
    struct Position: Equatable, Comparable, Sendable {
        let row: Int
        let col: Int

        static func < (lhs: Position, rhs: Position) -> Bool {
            lhs.row != rhs.row ? lhs.row < rhs.row : lhs.col < rhs.col
        }
    }

    var anchor: Position
    var head: Position

    var start: Position { min(anchor, head) }
    var end: Position { max(anchor, head) }

    func contains(row: Int, col: Int, width: Int = 1) -> Bool {
        let span = max(1, width)
        let lo = start
        let hi = end
        guard row >= lo.row && row <= hi.row else { return false }
        let rowStart = row == lo.row ? lo.col : 0
        let rowEnd = row == hi.row ? hi.col : Int.max
        let cellStart = col
        let cellEnd = col + span - 1
        return cellEnd >= rowStart && cellStart <= rowEnd
    }

    /// Adjust selection rows after scrollback discards lines from the top.
    func shifted(by deltaRows: Int, maxRows: Int) -> TerminalSelection? {
        guard maxRows > 0 else { return nil }
        let newStartRow = start.row + deltaRows
        let newEndRow = end.row + deltaRows
        guard newEndRow >= 0 && newStartRow < maxRows else { return nil }
        func shift(_ pos: Position) -> Position {
            let nextRow = pos.row + deltaRows
            if nextRow < 0 { return Position(row: 0, col: 0) }
            if nextRow >= maxRows { return Position(row: maxRows - 1, col: pos.col) }
            return Position(row: nextRow, col: pos.col)
        }
        return TerminalSelection(anchor: shift(anchor), head: shift(head))
    }

    func clamped(to screen: TerminalScreen) -> TerminalSelection? {
        guard screen.lineCount > 0, screen.columns > 0 else { return nil }
        let maxRow = screen.lineCount - 1
        let maxCol = screen.columns - 1
        return TerminalSelection(
            anchor: Position(row: max(0, min(maxRow, anchor.row)), col: max(0, min(maxCol, anchor.col))),
            head: Position(row: max(0, min(maxRow, head.row)), col: max(0, min(maxCol, head.col)))
        )
    }

    /// Expand a single cell position to the surrounding non-whitespace token,
    /// falling back to the single cell (including wide glyph span) on blanks.
    static func wordSelection(in screen: TerminalScreen, at position: Position) -> TerminalSelection? {
        guard screen.lineCount > 0, screen.columns > 0 else { return nil }
        let row = max(0, min(screen.lineCount - 1, position.row))
        let line = screen.line(row)
        guard !line.cells.isEmpty else { return nil }
        var col = max(0, min(line.cells.count - 1, position.col))
        if line.cells[col].width == 0 && col > 0 { col -= 1 }

        func isBlank(_ index: Int) -> Bool {
            let cell = line.cells[index]
            if cell.width == 0 { return index > 0 ? isBlank(index - 1) : true }
            return cell.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        if isBlank(col) {
            let endCol = min(line.cells.count - 1, col + max(0, line.cells[col].width - 1))
            return TerminalSelection(
                anchor: Position(row: row, col: col),
                head: Position(row: row, col: endCol)
            )
        }

        var left = col
        while left > 0 && !isBlank(left - 1) { left -= 1 }
        if line.cells[left].width == 0 && left > 0 { left -= 1 }

        var right = col
        while right + 1 < line.cells.count && !isBlank(right + 1) { right += 1 }
        if line.cells[right].width == 2 && right + 1 < line.cells.count { right += 1 }

        return TerminalSelection(
            anchor: Position(row: row, col: left),
            head: Position(row: row, col: right)
        )
    }

    /// Extract selected plain text from `screen`, preserving soft-wrapped lines
    /// without injecting artificial newlines and handling wide glyphs cleanly.
    func extractText(from screen: TerminalScreen) -> String {
        guard let bounded = clamped(to: screen) else { return "" }
        let lo = bounded.start
        let hi = bounded.end
        var output = ""
        for row in lo.row...hi.row {
            let line = screen.line(row)
            guard !line.cells.isEmpty else { continue }
            let softWrapped = line.wrappedAt != nil
            var firstCol = row == lo.row ? lo.col : 0
            var lastCol = row == hi.row ? hi.col : (line.cells.count - 1)
            if let wrappedAt = line.wrappedAt, row < hi.row {
                if wrappedAt <= firstCol {
                    continue
                }
                lastCol = min(lastCol, wrappedAt - 1)
            }
            firstCol = max(0, min(line.cells.count - 1, firstCol))
            lastCol = max(firstCol, min(line.cells.count - 1, lastCol))
            if line.cells[firstCol].width == 0 && firstCol > 0 {
                firstCol -= 1
            }
            if line.cells[lastCol].width == 2 && lastCol + 1 < line.cells.count {
                lastCol += 1
            }

            var fragment = ""
            for col in firstCol...lastCol {
                let cell = line.cells[col]
                if cell.width > 0 {
                    fragment += cell.text
                }
            }
            if !softWrapped || row == hi.row {
                while fragment.last == " " {
                    fragment.removeLast()
                }
            }
            output += fragment
            if row < hi.row && !softWrapped {
                output += "\n"
            }
        }
        return output
    }
}

/// Grid dimensions derived from the terminal viewport bounds.
struct LinuxTerminalViewportGrid: Equatable, Sendable {
    let columns: Int
    let rows: Int

    static func compute(
        viewportWidth: Double,
        viewportHeight: Double,
        cellWidth: Double,
        cellHeight: Double,
        horizontalPadding: Double = 12.0,
        verticalPadding: Double = 8.0
    ) -> LinuxTerminalViewportGrid {
        guard cellWidth > 0, cellHeight > 0 else {
            return LinuxTerminalViewportGrid(columns: 0, rows: 0)
        }
        return LinuxTerminalViewportGrid(
            columns: Int((viewportWidth - horizontalPadding) / cellWidth),
            rows: Int((viewportHeight - verticalPadding) / cellHeight)
        )
    }

    func shouldResetSelection(previousColumns: Int, previousRows: Int) -> Bool {
        columns != previousColumns || rows != previousRows
    }
}

/// Pure-Swift presentation state for the floating selection action pill.
/// Keeping selection actions in a viewport overlay guarantees that activating,
/// dragging, copying, or clearing a selection never alters viewport height,
/// grid row count, or PTY size.
struct LinuxTerminalSelectionOverlayState: Equatable, Sendable {
    enum VerticalEdge: Equatable, Sendable {
        case top
        case bottom
    }

    let isVisible: Bool
    let isDragging: Bool
    let preferredEdge: VerticalEdge

    static let hidden = LinuxTerminalSelectionOverlayState(
        isVisible: false,
        isDragging: false,
        preferredEdge: .top
    )

    var allowsHitTesting: Bool {
        isVisible && !isDragging
    }

    /// Place the floating copy/cancel pill on the vertical edge opposite the
    /// active selection's visible center so it neither changes viewport height
    /// nor obscures the selected lines or bottom accessory controls.
    static func resolve(
        selection: TerminalSelection?,
        isDragging: Bool,
        viewportOffsetY: Double,
        viewportHeight: Double,
        cellHeight: Double,
        topPadding: Double = 4.0
    ) -> LinuxTerminalSelectionOverlayState {
        guard let selection, viewportHeight > 0, cellHeight > 0 else {
            return .hidden
        }
        let startY = topPadding + Double(selection.start.row) * cellHeight - viewportOffsetY
        let endY = topPadding + Double(selection.end.row + 1) * cellHeight - viewportOffsetY
        let visibleTop = max(0.0, min(viewportHeight, startY))
        let visibleBottom = max(0.0, min(viewportHeight, endY))
        let midpoint = (visibleTop + visibleBottom) * 0.5
        let edge: VerticalEdge = midpoint < (viewportHeight * 0.5) ? .bottom : .top
        return LinuxTerminalSelectionOverlayState(
            isVisible: true,
            isDragging: isDragging,
            preferredEdge: edge
        )
    }
}
