import Foundation

/// A declarative subset of Make/CMake. A target is a list of translation
/// units, never a path to a host executable. Rebuild on every invocation.
enum BuildDriver {
    struct Job {
        let label: String
        let words: [String]
        var buildOnly = false
        var stdin: String?
    }

    static func command(_ cmd: String, args: [String], state: CommandState, input: String?) async throws -> CommandOutput {
        var local = state
        guard local.scriptDepth < 2 else { throw Failure("不支持递归构建") }
        local.scriptDepth += 1
        let jobs: [Job]
        switch cmd {
        case "make":
            var parser = MakePlan(state:local)
            jobs = try parser.parse(args)
        case "cmake","ctest":
            var parser = CMakePlan(state:local)
            jobs = try parser.parse(cmd,args)
        default: throw UnsupportedCommand(name:cmd)
        }
        guard !jobs.isEmpty, jobs.count <= 32 else { throw Failure("构建计划为空或超过 32 个步骤") }
        var log = ""
        for job in jobs {
            try Task.checkCancellation()
            let source = try job.stdin.map { try local.read($0) } ?? input
            let result: CommandOutput
            if job.buildOnly {
                var request = try ProgramRequest.prepare("run",args:Array(job.words.dropFirst()),state:local,input:nil)
                request.buildOnly = true
                result = try await request.execute(io:local.programIO,workspace:local.workspace,folder:local.folder)
            } else {
                result = try await local.execute(job.words,input:source)
            }
            log += "[\(job.label)]\n" + result.text
            if !log.hasSuffix("\n") { log += "\n" }
            if result.status != 0 { return CommandOutput(log,result.status) }
            if job.buildOnly { log += "编译和链接已通过（仅内存验证，未执行或保存二进制）。\n" }
            if log.utf8.count > 1_048_576 { throw Failure("构建日志超过 1 MiB") }
        }
        return CommandOutput(log)
    }

    static func check(_ name: String) throws {
        guard !name.isEmpty, name.utf8.count <= 1024, !name.hasPrefix("/"),
              !name.hasPrefix("-"), !name.contains("\\"), !name.contains(":"),
              !name.split(separator:"/").contains(".."), !name.contains("\0")
        else { throw Failure("无效的构建路径或目标 \(name.prefix(100))") }
    }

    static func sources(_ paths: [String], state: CommandState) throws -> [String] {
        var result = [String]()
        for file in paths {
            try check(file)
            _ = try state.read(file)
            if ["h","hpp","hh","inc"].contains((file as NSString).pathExtension.lowercased()) { continue }
            guard let lang = ProgramRequest.language(for:file), ["c","cpp"].contains(lang),
                  result.first.map({ ProgramRequest.language(for:$0) == lang }) ?? true else {
                throw Failure("每个目标仅支持同语言的 C 或 C++ 源码和头文件")
            }
            if !result.contains(file) { result.append(file) }
        }
        guard (1...8).contains(result.count) else { throw Failure("目标需要 1 到 8 个源码文件") }
        return result
    }

    static func lines(_ text: String) throws -> [String] {
        guard text.utf8.count <= 131072 else { throw Failure("构建文件超过 128 KiB") }
        return text.replacingOccurrences(of:"\r\n",with:"\n")
            .replacingOccurrences(of:"\\\n",with:" ").components(separatedBy:"\n")
    }

    /// No nested interpreters, filesystem mutators, network requests, or
    /// command substitutions can be introduced through a recipe.
    static func words(_ text: String) throws -> ([String], String?) {
        let plan = try CommandLine(text,scriptBody:true)
        guard plan.steps.count == 1, let step = plan.steps.first, step.pipeline.count == 1,
              let command = step.pipeline.first,command.output == nil,
              command.words.count <= 128 else { throw Failure("构建命令只允许单条受支持的指令") }
        func literal(_ word: CommandLine.Word) throws -> String {
            guard let value = word.constant,!word.glob else { throw Failure("不支持构建脚本中的动态命令或通配符") }
            return value
        }
        let args = try command.words.map(literal)
        let source = try command.input.map(literal)
        if let source { try check(source) }
        return (args,source)
    }

