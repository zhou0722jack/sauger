import Foundation

/// Passive chat markup. Only an explicit tap can resolve a destination.
enum ChatMarkdown {
    enum Block: Equatable {
        case paragraph(String)
        case heading(Int,String)
        case list(String,String,Int)
        case code(String,String)
        case table([[String]])
    }

    static func blocks(_ source:String) -> [Block] {
        parse(lines(in: source).map(String.init)) { _,_ in }
    }

    // A combining mark or variation selector following CRLF can change a
    // Foundation substring match. Swift treats LF and CRLF as whole Characters
    // regardless of the next fragment, so a committed blank line stays blank.
    private static func lines(in source: String) -> [Substring] {
        source.split(omittingEmptySubsequences:false) { $0 == "\n" || $0 == "\r\n" }
    }

    /// A view-local cache. Only a complete blank line outside a fence is
    /// irreversible. A later fragment can still turn the preceding line into
    /// a table header, close a diagram, or finish a split CRLF.
    final class BlockCache {
        private var source = ""
        private var result = [Block]()
        private var stableCount = 0
        private var tail = ""

        func blocks(_ text: String) -> [Block] {
            if text.utf8.starts(with: source.utf8) {
                if text.utf8.count == source.utf8.count { return result }
                tail += String(decoding: text.utf8.dropFirst(source.utf8.count), as: UTF8.self)
            } else {
                stableCount = 0
                tail = text
            }
            source = text
            result.removeLast(result.count - stableCount)
            let lines = ChatMarkdown.lines(in: tail)
            var nextLine = 0
            let suffix = parse(lines.map(String.init)) { index, count in
                nextLine = index
                stableCount = result.count + count
            }
            if nextLine > 0 { tail = String(tail[lines[nextLine].startIndex...]) }
            result += suffix
            return result
        }
    }

    private static func parse(_ lines: [String], committed: (Int, Int) -> Void) -> [Block] {
        var result = [Block](), paragraph = [String]()
        func flush() {
            if !paragraph.isEmpty { result.append(.paragraph(paragraph.joined(separator:"\n"))); paragraph = [] }
        }
        var i = 0
        while i < lines.count {
            let raw = lines[i]
            let line = raw.trimmingCharacters(in:.whitespaces)
            i += 1
            if line.isEmpty {
                flush()
                if i < lines.count { committed(i, result.count) }
                continue
            }
            if let char = line.first, char == "`" || char == "~" {
                let fence = line.prefix { $0 == char }
                if fence.count >= 3 {
                    flush()
                    let language = line.dropFirst(fence.count).split(whereSeparator:\.isWhitespace).first
                    let start = i
                    while i < lines.count {
                        let candidate = lines[i].trimmingCharacters(in:.whitespaces)
                        if candidate.hasPrefix(fence) && candidate.allSatisfy({ $0 == char }) { break }
                        i += 1
                    }
                    let closed = i < lines.count
                    let tag = language.map(String.init) ?? ""
                    // A partial streamed diagram can already be valid data.
                    // Keep its body as plain code until the matching fence arrives.
                    let plain = !closed && ChatVisual.format(tag) != nil
                    result.append(.code(plain ? "" : tag, lines[start..<i].joined(separator:"\n")))
                    if closed { i += 1 }
                    continue
                }
            }
            if i < lines.count, line.contains("|"), lines[i].contains("|") {
                let header = cells(line), rule = cells(lines[i])
                if !header.isEmpty, header.count == rule.count, rule.allSatisfy(isRule) {
                    flush()
                    var rows = [header]
                    i += 1
                    while i < lines.count && lines[i].contains("|") {
                        let row = cells(lines[i])
                        guard row.count == header.count else { break }
                        rows.append(row)
                        i += 1
                    }
                    result.append(.table(rows))
                    continue
                }
            }
            let words = line.split(maxSplits:1,whereSeparator:\.isWhitespace)
            if words.count == 2 {
                let marker = words[0], text = String(words[1])
                if marker.count <= 6 && marker.allSatisfy({ $0 == "#" }) {
                    flush()
                    result.append(.heading(marker.count,text))
                    continue
                }
                let bullet = ["-","+","*"].contains(String(marker))
                let ordered = (2...10).contains(marker.count) && (marker.last == "." || marker.last == ")")
                    && marker.dropLast().allSatisfy(\.isNumber)
                if bullet || ordered {
                    flush()
                    let indent = min(12,raw.prefix(while:\.isWhitespace).count)
                    result.append(.list(bullet ? "•" : String(marker),text,indent))
                    continue
                }
            }
            paragraph.append(raw)
        }
        flush()
        return result
    }

