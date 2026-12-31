import Foundation

/// Wire format shared by the accessory row, external keyboard and paste.
enum TerminalKey: String, CaseIterable {
    case escape = "Esc", tab = "Tab", up = "↑", down = "↓", left = "←", right = "→"
    case interrupt = "^C", eof = "^D", enter = "↵"

    func sequence(application: Bool) -> String {
        let prefix = application ? "\u{1b}O" : "\u{1b}["
        switch self {
        case .escape: return "\u{1b}"
        case .tab: return "\t"
        case .up: return prefix + "A"
        case .down: return prefix + "B"
        case .left: return prefix + "D"
        case .right: return prefix + "C"
        case .interrupt: return "\u{3}"
        case .eof: return "\u{4}"
        case .enter: return "\r"
        }
    }
}

struct TerminalInput {
    private var queue = [String]()
    private var bytes = 0
    var isEmpty: Bool { queue.isEmpty }

    static func paste(_ source: String, bracketed: Bool) -> String {
        // Pasted ESC must not be able to close a bracketed paste early.
        let text = source.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{1b}", with: "")
            .replacingOccurrences(of: "\u{9b}", with: "")
        return bracketed ? "\u{1b}[200~" + text + "\u{1b}[201~" : text.replacingOccurrences(of: "\n", with: "\r")
    }

    /// Chunk by UTF-8 scalar boundaries, including for a single very large
    /// grapheme cluster. Reject an oversized paste atomically.
    mutating func enqueue(_ value: String) -> Bool {
        guard value.utf8.count <= 65_536 - bytes, !value.utf8.contains(0) else { return false }
        guard !value.isEmpty else { return true }
        bytes += value.utf8.count
        var tail = queue.popLast() ?? ""
        for scalar in value.unicodeScalars {
            if tail.utf8.count + scalar.utf8.count > 4095 {
                queue.append(tail)
                tail = ""
            }
            tail.unicodeScalars.append(scalar)
        }
        queue.append(tail)
        return true
    }

    mutating func next() -> String? {
        guard !queue.isEmpty else { return nil }
        let result = queue.removeFirst()
        bytes -= result.utf8.count
        return result
    }
}