    static func expand(_ text: String, _ vars: [String:String], make: Bool) throws -> String {
        var out = "", index = text.startIndex
        while index < text.endIndex {
            let c = text[index]
            index = text.index(after:index)
            if c != "$" { out.append(c); continue }
            guard index < text.endIndex else { throw Failure("变量引用不完整") }
            let open = text[index]
            index = text.index(after:index)
            let key: String
            if open == "{" || (make && open == "(") {
                let close: Character = open == "{" ? "}" : ")"
                guard let end = text[index...].firstIndex(of:close) else { throw Failure("未闭合的变量引用") }
                key = String(text[index..<end])
                index = text.index(after:end)
            } else if make && "@^<".contains(open) {
                key = String(open)
            } else { throw Failure("不支持的构建表达式") }
            guard let value = vars[key] else { throw Failure("未知构建变量 \(key.prefix(80))") }
            guard out.utf8.count + value.utf8.count <= 65536 else { throw Failure("构建变量展开过长") }
            out += value
        }
        guard out.utf8.count <= 65536 else { throw Failure("构建变量展开过长") }
        return out
    }
}

struct MakePlan {
    struct Rule {
        let dependencies: [String]
        var recipes = [String]()
    }

    let state: CommandState
    private var rules = [String:Rule]()
    private var vars = ["CC":"cc", "CXX":"c++", "CFLAGS":"", "CXXFLAGS":"", "CPPFLAGS":"", "LDFLAGS":"", "LDLIBS":""]
    private var binaries = [String:[String]]()
    private var objects = [String:[String]]()
    private var visiting = Set<String>()
    private var done = Set<String>()
    private var jobs = [BuildDriver.Job]()
    private var executed = Set<String>()
    private var dry = false
    private var variablesSize = 0

    init(state: CommandState) { self.state = state }

    mutating func parse(_ arguments: [String]) throws -> [BuildDriver.Job] {
        var args = arguments[...]
        var file = "Makefile"
        if let first = args.first,first == "-f" {
            args = args.dropFirst()
            guard let path = args.popFirst() else { throw Failure("make -f 需要文件名") }
            try BuildDriver.check(path)
            file = path
        } else if !FileManager.default.fileExists(atPath:try state.workspace.url(state.path(file)).path) {
            file = "makefile"
        }
        if args.first == "-n" { dry = true; args = args.dropFirst() }
        var previous = "", first = ""
        for raw in try BuildDriver.lines(state.read(file)) {
            let line = String(raw.prefix(while: { $0 != "#" })).trimmingCharacters(in:.whitespaces)
            if line.isEmpty { continue }
            if raw.hasPrefix("\t") {
                guard !previous.isEmpty else { throw Failure("命令缺少对应目标") }
                rules[previous]?.recipes.append(line.hasPrefix("@") ? String(line.dropFirst()) : line)
                continue
            }
            previous = ""
            if let eq = line.firstIndex(of:"=") {
                let left = line[..<eq].trimmingCharacters(in:.whitespaces)
                let op = left.last
                let key = (op == ":" || op == "?" || op == "+") ? String(left.dropLast()).trimmingCharacters(in:.whitespaces) : left
                guard !key.isEmpty,key.allSatisfy({$0.isLetter || $0.isNumber || $0 == "_"}) else { throw Failure("无效 Makefile 变量") }
                if op == "?", vars[key]?.isEmpty == false { continue }
                let rhs = line[line.index(after:eq)...].trimmingCharacters(in:.whitespaces)
                let value = try BuildDriver.expand(rhs,vars,make:true)
                let joined = op == "+" ? (vars[key] ?? "") + " " + value : value
                variablesSize += joined.utf8.count
                guard joined.utf8.count <= 65536, variablesSize <= 1_048_576 else { throw Failure("构建变量过长") }
                vars[key] = joined
                continue
            }
            let pair = try BuildDriver.expand(line,vars,make:true).split(separator:":",omittingEmptySubsequences:false)
            guard pair.count == 2 else { throw Failure("无法识别 Makefile 规则 \(line.prefix(80))") }
            let target = pair[0].trimmingCharacters(in:.whitespaces)
            if target == ".PHONY" { continue }
            try BuildDriver.check(target)
            guard !target.contains(" "),!target.contains("%"),rules[target] == nil,rules.count < 256 else { throw Failure("仅支持不重复的单目标规则") }
            let dependencies = pair[1].split(whereSeparator:\.isWhitespace).map(String.init)
            try dependencies.forEach(BuildDriver.check)
            rules[target] = Rule(dependencies:dependencies)
            previous = target
            if first.isEmpty { first = target }
        }
        guard !first.isEmpty else { throw Failure("没有可构建目标") }
        for target in (args.isEmpty ? [first] : Array(args)) { try visit(target) }
        if dry { return jobs }
        return jobs.filter { !($0.buildOnly && executed.contains($0.label)) }
    }

