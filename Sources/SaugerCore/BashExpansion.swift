import Foundation

enum BashRange {
    static func values(_ body:String) throws -> [String]? {
        guard body.allSatisfy({ $0.isLetter || $0.isNumber || "._-,".contains($0) }) else { return nil }
        if body.contains(",") { return body.components(separatedBy:",") }
        let parts = body.components(separatedBy:"..")
        guard (2...3).contains(parts.count) else { return nil }
        func letter(_ x:String) -> Int? {
            guard x.count == 1,let c = x.first,c.isLetter,let ascii = c.asciiValue else { return nil }
            return Int(ascii)
        }
        let alpha = letter(parts[0]) != nil
        guard let first = Int(parts[0]) ?? letter(parts[0]),let last = alpha ? letter(parts[1]) : Int(parts[1]),
              let step = Int(parts.count == 3 ? parts[2] : "1"),step != 0,step != Int.min else {
            throw Failure("花括号范围无效")
        }
        let delta = first <= last ? abs(step) : -abs(step)
        let padded = !alpha && parts.prefix(2).contains(where: { $0.count > 1 && $0.first == "0" })
        let width = padded ? max(parts[0].count,parts[1].count) : 0
        guard width <= 30 else { throw Failure("花括号数字过宽") }
        var n = first, result = [String]()
        while delta > 0 ? n <= last : n >= last {
            guard result.count < 2048 else { throw Failure("花括号范围过长") }
            if alpha, let scalar = UnicodeScalar(n) { result.append(String(scalar)) }
            else { result.append(padded ? String(format:"%0*lld",Int32(width),Int64(n)) : String(n)) }
            let (next,overflow) = n.addingReportingOverflow(delta)
            if overflow { break }
            n = next
        }
        return result
    }
}

// Scan the source only. Expanding a variable never feeds its value into the lexer.
enum BashDelimiter {
    static func take(_ chars:[Character], _ i:inout Int, depth:Int = 0) throws -> String {
        guard depth < 16 else { throw Failure("命令替换或括号嵌套过深") }
        let start = i
        var quote: Character?
        while i < chars.count {
            let c = chars[i]
            i += 1
            if c == quote { quote = nil; continue }
            if quote == "'" { continue }
            if c == "\\" { i += 1; continue }
            if c == "\u{60}" { _ = try backticks(chars,&i); continue }
            if c == "(", quote == nil || (i > 1 && chars[i-2] == "$") {
                _ = try take(chars,&i,depth:depth+1)
                continue
            }
            if quote != nil { continue }
            if c == "'" || c == "\"" { quote = c; continue }
            if c == ")" { return String(chars[start..<(i-1)]) }
        }
        throw Failure("命令替换或算术表达式未闭合")
    }

    static func backticks(_ chars:[Character], _ i:inout Int) throws -> String {
        var body = ""
        while i < chars.count {
            let c = chars[i]
            i += 1
            if c == "\u{60}" { return body }
            if c == "\\", i < chars.count, "\\$\u{60}".contains(chars[i]) {
                body.append(chars[i])
                i += 1
            } else { body.append(c) }
        }
        throw Failure("反引号未闭合")
    }
}

