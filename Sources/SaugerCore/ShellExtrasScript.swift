import Foundation

private indirect enum ScriptStatement {
    case pipeline(CommandLine.Step)
    case branch([ScriptStatement],[ScriptStatement],[ScriptStatement])
    case each(String,[CommandLine.Word],[ScriptStatement])
    case loop(Bool,[ScriptStatement],[ScriptStatement])
    case function(String,[ScriptStatement])
    case counted([String],[ScriptStatement])
    case arithmetic(String)
    case assign(String,Bool,[CommandLine.Word])
    case match(CommandLine.Word,[([CommandLine.Word],[ScriptStatement])])
}

private struct ScriptParser {
    typealias Step = CommandLine.Step
    private var pending: ArraySlice<Step>

    init(_ source: String) throws {
        let steps = try CommandLine(source,scriptBody:true).steps
        var expanded = [Step]()
        for step in steps {
            var pipeline = step.pipeline
            var gate = step.gate
            while let word = pipeline.first?.words.first,!word.quoted,
               ["if","elif","while","until","do","then","else"].contains(word.constant ?? ""),pipeline[0].words.count > 1 {
                pipeline[0].words.removeFirst()
                expanded.append(Step(gate:gate,pipeline:[CommandLine.Command(words:[word])]))
                gate = ";"
            }
            if pipeline[0].words.count > 3,pipeline[0].words.first?.constant == "case",
               pipeline[0].words[2].constant == "in" {
                let head = Array(pipeline[0].words.prefix(3))
                expanded.append(Step(gate:gate,pipeline:[CommandLine.Command(words:head)]))
                pipeline[0].words.removeFirst(3)
                gate = ";"
            }
            expanded.append(Step(gate:gate,pipeline:pipeline))
        }
        pending = expanded[...]
    }

    private var keyword: String {
        guard let word = pending.first?.pipeline.first?.words.first,!word.quoted else { return "" }
        return word.constant ?? ""
    }

    private mutating func consume(_ name: String) throws {
        guard keyword == name, let step = pending.popFirst(),step.pipeline.count == 1,
              step.pipeline[0].words.count == 1,step.pipeline[0].input == nil,step.pipeline[0].output == nil
        else { throw Failure("脚本缺少 \(name)，或控制符上使用了不支持的重定向") }
    }

    private mutating func branch(_ depth: Int) throws -> ScriptStatement {
        guard depth < 12 else { throw Failure("条件嵌套过深") }
        let test = try parse(until:["then"],depth:depth+1)
        guard !test.isEmpty else { throw Failure("if 缺少条件") }
        try consume("then")
        let yes = try parse(until:["else","elif","fi"],depth:depth+1)
        var no = [ScriptStatement]()
        if keyword == "elif" {
            try consume("elif")
            no = [try branch(depth+1)]
        } else {
            if keyword == "else" { try consume("else"); no = try parse(until:["fi"],depth:depth+1) }
            try consume("fi")
        }
        return .branch(test,yes,no)
    }

    private mutating func match(_ step:Step,depth:Int) throws -> ScriptStatement {
        let words = step.pipeline[0].words
        guard step.pipeline.count == 1,words.count == 3,words[2].constant == "in" else { throw Failure("用法：case 值 in 模式) 命令 ;; esac") }
        var arms = [([CommandLine.Word],[ScriptStatement])]()
        while keyword != "esac" {
            guard let patterns = pending.popFirst(),patterns.pipeline.last?.words.last?.constant == ")" else { throw Failure("case 缺少模式或 esac") }
            var choices = [CommandLine.Word]()
            for (index,pattern) in patterns.pipeline.enumerated() {
                guard pattern.words.count == (index+1 == patterns.pipeline.count ? 2 : 1),
                      pattern.input == nil,pattern.output == nil else { throw Failure("无效 case 模式") }
                choices.append(pattern.words[0])
            }
            let body = try parse(until:[";;","esac"],depth:depth+1)
            arms.append((choices,body))
            if keyword == ";;" { try consume(";;") }
        }
        try consume("esac")
        return .match(words[1],arms)
    }

