import Foundation

private indirect enum ScriptStatement {
    case pipeline(CommandLine.Step)
    case branch([ScriptStatement],[ScriptStatement],[ScriptStatement])
    case each(String,[CommandLine.Word],[ScriptStatement])
    case loop(Bool,[ScriptStatement],[ScriptStatement])
}

private struct ScriptParser {
    typealias Step = CommandLine.Step
    private var pending: ArraySlice<Step>

    init(_ source: String) throws {
        let steps = try CommandLine(source,scriptBody:true).steps
        var expanded = [Step]()
        for step in steps {
            var pipeline = step.pipeline
            if let word = pipeline.first?.words.first,!word.quoted,
               ["if","while","until","do","then","else"].contains(word.constant ?? ""),pipeline[0].words.count > 1 {
                pipeline[0].words.removeFirst()
                expanded.append(Step(gate:step.gate,pipeline:[CommandLine.Command(words:[word])]))
                expanded.append(Step(gate:";",pipeline:pipeline))
            } else { expanded.append(step) }
        }
        pending = expanded[...]
    }

    private var keyword: String {
        guard let word = pending.first?.pipeline.first?.words.first,!word.quoted else { return "" }
        return word.constant ?? ""
    }

    private mutating func consume(_ name: String) throws {
        guard keyword == name, let step = pending.popFirst(),step.pipeline.count == 1,
              step.pipeline[0].words.count == 1 else { throw Failure("脚本缺少 \(name)") }
    }

    mutating func parse(until: Set<String> = [],depth: Int = 0) throws -> [ScriptStatement] {
        guard depth < 12 else { throw Failure("脚本嵌套过深") }
        var list = [ScriptStatement]()
        while let step = pending.first, !until.contains(keyword) {
            let head = keyword
            pending = pending.dropFirst()
            switch head {
            case "if":
                let test = try parse(until:["then"],depth:depth+1)
                try consume("then")
                let yes = try parse(until:["else","fi"],depth:depth+1)
                var no = [ScriptStatement]()
                if keyword == "else" { try consume("else"); no = try parse(until:["fi"],depth:depth+1) }
                try consume("fi")
                list.append(.branch(test,yes,no))
            case "for":
                let words = step.pipeline[0].words
                guard words.count >= 3, let key = words[1].constant, words[2].constant == "in" else {
                    throw Failure("用法：for NAME in 列表; do 命令; done")
                }
                try consume("do")
                let body = try parse(until:["done"],depth:depth+1)
                try consume("done")
                list.append(.each(key,Array(words.dropFirst(3)),body))
            case "while","until":
                let test = try parse(until:["do"],depth:depth+1)
                try consume("do")
                let body = try parse(until:["done"],depth:depth+1)
                try consume("done")
                list.append(.loop(head == "while",test,body))
            case "else","elif","done","fi","do","then": throw Failure("脚本中出现意外的 \(head)")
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
    var state: CommandState
    var stdin: ArraySlice<String>
    var status: Int32 = 0
    var exited = false
    var errexit = false
    var output = ""

    mutating func tick() throws {
        try state.allowance?.consume()
    }

    mutating func run(_ statements: [ScriptStatement], testing: Bool = false) async throws {
        for (index,statement) in statements.enumerated() {
            if exited { return }
            try tick()
            switch statement {
            case .each(let key,let words,let body):
                guard state.validName(key) else { throw Failure("无效变量名") }
                let values = try state.arguments([CommandLine.Word(pieces:[("for",false)])]+words,status:status)
                for value in values.dropFirst() {
                    if exited { break }
                    try tick()
                    state.vars[key] = value
                    try await run(body)
                }
            case .branch(let condition,let yes,let no):
                try await run(condition,testing:true)
                let chosen = status == 0 ? yes : no
                if !exited { status = 0; try await run(chosen) }
            case .loop(let positive,let test,let body):
                var previous: Int32 = 0
                while !exited {
                    try tick()
                    try await run(test,testing:true)
                    if exited { break }
                    if (status == 0) != positive { status = previous; break }
                    try await run(body)
                    previous = status
                }
            case .pipeline(let step):
                if step.gate == "&&" && status != 0 || step.gate == "||" && status == 0 { continue }
                var pipe: String?
                for (i,command) in step.pipeline.enumerated() {
                    try tick()
                    let words = try state.arguments(command.words,status:status)
                    let incoming = try command.input.map { try state.read($0.expand(state.vars)) } ?? pipe
                    let result: CommandOutput
                    switch words.first {
                    case "read":
                        let name = try state.readVariable(words)
                        let line = incoming.map { String($0.prefix(while:{ $0 != "\n" })) } ?? stdin.popFirst()
                        state.vars[name] = line ?? ""
                        result = CommandOutput("",line == nil ? 1 : 0)
                    case "set":
                        guard words.count == 2, ["-e","+e"].contains(words[1]) else { throw Failure("仅支持 set -e / +e") }
                        errexit = words[1] == "-e"
                        result = CommandOutput()
                    default: result = try await state.execute(words,input:incoming)
                    }
                    status = result.status
                    if let target = command.output {
                        try state.write(result.text,to:target.expand(state.vars),append:command.append)
                    } else if i == step.pipeline.count-1 { output += result.text }
                    else { pipe = result.text }
                    guard output.utf8.count <= 1048576 else { throw Failure("脚本输出过大") }
                    if words.first == "exit" { exited = true; return }
                }
                if errexit && status != 0 && !testing {
                    if index+1 < statements.count, case .pipeline(let next) = statements[index+1],
                       ["&&","||"].contains(next.gate) { continue }
                    exited = true
                }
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
        let inline = args[0] == "-c"
        guard !inline || args.count >= 2 else { throw Failure("缺少 -c 命令") }
        let code = inline ? args[1] : try read(args[0])
        var parser = try ScriptParser(code)
        let statements = try parser.parse()
        var sub = self
        if sub.allowance == nil { sub.allowance = ScriptAllowance() }
        sub.scriptDepth += 1
        sub.approvedDiff = nil
        let params = args.dropFirst(inline ? 2 : 0)
        sub.scriptArgs = Array(params.dropFirst())
        sub.vars = sub.vars.filter { Int($0.key) == nil }
        for (i,value) in params.enumerated() { sub.vars[String(i)] = value }
        sub.vars["#"] = String(max(params.count-1,0))
        sub.vars["@"] = params.dropFirst().joined(separator:" ")
        sub.vars["*"] = sub.vars["@"]
        var evaluator = ScriptEvaluator(state:sub,stdin:lines(input ?? "")[...])
        try await evaluator.run(statements)
        return CommandOutput(evaluator.output,evaluator.status)
    }
}