    private static func isRule(_ cell:String) -> Bool {
        var rule = cell[...]
        if rule.first == ":" { rule = rule.dropFirst() }
        if rule.last == ":" { rule = rule.dropLast() }
        return !rule.isEmpty && rule.allSatisfy { $0 == "-" }
    }

    private static func cells(_ raw:String) -> [String] {
        var line = raw.trimmingCharacters(in:.whitespaces)[...]
        if line.first == "|" { line = line.dropFirst() }
        if line.last == "|" && !line.hasSuffix("\\|") { line = line.dropLast() }
        var columns = [String](), cell = "", code = false, escaped = false
        for c in line {
            if escaped {
                if c != "|" { cell.append("\\") }
                cell.append(c)
                escaped = false
            } else if c == "\\" { escaped = true }
            else if c == "|" && !code {
                columns.append(cell.trimmingCharacters(in:.whitespaces))
                cell = ""
            } else {
                if c == "`" { code.toggle() }
                cell.append(c)
            }
        }
        if escaped { cell.append("\\") }
        columns.append(cell.trimmingCharacters(in:.whitespaces))
        return columns
    }

    struct Run: Equatable {
        let text: String
        let bold: Bool
        let code: Bool
        let link: String?
    }

    // Keep code literal, including inside a link label. Images are alt text only.
    private static let token = try! NSRegularExpression(
        pattern:#"\\([\\`*_\[\]])|`([^`\n]+)`|(!?)\[((?:\\[\[\]]|[^\[\]\n])+)\]\(([^()\n]*(?:\([^()\n]*\)[^()\n]*)*)\)|\*\*([^*\n]+)\*\*|__([^_\n]+)__"#)

    static func inline(_ source:String) -> [Run] {
        var runs = [Run]()
        func parse(_ text:String, bold:Bool, link:String?, depth:Int) {
            func append(_ value:String, code:Bool = false) {
                if !value.isEmpty { runs.append(Run(text:value,bold:bold,code:code,link:link)) }
            }
            guard depth < 3 else { append(text); return }
            let string = text as NSString
            var cursor = 0
            for match in token.matches(in:text,range:NSRange(location:0,length:string.length)) {
                func capture(_ i:Int) -> String? {
                    let range = match.range(at:i)
                    return range.location == NSNotFound ? nil : string.substring(with:range)
                }
                append(string.substring(with:NSRange(location:cursor,length:match.range.location-cursor)))
                if let literal = capture(1) { append(literal) }
                else if let code = capture(2) { append(code,code:true) }
                else if let label = capture(4), let target = capture(5) {
                    parse(label,bold:bold,link:capture(3) == "!" ? nil : target,depth:depth+1)
                } else if let strong = capture(6) ?? capture(7) {
                    parse(strong,bold:true,link:link,depth:depth+1)
                }
                cursor = NSMaxRange(match.range)
            }
            append(string.substring(from:cursor))
        }
        parse(source,bold:false,link:nil,depth:0)
        return runs
    }

    enum Destination: Equatable {
        case project(String)
        case shareFile(FileShareLink.Target)
        case web(URL)
        case blocked
    }

    static func destination(_ raw:String) -> Destination {
        guard !raw.isEmpty, raw.utf8.count <= 4096, !raw.contains("\\"),
              raw.rangeOfCharacter(from:.controlCharacters) == nil else { return .blocked }
        if let url = URL(string:raw), let scheme = url.scheme {
            let lower = scheme.lowercased()
            if lower == FileShareLink.scheme {
                return FileShareLink.parseURL(raw).map(Destination.shareFile) ?? .blocked
            }
            guard ["https","http"].contains(lower), url.host?.isEmpty == false,
                  url.user == nil, url.password == nil else { return .blocked }
            return .web(url)
        }
        let base = raw.prefix { $0 != "#" && $0 != "?" }
        guard var path = String(base).removingPercentEncoding,
              path.rangeOfCharacter(from:.controlCharacters) == nil,
              !path.contains("\\"), !path.contains(":"), !path.contains("%") else { return .blocked }
        if path.hasPrefix("./") { path.removeFirst(2) }
        guard !path.components(separatedBy:"/").contains(where:{ ["",".",".."].contains($0) }) else { return .blocked }
        return .project(path)
    }
}