    mutating func parse(until: Set<String> = [],depth: Int = 0) throws -> [ScriptStatement] {
        guard depth < 12 else { throw Failure("脚本嵌套过深") }
        var list = [ScriptStatement]()
        while let step = pending.first, !until.contains(keyword) {
            let head = keyword
            pending = pending.dropFirst()
            // Never drop a short-circuit guard when parsing a compound command.
            if ["&&","||"].contains(step.gate),
               ["if","while","until","for","function","case"].contains(head) || head.hasSuffix("()") || head.hasPrefix("((") {
                throw Failure("请用 if 语句控制复合命令")
            }
            if let declaration = step.pipeline[0].words.first,let body = declaration.arrayBody {
                guard !["&&","||"].contains(step.gate),step.pipeline.count == 1,step.pipeline[0].words.count == 1,
                      step.pipeline[0].input == nil,step.pipeline[0].output == nil else { throw Failure("请单独执行数组赋值") }
                let raw = declaration.pieces.first?.0 ?? ""
                let append = raw.hasSuffix("+=")
                let plan = try CommandLine("values " + body.replacingOccurrences(of:"\n",with:" "),scriptBody:true)
                guard plan.steps.count == 1,plan.steps[0].pipeline.count == 1,
                      let values = plan.steps[0].pipeline.first,values.input == nil,values.output == nil,
                      !values.words.contains(where: { $0.arrayBody != nil }) else { throw Failure("只支持一维数组的值列表") }
                list.append(.assign(String(raw.dropLast(append ? 2 : 1)),append,values.words))
                continue
            }
            if head.hasPrefix("(("), head.hasSuffix("))") {
                guard step.pipeline.count == 1,step.pipeline[0].words.count == 1,step.pipeline[0].input == nil,
                      step.pipeline[0].output == nil else { throw Failure("请单独执行算术命令") }
                list.append(.arithmetic(String(head.dropFirst(2).dropLast(2))))
                continue
            }
            if head == "function" || head.hasSuffix("()") {
                var declaration = step.pipeline[0].words
                if head == "function" { declaration.removeFirst() }
                guard step.pipeline.count == 1,step.pipeline[0].input == nil,step.pipeline[0].output == nil,
                      let label = declaration.first?.constant, !declaration[0].quoted else { throw Failure("无效函数声明") }
                let name = label.hasSuffix("()") ? String(label.dropLast(2)) : label
                guard BashParameter.simple(name), let initial = name.first,initial.isLetter || initial == "_" else {
                    throw Failure("函数名无效")
                }
                if declaration.count == 1 { try consume("{") }
                else if declaration.count != 2 || declaration[1].constant != "{" { throw Failure("函数缺少 {") }
                let body = try parse(until:["}"],depth:depth+1)
                try consume("}")
                list.append(.function(name,body))
                continue
            }
            switch head {
            case "case": list.append(try match(step,depth:depth))
            case "if":
                list.append(try branch(depth))
            case "for":
                let words = step.pipeline[0].words
                if words.count == 2,let raw = words[1].constant,raw.hasPrefix("(("),raw.hasSuffix("))") {
                    let parts = raw.dropFirst(2).dropLast(2).components(separatedBy:";").map { $0.trimmingCharacters(in:.whitespacesAndNewlines) }
                    guard parts.count == 3 else { throw Failure("用法：for ((初值;条件;递增)); do …; done") }
                    try consume("do")
                    let body = try parse(until:["done"],depth:depth+1)
                    try consume("done")
                    list.append(.counted(parts,body))
                    continue
                }
                guard words.count >= 2, let key = words[1].constant, words.count == 2 || words[2].constant == "in" else {
                    throw Failure("用法：for NAME in 列表; do 命令; done")
                }
                try consume("do")
                let body = try parse(until:["done"],depth:depth+1)
                try consume("done")
                list.append(.each(key,words.count == 2 ? [CommandLine.Word(pieces:[("@",true)])] : Array(words.dropFirst(3)),body))
            case "while","until":
                let test = try parse(until:["do"],depth:depth+1)
                try consume("do")
                let body = try parse(until:["done"],depth:depth+1)
                try consume("done")
                list.append(.loop(head == "while",test,body))
            case "else","elif","done","fi","do","then","{","}","esac",";;",")": throw Failure("脚本中出现意外的 \(head)")
            default: list.append(.pipeline(step))
            }
        }
        return list
    }
}

