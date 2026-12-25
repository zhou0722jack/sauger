import Foundation

// Stable numeric releases and PEP 440 post releases. Pre-releases and tags
// require special ordering rules, so unsupported forms fail instead of floating.
struct DependencyVersion: Comparable {
    let parts: [Int]
    let post: Int

    init?(_ raw: String) {
        let segments = raw.components(separatedBy:".post")
        guard segments.count <= 2 else { return nil }
        func number(_ s: String) -> Int? {
            guard s.utf8.count <= 9, s.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(s)
        }
        let tokens = segments[0].components(separatedBy:".")
        parts = tokens.compactMap(number)
        guard parts.count == tokens.count, tokens.count <= 4 else { return nil }
        if segments.count == 2 {
            guard let n = number(segments[1]) else { return nil }
            post = n
        } else { post = -1 }
    }

    private var key: [Int] { parts + Array(repeating:0,count:4-parts.count) + [post] }
    static func ==(a:Self,b:Self) -> Bool { a.key == b.key }
    static func <(a:Self,b:Self) -> Bool { a.key.lexicographicallyPrecedes(b.key) }
}

struct DependencyRequirement {
    let name: String
    let spec: String
    let pin: String?
    let extras: Set<String>
    private let alternatives: [[(DependencyVersion) -> Bool]]

    func accepts(_ version: String) -> Bool {
        guard let v = DependencyVersion(version) else { return false }
        return alternatives.contains { group in group.allSatisfy { $0(v) } }
    }

