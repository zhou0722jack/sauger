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
    var programIO: ProgramIO? = nil
    var scriptDepth = 0
    var allowance: ScriptAllowance?
    var scriptArgs: [String] = []
    private(set) var staticCurl = false
    private(set) var directLiteralCommand = false
    private let fm = FileManager.default

    static let help = """
    Sauger · 单进程命令
    pwd  cd  ls [-la]  cat  echo [-n]  printf  read [-r] NAME
    grep [-EinrFqv]  head/tail [-n N]  wc [-lwc]  sort  uniq
    find [目录] [-name 模式] [-type f|d] [-maxdepth N]
    sed [-nE] 's/原文/替换/g' / '2,5p' / '/模式/d'
    awk [-F 分隔符] '/模式/ {print $1, $NF}'
    curl [-fsS] https://公开白名单地址（仅直接 GET，不跟随跳转）
    sh / bash 脚本子集：函数、local、return、source、$(命令)、for、if/elif、while、until、break/continue、set -euo pipefail、整数运算
    mkdir [-p]  touch  cp  mv  rm (单个文本文件)
    true  false  exit [0-255]  sleep [0-10]  help
    git status / diff [--cached | --stat] / branch / log --oneline
    git add <文件...> / commit -m '提交说明'
    git branch [-a | 分支 | -d 分支] / switch 分支 / switch --track origin/分支
    git stash push [-m 说明]（含未跟踪文件） / stash list / stash apply|pop|drop [序号]
    git merge 或 git rebase，后接分支、--continue 或 --abort
    git conflicts / git resolve --ours|--theirs|--working|--delete 文件
    新增的 Git 写操作需直接输入固定参数并确认。GitHub 网络操作请使用应用界面。
    run main.py / main.js / main.c / main.cpp
    代理工具 native_build 仅构建，支持 probe / plan / typecheck / compile / link / package（iOS arm64、默认未签名 IPA）。内置模拟器原生运行当前工作区源码请用 app_runtime，先 capabilities，单设备交互用 panel_open、device_set、preview_run 和 preview_inspect；系统请求须用户确认。源码原生运行用 native_run（stage=auto 或 live_process）。run、swift、objc 仍用 WASI。
    run main.c lib.c -- 参数（最多八个同语言源码文件）
    go run main.go / rust main.rs / swift main.swift / objc main.m / node app.js
    本地清单项目：go run . / go run ./cmd/app / cargo run / swift run
    make test / cmake --build build / ctest
    python -c 'print(42)' / js -e 'console.log(42)'
    python -m unittest discover / test-python
    node app.js / node -e 'console.log(42)'（QuickJS 的 CommonJS 兼容层）
    pip install six==1.17.0 / npm install is-number@7.0.0
    pip install -r requirements.txt / npm install（读取 package.json）
    pip 和 npm 支持递归安装纯 Python wheel 与 JS 依赖、list、uninstall。含比较符的版本范围请加单引号。
    程序按需读入一行，或用管道、< 提供输入。成功后可保存文本更改。
    支持引号、$变量、$?、*、?、[a-z]、**、|、&&、||、;、<、>、>>。
    grep 默认正则，-F 按字面搜索。无外部进程。
    """

    mutating func arguments(_ words: [CommandLine.Word], status: Int32) throws -> [String] {
        vars["?"] = String(status)
        vars["PWD"] = folder == "." ? "/" : "/"+folder
        staticCurl = scriptDepth == 0 && words.first?.constant == "curl" && words.allSatisfy { $0.constant != nil && !$0.glob }
        directLiteralCommand = scriptDepth == 0 && words.allSatisfy { $0.constant != nil && !$0.glob }
        var total = 0, args = [String]()
        for (index,word) in words.enumerated() {
            let s = try word.expand(vars)
            let values: [String]
            if index > 0 && word.pieces.count == 1 && word.pieces[0].0 == "@" && word.pieces[0].1 {
                values = scriptArgs
            } else if index > 0 && word.glob && s != "[" && s != "[[" && args.first != "[[" {
                values = try glob(s)
            } else { values = [s] }
            for value in values {
                total += value.utf8.count
                guard total <= 65536, args.count < 4096 else { throw Failure("参数过长") }
                args.append(value)
            }
        }
        return args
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

    func source(_ files: [String], _ input: String?) throws -> String {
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

    func lines(_ text: String) -> [String] {
        if text.isEmpty { return [] }
        var result = text.replacingOccurrences(of:"\r\n",with:"\n").components(separatedBy:"\n")
        if result.last == "" { result.removeLast() }
        return result
    }

    func joined(_ lines: [String]) -> String {
        lines.isEmpty ? "" : lines.joined(separator:"\n")+"\n"
    }

    private func grep(_ args: [String], input: String?) throws -> CommandOutput {
        var rest = args[...], flags = Set<Character>()
        while let a = rest.first, a.hasPrefix("-") {
            rest = rest.dropFirst()
            if a == "--" { break }
            guard a.count > 1 && a.dropFirst().allSatisfy("EinFrRqv".contains) else { throw Failure("不支持的 grep 选项") }
            flags.formUnion(a.dropFirst())
        }
        guard let needle = rest.first else { throw Failure("缺少搜索文本") }
        rest = rest.dropFirst()
        let recursive = flags.contains("r") || flags.contains("R")
        let multiple = rest.count > 1 || recursive
        let regex = try flags.contains("F") || needle.isEmpty ? nil : ShellRegex(needle,ignoreCase:flags.contains("i"))
        var files = try rest.reversed().map(path)
        if recursive && files.isEmpty { files = [folder] }
        var hits = [String](), bytes = 0, scanned = 0
        func scan(_ data: String, name: String) throws {
            for (i,line) in lines(data).enumerated() {
                let match: Bool
                if let regex { match = try regex.matches(line) }
                else { match = needle.isEmpty || line.range(of:needle,options:flags.contains("i") ? [.caseInsensitive] : []) != nil }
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
        guard !words.isEmpty else { throw Failure("缺少命令") }
        let cmd = words[0]
        var args = Array(words.dropFirst())
        if args.isEmpty, let equals = cmd.firstIndex(of:"="), validName(String(cmd[..<equals])) {
            vars[String(cmd[..<equals])] = String(cmd[cmd.index(after:equals)...])
            return CommandOutput()
        }
        if cmd.hasPrefix("./") && cmd.hasSuffix(".sh") { return try await script([cmd] + args,input:input) }
        if ["sh","bash"].contains(cmd) || (cmd == "run" && args.first?.hasSuffix(".sh") == true) {
            return try await script(args,input:input)
        }
        let pythonPip = ["python","python3"].contains(cmd) && args.starts(with:["-m","pip"])
        if pythonPip || ["pip","pip3","npm"].contains(cmd) {
            guard directLiteralCommand, input == nil else {
                throw Failure("包管理只接受直接输入的静态参数，不支持脚本、变量、通配符或重定向输入")
            }
            return try await Packages.command(pythonPip ? "pip" : cmd,
                                              args:pythonPip ? Array(args.dropFirst(2)) : args,
                                              workspace:workspace,folder:folder)
        }
        if ["make","cmake","ctest"].contains(cmd) {
            return try await BuildDriver.command(cmd,args:args,state:self,input:input)
        }
        if ProgramRequest.commands.contains(cmd) {
            let request = try ProgramRequest.prepare(cmd,args:args,state:self,input:input)
            return try await request.execute(io:programIO, workspace:workspace, folder:folder)
        }
        switch cmd {
        case "find": return try find(args)
        case "sed": return try sed(args,input:input)
        case "awk": return try awk(args,input:input)
        case "curl":
            guard staticCurl else { throw Failure("curl 只接受直接输入的静态公开 HTTPS 地址") }
            return try await ShellFetch.get(args)
        case "test","[","[[": return try condition(words)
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
        case "git":
            if let request = try LocalGitCommand.parse(args) {
                return try await localGit(request)
            }
            return try git(args)
        #endif
        default: throw UnsupportedCommand(name:cmd)
        }
        return CommandOutput()
    }
}
