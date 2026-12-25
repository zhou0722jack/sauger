import Foundation

struct UnsupportedCommand: LocalizedError {
    let name: String
    var errorDescription: String? { "不支持的内置命令 \(name)。输入 help 查看列表。未启动外部程序。" }
}

struct CommandOutput {
    let text: String
    let status: Int32
    init(_ text: String = "", _ status: Int32 = 0) { self.text = text; self.status = status }
}

struct CommandState {
    let workspace: Workspace
    var folder: String
    let author: GitAuthor
    var approvedDiff: String?
    var vars = [String:String]()
    private let fm = FileManager.default

    static let help = """
    Sauger · 单进程命令
    pwd  cd  ls [-la]  cat  echo [-n]  printf  read [-r] NAME
    grep [-inrFqv]  head/tail [-n N]  wc [-lwc]  sort  uniq
    mkdir [-p]  touch  cp  mv  rm (单个文本文件)
    true  false  exit [0-255]  sleep [0-10]  help
    git status / diff [--cached | --stat] / branch / log --oneline
    git add <文件...> / commit -m '提交说明'
    run main.py / main.js / main.c / main.cpp
    run main.c lib.c -- 参数（最多八个同语言源码文件）
    python -c 'print(42)' / js -e 'console.log(42)'
    python -m unittest discover / test-python
    使用管道或 < 文件提供标准输入。代码只能读取当前目录快照。
    支持引号、$变量、$?、|、&&、||、;、<、>、>>。grep 按字面搜索。
    路径相对于项目。无外部程序、系统终端、网络或脚本替换。
    """

    mutating func arguments(_ words: [CommandLine.Word], status: Int32) throws -> [String] {
        vars["?"] = String(status)
        vars["PWD"] = folder == "." ? "/" : "/"+folder
        var total = 0
        return try words.map {
            let s = try $0.expand(vars)
            total += s.utf8.count
            guard total <= 65536 else { throw Failure("参数过长") }
            return s
        }
    }

    func readVariable(_ args: [String]) throws -> String {
        guard (args.count == 2 || (args.count == 3 && args[1] == "-r")),
              let name = args.last, let first = name.first, first.isLetter || first == "_",
              name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { throw Failure("用法：read [-r] NAME") }
        return name
    }

    func path(_ name: String) throws -> String {
        guard !name.isEmpty, !name.contains("\0"), !name.contains("\\") else { throw Failure("无效路径") }
        var parts = name.hasPrefix("/") || folder == "." ? [] : folder.components(separatedBy:"/")
        for item in name.split(separator:"/") {
            if item == "." { continue }
            if item == ".." {
                guard !parts.isEmpty else { throw Failure("不允许离开项目") }
                parts.removeLast()
            } else { parts.append(String(item)) }
        }
        let key = parts.isEmpty ? "." : parts.joined(separator:"/")
        _ = try workspace.url(key)
        return key
    }

    func requireDirectory(_ key: String) throws {
        var dir: ObjCBool = false
        guard fm.fileExists(atPath:try workspace.url(key).path,isDirectory:&dir),dir.boolValue else {
            throw Failure("目录不存在 \(key)")
        }
    }

    func read(_ file: String) throws -> String { try workspace.read(path(file)) }

    func write(_ text: String, to file: String, append: Bool) throws {
        let key = try path(file)
        let url = try workspace.url(key)
        guard key != ".", fm.fileExists(atPath:url.deletingLastPathComponent().path) else { throw Failure("目标目录无效") }
        let old = fm.fileExists(atPath:url.path) ? try workspace.read(key) : nil
        let new = (append ? old ?? "" : "") + text
        guard new.utf8.count <= 1048576 else { throw Failure("输出超过 1 MiB") }
        try workspace.commit([.init(path:key,before:old,after:new)])
    }

    private func source(_ files: [String], _ input: String?) throws -> String {
        if files.isEmpty {
            guard let input else { throw Failure("请提供文件或管道输入") }
            return input
        }
        var text = ""
        for file in files {
            try Task.checkCancellation()
            text += try read(file)
            guard text.utf8.count <= 1048576 else { throw Failure("输入超过 1 MiB") }
        }
        return text
    }

    private func lines(_ text: String) -> [String] {
        if text.isEmpty { return [] }
        var result = text.replacingOccurrences(of:"\r\n",with:"\n").components(separatedBy:"\n")
        if result.last == "" { result.removeLast() }
        return result
    }

