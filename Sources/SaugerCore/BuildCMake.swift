import Foundation

struct CMakePlan {
    private struct Target {
        let library: Bool
        let interface: Bool
        var paths: [String]
        var flags = [String]()
        var exports = [String]()
        var links = [String]()
        var publicLinks = [String]()
        var before = [String]()
        var standards = [String:String]()
    }
    private let state: CommandState
    private var vars = ["CMAKE_CURRENT_SOURCE_DIR":"@root","CMAKE_SOURCE_DIR":"@root","PROJECT_SOURCE_DIR":"@root","CMAKE_CURRENT_LIST_DIR":"@root"]
    private var targets = [String:Target]()
    private var order = [String]()
    private var tests = [(name:String,target:String,args:[String])]()
    private var expansionSize = 0
    private var dependencyVisits = 0
    private var dir = "."
    private var defaults = [String]()
    private var loaded = Set<String>()
    private var jobs = [String:BuildDriver.Job]()
    private var exports = [String:[String]]()

    init(state: CommandState) { self.state = state }

    mutating func parse(_ cmd: String,_ args: [String]) throws -> [BuildDriver.Job] {
        try load("CMakeLists.txt")
        guard !order.isEmpty else { throw Failure("未找到可编译的 CMake 目标") }
        for name in order { try resolve(name,visited:[]) }

        var options = args[...]
        let action = options.first
        if cmd == "ctest" || action == "--test" {
            if action == "--test" { options = options.dropFirst() }
            var filter: ShellRegex?,exclude: ShellRegex?, list = false
            while let argument = options.popFirst() {
                switch argument {
                case "--test-dir":
                    guard let path = options.popFirst() else { throw Failure("--test-dir 需要目录名") }
                    try BuildDriver.check(path)
                case "--output-on-failure","-V","--verbose": break
                case "-N","--show-only": list = true
                case "-R","-E","--tests-regex","--exclude-regex":
                    guard let pattern = options.popFirst() else { throw Failure("ctest 需要正则表达式") }
                    if argument == "-R" || argument == "--tests-regex" { filter = try ShellRegex(pattern) }
                    else { exclude = try ShellRegex(pattern) }
                default: throw Failure("不支持的 ctest 参数 \(argument)")
                }
            }
            return try testJobs(filter:filter,exclude:exclude,list:list)
        }
        if action == "--run" {
            options = options.dropFirst()
            guard let name = options.popFirst(), let job = jobs[name] else {
                throw Failure("cmake --run 需要已声明的目标名")
            }
            if options.first == "--" { options = options.dropFirst() }
            return try prerequisites([name]) + [job.launch(label:name,args:Array(options))]
        }
        if action == "--build" {
            options = options.dropFirst()
            if let path = options.first,!path.hasPrefix("-") {
                try BuildDriver.check(path)
                options = options.dropFirst()
            }
            var names = [String]()
            while let opt = options.popFirst() {
                switch opt {
                case "--target","-t":
                    guard let target = options.first,!target.hasPrefix("-") else { throw Failure("缺少构建目标名") }
                    while let name = options.first,!name.hasPrefix("-") { names.append(name); options = options.dropFirst() }
                case "--clean-first","--verbose","-v": break // Always rebuild in memory.
                default: throw Failure("不支持的内存构建选项 \(opt)")
                }
            }
            if names == ["test"] { return try testJobs() }
            if names.isEmpty || names == ["all"] {
                // Libraries linked into a program already get compiled as part
                // of that program. Unreferenced libraries still need checking.
                let linked = Set(targets.values.flatMap(\.links))
                names = order.filter { !linked.contains($0) && jobs[$0] != nil }
            }
            let required = try prerequisites(names)
            var seen = Set(required.map(\.label))
            var result = required
            for name in names where seen.insert(name).inserted {
                guard let job = jobs[name] else { throw Failure("无可编译目标 \(name)") }
                result.append(job)
            }
            return result
        }
        while let opt = options.popFirst() {
            switch opt {
            case ".": continue
            case "-S":
                guard options.popFirst() == "." else { throw Failure("请先 cd 到源码目录，再使用 cmake -S .") }
            case "-B":
                guard let path = options.popFirst() else { throw Failure("cmake -B 缺少目录名") }
                try BuildDriver.check(path)
            default: throw Failure("不支持的 CMake 参数 \(opt)")
            }
        }
        let summary = order.compactMap { jobs[$0] }.map { $0.label+" ← "+$0.words.dropFirst().joined(separator:" ") }.joined(separator:"\n")
        return [.init(label:"CMake 配置检查",words:["echo","\(summary)\n内存构建，不创建主机二进制或构建目录。使用 cmake --build build、cmake --run 目标或 ctest。"])]
    }