/// Shared by nested scripts so recursively invoked loops cannot multiply the
/// execution allowance. One shell session evaluates these statements serially.
final class ScriptAllowance {
    private var remaining = 2048
    private let deadline = ContinuousClock.now.advanced(by:.seconds(180))
    func consume() throws {
        try Task.checkCancellation()
        remaining -= 1
        guard remaining >= 0, ContinuousClock.now <= deadline else { throw Failure("脚本已达步数或时间上限") }
    }
}

private struct ScriptEvaluator {
    typealias Word = CommandLine.Word
    var state: CommandState
    var stdin: ArraySlice<String>
    var status: Int32 = 0
    var exited = false
    var errexit = false
    var nounset = false
    var pipefail = false
    var output = ""
    var functions = [String:[ScriptStatement]]()
    var arrays = [String:[Int:String]]()
    var locals = Set<String>()
    var depth = 0
    var function = false
    var returning = false
    var loopDepth = 0
    var loopControl: String?
    var substituted: Int32?

    var stopped: Bool { exited || returning || loopControl != nil }

    mutating func storeArray(_ name:String, _ items:[Int:String]) throws {
        guard state.validName(name),items.count <= 2048,
              items.values.reduce(0, { $0+$1.utf8.count }) <= 65536 else { throw Failure("数组名无效或数组过大") }
        arrays[name] = items
        state.vars[name] = items[0]
    }

    func arrayValues(_ key:String) throws -> [String] {
        var label = key.dropFirst()
        let count = label.first == "#"
        if count { label = label.dropFirst() }
        guard let bracket = label.firstIndex(of:"["),label.last == "]" else { throw Failure("数组表达式未闭合") }
        let name = String(label[..<bracket])
        guard state.validName(name) else { throw Failure("无效数组名") }
        let field = String(label[label.index(after:bracket)...].dropLast())
        let items = arrays[name] ?? [:]
        if field == "@" || field == "*" {
            if count { return [String(items.count)] }
            return items.keys.sorted().compactMap { items[$0] }
        }
        guard let index = Int(try BashArithmetic.evaluate(field,state.vars)),(0..<65536).contains(index) else { throw Failure("无效数组下标") }
        if nounset && items[index] == nil { throw Failure("未设置数组元素 \(label)") }
        let value = items[index] ?? ""
        return [count ? String(value.count) : value]
    }

    mutating func arithmetic(_ input:String) throws -> Bool {
        let raw = input.trimmingCharacters(in:.whitespacesAndNewlines)
        for op in ["++","--"] where raw.hasPrefix(op) || raw.hasSuffix(op) {
            let prefix = raw.hasPrefix(op)
            let name = String(prefix ? raw.dropFirst(2) : raw.dropLast(2))
            guard state.validName(name) else { throw Failure("无效算术变量") }
            let before = try BashArithmetic.evaluate(name,state.vars)
            let after = try BashArithmetic.evaluate(name + (op == "++" ? "+1" : "-1"),state.vars)
            state.vars[name] = after
            return (prefix ? after : before) != "0"
        }
        for op in ["+=","-=","*=","/=","%=","="] {
            guard let r = raw.range(of:op), op != "=" || !raw.contains("==") else { continue }
            let key = raw[..<r.lowerBound].trimmingCharacters(in:.whitespaces)
            if !state.validName(key) { continue }
            let expression = String(raw[r.upperBound...])
            let update = op == "=" ? expression : key + op.dropLast() + "(" + expression + ")"
            let result = try BashArithmetic.evaluate(update,state.vars)
            state.vars[key] = result
            return result != "0"
        }
        return try BashArithmetic.evaluate(raw,state.vars) != "0"
    }

    mutating func tick() throws {
        try state.allowance?.consume()
    }

    mutating func parameters(_ args: [String]) {
        state.scriptArgs = args
        state.vars = state.vars.filter { $0.key == "0" || Int($0.key) == nil }
        for (n, value) in args.enumerated() { state.vars[String(n+1)] = value }
        state.vars["#"] = String(args.count)
        state.vars["@"] = args.joined(separator:" ")
        state.vars["*"] = state.vars["@"]
    }

