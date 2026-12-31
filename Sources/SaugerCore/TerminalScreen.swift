import Foundation

/// A local VT screen. Feed decoded PTY output, including CR and escape sequences,
/// exactly once. No OSC, DCS, hyperlink, clipboard or file integration.
final class TerminalScreen {
    struct Style: Equatable {
        // 0...255 are palette entries. Higher values are tagged 24-bit RGB.
        var ink: Int?
        var paper: Int?
        var bold = false
        var underline = false
        var inverse = false
    }

    struct Cell: Equatable {
        var text = " "
        var width = 1   // zero marks the trailing half of a wide glyph
        var style = Style()
    }

    struct Line {
        var cells: [Cell]
        // The last column may be unused when a wide glyph wraps early.
        var wrappedAt: Int?

        var text: String {
            var value = cells.map(\.text).joined()
            while value.last == " " { value.removeLast() }
            return value
        }
    }

    private enum Parser { case text, escape, charset, csi, discardCSI, string, stringEscape }
    private var parser = Parser.text
    private var params = ""
    private(set) var columns: Int
    private(set) var rows: Int
    private(set) var x = 0
    private(set) var y = 0
    private(set) var cursorVisible = true
    private(set) var applicationCursor = false
    private(set) var bracketedPaste = false
    private var style = Style()
    private var pendingWrap = false
    private var autoWrap = true
    private var insert = false
    private var top = 0
    private var bottom: Int
    private var saved = (0, 0, Style())
    private var lines: [Line]
    private var history = [Line]()
    private var primary: TerminalScreen?
    private(set) var discardedLines = 0
    private var alternate: Bool { primary != nil }
    var lineCount: Int { history.count + rows }
    var cursorLine: Int { history.count + y }
    var plainText: String {
        var last = lineCount
        while last > 0 && line(last - 1).text.isEmpty { last -= 1 }
        return (0..<last).map { line($0).text }.joined(separator: "\n")
    }

    init(columns: Int = 80, rows: Int = 24) {
        self.columns = max(2, min(512, columns))
        self.rows = max(1, min(256, rows))
        bottom = self.rows - 1
        let empty = Line(cells: Array(repeating: Cell(), count: self.columns))
        lines = Array(repeating: empty, count: self.rows)
    }

    func line(_ index: Int) -> Line {
        index < history.count ? history[index] : lines[index - history.count]
    }

    private var blank: Cell { Cell(style: Style(paper: style.paper)) }
    private var emptyLine: Line { Line(cells: Array(repeating: blank, count: columns)) }

    private func trimHistory() {
        let limit = min(1500, 80_000 / columns)
        if history.count > limit + 32 {
            discardedLines += history.count - limit
            history.removeFirst(history.count - limit)
        }
    }

    // Reflow soft-wrapped lines while preserving hard breaks and cursor location.
    // A smaller viewport first consumes unused space below the prompt.
    func resize(columns width: Int, rows height: Int) {
        let w = max(2, min(512, width)), h = max(1, min(256, height))
        guard columns != w || rows != h else { return }
        primary?.resize(columns: w, rows: h)
        let old = history + lines
        let cursor = cursorLine
        let cursorOffset = x + (pendingWrap ? 1 : 0)
        columns = w
        rows = h
        top = 0
        bottom = h - 1
        var output = [Line]()
        var current = Line(cells: Array(repeating: Cell(), count: w))
        let empty = current
        var col = 0
        var newCursor = 0
        func wrap() {
            current.wrappedAt = col
            output.append(current)
            current = empty
            col = 0
        }
        for (i, source) in old.enumerated() {
            var end = source.wrappedAt ?? source.cells.count
            if source.wrappedAt == nil {
                while end > 0 && source.cells[end - 1] == Cell() { end -= 1 }
            }
            if i == cursor { end = max(end, cursorOffset) }
            for j in 0...end {
                let size = j < end ? source.cells[j].width : 0
                if size > 0 && col + size > w { wrap() }
                if i == cursor && j == cursorOffset {
                    newCursor = output.count
                    pendingWrap = col == w
                    x = min(w - 1, col)
                }
                if size == 0 { continue }
                current.cells[col] = source.cells[j]
                if size == 2 { current.cells[col + 1] = source.cells[j + 1] }
                col += size
            }
            if source.wrappedAt == nil || i == old.count - 1 {
                output.append(current)
                current = empty
                col = 0
            }
        }
        while output.count > h && output.count > newCursor + 1 && output.last?.cells == empty.cells {
            output.removeLast()
        }
        let start = min(newCursor, max(0, output.count - h))
        history = alternate ? [] : Array(output.prefix(start))
        lines = Array(output.dropFirst(start).prefix(h))
        lines += Array(repeating: empty, count: h - lines.count)
        y = newCursor - start
        trimHistory()
    }