    private func prerequisites(_ names:[String]) throws -> [BuildDriver.Job] {
        var emitted = Set<String>(), scanned = Set<String>(), result = [BuildDriver.Job]()
        func collect(_ name: String) throws {
            guard scanned.insert(name).inserted else { return }
            guard let target = targets[name] else { throw Failure("未知目标 \(name)") }
            for dep in target.links { try collect(dep) }
            for dep in target.before {
                try collect(dep)
                if let job = jobs[dep], emitted.insert(dep).inserted { result.append(job) }
            }
        }
        for name in names { try collect(name) }
        return result
    }

    private func testJobs(filter:ShellRegex? = nil,exclude:ShellRegex? = nil,list:Bool = false) throws -> [BuildDriver.Job] {
        var chosen = [BuildDriver.Job]()
        for spec in tests {
            if let filter, try !filter.matches(spec.name) { continue }
            if let exclude, try exclude.matches(spec.name) { continue }
            guard let job = jobs[spec.target], !job.objectsOnly else { throw Failure("未知测试程序 \(spec.target)") }
            chosen.append(try job.launch(label:spec.name,args:spec.args))
        }
        guard !chosen.isEmpty else { throw Failure("没有匹配的 add_test，未执行测试") }
        if list { return [.init(label:"CTest",words:["echo",chosen.map(\.label).joined(separator:"\n")])] }
        return chosen
    }

    private mutating func resolve(_ name: String, visited: Set<String>) throws {
        if exports[name] != nil { return }
        dependencyVisits += 1
        guard dependencyVisits <= 256, visited.count < 24,!visited.contains(name) else { throw Failure("CMake 依赖循环或过深") }
        guard let node = targets[name] else { throw Failure("未知目标 \(name)") }
        var flags = node.flags, exposed = node.exports
        let next = visited.union([name])
        for dep in node.before { try resolve(dep,visited:next) }
        for lib in node.links + node.publicLinks {
            guard targets[lib]?.library == true else { throw Failure("只能链接本项目声明的源码库 \(lib)") }
            try resolve(lib,visited:next)
            let inherited = exports[lib] ?? []
            if node.links.contains(lib) { flags += inherited }
            if node.publicLinks.contains(lib) { exposed += inherited }
            guard flags.count <= 128, exposed.count <= 128 else { throw Failure("继承编译选项过多") }
        }
        exports[name] = exposed
        if node.interface { return }
        let own = try BuildDriver.sources(node.paths,state:state)
        if let lang = ProgramRequest.language(for:own[0]), let standard = node.standards[lang] {
            flags.insert(standard,at:0)
        }
        let validated = try BuildDriver.flags(flags,state:state)
        var perFile = Dictionary(uniqueKeysWithValues:own.map { ($0,validated) })
        var paths = own
        for lib in node.links {
            guard let dep = jobs[lib] else { continue }
            for file in dep.words.dropFirst() where !paths.contains(file) {
                paths.append(file)
                perFile[file] = dep.flags[file] ?? []
            }
        }
        let files = try BuildDriver.sources(paths,state:state)
        jobs[name] = .init(label:name,words:["run"] + files,buildOnly:true,flags:perFile,objectsOnly:node.library)
    }

    private func relative(_ value: String) throws -> String {
        if value == "@root" { return "." }
        if value.hasPrefix("@root/") { return try BuildDriver.normalized(String(value.dropFirst(6))) }
        return try BuildDriver.normalized(value,base:dir)
    }