    mutating func options(_ args:[String]) throws {
        var rest = args[...]
        while let flag = rest.popFirst() {
            if flag == "--" { parameters(Array(rest)); return }
            guard flag.count > 1, flag.hasPrefix("-") || flag.hasPrefix("+") else {
                throw Failure("用法：set [-eu] [-o pipefail] 或 set -- 参数")
            }
            let enabled = flag.first == "-"
            for option in flag.dropFirst() {
                switch option {
                case "e": errexit = enabled
                case "u": nounset = enabled
                case "o":
                    guard rest.popFirst() == "pipefail" else { throw Failure("仅支持 set -o pipefail") }
                    pipefail = enabled
                default: throw Failure("不支持 set 选项 \(option)")
                }
            }
        }
    }

    // The nested parser only sees text from the original script. Its output
    // becomes a literal piece, never a second command or redirection.
    mutating func resolve(_ original:Word) async throws -> Word {
        var word = original
        for (i,(key,variable)) in original.pieces.enumerated() where variable {
            if key.hasPrefix("{"),key.hasSuffix("]") {
                word.pieces[i] = (try arrayValues(key).joined(separator:" "),false)
            } else if key.hasPrefix("$(") {
                guard depth < 12 else { throw Failure("命令替换嵌套过深") }
                var parser = try ScriptParser(String(key.dropFirst(2)))
                let stmts = try parser.parse()
                var child = self
                child.depth += 1
                child.output = ""
                child.errexit = false
                child.loopDepth = 0
                try await child.run(stmts)
                substituted = child.status
                var value = child.output[...]
                while value.last == "\n" { value.removeLast() }
                guard value.utf8.count <= 65536 else { throw Failure("命令替换输出过长") }
                word.pieces[i] = (String(value),false)
            } else if nounset && !key.hasPrefix("{") && !key.hasPrefix("(") && state.vars[key] == nil {
                throw Failure("未设置变量 \(key)")
            }
        }
        return word
    }

    mutating func arguments(_ words:[Word]) async throws -> [String] {
        _ = try state.arguments([],status:status)
        substituted = nil
        var resolved = [Word]()
        var size = 0
        for (index,word) in words.enumerated() {
            if index > 0,word.pieces.count == 1,word.pieces[0].1,word.pieces[0].0.hasPrefix("{"),
               !word.pieces[0].0.hasPrefix("{#"),word.pieces[0].0.hasSuffix("[@]") {
                for value in try arrayValues(word.pieces[0].0) {
                    size += value.utf8.count
                    guard resolved.count < 4096,size <= 65536 else { throw Failure("数组参数过长") }
                    resolved.append(Word(pieces:[(value,false)],quoted:true))
                }
                continue
            }
            let item = try await resolve(word)
            size += item.pieces.reduce(0) { $0 + $1.0.utf8.count }
            guard size <= 65536 else { throw Failure("参数过长") }
            if index > 0, !word.quoted,word.pieces.count == 1,word.pieces[0].1,
               word.pieces[0].0.hasPrefix("$("),let value = item.constant {
                // Split unquoted substitution output into data arguments only.
                // No second pass through the lexer, operators or glob expansion.
                for field in value.split(whereSeparator: { " \t\n".contains($0) }) {
                    guard resolved.count < 4096 else { throw Failure("参数过多") }
                    resolved.append(Word(pieces:[(String(field),false)],quoted:true))
                }
            } else { resolved.append(item) }
        }
        return try state.arguments(resolved,status:status)
    }

    mutating func invoke(_ body:[ScriptStatement], args:[String], input:String?,
                         sourcing:Bool, testing:Bool) async throws -> CommandOutput {
        guard depth < 12 else { throw Failure("函数或 source 嵌套过深") }
        var child = self
        child.depth += 1
        child.output = ""
        child.function = true
        child.locals = []
        if let input { child.stdin = state.lines(input)[...] }
        if !sourcing || !args.isEmpty { child.parameters(args) }
        try await child.run(body,testing:testing)
        if input == nil { stdin = child.stdin }
        for key in child.locals {
            child.state.vars[key] = state.vars[key]
            child.arrays[key] = arrays[key]
        }
        arrays = child.arrays
        let positional = state.scriptArgs
        state = child.state
        if !sourcing || !args.isEmpty { parameters(positional) }
        functions = child.functions
        exited = child.exited
        errexit = child.errexit
        nounset = child.nounset
        pipefail = child.pipefail
        loopControl = child.loopControl
        return CommandOutput(child.output,child.status)
    }

