import Foundation

/// Lightweight lexical highlighting. Offsets match UITextView's UTF-16 storage.
enum SourceSyntax: String, Sendable {
    case swift = "Swift", python = "Python", js = "JavaScript", ts = "TypeScript"
    case c = "C", cpp = "C++", objc = "Objective-C", rust = "Rust", go = "Go"
    case html = "HTML", xml = "XML", css = "CSS", json = "JSON"
    case shell = "Shell", yaml = "YAML", markdown = "Markdown", plain = "文本"

    init(path: String) {
        let file = path.lowercased() as NSString
        switch file.pathExtension {
        case "swift": self = .swift
        case "py", "pyi": self = .python
        case "js", "jsx", "mjs", "cjs": self = .js
        case "ts", "tsx": self = .ts
        case "c", "h": self = .c
        case "cpp", "cxx", "cc", "hpp", "hh": self = .cpp
        case "m", "mm": self = .objc
        case "rs": self = .rust
        case "go": self = .go
        case "htm", "html", "vue": self = .html
        case "plist", "xml", "svg": self = .xml
        case "css", "scss": self = .css
        case "json": self = .json
        case "sh", "bash", "zsh": self = .shell
        case "yml", "yaml": self = .yaml
        case "md", "markdown": self = .markdown
        default: self = .plain
        }
    }

    enum Kind: Sendable { case keyword, string, comment, number, symbol }
    struct Span: Sendable, Equatable {
        let kind: Kind
        let range: NSRange
    }

    private var keywords: Set<String> {
        let extra: String
        switch self {
        case .python:
            extra = "def class pass lambda from import try except raise finally and or not is del elif assert None True False with as yield nonlocal global async await match case"
        case .swift:
            extra = "let var func class struct enum actor protocol extension guard defer if inout nil self Self throws throw try catch as is mutating private fileprivate public internal final import async await some any static init typealias associatedtype override where weak case default switch"
        case .go:
            extra = "package import const var func interface type struct nil defer go chan select case switch default range map fallthrough"
        case .rust:
            extra = "fn let mut impl self Self match struct enum pub use mod trait where type as unsafe async await move ref super crate const static"
        case .js, .ts:
            extra = "function const let var null this undefined import from export default enum try throw catch finally case switch class instanceof async await yield new extends static typeof void interface type implements as of"
        case .c, .cpp, .objc:
            extra = "void int float double char unsigned long short static const signed bool struct enum auto switch case default nullptr union typedef extern sizeof namespace using class public protected private new template typename delete throw try catch return noexcept virtual override include define import interface implementation property end protocol nil YES NO"
        case .shell:
            extra = "then elif fi do done case esac function local export set unset echo printf read exit until"
        case .json, .yaml: return ["true","false","null"]
        default: return []
        }
        return Set(("if else while for return in break continue true false " + extra).split(separator:" ").map(String.init))
    }

