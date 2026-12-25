import Foundation

struct CMakePlan {
    private let state: CommandState
    private var vars = ["CMAKE_CURRENT_SOURCE_DIR":".","CMAKE_SOURCE_DIR":".","PROJECT_SOURCE_DIR":"."]
    private var targets = [String:[String]]()
    private var libs = [String:[String]]()
    private var dependencies = [String:[String]]()
    private var order = [String]()
    private var tests = [(name:String,target:String,args:[String])]()
    private var expansionSize = 0
    private var dependencyVisits = 0

    init(state: CommandState) { self.state = state }

    mutating func parse(_ cmd: String,_ args: [String]) throws -> [BuildDriver.Job] {
        let file = try state.read("CMakeLists.txt")
        var current = "", quoted = false
        for line in try BuildDriver.lines(file) {
            try Task.checkCancellation()
            for ch in line {
                if ch == "#" && !quoted { break }
                if ch == "\"" { quoted.toggle() }
                current.append(ch)
                if ch == ")" && !quoted {
                    try declaration(current.trimmingCharacters(in:.whitespaces))
                    current = ""
                }
            }
            if !current.isEmpty { current.append(" ") }
        }
        guard current.trimmingCharacters(in:.whitespaces).isEmpty, !order.isEmpty else {
            throw Failure("CMakeLists.txt 不完整或缺少 add_executable")
        }
        let results = try order.map { name -> BuildDriver.Job in
            let sources = try resolve(name,visited:[])
            return BuildDriver.Job(label:name,words:["run"]+sources,buildOnly:true)
        }
        var options = args[...]
        let action = options.first
        if cmd == "ctest" || action == "--test" {
            if action == "--test" { options = options.dropFirst() }
            var filter: String?
            while let argument = options.popFirst() {
                switch argument {
                case "--test-dir":
                    guard let dir = options.popFirst() else { throw Failure("--test-dir 需要目录名") }
                    try BuildDriver.check(dir)
                case "--output-on-failure","-V","--verbose": break
                case "-R":
                    guard let pattern = options.popFirst() else { throw Failure("ctest -R 需要测试名") }
                    filter = pattern
                default: throw Failure("不支持的 ctest 参数 \(argument)")
                }
            }
            return try parseTests(results,filter:filter)
        }
        if action == "--run" {
            options = options.dropFirst()
            guard let name = options.popFirst(), let job = results.first(where: { $0.label == name }) else {
                throw Failure("cmake --run 需要已声明的目标名")
            }
            if options.first == "--" { options = options.dropFirst() }
            return [.init(label:name,words:job.words+["--"]+Array(options))]
        }
        if action == "--build" {
            options = options.dropFirst()
            if let dir = options.first,!dir.hasPrefix("-") {
                try BuildDriver.check(dir)
                options = options.dropFirst()
            }
            if options.isEmpty { return results }
            guard options.popFirst() == "--target",let name = options.popFirst(),options.isEmpty else {
                throw Failure("用法：cmake --build build [--target 名称]")
            }
            if name == "test" { return try parseTests(results) }
            if name == "all" { return results }
            guard let target = results.first(where: { $0.label == name }) else {
                throw Failure("没有名为 \(name) 的 CMake 目标")
            }
            return [target]
        }
        while let opt = options.popFirst() {
            switch opt {
            case ".": continue
            case "-S":
                guard options.popFirst() == "." else { throw Failure("请先 cd 到源码目录，再使用 cmake -S .") }
            case "-B":
                guard let dir = options.popFirst() else { throw Failure("cmake -B 缺少目录名") }
                try BuildDriver.check(dir)
            default: throw Failure("不支持的 CMake 参数 \(opt)")
            }
        }
        let summary = results.map { $0.label+" ← "+$0.words.dropFirst().joined(separator:" ") }.joined(separator:"\n")
        return [.init(label:"CMake 配置检查",words:["echo","\(summary)\n内存构建，不创建主机二进制或构建目录。使用 cmake --build build、cmake --run 目标或 ctest。"])]
    }

    private func parseTests(_ results: [BuildDriver.Job],filter:String? = nil) throws -> [BuildDriver.Job] {
        let selected = tests.filter { spec in filter.map { spec.name.contains($0) } ?? true }
        guard !selected.isEmpty else { throw Failure("没有匹配的 add_test，未执行测试") }
        return try selected.map { spec in
            guard let job = results.first(where: { $0.label == spec.target }) else {
                throw Failure("未知测试目标 \(spec.target)")
            }
            return .init(label:spec.name,words:job.words+["--"]+spec.args)
        }
    }