    mutating func command(_ words:[String], input:String?, testing:Bool) async throws -> CommandOutput {
        guard let name = words.first else { throw Failure("缺少命令") }
        let args = Array(words.dropFirst())
        if args.isEmpty, let equal = name.range(of:"]="),let bracket = name.firstIndex(of:"["),bracket < equal.lowerBound {
            let base = String(name[..<bracket])
            let expression = String(name[name.index(after:bracket)..<equal.lowerBound])
            guard let index = Int(try BashArithmetic.evaluate(expression,state.vars)),(0..<65536).contains(index) else {
                throw Failure("无效数组下标")
            }
            var items = arrays[base] ?? [:]
            items[index] = String(name[equal.upperBound...])
            try storeArray(base,items)
            return CommandOutput()
        }
        if let body = functions[name] {
            return try await invoke(body,args:args,input:input,sourcing:false,testing:testing)
        }
        switch name {
        case "seq":
            guard (1...3).contains(args.count),args.allSatisfy({ Int($0) != nil }),
                  let start = Int(args.count == 1 ? "1" : args[0]),
                  let end = Int(args.last ?? ""),let step = Int(args.count == 3 ? args[1] : "1"),
                  step != 0,step != Int.min else { throw Failure("用法：seq [首项 [步长]] 末项") }
            if step > 0 ? start > end : start < end { return CommandOutput() }
            let values = try BashRange.values("\(start)..\(end)..\(step)") ?? []
            return CommandOutput(state.joined(values))
        case "read":
            let key = try state.readVariable(words)
            let line = input.map { String($0.prefix(while:{ $0 != "\n" })) } ?? stdin.popFirst()
            state.vars[key] = line ?? ""
            return CommandOutput("",line == nil || input == "" ? 1 : 0)
        case "set": try options(args)
        case "shift":
            guard args.count <= 1,let count = Int(args.first ?? "1"),count >= 0 else { throw Failure("shift 需要非负整数") }
            guard count <= state.scriptArgs.count else { return CommandOutput("",1) }
            parameters(Array(state.scriptArgs.dropFirst(count)))
        case "local","export","unset":
            guard name != "local" || function else { throw Failure("local 仅限函数内使用") }
            for pair in args {
                let parts = pair.split(separator:"=",maxSplits:1,omittingEmptySubsequences:false)
                let key = String(parts[0])
                guard state.validName(key) else { throw Failure("无效变量名") }
                if name == "local" { locals.insert(key) }
                if name == "unset" { state.vars[key] = nil; arrays[key] = nil }
                else if parts.count == 2 { state.vars[key] = String(parts[1]) }
                else if name == "local" { state.vars[key] = "" }
            }
        case "source",".":
            guard let path = args.first else { throw Failure("source 需要脚本路径") }
            var parser = try ScriptParser(state.read(path))
            let body = try parser.parse()
            return try await invoke(body,args:Array(args.dropFirst()),input:input,sourcing:true,testing:testing)
        case "return":
            guard function,args.count <= 1,let code = UInt8(args.first ?? String(status)) else { throw Failure("return 仅限函数和 source，退出码应为 0 到 255") }
            returning = true
            return CommandOutput("",Int32(code))
        case "break","continue":
            guard loopDepth > 0, args.isEmpty else { throw Failure("请在循环中使用 \(name)") }
            loopControl = name
        case ":": break
        default:
            let result = try await state.execute(words,input:input)
            if name == "exit" { exited = true }
            if args.isEmpty, let equal = name.firstIndex(of:"="), state.validName(String(name[..<equal])), let substituted {
                return CommandOutput("",substituted)
            }
            return result
        }
        return CommandOutput()
    }