    private func joined(_ lines: [String]) -> String {
        lines.isEmpty ? "" : lines.joined(separator:"\n")+"\n"
    }

    private func grep(_ args: [String], input: String?) throws -> CommandOutput {
        var rest = args[...], flags = Set<Character>()
        while let a = rest.first, a.hasPrefix("-") {
            rest = rest.dropFirst()
            if a == "--" { break }
            guard a.count > 1 && a.dropFirst().allSatisfy("inFrRqv".contains) else { throw Failure("不支持的 grep 选项") }
            flags.formUnion(a.dropFirst())
        }
        guard let needle = rest.first else { throw Failure("缺少搜索文本") }
        rest = rest.dropFirst()
        let recursive = flags.contains("r") || flags.contains("R")
        let multiple = rest.count > 1 || recursive
        var files = try rest.map(path)
        if recursive && files.isEmpty { files = [folder] }
        var hits = [String](), bytes = 0, scanned = 0
        func scan(_ data: String, name: String) throws {
            for (i,line) in lines(data).enumerated() {
                let match = needle.isEmpty || line.range(of:needle,options:flags.contains("i") ? [.caseInsensitive] : []) != nil
                if match == flags.contains("v") { continue }
                if flags.contains("q") { hits = [""]; return }
                let hit = (multiple ? name + ":" : "") + (flags.contains("n") ? "\(i+1):" : "") + line
                bytes += hit.utf8.count + 1
                guard bytes <= 1048576 else { throw Failure("搜索输出超过 1 MiB") }
                hits.append(hit)
            }
        }
        if files.isEmpty { try scan(source([],input),name:"") }
        while let file = files.popLast() {
            try Task.checkCancellation()
            scanned += 1
            guard scanned <= 3000 else { throw Failure("搜索超过 3000 项，请缩小范围") }
            var dir: ObjCBool = false
            let url = try workspace.url(file)
            if fm.fileExists(atPath:url.path,isDirectory:&dir),dir.boolValue {
                guard recursive else { throw Failure("目录搜索需要 -r") }
                files += try workspace.list(file).reversed().map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
            } else {
                let value: String
                do { value = try workspace.read(file) }
                catch { if recursive && error is Failure { continue }; throw error }
                try scan(value,name:file)
            }
            if flags.contains("q") && !hits.isEmpty { break }
        }
        return CommandOutput(flags.contains("q") ? "" : joined(hits),hits.isEmpty ? 1 : 0)
    }

    private func formatted(_ args: [String]) throws -> String {
        guard let format = args.first else { throw Failure("printf 需要格式字符串") }
        var chars = format.makeIterator(), values = args.dropFirst().makeIterator(), out = ""
        while let ch = chars.next() {
            if ch == "%" {
                switch chars.next() {
                case "s": out += values.next() ?? ""
                case "%": out += "%"
                default: throw Failure("printf 只支持 %s 和 %%")
                }
            } else if ch == "\\" {
                switch chars.next() {
                case "n": out += "\n"
                case "t": out += "\t"
                case "\\": out += "\\"
                default: throw Failure("未知转义")
                }
            } else { out.append(ch) }
        }
        guard values.next() == nil else { throw Failure("printf 参数数量过多") }
        return out
    }

