import Foundation

// A deliberately small grammar. Expansions stay inside their original argument
// and are never reparsed as commands or operators.
struct CommandLine {
    struct Word {
        var pieces: [(String, Bool)] = []
        var glob = false
        var quoted = false
        var rangeExpanded = false
        var here = false
        var arrayBody: String?
        var constant: String? {
            guard !here,arrayBody == nil,!rangeExpanded,!pieces.contains(where: { $0.1 }) else { return nil }
            return pieces.map(\.0).joined()
        }
        func expand(_ vars: [String:String]) throws -> String {
            var result = ""
            for (part, variable) in pieces {
                let text: String
                if variable && part.hasPrefix("(") {
                    text = try BashArithmetic.evaluate(String(part.dropFirst()),vars)
                } else if variable && part.hasPrefix("{") {
                    text = try BashParameter.expand(String(part.dropFirst()),vars)
                } else if variable && part.hasPrefix("$(") {
                    throw Failure("命令替换仅在内置脚本环境中执行")
                } else { text = variable ? vars[part, default:""] : part }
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

    init(_ text: String, scriptBody: Bool = false) throws {
        guard !text.contains("\0"), text.utf8.count <= 65536 else { throw Failure("无效命令或超出 64 KiB") }
        let tokens = try Self.lex(text)
        var startOfStatement = true, structured = false
        for token in tokens {
            switch token {
            case .op(let op): startOfStatement = [";","\n","&&","||"].contains(op)
            case .word(let word):
                if word.here || word.arrayBody != nil || word.rangeExpanded ||
                    word.pieces.contains(where: { $0.1 && ($0.0.hasPrefix("$(") || ($0.0.hasPrefix("{") && $0.0.hasSuffix("]"))) }) ||
                    (startOfStatement && word.pieces.first?.0.contains("]=") == true) ||
                    (startOfStatement && !word.quoted &&
                     (["if","for","while","until","set","function","source",".","unset","export","!","seq","case"].contains(word.constant ?? "")
                      || word.constant?.hasSuffix("()") == true || word.constant?.hasPrefix("((") == true)) {
                    structured = true
                }
                startOfStatement = false
            }
        }
        if !scriptBody && structured {
            // Reparse structured statements in the script evaluator. The source
            // is carried as a literal; variable values can never introduce syntax.
            var synthetic = Command()
            synthetic.words = ["sh","-c",text].map { Word(pieces:[($0,false)],quoted:true) }
            steps = [Step(gate:";",pipeline:[synthetic])]
            return
        }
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
        let limit = scriptBody ? 512 : 64
        guard !all.isEmpty, all.reduce(0, { $0 + $1.pipeline.count }) <= limit else { throw Failure("请输入 1 到 \(limit) 条命令") }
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
        var afterHere: Int?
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
                word.quoted = true
                guard i < chars.count else { throw Failure("转义不完整") }
                let next = chars[i]
                if quote == "\"" && !"\"\\$`\n".contains(next) { literal.append("\\") }
                if next != "\n" { literal.append(next); active = true }
                i += 1
                continue
            }
            if c == "$" {
                if i+1 < chars.count, chars[i] == "(", chars[i+1] == "(" {
                    let start = i+2
                    i = start
                    let expression = try BashDelimiter.take(chars, &i)
                    guard i < chars.count, chars[i] == ")" else {
                        throw Failure("算术表达式未闭合")
                    }
                    flushText()
                    word.pieces.append(("(" + expression,true))
                    active = true
                    i += 1
                    continue
                }
                if i == chars.count || chars[i].isWhitespace || chars[i] == "\"" {
                    literal.append(c)
                    active = true
                    continue
                }
                if chars[i] == "(" {
                    i += 1
                    flushText()
                    word.pieces.append(("$(" + (try BashDelimiter.take(chars,&i)),true))
                    active = true
                    continue
                }
                let braces = chars[i] == "{"
                if braces {
                    i += 1
                    guard let end = chars[i...].firstIndex(of:"}") else { throw Failure("变量名缺少 }") }
                    let name = String(chars[i..<end])
                    flushText()
                    word.pieces.append((BashParameter.simple(name) ? name : "{"+name,true))
                    i = end + 1
                    active = true
                    continue
                }
                guard i < chars.count else { throw Failure("变量名不完整") }
                let start = i
                if "?#@*".contains(chars[i]) || (!braces && chars[i].isNumber) { i += 1 }
                else {
                    while i < chars.count && (chars[i].isLetter || chars[i].isNumber || chars[i] == "_") { i += 1 }
                }
                guard i > start else { throw Failure("无效变量") }
                flushText()
                word.pieces.append((String(chars[start..<i]),true))
                active = true
                continue
            }
            if c == "\u{60}" {
                flushText()
                word.pieces.append(("$(" + (try BashDelimiter.backticks(chars,&i)),true))
                active = true
                continue
            }
            if quote == nil {
                if c == "\"" || c == "'" { quote = c; active = true; word.quoted = true; continue }
                if !active && c == "#" {
                    while i < chars.count && chars[i] != "\n" { i += 1 }
                    continue
                }
                if c == "<", i < chars.count, chars[i] == "<" {
                    guard afterHere == nil else { throw Failure("每行只支持一个 here-doc") }
                    flush()
                    i += 1
                    let document = try BashHere.read(chars,&i)
                    afterHere = document.resume
                    tokens += [.op("<"),.word(document.word)]
                    continue
                }
                if c == ";",i < chars.count,chars[i] == ";" {
                    flush()
                    tokens += [.op("\n"),.word(Word(pieces:[(";;",false)])),.op(";")]
                    i += 1
                    continue
                }
                if ";|&<>\n".contains(c) {
                    if c == "\n",let resume = afterHere { i = resume; afterHere = nil }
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
                if "*?[".contains(c) { word.glob = true }
                if c == "(",active,literal.hasSuffix("="),word.pieces.isEmpty,!word.quoted {
                    word.arrayBody = try BashDelimiter.take(chars,&i)
                    flush()
                    continue
                }
                if c == ")" {
                    flush()
                    tokens += [.word(Word(pieces:[(")",false)])),.op(";")]
                    continue
                }
                if c == "(", !active, i < chars.count, chars[i] == "(" {
                    i += 1
                    let body = try BashDelimiter.take(chars,&i)
                    guard i < chars.count, chars[i] == ")" else { throw Failure("未闭合的算术命令") }
                    i += 1
                    tokens.append(.word(Word(pieces:[( "((" + body + "))",false)])))
                    continue
                }
                if c == "(", i < chars.count, chars[i] == ")" {
                    if active { literal += "()" }
                    else if case .word(var previous)? = tokens.last, previous.constant != nil {
                        previous.pieces.append(("()",false))
                        tokens[tokens.count - 1] = .word(previous)
                    } else { throw Failure("函数名无效") }
                    i += 1
                    continue
                }
                if c == "{", !active, i < chars.count, !chars[i].isWhitespace,
                   let end = chars[i...].firstIndex(of:"}"), end+1 == chars.count || chars[end+1].isWhitespace || ";|&".contains(chars[end+1]),
                   let values = try BashRange.values(String(chars[i..<end])) {
                    guard tokens.count + values.count < 4096 else { throw Failure("花括号展开过长") }
                    for value in values { tokens.append(.word(Word(pieces:[(value,false)],quoted:true,rangeExpanded:true))) }
                    i = end + 1
                    continue
                }
                if c == "{" || c == "}" {
                    flush()
                    tokens.append(.word(Word(pieces:[(String(c), false)])))
                    if c == "{" { tokens.append(.op(";")) }
                    continue
                }
                if "()".contains(c) { throw Failure("不支持分组，字面字符请加引号") }
            }
            literal.append(c)
            active = true
        }
        guard quote == nil, afterHere == nil else { throw Failure("引号或 here-doc 未闭合") }
        flush()
        return tokens
    }
}