    private mutating func visit(_ name: String) throws {
        try BuildDriver.check(name)
        if done.contains(name) { return }
        guard visiting.count < 32,visiting.insert(name).inserted else { throw Failure("构建目标循环引用或超过深度限制") }
        guard let rule = rules[name] else {
            _ = try state.read(name)
            visiting.remove(name)
            done.insert(name)
            return
        }
        for dep in rule.dependencies { try visit(dep) }
        var env = vars
        env["@"] = name
        env["^"] = rule.dependencies.joined(separator:" ")
        env["<"] = rule.dependencies.first ?? ""
        for line in rule.recipes {
            let expanded = try BuildDriver.expand(line,env,make:true)
            let (args,stdin) = try BuildDriver.words(expanded)
            guard let cmd = args.first else { throw Failure("缺少命令") }
            if dry {
                jobs.append(.init(label:name,words:["echo",expanded]))
            } else if ["cc","gcc","clang","c++","g++","clang++"].contains(cmd) {
                guard stdin == nil else { throw Failure("编译命令不接受标准输入") }
                try compile(args,target:name)
            } else if cmd.hasPrefix("./") {
                let key = String(cmd.dropFirst(2))
                guard let sources = binaries[key] else { throw Failure("未声明的可执行目标 \(key)") }
                executed.insert(key)
                jobs.append(.init(label:name,words:["run"]+sources+["--"]+args.dropFirst(),stdin:stdin))
            } else {
                guard ["echo","printf","true","false","cat","ls","grep","test","python","python3","test-python","js","qjs","run"].contains(cmd),
                      !(cmd == "run" && args.dropFirst().first?.hasSuffix(".sh") == true),
                      !(["python","python3"].contains(cmd) && args.dropFirst().starts(with:["-m","pip"])) else {
                    throw Failure("不支持的 Makefile 指令 \(cmd)，已停止")
                }
                jobs.append(.init(label:name,words:args,stdin:stdin))
            }
            guard jobs.count <= 64 else { throw Failure("构建步骤过多") }
        }
        visiting.remove(name)
        done.insert(name)
    }

    private mutating func compile(_ args: [String], target: String) throws {
        var rest = args.dropFirst(), paths = [String](), output = target, object = false
        while let word = rest.popFirst() {
            if word == "-o" {
                guard let file = rest.popFirst() else { throw Failure("缺少编译目标名") }
                output = file.hasPrefix("./") ? String(file.dropFirst(2)) : file
                try BuildDriver.check(output)
            } else if word == "-c" { object = true }
            else if ["-std=c++17","-O0","-I."].contains(word) { continue }
            else if word.hasPrefix("-") { throw Failure("内置编译器暂不支持选项 \(word)") }
            else {
                paths += objects[word] ?? [word]
                guard paths.count <= 64 else { throw Failure("编译输入文件过多") }
            }
        }
        let sources = try BuildDriver.sources(paths,state:state)
        guard (["c++","g++","clang++"].contains(args[0]) ? "cpp" : "c") == ProgramRequest.language(for:sources[0]) else {
            throw Failure("编译器与文件类型不匹配")
        }
        if object { objects[output] = sources }
        else {
            binaries[output] = sources
            jobs.append(.init(label:output,words:["run"]+sources,buildOnly:true))
        }
    }
}