    mutating func execute(_ words: [String],input: String?) async throws -> CommandOutput {
        let cmd = words[0]
        var args = Array(words.dropFirst())
        if ProgramRequest.commands.contains(cmd) {
            let request = try ProgramRequest.prepare(cmd,args:args,state:self,input:input)
            return try await request.execute()
        }
        switch cmd {
        case "help": return CommandOutput(Self.help + "\n")
        case "true": return CommandOutput()
        case "false": return CommandOutput("",1)
        case "exit":
            guard args.count <= 1, let value = UInt8(args.first ?? vars["?"] ?? "0") else { throw Failure("无效退出码") }
            return CommandOutput("",Int32(value))
        case "sleep":
            guard args.count == 1, let seconds = Double(args[0]), (0...10).contains(seconds) else { throw Failure("sleep 只支持 0 到 10 秒") }
            try await Task.sleep(nanoseconds:UInt64(seconds * 1e9))
        case "pwd": return CommandOutput((vars["PWD"] ?? "/")+"\n")
        case "cd":
            guard args.count <= 1 else { throw Failure("请提供单个目录") }
            let next = try path(args.first ?? "/")
            try requireDirectory(next)
            folder = next
        case "echo":
            let newline = args.first != "-n"
            if !newline { args.removeFirst() }
            return CommandOutput(args.joined(separator:" ") + (newline ? "\n" : ""))
        case "printf": return try CommandOutput(formatted(args))
        case "ls":
            var flags = ""
            while let a = args.first, a.hasPrefix("-") {
                if args.removeFirst() == "--" { break }
                flags += a.dropFirst()
            }
            guard flags.allSatisfy("la1h".contains), args.count <= 1 else { throw Failure("用法：ls [-la] [目录]") }
            let dir = try path(args.first ?? ".")
            let entries = try workspace.list(dir).compactMap { item -> String? in
                let key = item.hasSuffix("/") ? String(item.dropLast()) : item
                let url = try workspace.url(key)
                if !flags.contains("a") && url.lastPathComponent.hasPrefix(".") { return nil }
                let label = url.lastPathComponent + (item.hasSuffix("/") ? "/" : "")
                if !flags.contains("l") { return label }
                let attrs = try fm.attributesOfItem(atPath:url.path)
                return "\(item.hasSuffix("/") ? "d" : "-") \(attrs[.size] ?? 0)  \(label)"
            }
            return CommandOutput(joined(entries))
        case "cat": return try CommandOutput(source(args,input))
        case "grep": return try grep(args,input:input)
        case "head","tail":
            var n = 10
            if args.first == "-n" {
                guard args.count >= 2, let count = Int(args[1]), count >= 0 else { throw Failure("无效行数") }
                n = count
                args.removeFirst(2)
            }
            let values = lines(try source(args,input))
            return CommandOutput(joined(Array(cmd == "head" ? values.prefix(n) : values.suffix(n))))
        case "wc":
            let flag = args.first?.hasPrefix("-") == true ? args.removeFirst() : ""
            let data = try source(args,input)
            let values = ["-l":data.utf8.filter { $0 == 10 }.count,"-w":data.split(whereSeparator:\.isWhitespace).count,"-c":data.utf8.count]
            guard flag.isEmpty || values[flag] != nil else { throw Failure("用法：wc [-l|-w|-c]") }
            return CommandOutput((flag.isEmpty ? ["-l","-w","-c"] : [flag]).compactMap { values[$0].map(String.init) }.joined(separator:" ")+"\n")
        case "sort","uniq":
            let unique = cmd == "uniq" || args.first == "-u"
            if cmd == "sort" && unique { args.removeFirst() }
            var values = lines(try source(args,input))
            if cmd == "sort" { values.sort() }
            if unique { values = values.reduce(into: [String]()) { if $0.last != $1 { $0.append($1) } } }
            return CommandOutput(joined(values))
        case "mkdir":
            let parents = args.first == "-p"
            if parents { args.removeFirst() }
            guard args.count == 1 else { throw Failure("用法：mkdir [-p] 目录") }
            try fm.createDirectory(at:workspace.url(path(args[0])),withIntermediateDirectories:parents)
        case "touch":
            guard args.count == 1 else { throw Failure("用法：touch 文件") }
            let file = try workspace.url(path(args[0]))
            if fm.fileExists(atPath:file.path) {
                _ = try read(args[0])
                try fm.setAttributes([.modificationDate:Date()],ofItemAtPath:file.path)
            } else { try write("",to:args[0],append:false) }
        case "cp","mv":
            guard args.count == 2 else { throw Failure("请指定源文件和目标文件") }
            let original = try path(args[0]), dest = try path(args[1])
            let value = try workspace.read(original)
            var edits = [Workspace.Change(path:dest,before:nil,after:value)]
            if cmd == "mv" { edits.append(.init(path:original,before:value,after:nil)) }
            try workspace.commit(edits)
        case "rm":
            guard args.count == 1, !args[0].hasPrefix("-") else { throw Failure("仅支持删除单个文本文件") }
            let key = try path(args[0])
            try workspace.commit([.init(path:key,before:workspace.read(key),after:nil)])
        #if SAUGER_NATIVE_GIT
        case "git": return try git(args)
        #endif
        default: throw UnsupportedCommand(name:cmd)
        }
        return CommandOutput()
    }
}
