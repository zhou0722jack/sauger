import Foundation

// AWK field-oriented subset: one filter, a print action or one sum and END.
extension CommandState {
    func awk(_ args: [String],input: String?) throws -> CommandOutput {
        var rest = args[...], separator = " "
        if let first = rest.first,first.hasPrefix("-F") {
            rest = rest.dropFirst()
            if first == "-F" {
                guard let arg = rest.popFirst() else { throw Failure("缺少分隔符") }
                separator = arg
            } else { separator = String(first.dropFirst(2)) }
            if separator == "\\t" { separator = "\t" }
        }
        guard let expression = rest.popFirst(), !expression.isEmpty,expression.utf8.count <= 2048 else {
            throw Failure("用法：awk [-F分隔符] '条件 {print $1, $2}' 文件")
        }
        func trim(_ text: String) -> String { text.trimmingCharacters(in:.whitespacesAndNewlines) }
        func captures(_ pattern: String,_ string: String) throws -> [String]? {
            let ns = string as NSString
            guard let match = try ShellRegex(pattern).scan(string,first:true).first else { return nil }
            return (1..<match.numberOfRanges).map { i in
                match.range(at:i).location == NSNotFound ? "" : ns.substring(with:match.range(at:i))
            }
        }
        var predicate = "", action = "print"
        if let brace = expression.firstIndex(of:"{") {
            guard expression.hasSuffix("}") else { throw Failure("awk 缺少右括号") }
            predicate = trim(String(expression[..<brace]))
            action = trim(String(expression[expression.index(after:brace)...].dropLast()))
        } else { predicate = trim(expression) }
        let aggregate = try captures(#"^([a-zA-Z_]\w*)\s*\+=\s*(\$\d+)\s*;?\s*\}\s*;?\s*END\s*\{\s*print\s+\1\s*;?$"#,action)
        if aggregate != nil { action = "print" }
        guard action == "print" || action.hasPrefix("print ") else { throw Failure("不支持该 awk 操作") }
        let columns = action == "print" ? ["$0"] : action.dropFirst(6).split(separator:",").map { trim(String($0)) }
        var number = 0, parts = [String](), line = "", output = "", sum = 0.0
        func value(_ name: String) throws -> String {
            switch name {
            case "NR","FNR": return String(number)
            case "NF": return String(parts.count)
            case "$NF": return parts.last ?? ""
            case "$0": return line
            default:
                if name.first == "$",let n = Int(name.dropFirst()),n > 0 {
                    return n <= parts.count ? parts[n-1] : ""
                }
                if name.hasPrefix("\"") && name.hasSuffix("\"") && name.count >= 2 {
                    return String(name.dropFirst().dropLast())
                }
                if Double(name) != nil { return name }
                throw Failure("不支持的 awk 字段 \(name)")
            }
        }
        let comparison = try captures(#"^(\$\d+|\$NF|NR|NF)\s*(==|!=|>=|<=|>|<|!~|~)\s*(.+)$"#,predicate)
        let pattern = (comparison?.last ?? predicate)
        let regex = pattern.hasPrefix("/") && pattern.hasSuffix("/") && pattern.count > 1 ?
            try ShellRegex(String(pattern.dropFirst().dropLast())) : nil
        if predicate != "" && predicate != "NF" && predicate != "1" && predicate != "END" && comparison == nil && regex == nil {
            throw Failure("不支持的 awk 条件")
        }
        let values = lines(try source(Array(rest),input))
        for row in values {
            try Task.checkCancellation()
            number += 1
            line = row
            parts = separator == " " ? row.split(whereSeparator:\.isWhitespace).map(String.init) : row.components(separatedBy:separator)
            if predicate == "END" && number < values.count { continue }
            if predicate == "NF" && parts.isEmpty { continue }
            if let comparison {
                let left = try value(comparison[0]), op = comparison[1]
                if op == "~" || op == "!~" {
                    guard let regex else { throw Failure("awk 正则需要 /模式/") }
                    if try regex.matches(left) == (op == "!~") { continue }
                } else {
                    let right = try value(comparison[2])
                    let order: ComparisonResult
                    if let x = Double(left),let y = Double(right) {
                        order = x == y ? .orderedSame : (x < y ? .orderedAscending : .orderedDescending)
                    } else { order = left.compare(right) }
                    switch op {
                    case "==" where order != .orderedSame, "!=" where order == .orderedSame,
                         ">" where order != .orderedDescending, "<" where order != .orderedAscending,
                         ">=" where order == .orderedAscending, "<=" where order == .orderedDescending: continue
                    default: break
                    }
                }
            } else if let regex, try !regex.matches(row) { continue }
            if let aggregate {
                sum += Double(try value(aggregate[1])) ?? 0
            } else {
                for (index,key) in columns.enumerated() {
                    if index > 0 { output += " " }
                    output += try value(key)
                    guard output.utf8.count < 1048576 else { throw Failure("awk 输出超出限制") }
                }
                output += "\n"
            }
        }
        if predicate == "END" && values.isEmpty { output = try columns.map(value).joined(separator:" ")+"\n" }
        if aggregate != nil { output = String(format:"%g\n",sum) }
        return CommandOutput(output)
    }
}