    /// Stop at explicit limits so minified files and huge generated sources stay editable.
    func highlights(_ source: String) -> [Span]? {
        guard self != .plain else { return [] }
        guard source.utf8.count <= 256 * 1024 else { return nil }
        let units = Array(source.utf16), words = keywords
        let hashComments = self == .python || self == .shell || self == .yaml
        let markup = self == .html || self == .xml
        let cStyle = !hashComments && !markup && self != .json && self != .markdown
        let backticks = self == .js || self == .ts || self == .go || self == .markdown || self == .shell
        var spans: [Span] = []
        var i = 0
        func at(_ n: Int) -> UInt16 { n < units.count ? units[n] : 0 }
        func newline(_ u: UInt16) -> Bool { u == 10 || u == 13 }
        func letter(_ u: UInt16) -> Bool { (65...90).contains(u) || (97...122).contains(u) || u == 95 || u > 127 }
        func digit(_ u: UInt16) -> Bool { (48...57).contains(u) }
        while i < units.count {
            if spans.count > 12_000 || Task.isCancelled { return nil }
            let start = i, u = units[i], next = at(i+1)
            let kind: Kind
            if (hashComments && u == 35) || (cStyle && self != .css && u == 47 && next == 47) ||
                (self == .markdown && u == 35 && (i == 0 || newline(units[i-1]))) {
                kind = self == .markdown ? .keyword : .comment
                while i < units.count && !newline(units[i]) { i += 1 }
            } else if (cStyle && u == 47 && next == 42) ||
                        (markup && u == 60 && next == 33 && at(i+2) == 45 && at(i+3) == 45) {
                kind = .comment
                i += markup ? 4 : 2
                while i < units.count {
                    if markup && at(i) == 45 && at(i+1) == 45 && at(i+2) == 62 { i += 3; break }
                    if !markup && at(i) == 42 && at(i+1) == 47 { i += 2; break }
                    i += 1
                }
            } else if u == 34 || (u == 39 && self != .swift && self != .json) || (backticks && u == 96) {
                let triple = (self == .swift || self == .python) && next == u && at(i+2) == u
                i += triple ? 3 : 1
                while i < units.count {
                    if units[i] == u && (!triple || (at(i+1) == u && at(i+2) == u)) {
                        i += triple ? 3 : 1
                        break
                    }
                    if !triple && u != 96 && newline(units[i]) { break }
                    i += units[i] == 92 && i+1 < units.count ? 2 : 1
                }
                kind = .string
            } else if digit(u) {
                i += 1
                while digit(at(i)) || letter(at(i)) || (at(i) == 46 && digit(at(i+1))) { i += 1 }
                kind = .number
            } else if letter(u) {
                i += 1
                while letter(at(i)) || digit(at(i)) { i += 1 }
                let word = String(decoding:units[start..<i],as:UTF16.self)
                if words.contains(word) { kind = .keyword }
                else if (start > 0 && markup && (units[start-1] == 60 || units[start-1] == 47)) ||
                            ((self == .css || self == .yaml) && at(i) == 58) || at(i) == 40 { kind = .symbol }
                else { continue }
            } else {
                i += 1
                continue
            }
            spans.append(Span(kind:kind, range:NSRange(location:start,length:i-start)))
        }
        return spans
    }

    enum Resolved: Equatable, Sendable {
        case builtin(SourceSyntax)
        case custom(CustomSyntaxGrammar)

        var displayName: String {
            switch self {
            case .builtin(let syntax): return syntax.rawValue
            case .custom(let grammar): return grammar.language
            }
        }

        var cursorSyntax: SourceSyntax {
            switch self {
            case .builtin(let syntax): return syntax
            case .custom: return .swift
            }
        }

        func highlights(_ source: String) -> [Span]? {
            switch self {
            case .builtin(let syntax):
                return syntax.highlights(source)
            case .custom(let grammar):
                return SourceSyntax.customHighlights(source, grammar: grammar)
            }
        }
    }

    /// Resolves built-in languages first (preserving 100% of built-in behavior),
    /// then falls back to active `editor` component grammars by file extension.
    static func resolve(
        path: String,
        componentCore: ComponentCore = .shared,
        projectKey: String? = nil,
        botID: String? = nil
    ) -> Resolved {
        let builtin = SourceSyntax(path: path)
        if builtin != .plain {
            return .builtin(builtin)
        }
        if let custom = ComponentWorkspaceBridge.editorGrammar(
            forPath: path,
            componentCore: componentCore,
            projectKey: projectKey,
            botID: botID
        ) {
            return .custom(custom)
        }
        return .builtin(.plain)
    }