    init(kind: String, name: String, spec: String, extras: Set<String> = []) throws {
        let pip = kind == "pip"
        let (checked, suffix) = try Packages.validate(kind,name)
        guard suffix == nil, spec.utf8.count <= 240 else { throw Failure("无效依赖名称或约束过长") }
        self.name = checked
        self.spec = spec
        self.extras = extras
        let failure = Failure("不支持的版本范围 · \(name) \(spec)")
        let branches = spec.components(separatedBy:"||")
        guard !pip || branches.count == 1 else { throw failure }
        var result = [[(DependencyVersion) -> Bool]]()
        var fixed: String?
        for branch in branches {
            var value = branch.trimmingCharacters(in:.whitespaces)
            if value.isEmpty && branches.count != 1 { throw failure }
            if pip && value.hasPrefix("(") && value.hasSuffix(")") { value = String(value.dropFirst().dropLast()) }
            value = value.replacingOccurrences(of:#"([<>=^~!])\s+"#,with:"$1",options:.regularExpression)
            if !pip {
                let bounds = value.components(separatedBy:" - ")
                if bounds.count == 2 { value = ">=" + bounds[0] + " <=" + bounds[1] }
            }
            let terms = value.split { $0 == "," || $0.isWhitespace }.map(String.init)
            guard (terms.count > 0 || spec.isEmpty), terms.count <= 16 else { throw failure }
            var group: [(DependencyVersion) -> Bool] = []
            for term in terms {
                let op = ["==","!=",">=","<=","~=",">","<","^","~","="].first(where:term.hasPrefix) ?? ""
                var raw = String(term.dropFirst(op.count))
                if pip {
                    guard ["==","!=",">=","<=","~=",">","<"].contains(op) else { throw failure }
                } else {
                    if term == "*" || term == "latest" || term.lowercased() == "x" { continue }
                    if raw.hasPrefix("v") { raw.removeFirst() }
                    guard op != "~=" && op != "!=" && op != "==" else { throw failure }
                }
                let wildcard = raw.hasSuffix(".*") || (!pip && raw.lowercased().hasSuffix(".x"))
                if wildcard { raw.removeLast(2) }
                guard let v = DependencyVersion(raw), pip || (v.parts.count <= 3 && v.post < 0) else { throw failure }
                let partial = !pip && v.parts.count < 3
                let prefix: (DependencyVersion) -> Bool = { candidate in
                    let padded = candidate.parts + [0,0,0]
                    return padded.starts(with:v.parts)
                }
                if wildcard {
                    guard ["","=","==","!="].contains(op) else { throw failure }
                    group.append { op == "!=" ? !prefix($0) : prefix($0) }
                    continue
                }
                switch op {
                case ">=": group.append { $0 >= v }
                case "<": group.append { $0 < v }
                case ">": group.append { $0 > v && (!partial || !prefix($0)) }
                case "<=": group.append { $0 <= v || (partial && prefix($0)) }
                case "!=": group.append { $0 != v }
                case "^","~","~=":
                    guard op != "~=" || v.parts.count >= 2 else { throw failure }
                    let bound: Int
                    if op == "^" { bound = (v.parts.firstIndex(where:{ $0 != 0 }) ?? v.parts.count-1) + 1 }
                    else if op == "~=" { bound = v.parts.count-1 }
                    else { bound = min(v.parts.count,2) }
                    group.append { candidate in
                        candidate >= v && (candidate.parts + [0,0,0]).starts(with:v.parts.prefix(bound))
                    }
                default:
                    if partial { group.append(prefix) }
                    else {
                        group.append { $0 == v }
                        if terms.count == 1 && branches.count == 1 { fixed = raw }
                    }
                }
            }
            result.append(group)
        }
        alternatives = result
        pin = fixed
    }

    static func npm(_ s: String) throws -> Self {
        if let at = s.dropFirst().firstIndex(of:"@") {
            let spec = String(s[s.index(after:at)...])
            guard !spec.isEmpty else { throw Failure("npm 版本不能为空") }
            return try Self(kind:"npm",name:String(s[..<at]),spec:spec)
        }
        return try Self(kind:"npm",name:s,spec:"")
    }

    static func pip(_ raw: String, active: Set<String> = []) throws -> Self? {
        let pieces = raw.components(separatedBy:";")
        guard pieces.count <= 2, raw.utf8.count <= 1024 else { throw Failure("无效的 Python 依赖") }
        if pieces.count == 2, try !active.union([""]).contains(where:{ try matchesMarker(pieces[1],extra:$0) }) { return nil }
        let value = pieces[0].trimmingCharacters(in:.whitespaces)
        let name = value.prefix { $0.isASCII && ($0.isNumber || $0.isLetter || "._-".contains($0)) }
        var spec = String(value.dropFirst(name.count)).trimmingCharacters(in:.whitespaces)
        var extras = Set<String>()
        if spec.hasPrefix("[") {
            guard let end = spec.firstIndex(of:"]") else { throw Failure("Python 可选依赖格式无效") }
            for item in spec[spec.index(after:spec.startIndex)..<end].components(separatedBy:",") {
                let (name,version) = try Packages.validate("pip",item.trimmingCharacters(in:.whitespaces))
                guard version == nil, extras.count < 16 else { throw Failure("可选依赖无效或过多") }
                extras.insert(name)
            }
            spec = String(spec[spec.index(after:end)...]).trimmingCharacters(in:.whitespaces)
        }
        return try Self(kind:"pip",name:String(name),spec:spec,extras:extras)
    }

    static func matchesMarker(_ expression: String, extra: String = "") throws -> Bool {
        let env = ["python_version":"3.11","python_full_version":"3.11.3","sys_platform":"wasi",
                   "implementation_name":"cpython","platform_python_implementation":"CPython",
                   "os_name":"posix","platform_system":"WASI","platform_machine":"wasm32","extra":extra]
        let pattern = #"^([a-z_]+)\s*(==|!=|>=|<=|>|<)\s*['"]([^'"]*)['"]$"#
        let regex = try NSRegularExpression(pattern:pattern)
        var any = false
        for alternative in expression.components(separatedBy:" or ") {
            var all = true
            for item in alternative.components(separatedBy:" and ") {
                let text = item.trimmingCharacters(in:.whitespaces)
                guard let match = regex.firstMatch(in:text,range:NSRange(text.startIndex...,in:text)),
                      let actual = env[(text as NSString).substring(with:match.range(at:1))]
                else { throw Failure("不支持的 Python 环境标记 · \(text)") }
                let op = (text as NSString).substring(with:match.range(at:2))
                let wanted = (text as NSString).substring(with:match.range(at:3))
                let ok: Bool
                if actual.first?.isNumber == true {
                    ok = try Self(kind:"pip",name:"python",spec:op + wanted).accepts(actual)
                } else if op == "==" || op == "!=" { ok = (actual == wanted) == (op == "==") }
                else { throw Failure("不支持的 Python 环境标记比较") }
                all = all && ok
            }
            any = any || all
        }
        return any
    }
}
