import Foundation

// ICU can take an unbounded amount of work for ambiguous patterns. The progress
// callback gives each scan a deadline as well as supporting task cancellation.
struct ShellRegex {
    let engine: NSRegularExpression

    init(_ pattern: String, ignoreCase: Bool = false) throws {
        guard pattern.utf8.count <= 1024 else { throw Failure("正则表达式过长") }
        engine = try NSRegularExpression(pattern:pattern,options:ignoreCase ? .caseInsensitive : [])
    }

    func scan(_ text: String, first: Bool) throws -> [NSTextCheckingResult] {
        try Task.checkCancellation()
        let deadline = ContinuousClock.now.advanced(by:.milliseconds(200))
        var results = [NSTextCheckingResult]()
        var exceeded = false
        engine.enumerateMatches(in:text,options:.reportProgress,range:NSRange(text.startIndex...,in:text)) { result,_,stop in
            if Task.isCancelled || ContinuousClock.now > deadline || results.count >= 32768 {
                exceeded = true
                stop.pointee = true
            } else if let result {
                results.append(result)
                if first { stop.pointee = true }
            }
        }
        try Task.checkCancellation()
        if exceeded { throw Failure("正则表达式超时或匹配数量过多") }
        return results
    }

    func matches(_ text: String) throws -> Bool { try !scan(text,first:true).isEmpty }

    static func wildcard(_ pattern: String, ignoreCase: Bool = false) throws -> ShellRegex {
        var regex = "\\A"
        var remaining = pattern[...]
        while let c = remaining.popFirst() {
            switch c {
            case "*": if !regex.hasSuffix(".*") { regex += ".*" }
            case "?": regex += "."
            case "[":
                if let end = remaining.firstIndex(of:"]"), end != remaining.startIndex {
                    var group = String(remaining[..<end])
                    let negated = group.hasPrefix("!") || group.hasPrefix("^")
                    if negated { group.removeFirst() }
                    guard !group.isEmpty, !group.contains("\\"), !group.contains("["), !group.contains("&") else {
                        throw Failure("无效通配符")
                    }
                    regex += (negated ? "[^" : "[") + group + "]"
                    remaining = remaining[remaining.index(after:end)...]
                } else { regex += "\\[" }
            default: regex += NSRegularExpression.escapedPattern(for:String(c))
            }
        }
        return try ShellRegex(regex+"\\z",ignoreCase:ignoreCase)
    }
}

extension CommandState {
    func glob(_ pattern: String) throws -> [String] {
        let parts = pattern.split(separator:"/").map(String.init)
        guard parts.count <= 40 else { throw Failure("目录层级过深") }
        var matches = Set<String>()
        var visits = 0
        let expressions = try parts.map { try ShellRegex.wildcard($0) }
        func walk(_ prefix: String, _ index: Int, _ depth: Int) throws {
            try Task.checkCancellation()
            visits += 1
            guard depth <= 48, visits <= 4096 else { throw Failure("通配范围过大") }
            if index == parts.count {
                if !prefix.isEmpty && prefix != "/" { matches.insert(prefix) }
                return
            }
            let part = parts[index]
            let base = prefix.isEmpty || prefix == "/" ? prefix : prefix + "/"
            if part == "**" && index+1 < parts.count { try walk(prefix,index+1,depth+1) }
            if part == "." || part == ".." {
                _ = try path(base+part)
                try walk(base+part,index+1,depth+1)
                return
            }
            let key = try path(prefix.isEmpty ? "." : prefix)
            for item in try workspace.list(key) {
                let directory = item.hasSuffix("/")
                let name = (item as NSString).lastPathComponent
                if name.hasPrefix(".") && !part.hasPrefix(".") { continue }
                guard try expressions[index].matches(name) else { continue }
                if directory && part == "**" { try walk(base+name,index,depth+1) }
                if directory || (index+1 == parts.count && !pattern.hasSuffix("/")) {
                    try walk(base+name,index+1,depth+1)
                }
            }
        }
        try walk(pattern.hasPrefix("/") ? "/" : "",0,0)
        return matches.isEmpty ? [pattern] : matches.sorted()
    }

