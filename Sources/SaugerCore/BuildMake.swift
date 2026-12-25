import Foundation

struct MakePlan {
    private struct Rule {
        var deps: [String]
        var recipes = [String]()
    }

    private let state: CommandState
    private var rules = [String:Rule]()
    private var patterns = [String]()
    private var vars = ["CC":"cc","CXX":"c++","AR":"ar","ARFLAGS":"rcs","CFLAGS":"","CXXFLAGS":"","CPPFLAGS":"","LDFLAGS":"","LDLIBS":"","CURDIR":"."]
    private var overrides = Set<String>()
    private var delayed = Set<String>()
    private var builds = [String:BuildDriver.Job]()
    private var visiting = Set<String>()
    private var done = Set<String>()
    private var jobs = [BuildDriver.Job]()
    private var consumed = Set<String>()
    private var dry = false
    private var defaultGoal = ""
    private var expansions = 0, expandedBytes = 0, parsedFiles = 0

    init(state: CommandState) { self.state = state }

    mutating func parse(_ arguments: [String]) throws -> [BuildDriver.Job] {
        var args = arguments[...], goals = [String]()
        var file = "Makefile"
        if !FileManager.default.fileExists(atPath:try state.workspace.url(state.path(file)).path) { file = "makefile" }
        while let arg = args.popFirst() {
            switch arg {
            case "-f","--file":
                guard let f = args.popFirst() else { throw Failure("make -f 需要文件名") }
                file = f
            case "-n","--dry-run": dry = true
            case "-B","--always-make": break // Every build already starts from source.
            default:
                if let ix = arg.firstIndex(of:"=") {
                    let key = String(arg[..<ix])
                    try validate(key)
                    let value = String(arg[arg.index(after:ix)...])
                    guard !value.contains("$"), value.utf8.count <= 4096 else { throw Failure("请使用普通赋值") }
                    vars[key] = value
                    overrides.insert(key)
                } else { goals.append(arg) }
            }
        }
        vars["MAKECMDGOALS"] = goals.joined(separator:" ")
        try parseFile(file)
        guard !defaultGoal.isEmpty || !goals.isEmpty else { throw Failure("没有可构建目标") }
        for target in goals.isEmpty ? [defaultGoal] : goals { try visit(target) }
        if dry { return jobs }
        return jobs.filter { !($0.buildOnly && consumed.contains($0.label)) }
    }

    private func validate(_ key: String) throws {
        guard !key.isEmpty, key.allSatisfy({$0.isLetter || $0.isNumber || $0 == "_"}) else { throw Failure("无效 Makefile 变量") }
    }

    private mutating func parseFile(_ file:String) throws {
        parsedFiles += 1
        guard parsedFiles <= 12 else { throw Failure("Makefile 包含文件过多或存在循环") }
        try BuildDriver.check(file)
        var previous = ""
        for raw in try BuildDriver.lines(state.read(file)) {
            try Task.checkCancellation()
            let line = String(raw.prefix(while: { $0 != "#" })).trimmingCharacters(in:.whitespaces)
            if line.isEmpty { continue }
            if raw.hasPrefix("\t") {
                guard !previous.isEmpty else { throw Failure("命令缺少对应目标") }
                rules[previous]?.recipes.append(line.hasPrefix("@") ? String(line.dropFirst()) : line)
                continue
            }
            previous = ""
            if line.hasPrefix("include ") {
                let files = try expand(String(line.dropFirst(8))).split(whereSeparator:\.isWhitespace)
                for f in files { try parseFile(String(f)) }
                continue
            }
            if let eq = line.firstIndex(of:"="), !line[..<eq].contains("$"),
               !line[..<eq].dropLast().contains(":") {
                let left = line[..<eq].trimmingCharacters(in:.whitespaces)
                let op = left.last
                let key = (op == ":" || op == "?" || op == "+") ? String(left.dropLast()).trimmingCharacters(in:.whitespaces) : left
                let rhs = line[line.index(after:eq)...].trimmingCharacters(in:.whitespaces)
                if key == ".DEFAULT_GOAL" { defaultGoal = try expand(rhs); continue }
                try validate(key)
                if overrides.contains(key) || (op == "?" && vars[key]?.isEmpty == false) { continue }
                let immediate = op == ":" || (op == "+" && vars[key] != nil && !delayed.contains(key))
                let value = immediate ? try expand(rhs) : rhs
                let joined = op == "+" ? (vars[key] ?? "") + " " + value : value
                guard joined.utf8.count <= 65536 else { throw Failure("构建变量过长") }
                if immediate { delayed.remove(key) } else { delayed.insert(key) }
                vars[key] = joined
                continue
            }
            let pair = try expand(line).split(separator:":",omittingEmptySubsequences:false)
            guard pair.count == 2 else { throw Failure("无法识别 Makefile 规则 \(line.prefix(80))") }
            let target = pair[0].trimmingCharacters(in:.whitespaces)
            if target == ".PHONY" { continue }
            try BuildDriver.check(target)
            guard !target.contains(where:\.isWhitespace),rules[target] == nil,rules.count < 256 else { throw Failure("仅支持不重复的单目标规则") }
            let deps = pair[1].split(whereSeparator:\.isWhitespace).map(String.init)
            guard deps.count <= 256 else { throw Failure("依赖项过多") }
            try deps.forEach(BuildDriver.check)
            rules[target] = Rule(deps:deps)
            previous = target
            if target.contains("%") {
                guard target.filter({$0 == "%"}).count == 1 else { throw Failure("模式规则只能有一个 %") }
                patterns.append(target)
            } else if defaultGoal.isEmpty { defaultGoal = target }
        }
    }