    private mutating func resolve(_ name: String, visited: Set<String>) throws -> [String] {
        dependencyVisits += 1
        guard dependencyVisits <= 256 else { throw Failure("CMake 依赖图过大") }
        guard visited.count < 16,!visited.contains(name) else { throw Failure("CMake 依赖循环或过深") }
        guard var paths = targets[name] ?? libs[name] else { throw Failure("未知目标 \(name)") }
        for lib in dependencies[name] ?? [] {
            guard libs[lib] != nil else { throw Failure("只能链接本项目声明的源码库 \(lib)") }
            paths += try resolve(lib,visited:visited.union([name]))
            guard paths.count <= 64 else { throw Failure("目标源文件数量过多") }
        }
        return try BuildDriver.sources(paths,state:state)
    }

    private mutating func declaration(_ text: String) throws {
        guard let start = text.firstIndex(of:"("),text.last == ")" else { throw Failure("CMake 语法错误") }
        let key = text[..<start].trimmingCharacters(in:.whitespaces).lowercased()
        let body = String(text[text.index(after:start)...].dropLast())
        let expanded = try BuildDriver.expand(body,vars,make:false).replacingOccurrences(of:";",with:" ")
        expansionSize += expanded.utf8.count
        guard expansionSize <= 1_048_576 else { throw Failure("CMake 变量展开过长") }
        if key == "enable_testing" && expanded.trimmingCharacters(in:.whitespaces).isEmpty { return }
        let (args,stdin) = try BuildDriver.words(expanded)
        guard stdin == nil,let first = args.first else { throw Failure("CMake 不支持该表达式") }
        var rest = Array(args.dropFirst())
        switch key {
        case "cmake_minimum_required": break
        case "project":
            vars["PROJECT_NAME"] = first
            vars["CMAKE_PROJECT_NAME"] = first
        case "set":
            if first == "CMAKE_CXX_STANDARD" && rest != ["17"] { throw Failure("仅支持 C++17") }
            if first == "CMAKE_C_STANDARD" && rest != ["11"] { throw Failure("仅支持 C11") }
            guard !first.hasPrefix("CMAKE_") || ["CMAKE_CXX_STANDARD","CMAKE_C_STANDARD","CMAKE_C_STANDARD_REQUIRED","CMAKE_CXX_STANDARD_REQUIRED"].contains(first) else {
                throw Failure("不支持修改 \(first)")
            }
            vars[first] = rest.joined(separator:" ")
        case "add_library","add_executable":
            try BuildDriver.check(first)
            guard targets[first] == nil,libs[first] == nil,libs.count+targets.count < 48 else {
                throw Failure("目标重复或数量过多")
            }
            if key == "add_library" {
                if rest.first == "STATIC" { rest.removeFirst() }
                libs[first] = rest
            } else {
                targets[first] = rest
                order.append(first)
            }
        case "target_sources","target_link_libraries","target_include_directories":
            guard targets[first] != nil || libs[first] != nil else { throw Failure("未知目标 \(first)") }
            rest.removeAll(where:["PRIVATE","PUBLIC","INTERFACE"].contains)
            if key == "target_link_libraries" { dependencies[first,default:[]] += rest }
            else if key == "target_include_directories" {
                guard rest.allSatisfy({$0 == "." || $0 == "./"}) else { throw Failure("仅支持项目根目录及源文件相对头文件") }
            } else if targets[first] != nil { targets[first,default:[]] += rest }
            else { libs[first,default:[]] += rest }
        case "add_test":
            var name = first
            if first == "NAME" {
                guard rest.count >= 3,rest[1] == "COMMAND" else { throw Failure("add_test 需要 NAME 名称 COMMAND 目标") }
                name = rest[0]
                rest.removeFirst(2)
            }
            guard !rest.isEmpty else { throw Failure("缺少测试命令") }
            let target = rest.removeFirst()
            guard tests.count < 32 else { throw Failure("最多支持 32 项测试") }
            tests.append((name,target,rest))
        default: throw Failure("尚不支持 CMake 指令 \(key.prefix(80))")
        }
    }
}
