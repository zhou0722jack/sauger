import Foundation

/// A declarative subset of Make/CMake. A target is a list of translation
/// units, never a path to a host executable. Rebuild on every invocation.
enum BuildDriver {
    struct Job {
        let label: String
        let words: [String]
        var buildOnly = false
        var stdin: String?
        var flags = [String:[String]]()
        var objectsOnly = false

        func launch(label: String, args: [String], stdin: String? = nil) throws -> Self {
            guard !objectsOnly else { throw Failure("无法执行静态库或对象文件") }
            return Self(label:label, words:words+["--"]+args, stdin:stdin, flags:flags)
        }
    }

    static func command(_ cmd: String, args: [String], state: CommandState, input: String?) async throws -> CommandOutput {
        var local = state
        guard local.scriptDepth < 2 else { throw Failure("不支持递归构建") }
        local.scriptDepth += 1
        var args = args
        if cmd == "make", args.first == "-C" {
            guard args.count > 1 else { throw Failure("make -C 需要目录名") }
            try check(args[1])
            local.folder = try local.path(args[1])
            try local.requireDirectory(local.folder)
            args.removeFirst(2)
        }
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
            if job.buildOnly || !job.flags.isEmpty {
                var request = try ProgramRequest.prepare("run",args:Array(job.words.dropFirst()),state:local,input:source)
                request.buildOnly = job.buildOnly
                request.compileFlags = job.flags
                request.objectsOnly = job.objectsOnly
                result = try await request.execute(io:local.programIO,workspace:local.workspace,folder:local.folder)
            } else {
                result = try await local.execute(job.words,input:source)
            }
            log += "[\(job.label)]\n" + result.text
            if !log.hasSuffix("\n") { log += "\n" }
            if result.status != 0 { return CommandOutput(log,result.status) }
            if job.objectsOnly { log += "对象文件编译已通过（仅内存验证，不导出静态库）。\n" }
            else if job.buildOnly { log += "编译和链接已通过（仅内存验证，未执行或保存二进制）。\n" }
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

    static func normalized(_ file: String, base: String = ".") throws -> String {
        guard !file.isEmpty, !file.hasPrefix("/"), !file.hasPrefix("-") else { throw Failure("非法构建路径") }
        var components = base == "." ? [] : base.split(separator:"/").map(String.init)
        for c in file.split(separator:"/") {
            if c == "." { continue }
            if c == ".." {
                guard !components.isEmpty else { throw Failure("构建路径超出项目目录") }
                components.removeLast()
            } else { components.append(String(c)) }
        }
        let value = components.isEmpty ? "." : components.joined(separator:"/")
        try check(value)
        return value
    }

    static func flags(_ raw:[String], state: CommandState) throws -> [String] {
        guard raw.count <= 64 else { throw Failure("编译选项过多") }
        return try raw.map { flag in
            guard flag.utf8.count <= 1024,!flag.contains("\n") else { throw Failure("编译选项过长") }
            if flag.hasPrefix("-I") {
                let path = try normalized(String(flag.dropFirst(2)))
                try state.requireDirectory(state.path(path))
                return "-I" + path
            }
            if flag.hasPrefix("-D") || flag.hasPrefix("-U") {
                let key = flag.dropFirst(2).prefix(while:{ $0 != "=" })
                guard !key.isEmpty, key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else {
                    throw Failure("无效宏名称")
                }
                return flag
            }
            guard ["-std=c++11","-std=c++14","-std=c++17","-std=gnu++17","-std=c99","-std=c11","-std=gnu11","-std=gnu99",
                   "-O0","-O1","-O2","-O3","-Os","-Oz","-Wall","-Wextra","-Werror","-Wpedantic","-pedantic","-w"].contains(flag)
            else { throw Failure("内置编译器暂不支持选项 \(flag.prefix(80))") }
            return flag
        }
    }

    static func sources(_ paths: [String], state: CommandState) throws -> [String] {
        var result = [String]()
        for path in paths {
            let file = try normalized(path)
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
            } else if make && "@^<*+".contains(open) {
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