    // Resolve recursively defined variables lazily. Count references as well as
    // bytes to bound empty expansions and exponential variable chains.
    private mutating func expand(_ raw:String, auto:[String:String] = [:], depth:Int = 0) throws -> String {
        guard depth < 16 else { throw Failure("Make 变量循环或嵌套过深") }
        var text = raw[...], result = ""
        while let c = text.popFirst() {
            guard c == "$" else { result.append(c); continue }
            expansions += 1
            guard expansions <= 4096, let open = text.popFirst() else { throw Failure("变量引用过多或不完整") }
            let key:String
            if open == "(" || open == "{" {
                let end: Character = open == "(" ? ")" : "}"
                var level = 1, token = ""
                while let n = text.popFirst() {
                    if n == open { level += 1 }
                    if n == end { level -= 1 }
                    if level == 0 { break }
                    token.append(n)
                }
                guard level == 0 else { throw Failure("变量未闭合") }
                key = try expand(token,auto:auto,depth:depth+1)
            } else { key = String(open) }
            let value:String
            if key.hasPrefix("wildcard ") {
                var matches = [String]()
                for pattern in key.dropFirst(9).split(whereSeparator:\.isWhitespace).map(String.init) {
                    try BuildDriver.check(pattern)
                    let paths = try state.glob(pattern)
                    if paths != [pattern] {
                        matches += paths
                    } else if !pattern.contains(where:{"*?[".contains($0)}),
                              FileManager.default.fileExists(atPath:try state.workspace.url(state.path(pattern)).path) {
                        matches.append(pattern)
                    }
                    guard matches.count < 512 else { throw Failure("通配匹配过多") }
                }
                value = matches.joined(separator:" ")
            } else if key.hasPrefix("patsubst ") {
                let parts = key.dropFirst(9).split(separator:",",maxSplits:2,omittingEmptySubsequences:false)
                guard parts.count == 3 else { throw Failure("patsubst 需要匹配模式、替换模式和文件列表") }
                value = try substitute(String(parts[2]),from:String(parts[0]),to:String(parts[1]),suffix:false)
            } else {
                let parts = key.split(separator:":",maxSplits:1,omittingEmptySubsequences:false)
                let name = String(parts[0])
                guard let source = auto[name] ?? vars[name] else { throw Failure("未知构建变量 \(name.prefix(80))") }
                let resolved = delayed.contains(name) ? try expand(source,auto:auto,depth:depth+1) : source
                if parts.count == 1 { value = resolved }
                else {
                    let pair = parts[1].split(separator:"=",maxSplits:1,omittingEmptySubsequences:false).map(String.init)
                    guard pair.count == 2, !pair[0].isEmpty, pair[1].count <= 128 else { throw Failure("无效的后缀替换") }
                    value = try substitute(resolved,from:pair[0],to:pair[1],suffix:true)
                }
            }
            result += value
            guard result.utf8.count <= 65536 else { throw Failure("Make 展开过长") }
        }
        expandedBytes += result.utf8.count
        guard expandedBytes <= 2_097_152 else { throw Failure("Make 展开总量过大") }
        return result
    }

    private func substitute(_ values:String,from:String,to:String,suffix:Bool) throws -> String {
        let pattern = from.components(separatedBy:"%")
        guard pattern.count <= 2, to.filter({$0 == "%"}).count <= 1 else { throw Failure("仅支持单个 % 模式") }
        var result = [String](), size = 0
        for item in values.split(whereSeparator:\.isWhitespace).map(String.init) {
            var next = item
            if pattern.count == 2 {
                if item.count >= pattern[0].count + pattern[1].count, item.hasPrefix(pattern[0]), item.hasSuffix(pattern[1]) {
                    let stem = item.dropFirst(pattern[0].count).dropLast(pattern[1].count)
                    next = to.replacingOccurrences(of:"%",with:String(stem))
                }
            } else if suffix && item.hasSuffix(from) {
                next = String(item.dropLast(from.count))+to
            } else if item == from { next = to }
            size += next.utf8.count+1
            guard size <= 65536 else { throw Failure("Make 模式替换过长") }
            result.append(next)
        }
        return result.joined(separator:" ")
    }

