import Foundation

// A deliberately small grammar. Expansions stay inside their original argument
// and are never reparsed as commands or operators.
struct CommandLine {
    struct Word {
        var pieces: [(String, Bool)] = []
        func expand(_ vars: [String:String]) throws -> String {
            var result = ""
            for (part, variable) in pieces {
                let text = variable ? vars[part, default:""] : part
                guard result.utf8.count + text.utf8.count <= 65536 else { throw Failure("参数过长") }
                result += text
            }
            return result
        }
    }
    struct Step {
        let gate: String
        let pipeline: [Command]
    }
    struct Command {
        var words = [Word]()
        var input: Word?
        var output: Word?
        var append = false
    }
    private enum Token {
        case word(Word)
        case op(String)
    }

    let steps: [Step]

    init(_ text: String) throws {
        guard !text.contains("\0"), text.utf8.count <= 65536 else { throw Failure("无效命令或超出 64 KiB") }
        let tokens = try Self.lex(text)
        var all = [Step](), pipeline = [Command]()
        var gate = ";", cmd = Command(), redir = ""
        for token in tokens {
            switch token {
            case .word(let word):
                switch redir {
                case "<": cmd.input = word
                case ">", ">>": cmd.output = word; cmd.append = redir == ">>"
                default: cmd.words.append(word)
                }
                redir = ""
            case .op(let op):
                guard redir.isEmpty else { throw Failure("缺少重定向路径") }
                if ["<",">",">>"].contains(op) {
                    guard op == "<" ? cmd.input == nil : cmd.output == nil else { throw Failure("重复重定向") }
                    redir = op
                    continue
                }
                if op == "\n" && cmd.words.isEmpty { continue }
                guard !cmd.words.isEmpty else { throw Failure("缺少命令") }
                pipeline.append(cmd)
                cmd = Command()
                if op != "|" {
                    all.append(Step(gate:gate,pipeline:pipeline))
                    pipeline = []
                    gate = op
                }
            }
        }
        guard redir.isEmpty else { throw Failure("缺少重定向路径") }
        if !cmd.words.isEmpty {
            pipeline.append(cmd)
            all.append(Step(gate:gate,pipeline:pipeline))
        } else if !pipeline.isEmpty || ["&&","||"].contains(gate) { throw Failure("操作符后缺少命令") }
        guard !all.isEmpty, all.reduce(0, { $0 + $1.pipeline.count }) <= 64 else { throw Failure("请输入 1 到 64 条命令") }
        for step in all {
            for (i,c) in step.pipeline.enumerated() {
                if i > 0 && c.input != nil || i+1 < step.pipeline.count && c.output != nil {
                    throw Failure("不能同时使用管道与同方向重定向")
                }
            }
        }
        steps = all
    }

    private static func lex(_ source: String) throws -> [Token] {
        let chars = Array(source.replacingOccurrences(of:"\r\n",with:"\n"))
        var tokens = [Token](), word = Word(), literal = "", active = false
        var quote: Character?
        var i = 0
        func flushText() {
            if !literal.isEmpty { word.pieces.append((literal,false)); literal = "" }
        }
        func flush() {
            flushText()
            if active { tokens.append(.word(word)) }
            word = Word()
            active = false
        }
        while i < chars.count {
            let c = chars[i]
            i += 1
            if c == quote { quote = nil; continue }
            if quote == "'" { literal.append(c); continue }
            if c == "\\" {
                guard i < chars.count else { throw Failure("转义不完整") }
                let next = chars[i]
                if quote == "\"" && !"\"\\$\n".contains(next) { literal.append("\\") }
                if next != "\n" { literal.append(next); active = true }
                i += 1
                continue
            }
            if c == "$" {
                guard i < chars.count, chars[i] != "(", chars[i] != "{" else { throw Failure("只支持 $变量名 和 $?") }
                let start = i
                if chars[i] == "?" { i += 1 }
                else {
                    while i < chars.count && (chars[i].isLetter || chars[i].isNumber || chars[i] == "_") { i += 1 }
                }
                guard i > start else { throw Failure("无效变量") }
                flushText()
                word.pieces.append((String(chars[start..<i]),true))
                active = true
                continue
            }
            if c == "\u{60}" { throw Failure("不支持命令替换") }
            if quote == nil {
                if c == "\"" || c == "'" { quote = c; active = true; continue }
                if !active && c == "#" {
                    while i < chars.count && chars[i] != "\n" { i += 1 }
                    continue
                }
                if ";|&<>\n".contains(c) {
                    if "<>".contains(c) && active && literal.allSatisfy(\.isNumber) && !literal.isEmpty {
                        throw Failure("不支持文件描述符重定向")
                    }
                    flush()
                    var op = String(c)
                    if i < chars.count && chars[i] == c && "&|>".contains(c) { op.append(c); i += 1 }
                    guard op != "&" else { throw Failure("不支持后台命令") }
                    tokens.append(.op(op))
                    continue
                }
                if c.isWhitespace { flush(); continue }
                if "(){}*?[]".contains(c) { throw Failure("不支持通配、分组或子命令，字面字符请加引号") }
            }
            literal.append(c)
            active = true
        }
        guard quote == nil else { throw Failure("引号未闭合") }
        flush()
        return tokens
    }
}