    func find(_ args: [String]) throws -> CommandOutput {
        var rest = args[...]
        let root = rest.first?.hasPrefix("-") == false ? rest.removeFirst() : "."
        var maximum = Int.max, minimum = 0
        var kind: String?, name: ShellRegex?, full: ShellRegex?
        while let flag = rest.popFirst() {
            if flag == "-print" { continue }
            guard let value = rest.popFirst() else { throw Failure("find 缺少参数") }
            switch flag {
            case "-type" where ["f","d"].contains(value): kind = value
            case "-name","-iname": name = try ShellRegex.wildcard(value,ignoreCase:flag == "-iname")
            case "-path": full = try ShellRegex.wildcard(value)
            case "-mindepth","-maxdepth":
                guard let n = Int(value),n >= 0 else { throw Failure("无效深度") }
                if flag == "-mindepth" { minimum = n } else { maximum = n }
            default: throw Failure("不支持的 find 选项 \(flag)")
            }
        }
        var stack = [(try path(root),root,0)], output = "", visited = 0
        while let (key,label,depth) = stack.popLast() {
            try Task.checkCancellation()
            visited += 1
            guard visited <= 8000, output.utf8.count < 1048576 else { throw Failure("find 超出项目搜索限制") }
            var dir: ObjCBool = false
            guard FileManager.default.fileExists(atPath:try workspace.url(key).path,isDirectory:&dir) else {
                throw Failure("找不到 \(label)")
            }
            if depth >= minimum, kind == nil || kind == (dir.boolValue ? "d" : "f"),
               try name?.matches((label as NSString).lastPathComponent) != false,
               try full?.matches(label) != false {
                output += label+"\n"
            }
            if dir.boolValue && depth < maximum {
                for child in try workspace.list(key).reversed() {
                    let path = child.hasSuffix("/") ? String(child.dropLast()) : child
                    let display = label + (label.hasSuffix("/") ? "" : "/") + (path as NSString).lastPathComponent
                    stack.append((path,display,depth+1))
                }
            }
        }
        return CommandOutput(output)
    }

    func sed(_ args: [String],input: String?) throws -> CommandOutput {
        var rest = args[...], quiet = false
        while let flag = rest.first,flag.hasPrefix("-") {
            rest = rest.dropFirst()
            if flag == "-e" || flag == "--" { break }
            guard flag.dropFirst().allSatisfy("nE".contains) else { throw Failure("sed 不支持该选项，使用重定向写入结果") }
            if flag.contains("n") { quiet = true }
        }
        guard let expr = rest.popFirst(),!expr.isEmpty else { throw Failure("缺少 sed 表达式") }
        var cmd = expr[...]
        func field(_ delimiter: Character) throws -> String {
            var value = ""
            while let c = cmd.popFirst() {
                if c == delimiter { return value }
                if c == "\\", let next = cmd.popFirst() {
                    if next != delimiter { value.append(c) }
                    value.append(next)
                } else { value.append(c) }
            }
            throw Failure("未闭合的 sed 表达式")
        }
        var filter: ShellRegex?, span: ClosedRange<Int>?, last = false
        if cmd.first == "/" {
            cmd = cmd.dropFirst()
            filter = try ShellRegex(field("/"))
        } else if cmd.first == "$" {
            cmd = cmd.dropFirst()
            last = true
        } else if cmd.first?.isNumber == true {
            let range = cmd.prefix { $0.isNumber || $0 == "," || $0 == "$" }
            cmd = cmd.dropFirst(range.count)
            let parts = range.components(separatedBy:",")
            guard parts.count <= 2,let start = Int(parts[0]),start > 0,
                  let end = parts.last == "$" ? Int.max : Int(parts.last ?? ""),end >= start else { throw Failure("无效行号") }
            span = start...end
        }
        guard let action = cmd.popFirst(), "spd".contains(action) else { throw Failure("支持 sed s、p、d") }
        var regex: ShellRegex?, replacement = "", global = false, printMatch = false
        if action == "s" {
            guard let delimiter = cmd.popFirst() else { throw Failure("缺少分隔符") }
            let pattern = try field(delimiter)
            let value = try field(delimiter)
            guard cmd.allSatisfy("gipI".contains),!pattern.isEmpty else { throw Failure("无效替换") }
            regex = try ShellRegex(pattern,ignoreCase:cmd.lowercased().contains("i"))
            global = cmd.contains("g")
            printMatch = cmd.contains("p")
            var chars = value.makeIterator()
            while let c = chars.next() {
                if c == "&" { replacement += "$0" }
                else if c == "\\", let next = chars.next() {
                    if next.isNumber { replacement += "$" + String(next) }
                    else { replacement += NSRegularExpression.escapedTemplate(for:String(next)) }
                } else { replacement += NSRegularExpression.escapedTemplate(for:String(c)) }
            }
        } else if !cmd.isEmpty { throw Failure("sed 表达式尾部有多余字符") }
        let all = lines(try source(Array(rest),input))
        var result = ""
        for (index,original) in all.enumerated() {
            try Task.checkCancellation()
            var line = original
            if !last || index == all.count-1,span?.contains(index+1) != false,try filter?.matches(line) != false {
                if action == "d" { continue }
                if action == "p" { result += line+"\n" }
                if let regex {
                    let hits = try regex.scan(original,first:!global)
                    if !hits.isEmpty {
                        let ns = original as NSString
                        var cursor = 0
                        line = ""
                        for hit in hits {
                            line += ns.substring(with:NSRange(location:cursor,length:hit.range.location-cursor))
                            line += regex.engine.replacementString(for:hit,in:original,offset:0,template:replacement)
                            cursor = NSMaxRange(hit.range)
                            guard line.utf8.count <= 1048576 else { throw Failure("替换内容过长") }
                        }
                        line += ns.substring(from:cursor)
                        if printMatch { result += line+"\n" }
                    }
                }
            }
            if !quiet { result += line+"\n" }
            guard result.utf8.count <= 1048576 else { throw Failure("sed 输出过大") }
        }
        return CommandOutput(result)
    }
}