    private func rule(for name:String) throws -> (Rule,String)? {
        if let rule = rules[name] { return (rule,"") }
        for pattern in patterns {
            let pair = pattern.components(separatedBy:"%")
            guard name.hasPrefix(pair[0]), name.hasSuffix(pair[1]), name.count > pair[0].count+pair[1].count else { continue }
            let stem = String(name.dropFirst(pair[0].count).dropLast(pair[1].count))
            guard let template = rules[pattern] else { continue }
            let deps = try template.deps.map { dep -> String in
                guard dep.filter({$0 == "%"}).count <= 1 else { throw Failure("仅支持单个 % 模式") }
                return dep.replacingOccurrences(of:"%",with:stem)
            }
            if let file = deps.first,rules[file] == nil {
                try BuildDriver.check(file)
                if !FileManager.default.fileExists(atPath:try state.workspace.url(state.path(file)).path) { continue }
            }
            return (Rule(deps:deps,recipes:template.recipes),stem)
        }
        if name.hasSuffix(".o") {
            let stem = String(name.dropLast(2))
            for ext in [".c",".cc",".cpp",".cxx"] {
                let file = stem + ext
                if FileManager.default.fileExists(atPath:try state.workspace.url(state.path(file)).path) {
                    let compiler = ext == ".c" ? "$(CC) $(CPPFLAGS) $(CFLAGS)" : "$(CXX) $(CPPFLAGS) $(CXXFLAGS)"
                    return (Rule(deps:[file],recipes:[compiler + " -c $< -o $@"]),stem)
                }
            }
        }
        return nil
    }

    private mutating func visit(_ name: String) throws {
        try Task.checkCancellation()
        try BuildDriver.check(name)
        if done.contains(name) { return }
        guard visiting.count < 32,done.count < 512,visiting.insert(name).inserted else { throw Failure("构建目标循环引用或超过深度限制") }
        defer { visiting.remove(name); done.insert(name) }
        guard let (rule,stem) = try rule(for:name) else { _ = try state.read(name); return }
        for dep in rule.deps { try visit(dep) }
        var seen = Set<String>()
        let env = ["@":name, "^":rule.deps.filter { seen.insert($0).inserted }.joined(separator:" "),
                   "+":rule.deps.joined(separator:" "), "<":rule.deps.first ?? "", "*":stem]
        for line in rule.recipes {
            let expanded = try expand(line,auto:env)
            let (args,stdin) = try BuildDriver.words(expanded)
            guard let cmd = args.first else { throw Failure("缺少命令") }
            if dry {
                jobs.append(.init(label:name,words:["echo",expanded]))
            } else if ["cc","gcc","clang","c++","g++","clang++","ar","llvm-ar"].contains(cmd) {
                guard stdin == nil else { throw Failure("编译命令不接受标准输入") }
                try compile(args,target:name)
            } else if cmd.hasPrefix("./") {
                let key = try BuildDriver.normalized(cmd)
                guard let build = builds[key] else { throw Failure("未声明的可执行目标 \(key)") }
                consumed.insert(key)
                jobs.append(try build.launch(label:name,args:Array(args.dropFirst()),stdin:stdin))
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
    }

    private mutating func compile(_ args: [String], target: String) throws {
        var rest = args.dropFirst(), paths = [String](), output = target, object = false
        var params = [String](), perFile = [String:[String]]()
        let archive = ["ar","llvm-ar"].contains(args[0])
        if archive {
            guard let action = rest.popFirst(), ["rcs","rc","-rcs","crs","-crs"].contains(action),
                  let file = rest.popFirst(), file.hasSuffix(".a") else { throw Failure("用法：ar rcs libname.a 对象文件…") }
            output = file
        }
        while let word = rest.popFirst() {
            if !archive && word == "-o" {
                guard let file = rest.popFirst() else { throw Failure("缺少编译目标名") }
                output = file
            } else if !archive && word == "-c" { object = true }
            else if !archive && word.hasPrefix("-") {
                if ["-I","-D","-U"].contains(word) {
                    guard let arg = rest.popFirst() else { throw Failure("选项缺少参数") }
                    params.append(word+arg)
                } else { params.append(word) }
            } else {
                let key = try BuildDriver.normalized(word)
                if let input = builds[key], input.objectsOnly {
                    paths += input.words.dropFirst()
                    consumed.insert(key)
                    perFile.merge(input.flags) { prior,_ in prior }
                } else {
                    guard !archive else { throw Failure("归档需要已编译的对象文件") }
                    paths.append(key)
                }
                guard paths.count <= 64 else { throw Failure("编译输入文件过多") }
            }
        }
        output = try BuildDriver.normalized(output)
        let sources = try BuildDriver.sources(paths,state:state)
        guard archive || (["c++","g++","clang++"].contains(args[0]) ? "cpp" : "c") == ProgramRequest.language(for:sources[0]) else {
            throw Failure("编译器与文件类型不匹配")
        }
        guard builds[output] == nil else { throw Failure("重复构建目标 \(output)") }
        let flags = try BuildDriver.flags(params,state:state)
        for path in sources where perFile[path] == nil { perFile[path] = flags }
        let build = BuildDriver.Job(label:output, words:["run"]+sources,buildOnly:true,flags:perFile,objectsOnly:object || archive)
        builds[output] = build
        jobs.append(build)
    }
}