    static func customHighlights(_ source: String, grammar: CustomSyntaxGrammar) -> [Span]? {
        guard source.utf8.count <= 256 * 1024 else { return nil }
        let units = Array(source.utf16)
        let lineMarker = grammar.lineComment.map { Array($0.utf16) }
        let blockStart = grammar.blockCommentStart.map { Array($0.utf16) }
        let blockEnd = grammar.blockCommentEnd.map { Array($0.utf16) }
        var spans: [Span] = []
        var i = 0

        func at(_ n: Int) -> UInt16 { n < units.count ? units[n] : 0 }
        func newline(_ u: UInt16) -> Bool { u == 10 || u == 13 }
        func letter(_ u: UInt16) -> Bool { (65...90).contains(u) || (97...122).contains(u) || u == 95 || u > 127 }
        func digit(_ u: UInt16) -> Bool { (48...57).contains(u) }
        func matches(_ marker: [UInt16], at index: Int) -> Bool {
            guard !marker.isEmpty, index + marker.count <= units.count else { return false }
            for k in 0..<marker.count where units[index + k] != marker[k] { return false }
            return true
        }

        while i < units.count {
            if spans.count > 12_000 || Task.isCancelled { return nil }
            let start = i
            let u = units[i]
            let kind: Kind

            if let lineMarker, matches(lineMarker, at: i) {
                kind = .comment
                i += lineMarker.count
                while i < units.count && !newline(units[i]) { i += 1 }
            } else if let blockStart, let blockEnd, matches(blockStart, at: i) {
                kind = .comment
                i += blockStart.count
                while i < units.count {
                    if matches(blockEnd, at: i) {
                        i += blockEnd.count
                        break
                    }
                    i += 1
                }
            } else if u == 34 || u == 39 || (grammar.supportsBacktickStrings && u == 96) {
                i += 1
                while i < units.count {
                    if units[i] == u {
                        i += 1
                        break
                    }
                    if u != 96 && newline(units[i]) { break }
                    i += units[i] == 92 && i + 1 < units.count ? 2 : 1
                }
                kind = .string
            } else if digit(u) {
                i += 1
                while digit(at(i)) || letter(at(i)) || (at(i) == 46 && digit(at(i + 1))) { i += 1 }
                kind = .number
            } else if letter(u) {
                i += 1
                while letter(at(i)) || digit(at(i)) { i += 1 }
                let word = String(decoding: units[start..<i], as: UTF16.self)
                if grammar.keywords.contains(word) {
                    kind = .keyword
                } else if grammar.types.contains(word) || at(i) == 40 {
                    kind = .symbol
                } else {
                    continue
                }
            } else {
                i += 1
                continue
            }
            spans.append(Span(kind: kind, range: NSRange(location: start, length: i - start)))
        }
        return spans
    }
}

enum SourceCursor {
    // Count grapheme clusters so an emoji and a decomposed character each advance one column.
    static func position(in source: String, offset: Int) -> (line: Int, column: Int) {
        let prefix = source.utf16.prefix(max(0,offset))
        var line = 1, start = prefix.startIndex, previous: UInt16 = 0
        for i in prefix.indices {
            let u = prefix[i]
            if u == 13 || u == 10 {
                if !(previous == 13 && u == 10) { line += 1 }
                start = prefix.index(after:i)
            }
            previous = u
        }
        return (line,String(decoding:prefix[start...],as:UTF16.self).count + 1)
    }

    static func newline(in source: NSString, offset: Int, syntax: SourceSyntax) -> String {
        var start = 0, end = 0, contents = 0
        source.getLineStart(&start,end:&end,contentsEnd:&contents,for:NSRange(location:offset,length:0))
        let before = source.substring(with:NSRange(location:start,length:offset-start))
        let eol = end > contents ? source.substring(with:NSRange(location:contents,length:end-contents))
            : (start >= 2 && source.character(at:start-2) == 13 && source.character(at:start-1) == 10 ? "\r\n" : "\n")
        let extra = (syntax == .python && before.last == ":") ||
            (syntax != .plain && ["{","[","("].contains(before.last))
        return eol + before.prefix { $0 == " " || $0 == "\t" } + (extra ? "    " : "")
    }

    struct Indent {
        let range: NSRange
        let replacement: String
        let selection: NSRange
    }
    static func indent(_ source: NSString, selection: NSRange, removing: Bool) -> Indent? {
        guard selection.location <= source.length, selection.length <= source.length - selection.location else { return nil }
        let range = source.lineRange(for:selection)
        let lines = source.substring(with:range) as NSString
        var result = "", firstChange = 0, offset = 0
        repeat {
            let row = lines.lineRange(for:NSRange(location:offset,length:0))
            let line = lines.substring(with:row)
            let count = line.first == "\t" ? 1 : line.prefix(4).prefix { $0 == " " }.count
            if offset == 0 { firstChange = removing ? -min(count,selection.location-range.location) : 4 }
            result += removing ? String(line.dropFirst(count)) : "    " + line
            offset = NSMaxRange(row)
        } while offset < lines.length
        guard !result.utf8.elementsEqual((lines as String).utf8) else { return nil }
        let updated = selection.length == 0 ? NSRange(location:selection.location+firstChange,length:0) :
            NSRange(location:range.location,length:result.utf16.count)
        return Indent(range:range,replacement:result,selection:updated)
    }
}