    mutating func run(_ statements: [ScriptStatement], testing: Bool = false) async throws {
        for (index,statement) in statements.enumerated() {
            if stopped { return }
            try tick()
            switch statement {
            case .assign(let name,let append,let words):
                var items = append ? arrays[name] ?? [:] : [:]
                var next = (items.keys.max() ?? -1) + 1
                for value in try await arguments(words).dropFirst() {
                    guard next < 65536 else { throw Failure("数组过长") }
                    items[next] = value
                    next += 1
                }
                try storeArray(name,items)
                status = substituted ?? 0
            case .match(let word,let arms):
                _ = try state.arguments([],status:status)
                let value = try await resolve(word).expand(state.vars)
                status = 0
                outer: for (patterns,body) in arms {
                    for pattern in patterns {
                        try tick()
                        let p = try await resolve(pattern).expand(state.vars)
                        let matched = try pattern.quoted ? p == value : ShellRegex.wildcard(p).matches(value)
                        if matched { try await run(body,testing:testing); break outer }
                    }
                }
            case .arithmetic(let text):
                status = try arithmetic(text) ? 0 : 1
                if errexit && !testing && status != 0 { exited = true }
            case .counted(let parts,let body):
                if !parts[0].isEmpty { _ = try arithmetic(parts[0]) }
                status = 0
                loopDepth += 1
                while !stopped {
                    try tick()
                    if !parts[1].isEmpty, try !arithmetic(parts[1]) { break }
                    try await run(body,testing:testing)
                    if exited || returning || loopControl == "break" { break }
                    loopControl = nil
                    if !parts[2].isEmpty { _ = try arithmetic(parts[2]) }
                }
                loopControl = nil
                loopDepth -= 1
            case .function(let key,let body):
                functions[key] = body
                status = 0
            case .each(let key,let words,let body):
                guard state.validName(key) else { throw Failure("无效变量名") }
                let values = try await arguments([Word(pieces:[("for",false)])]+words)
                loopDepth += 1
                status = 0
                for value in values.dropFirst() {
                    if stopped { break }
                    try tick()
                    state.vars[key] = value
                    try await run(body,testing:testing)
                    if loopControl == "break" { break }
                    loopControl = nil
                }
                loopControl = nil
                loopDepth -= 1
            case .branch(let condition,let yes,let no):
                try await run(condition,testing:true)
                let chosen = status == 0 ? yes : no
                if !stopped { status = 0; try await run(chosen,testing:testing) }
            case .loop(let positive,let test,let body):
                var previous: Int32 = 0
                loopDepth += 1
                while !stopped {
                    try tick()
                    try await run(test,testing:true)
                    if stopped { break }
                    if (status == 0) != positive { status = previous; break }
                    try await run(body,testing:testing)
                    previous = status
                    if loopControl == "break" { break }
                    loopControl = nil
                }
                loopControl = nil
                loopDepth -= 1
            case .pipeline(let step):
                if step.gate == "&&" && status != 0 || step.gate == "||" && status == 0 { continue }
                let negated = step.pipeline.first?.words.first?.constant == "!" && step.pipeline.first?.words.first?.quoted == false
                var guarded = testing || negated
                if index + 1 < statements.count, case .pipeline(let next) = statements[index+1],
                   ["&&","||"].contains(next.gate) { guarded = true }
                var pipe: String?
                var failed: Int32 = 0
                for (i,cmd) in step.pipeline.enumerated() {
                    try tick()
                    let words = try await arguments(negated && i == 0 ? Array(cmd.words.dropFirst()) : cmd.words)
                    var incoming = pipe
                    if let input = cmd.input {
                        let source = try await resolve(input)
                        let text = try source.expand(state.vars)
                        incoming = try input.here ? text : state.read(text)
                    }
                    var target: String?
                    if let out = cmd.output { let dest = try await resolve(out); target = try dest.expand(state.vars) }
                    let result: CommandOutput
                    if step.pipeline.count == 1 {
                        result = try await command(words,input:incoming,testing:guarded)
                    } else {
                        var stage = self
                        result = try await stage.command(words,input:incoming,testing:guarded || i+1 < step.pipeline.count)
                    }
                    status = result.status
                    if status != 0 { failed = status }
                    if let target { try state.write(result.text,to:target,append:cmd.append) }
                    else if i+1 == step.pipeline.count { output += result.text }
                    else { pipe = result.text }
                    guard output.utf8.count <= 1048576, result.text.utf8.count <= 1048576 else { throw Failure("脚本输出过大") }
                    if stopped { return }
                }
                if pipefail && failed != 0 { status = failed }
                if negated { status = status == 0 ? 1 : 0 }
                if errexit && status != 0 && !guarded { exited = true }
            }
        }
    }
}