enum BashParameter {
    static func simple(_ key:String) -> Bool {
        !key.isEmpty && (["?","#","@","*"].contains(key) || key.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" })
    }

    static func expand(_ body:String,_ vars:[String:String]) throws -> String {
        if body.hasPrefix("#"), simple(String(body.dropFirst())) {
            let key = String(body.dropFirst())
            return ["@","*"].contains(key) ? (vars["#"] ?? "0") : String(vars[key,default:""].count)
        }
        let key = body.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
        var rest = body.dropFirst(key.count)
        let emptyIsUnset = rest.first == ":"
        if emptyIsUnset { rest = rest.dropFirst() }
        guard !key.isEmpty, let op = rest.first, "-+?".contains(op) else { throw Failure("不支持该参数扩展") }
        let text = String(rest.dropFirst())
        let fallback: String
        if text.first == "$",simple(String(text.dropFirst())) { fallback = vars[String(text.dropFirst()),default:""] }
        else if !text.contains("$") && !text.contains("\u{60}") { fallback = text }
        else { throw Failure("参数默认值只支持文字或单个变量") }
        let value = vars[String(key)]
        let set = emptyIsUnset ? value?.isEmpty == false : value != nil
        if op == "+" { return set ? fallback : "" }
        if set { return value ?? "" }
        if op == "?" { throw Failure(fallback.isEmpty ? "未设置变量 \(key)" : fallback) }
        return fallback
    }
}

// Small precedence parser. Variables must contain plain decimal integers.
struct BashArithmetic {
    private let source: [Character]
    private let vars: [String:String]
    private var pos = 0

    static func evaluate(_ raw:String,_ variables:[String:String]) throws -> String {
        var parser = Self(source:Array(raw),vars:variables)
        var value = try parser.expression(minimum:0,depth:0)
        parser.skip()
        if parser.pos < parser.source.count {
            let start = parser.pos
            while parser.pos < parser.source.count && "<>!=".contains(parser.source[parser.pos]) { parser.pos += 1 }
            let op = String(parser.source[start..<parser.pos])
            let rhs = try parser.expression(minimum:0,depth:0)
            guard let condition = ["<":value < rhs, ">":value > rhs,"==":value == rhs,"!=":value != rhs,
                                   "<=":value <= rhs, ">=":value >= rhs][op] else {
                throw Failure("不支持该算术比较")
            }
            value = condition ? 1 : 0
            parser.skip()
        }
        guard parser.pos == parser.source.count else { throw Failure("不支持该算术表达式") }
        return String(value)
    }

    private mutating func skip() {
        while pos < source.count && source[pos].isWhitespace { pos += 1 }
    }

    private mutating func expression(minimum:Int, depth:Int) throws -> Int {
        guard depth < 32 else { throw Failure("算术表达式嵌套过深") }
        skip()
        guard pos < source.count else { throw Failure("需要整数操作数") }
        var value: Int
        if source[pos] == "(" {
            pos += 1
            value = try expression(minimum:0,depth:depth+1)
            skip()
            guard pos < source.count, source[pos] == ")" else { throw Failure("算术括号不匹配") }
            pos += 1
        } else if source[pos] == "-" || source[pos] == "+" {
            let negative = source[pos] == "-"
            pos += 1
            let number = try expression(minimum:3,depth:depth+1)
            guard !negative || number != Int.min else { throw Failure("整数溢出") }
            value = negative ? -number : number
        } else {
            if source[pos] == "$" { pos += 1 }
            let start = pos
            while pos < source.count && (source[pos].isLetter || source[pos].isNumber || source[pos] == "_") { pos += 1 }
            let key = String(source[start..<pos])
            guard let first = key.first, let number = Int(first.isNumber ? key : vars[key] ?? "0") else {
                throw Failure("需要整数操作数")
            }
            value = number
        }
        while true {
            skip()
            guard pos < source.count else { break }
            let op = source[pos]
            let level = "+-".contains(op) ? 1 : ("*/%".contains(op) ? 2 : -1)
            if level < minimum { break }
            pos += 1
            let rhs = try expression(minimum:level+1,depth:depth+1)
            let pair: (Int,Bool)
            switch op {
            case "+": pair = value.addingReportingOverflow(rhs)
            case "-": pair = value.subtractingReportingOverflow(rhs)
            case "*": pair = value.multipliedReportingOverflow(by:rhs)
            case "/": pair = value.dividedReportingOverflow(by:rhs)
            default: pair = value.remainderReportingOverflow(dividingBy:rhs)
            }
            guard !pair.1 else { throw Failure("整数溢出或除以零") }
            value = pair.0
        }
        return value
    }
}