    /// Return only fixed-format device status replies. Never reflect arbitrary
    /// terminal bytes into stdin, and bound query amplification per read.
    @discardableResult
    func feed(_ text: String, truncated: Bool = false) -> String {
        var replies = ""
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v == 0x18 || v == 0x1a { parser = .text; continue }
            switch parser {
            case .string, .stringEscape:
                if v == 7 || v == 0x9c || (parser == .stringEscape && v == 92) { parser = .text }
                else { parser = v == 27 ? .stringEscape : .string }
                continue
            default: break
            }
            if v == 27 { parser = .escape; continue }
            if v < 32 || v == 127 {
                switch v {
                case 8: move(x - 1, y)
                case 9: move((x / 8 + 1) * 8, y)
                case 10...12: newline()
                case 13: move(0, y)
                default: break
                }
                continue
            }
            switch parser {
            case .text:
                if v == 0x9b { parser = .csi; params = "" }
                else if [0x90, 0x9d, 0x9e, 0x9f].contains(v) { parser = .string }
                else if v < 128 || v >= 160 { put(scalar) }
            case .escape:
                parser = .text
                switch scalar {
                case "[": params = ""; parser = .csi
                case "]", "P", "^", "_", "X": parser = .string
                case "(", ")", "*", "+", "%", "#": parser = .charset
                case "7": saved = (x, y, style)
                case "8": restore()
                case "D": newline()
                case "E": newline(); move(0, y)
                case "M": if y == top { scroll(up: false) } else { move(x, y - 1) }
                case "c":
                    primary = nil
                    history.removeAll()
                    autoWrap = true
                    cursorVisible = true
                    applicationCursor = false
                    bracketedPaste = false
                    reset()
                default: break
                }
            case .charset: parser = .text
            case .csi, .discardCSI:
                if (64...126).contains(v) {
                    if parser == .csi {
                        let reply = command(scalar)
                        if replies.utf8.count < 128 { replies += reply }
                    }
                    parser = .text
                } else if params.utf8.count < 128 && v < 64 {
                    params.unicodeScalars.append(scalar)
                } else { parser = .discardCSI }
            case .string, .stringEscape: break
            }
        }
        if truncated { parser = .text }
        return replies
    }

    private func reset() {
        style = Style()
        saved = (0, 0, style)
        lines = Array(repeating: emptyLine, count: rows)
        top = 0
        bottom = rows - 1
        insert = false
        move(0, 0)
    }

    private func restore() {
        move(saved.0, saved.1)
        style = saved.2
    }

    private func move(_ col: Int, _ row: Int) {
        x = max(0, min(columns - 1, col))
        y = max(0, min(rows - 1, row))
        pendingWrap = false
    }

    private func scroll(up: Bool, from: Int? = nil) {
        let first = from ?? top
        if up {
            let old = lines.remove(at: first)
            if first == 0 && bottom == rows - 1 && !alternate && from == nil {
                history.append(old)
                trimHistory()
            }
            lines.insert(emptyLine, at: bottom)
        } else {
            lines.remove(at: bottom)
            lines.insert(emptyLine, at: first)
        }
    }

    private func newline() {
        pendingWrap = false
        if y == bottom { scroll(up: true) }
        else { y = min(y + 1, rows - 1) }
    }

    private func erase(_ start: Int, _ end: Int) {
        guard start < end else { return }
        let lo = lines[y].cells[start].width == 0 ? max(0, start - 1) : start
        let hi = lines[y].cells[end - 1].width == 2 ? min(end + 1, columns) : end
        lines[y].cells.replaceSubrange(lo..<hi, with: repeatElement(blank, count: hi - lo))
        if hi == columns { lines[y].wrappedAt = nil }
    }

    private func shift(_ amount: Int) {
        let n = min(abs(amount), columns - x)
        if lines[y].cells[x].width == 0 { erase(x, x + 1) }
        if amount > 0 {
            lines[y].cells.removeLast(n)
            lines[y].cells.insert(contentsOf: repeatElement(blank, count: n), at: x)
            if lines[y].cells[columns - 1].width == 2 { lines[y].cells[columns - 1] = blank }
        } else {
            erase(x, x + n)
            lines[y].cells.removeSubrange(x..<(x + n))
            lines[y].cells.append(contentsOf: repeatElement(blank, count: n))
        }
    }

    private static func width(_ s: Unicode.Scalar) -> Int {
        if s.isASCII { return 1 }
        switch s.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format: return 0
        default: break
        }
        switch s.value {
        case 0x1100...0x115f, 0x2329...0x232a, 0x2e80...0xa4cf, 0xac00...0xd7a3,
             0xf900...0xfaff, 0xfe10...0xfe19, 0xfe30...0xfe6f, 0xff01...0xff60,
             0xffe0...0xffe6, 0x20000...0x3fffd: return 2
        default: return s.properties.isEmojiPresentation ? 2 : 1
        }
    }

    private func put(_ s: Unicode.Scalar) {
        let size = Self.width(s)
        if !s.isASCII {
            var prev = pendingWrap ? x : x - 1
            if prev >= 0 && lines[y].cells[prev].width == 0 { prev -= 1 }
            if prev >= 0 && (size == 0 || lines[y].cells[prev].text.unicodeScalars.last == "\u{200d}" ||
                             s.properties.isEmojiModifier) {
                if lines[y].cells[prev].text.utf8.count < 64 { lines[y].cells[prev].text.unicodeScalars.append(s) }
                return
            }
            if size == 0 { return }
        }
        if pendingWrap || x + size > columns {
            guard autoWrap else { return }
            lines[y].wrappedAt = pendingWrap ? columns : x
            newline()
            x = 0
        }
        if let end = lines[y].wrappedAt, x + size > end { lines[y].wrappedAt = columns }
        if insert { shift(size) }
        if lines[y].cells[x].width != 1 || (size == 2 && lines[y].cells[x + 1].width != 1) {
            erase(x, x + size)
        }
        lines[y].cells[x] = Cell(text: String(s), width: size, style: style)
        if size == 2 { lines[y].cells[x + 1] = Cell(text: "", width: 0, style: style) }
        x += size
        pendingWrap = x >= columns && autoWrap
        x = min(x, columns - 1)
    }

    private func setAlternate(_ enabled: Bool) {
        guard enabled != alternate else { return }
        if enabled {
            let copy = TerminalScreen(columns: columns, rows: rows)
            copy.lines = lines
            copy.history = history
            copy.move(x, y)
            copy.pendingWrap = pendingWrap
            copy.saved = saved
            copy.style = style
            copy.top = top
            copy.bottom = bottom
            primary = copy
            history = []
            reset()
        } else if let copy = primary {
            lines = copy.lines
            history = copy.history
            move(copy.x, copy.y)
            pendingWrap = copy.pendingWrap
            saved = copy.saved
            style = copy.style
            top = copy.top
            bottom = copy.bottom
            primary = nil
        }
    }

    private func command(_ code: Unicode.Scalar) -> String {
        let priv = params.first == "?"
        let raw = params.dropFirst(priv ? 1 : 0)
        guard raw.allSatisfy({ $0.isNumber || $0 == ";" }) else { return "" }
        let p = raw.split(separator: ";", omittingEmptySubsequences: false).map { min(65535, Int($0) ?? 0) }
        let first = p.first ?? 0, n = max(1, first)
        let second = p.count > 1 ? p[1] : 0
        if code == "h" || code == "l" {
            let enabled = code == "h"
            for mode in p {
                if !priv { if mode == 4 { insert = enabled }; continue }
                switch mode {
                case 1: applicationCursor = enabled
                case 7: autoWrap = enabled; pendingWrap = false
                case 25: cursorVisible = enabled
                case 47, 1047, 1049: setAlternate(enabled)
                case 2004: bracketedPaste = enabled
                default: break
                }
            }
            return ""
        }
        guard !priv else { return "" }
        switch code {
        case "A": move(x, y - n)
        case "B", "e": move(x, y + n)
        case "C", "a": move(x + n, y)
        case "D": move(x - n, y)
        case "E": move(0, y + n)
        case "F": move(0, y - n)
        case "G", "\u{60}": move(n - 1, y)
        case "H", "f": move(max(0, second - 1), n - 1)
        case "d": move(x, n - 1)
        case "s": saved = (x, y, style)
        case "u": restore()
        case "r":
            let last = second == 0 ? rows : second
            if n < last && last <= rows { top = n - 1; bottom = last - 1; move(0, 0) }
        case "S", "T":
            for _ in 0..<min(n, bottom - top + 1) { scroll(up: code == "S") }
        case "L", "M":
            if y >= top && y <= bottom {
                for _ in 0..<min(n, bottom - y + 1) { scroll(up: code == "M", from: y) }
            }
        case "@", "P": shift(code == "@" ? n : -n)
        case "X": erase(x, min(x + n, columns))
        case "J":
            switch first {
            case 0: erase(x, columns); for i in (y + 1)..<rows { lines[i] = emptyLine }
            case 1: erase(0, x + 1); for i in 0..<y { lines[i] = emptyLine }
            case 2: lines = Array(repeating: emptyLine, count: rows)
            case 3: history.removeAll()
            default: break
            }
        case "K":
            if first == 0 { erase(x, columns) }
            if first == 1 { erase(0, x + 1) }
            if first == 2 { erase(0, columns) }
        case "m": attributes(p)
        case "n":
            if first == 6 { return "\u{1b}[\(y + 1);\(x + 1)R" }
            if first == 5 { return "\u{1b}[0n" }
        default: break
        }
        return ""
    }

    private func attributes(_ p: [Int]) {
        var i = 0
        while i < p.count {
            let code = p[i]
            i += 1
            switch code {
            case 0: style = Style()
            case 1: style.bold = true
            case 4: style.underline = true
            case 7: style.inverse = true
            case 22: style.bold = false
            case 24: style.underline = false
            case 27: style.inverse = false
            case 30...37: style.ink = code - 30
            case 40...47: style.paper = code - 40
            case 90...97: style.ink = code - 90 + 8
            case 100...107: style.paper = code - 100 + 8
            case 39: style.ink = nil
            case 49: style.paper = nil
            case 38, 48:
                let color: Int
                if i + 1 < p.count && p[i] == 5 {
                    color = min(255, p[i + 1])
                    i += 2
                } else if i + 3 < p.count && p[i] == 2 {
                    color = p[(i + 1)...(i + 3)].reduce(1) { ($0 << 8) | min(255, $1) }
                    i += 4
                } else { return }
                if code == 38 { style.ink = color } else { style.paper = color }
            default: break
            }
        }
    }
}