extension CommandState {
    func validName(_ name: String) -> Bool {
        guard let c = name.first,c == "_" || c.isLetter else { return false }
        return name.allSatisfy { $0 == "_" || $0.isLetter || $0.isNumber }
    }

    func condition(_ words: [String]) throws -> CommandOutput {
        var args = words.dropFirst()
        if let cmd = words.first,cmd != "test" {
            guard args.popLast() == (cmd == "[" ? "]" : "]]") else { throw Failure("缺少测试结束符") }
        }
        let negate = args.first == "!"
        if negate { args = args.dropFirst() }
        let values = Array(args)
        let result: Bool
        switch values.count {
        case 0: result = false
        case 1: result = !values[0].isEmpty
        case 2:
            switch values[0] {
            case "-n": result = !values[1].isEmpty
            case "-z": result = values[1].isEmpty
            case "-d","-e","-f","-s":
                let file = try workspace.url(path(values[1]))
                var dir: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath:file.path,isDirectory:&dir)
                switch values[0] {
                case "-d": result = exists && dir.boolValue
                case "-f": result = exists && !dir.boolValue
                case "-s": result = exists && ((try? workspace.read(path(values[1])).isEmpty) == false)
                default: result = exists
                }
            default: throw Failure("不支持该文件测试")
            }
        case 3:
            switch values[1] {
            case "=","==","!=":
                let same = words.first == "[[" ? try ShellRegex.wildcard(values[2]).matches(values[0]) : values[0] == values[2]
                result = same != (values[1] == "!=")
            case "=~": result = try ShellRegex(values[2]).matches(values[0])
            default:
                guard let a = Int(values[0]),let b = Int(values[2]),
                      let comparison = ["-gt":a>b,"-ge":a>=b,"-lt":a<b,"-le":a<=b,"-eq":a==b,"-ne":a != b][values[1]]
                else { throw Failure("不支持该比较运算") }
                result = comparison
            }
        default: throw Failure("无效 test 表达式")
        }
        return CommandOutput("",result != negate ? 0 : 1)
    }

    func script(_ args: [String],input: String?) async throws -> CommandOutput {
        guard scriptDepth < 3, !args.isEmpty else { throw Failure("脚本缺少路径或嵌套超过三层") }
        var rest = args[...]
        var options = [String]()
        var inline = false
        while let flag = rest.first, flag.hasPrefix("-") {
            rest = rest.dropFirst()
            if flag == "--" { break }
            inline = flag.hasSuffix("c")
            let option = inline ? String(flag.dropLast()) : flag
            if option != "-" {
                options.append(option)
                if option.hasSuffix("o"), let name = rest.popFirst() { options.append(name) }
            }
            if inline { break }
        }
        guard let source = rest.popFirst() else { throw Failure("缺少脚本路径或 -c 命令") }
        let code = inline ? source : try read(source)
        if code.split(separator:"\n").allSatisfy({ let s = $0.trimmingCharacters(in:.whitespacesAndNewlines); return s.isEmpty || s.hasPrefix("#") }) { return CommandOutput() }
        var parser = try ScriptParser(code)
        let statements = try parser.parse()
        var sub = self
        if sub.allowance == nil { sub.allowance = ScriptAllowance() }
        sub.scriptDepth += 1
        sub.approvedDiff = nil
        sub.vars["0"] = inline ? rest.popFirst() ?? "bash" : source
        var evaluator = ScriptEvaluator(state:sub,stdin:lines(input ?? "")[...])
        evaluator.parameters(Array(rest))
        try evaluator.options(options)
        try await evaluator.run(statements)
        return CommandOutput(evaluator.output,evaluator.status)
    }
}