    private mutating func load(_ file:String) throws {
        guard loaded.count < 24, loaded.insert(file).inserted else { throw Failure("重复包含 CMake 文件或目录层级过深") }
        let text = try state.read(file)
        var current = "", quoted = false
        for line in try BuildDriver.lines(text) {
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
        guard current.trimmingCharacters(in:.whitespaces).isEmpty else { throw Failure("\(file) 语法不完整") }
    }

    private mutating func declaration(_ text: String) throws {
        guard let start = text.firstIndex(of:"("),text.last == ")" else { throw Failure("CMake 语法错误") }
        let key = text[..<start].trimmingCharacters(in:.whitespaces).lowercased()
        let body = String(text[text.index(after:start)...].dropLast())
        let expanded = try BuildDriver.cmakeExpand(body,vars).replacingOccurrences(of:";",with:" ")
        expansionSize += expanded.utf8.count
        guard expansionSize <= 1_048_576 else { throw Failure("CMake 变量展开过长") }
        if key == "enable_testing" && expanded.trimmingCharacters(in:.whitespaces).isEmpty { return }
        let (args,stdin) = try BuildDriver.words(expanded,allowGlob:key == "file")
        guard stdin == nil,let first = args.first else { throw Failure("CMake 不支持该表达式") }
        var rest = Array(args.dropFirst())
        switch key {
        case "cmake_minimum_required": break
        case "project":
            vars["PROJECT_NAME"] = first
            vars["PROJECT_SOURCE_DIR"] = vars["CMAKE_CURRENT_SOURCE_DIR"]
            if vars["CMAKE_PROJECT_NAME"] == nil { vars["CMAKE_PROJECT_NAME"] = first }
        case "include":
            guard rest.isEmpty else { throw Failure("不支持 include 附加选项") }
            if first == "CTest" { return }
            guard first.hasSuffix(".cmake") else { throw Failure("只支持本项目 .cmake 文件") }
            let file = try relative(first)
            let parent = (file as NSString).deletingLastPathComponent
            let previous = vars["CMAKE_CURRENT_LIST_DIR"]
            defer { vars["CMAKE_CURRENT_LIST_DIR"] = previous }
            vars["CMAKE_CURRENT_LIST_DIR"] = parent.isEmpty ? "@root" : "@root/"+parent
            try load(file)
        case "add_subdirectory":
            guard rest.isEmpty else { throw Failure("只支持 add_subdirectory(源码目录)") }
            let previous = dir, inherited = vars, flags = defaults
            defer { vars = inherited; dir = previous; defaults = flags }
            dir = try relative(first)
            vars["CMAKE_CURRENT_SOURCE_DIR"] = "@root/"+dir
            vars["CMAKE_CURRENT_LIST_DIR"] = "@root/"+dir
            try load(try relative("CMakeLists.txt"))
        case "file":
            guard ["GLOB","GLOB_RECURSE"].contains(first),rest.count >= 2 else {
                throw Failure("file 只支持项目源码 GLOB 与 GLOB_RECURSE")
            }
            let key = rest.removeFirst()
            if rest.first == "CONFIGURE_DEPENDS" { rest.removeFirst() }
            guard !rest.isEmpty else { throw Failure("file 缺少匹配模式") }
            var matches = Set<String>()
            for raw in rest {
                var pattern = try relative(raw)
                if first == "GLOB_RECURSE" {
                    var parts = pattern.components(separatedBy:"/")
                    parts.insert("**",at:parts.count-1)
                    pattern = parts.joined(separator:"/")
                }
                for file in try state.glob(pattern) {
                    let url = try state.workspace.url(state.path(file))
                    var directory: ObjCBool = false
                    guard FileManager.default.fileExists(atPath:url.path,isDirectory:&directory), !directory.boolValue else { continue }
                    guard !file.contains(where:\.isWhitespace), !file.contains(";") else {
                        throw Failure("file(GLOB) 只支持不含空格及分号的路径")
                    }
                    matches.insert("@root/" + file)
                    guard matches.count <= 256 else { throw Failure("匹配文件过多") }
                }
            }
            let joined = matches.sorted().joined(separator:" ")
            guard joined.utf8.count <= 65536 else { throw Failure("匹配结果过长") }
            vars[key] = joined
        case "set":
            if first == "CMAKE_CXX_STANDARD" && !(rest.count == 1 && ["11","14","17"].contains(rest[0])) {
                throw Failure("仅支持 C++11、C++14、C++17")
            }
            if first == "CMAKE_C_STANDARD" && !(rest.count == 1 && ["99","11"].contains(rest[0])) {
                throw Failure("仅支持 C99、C11")
            }
            guard !first.hasPrefix("CMAKE_") || ["CMAKE_CXX_STANDARD","CMAKE_C_STANDARD","CMAKE_C_STANDARD_REQUIRED","CMAKE_CXX_STANDARD_REQUIRED"].contains(first) else {
                throw Failure("不支持修改 \(first)")
            }
            vars[first] = rest.joined(separator:" ")
        case "list":
            guard first == "APPEND",!rest.isEmpty else { throw Failure("只支持 list(APPEND ...)") }
            let name = rest.removeFirst()
            let value = [vars[name] ?? "",rest.joined(separator:" ")].joined(separator:" ")
            guard value.utf8.count <= 65536 else { throw Failure("CMake 列表过长") }
            vars[name] = value
        case "include_directories","add_compile_options","add_compile_definitions":
            defaults += try flags(key,args)
            guard defaults.count <= 64 else { throw Failure("编译选项过多") }
        case "add_library","add_executable":
            try BuildDriver.check(first)
            guard targets[first] == nil,targets.count < 48 else { throw Failure("目标重复或数量过多") }
            let library = key == "add_library"
            let interface = library && rest.first == "INTERFACE"
            if library && ["INTERFACE","STATIC","OBJECT"].contains(rest.first ?? "") { rest.removeFirst() }
            guard !interface || rest.isEmpty else { throw Failure("INTERFACE 库不能包含实现文件") }
            targets[first] = Target(library:library,interface:interface,paths:try rest.map(relative),flags:defaults)
            if let c = vars["CMAKE_C_STANDARD"] { targets[first]?.standards["c"] = "-std=c" + c }
            if let cpp = vars["CMAKE_CXX_STANDARD"] { targets[first]?.standards["cpp"] = "-std=c++" + cpp }
            order.append(first)
        case "add_dependencies":
            guard targets[first] != nil,!rest.isEmpty else { throw Failure("无效目标依赖") }
            targets[first]?.before += rest
        case "target_sources","target_link_libraries","target_include_directories","target_compile_definitions","target_compile_options","target_compile_features":
            guard var target = targets[first] else { throw Failure("未知目标 \(first)") }
            var scope = key == "target_link_libraries" ? "PUBLIC" : "PRIVATE"
            for value in rest {
                if ["PRIVATE","PUBLIC","INTERFACE"].contains(value) { scope = value; continue }
                let build = scope != "INTERFACE", publish = scope != "PRIVATE"
                if key == "target_link_libraries" {
                    if scope == "INTERFACE" { throw Failure("尚不支持 INTERFACE 间接链接库") }
                    if !target.links.contains(value) { target.links.append(value) }
                    if publish && !target.publicLinks.contains(value) { target.publicLinks.append(value) }
                } else if key == "target_sources" {
                    guard build else { throw Failure("不支持 INTERFACE 源文件") }
                    target.paths.append(try relative(value))
                } else {
                    let additions = try flags(key,[value])
                    if build { target.flags += additions }
                    if publish { target.exports += additions }
                }
            }
            targets[first] = target
        case "add_test":
            var name = first
            if first == "NAME" {
                guard rest.count >= 3,rest[1] == "COMMAND" else { throw Failure("add_test 需要 NAME 名称 COMMAND 目标") }
                name = rest[0]
                rest.removeFirst(2)
            }
            guard !rest.isEmpty else { throw Failure("缺少测试命令") }
            let target = rest.removeFirst()
            guard tests.count < 32,!tests.contains(where:{$0.name == name}) else { throw Failure("最多支持 32 项不重名的测试") }
            tests.append((name,target,rest))
        default: throw Failure("尚不支持 CMake 指令 \(key.prefix(80))")
        }
    }

    private func flags(_ key:String,_ values:[String]) throws -> [String] {
        try values.map { value in
            if key.hasSuffix("include_directories") { return "-I" + (try relative(value)) }
            if key.hasSuffix("compile_definitions") { return value.hasPrefix("-D") ? value : "-D" + value }
            if key.hasSuffix("compile_features") {
                if value.hasPrefix("c_std_") { return "-std=c" + value.dropFirst(6) }
                if value.hasPrefix("cxx_std_") { return "-std=c++" + value.dropFirst(8) }
                throw Failure("未知编译特性 \(value)")
            }
            return value
        }
    }
}
