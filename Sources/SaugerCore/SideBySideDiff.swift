import Foundation

/// Interprets the patch sections emitted by sg_git_action("report").
/// Paths are labels only. No file is reopened when viewing a report.
struct SideBySideDiff {
    enum Stage: String {
        case unstaged = "未暂存"
        case staged = "已暂存"
    }

    struct Line: Equatable {
        let number: Int
        let text: String
        var noNewline = false
    }

    enum Row: Equatable {
        case hunk(String)
        case context(Line, Line)
        case change(Line?, Line?)
    }

    struct File: Identifiable {
        let id: Int
        let stage: Stage
        var path: String
        var snapshotID: String?
        var metadata = [String]()
        var binary = false
        var rows = [Row]()
        var additions = 0
        var deletions = 0
    }

    let status: String
    let files: [File]
    let truncated: Bool
    let untracked: Int

    init(report: String) {
        var builder = Builder()
        for line in report.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false) {
            builder.consume(String(line))
        }
        builder.finishFile()
        status = builder.summary.joined(separator: "\n")
        files = builder.files
        truncated = builder.truncated
        untracked = builder.summary.filter { $0.hasPrefix("?? ") }.count
    }

    private struct Builder {
        var summary = [String]()
        var files = [File]()
        var truncated = false
        var stage = Stage.unstaged
        var file: File?
        var oldNumber = 0
        var newNumber = 0
        var inHunk = false
        var removed = [Line]()
        var added = [Line]()

        // Pair the deletion and insertion runs between shared lines. Uneven
        // runs leave blanks on one side without shifting subsequent context.
        mutating func flushChanges() {
            for index in 0..<max(removed.count, added.count) {
                let left = index < removed.count ? removed[index] : nil
                let right = index < added.count ? added[index] : nil
                file?.rows.append(.change(left, right))
            }
            removed.removeAll(keepingCapacity: true)
            added.removeAll(keepingCapacity: true)
        }

        mutating func finishFile() {
            flushChanges()
            if let file { files.append(file) }
            file = nil
            inHunk = false
        }

        mutating func consume(_ line: String) {
            if line.isEmpty { return }
            if line == "[输出已截断]" {
                truncated = true
                return
            }
            if let heading = Stage(rawValue: line) {
                finishFile()
                stage = heading
                return
            }
            if line.hasPrefix("diff --git ") {
                finishFile()
                let pair = String(line.dropFirst("diff --git ".count))
                let parts = pair.components(separatedBy: " b/")
                let fallback = parts.count == 2 ? parts[1] : pair
                file = File(id: files.count, stage: stage, path: fallback)
                return
            }
            guard file != nil else {
                summary.append(line)
                return
            }
            if line.hasPrefix("@@ ") {
                flushChanges()
                let parts = line.split(separator: " ", maxSplits: 3)
                guard parts.count == 4, parts[3].hasPrefix("@@"),
                      let old = start(parts[1], prefix: "-"),
                      let new = start(parts[2], prefix: "+") else {
                    truncated = true
                    inHunk = false
                    return
                }
                oldNumber = old
                newNumber = new
                inHunk = true
                file?.rows.append(.hunk(line))
                return
            }
            if !inHunk {
                if line.hasPrefix("--- ") || line.hasPrefix("+++ ") {
                    var path = Self.label(String(line.dropFirst(4)))
                    if path == "/dev/null" { return }
                    if path.hasPrefix("a/") || path.hasPrefix("b/") { path.removeFirst(2) }
                    file?.path = path
                } else if line.hasPrefix("Binary files ") || line == "GIT binary patch" {
                    file?.binary = true
                } else if !line.hasPrefix("index "), file?.binary == false {
                    file?.metadata.append(line)
                }
                return
            }
            let text = String(line.dropFirst())
            switch line.first {
            case "-":
                removed.append(Line(number: oldNumber, text: text))
                file?.deletions += 1
                oldNumber += 1
            case "+":
                added.append(Line(number: newNumber, text: text))
                file?.additions += 1
                newNumber += 1
            case " ":
                flushChanges()
                file?.rows.append(.context(Line(number: oldNumber, text: text), Line(number: newNumber, text: text)))
                oldNumber += 1
                newNumber += 1
            case "\\":
                if !added.isEmpty { added[added.count - 1].noNewline = true }
                else if !removed.isEmpty { removed[removed.count - 1].noNewline = true }
                else if case .context(var old, var new) = file?.rows.last {
                    old.noNewline = true
                    new.noNewline = true
                    file?.rows.removeLast()
                    file?.rows.append(.context(old, new))
                }
            default: break
            }
        }

        private func start(_ range: Substring, prefix: Character) -> Int? {
            guard range.first == prefix,
                  let start = Int(range.dropFirst().prefix(while: { $0 != "," })),
                  (0...Int(Int32.max)).contains(start) else { return nil }
            return start
        }

        // Quoted Git paths escape non-ASCII bytes as octal sequences.
        private static func label(_ input: String) -> String {
            let value = String(input.prefix { $0 != "\t" })
            guard value.hasPrefix("\""), value.hasSuffix("\""), value.count > 1 else { return value }
            var bytes = value.utf8.dropFirst().dropLast()
            var result = [UInt8]()
            while let byte = bytes.popFirst() {
                guard byte == 92, let next = bytes.first else { result.append(byte); continue }
                let octal = bytes.prefix(3)
                if octal.count == 3, octal.allSatisfy({ (48...55).contains($0) }),
                   let decoded = UInt8(String(decoding:octal, as:UTF8.self), radix:8) {
                    result.append(decoded)
                    bytes = bytes.dropFirst(3)
                } else if next == 92 || next == 34 {
                    result.append(next)
                    bytes = bytes.dropFirst()
                } else {
                    result.append(byte)
                }
            }
            return String(decoding:result, as:UTF8.self)
        }
    }
}
