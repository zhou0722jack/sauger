import Foundation
#if canImport(DeviceShell)
import DeviceShell
#endif

// Only the snapshot crosses the runtime boundary. Never pass a host path.
struct ProgramRequest: Codable, Sendable {
    let language: String
    let entry: String
    let sources: [String]
    let files: [String:String]
    let args: [String]
    let stdin: String

    static let sourceTypes = ["py","js","mjs","c","cc","cpp","cxx"]
    static let dependencies = Set(sourceTypes + ["h","hpp","hh","inc","json","csv","txt","tsv"])
    static let commands = ["python","python3","js","qjs","quickjs","run","cc","clang","c++","clang++","test-python"]

    static func language(for name: String) -> String? {
        switch (name as NSString).pathExtension.lowercased() {
        case "py": return "python"
        case "js","mjs": return "js"
        case "c": return "c"
        case "cc","cpp","cxx": return "cpp"
        default: return nil
        }
    }

    static func snapshot(_ workspace: Workspace, folder: String = ".", types: Set<String> = dependencies) throws -> [String:String] {
        var pending = [folder], files = [String:String](), count = 0, total = 0
        while let dir = pending.popLast() {
            for path in try workspace.list(dir) {
                try Task.checkCancellation()
                count += 1
                guard count <= 8000 else { throw Failure("项目过大，请在较小的子目录运行") }
                let name = (path as NSString).lastPathComponent
                if name.hasPrefix(".") || ["__pycache__","venv","Pods","DerivedData"].contains(name) { continue }
                if path.hasSuffix("/") { pending.append(String(path.dropLast())); continue }
                guard types.contains((name as NSString).pathExtension.lowercased()) else { continue }
                let text = try workspace.read(path)
                total += text.utf8.count
                guard total <= 8*1024*1024, files.count < 1000 else { throw Failure("运行快照上限为 8 MiB、1000 个文件") }
                let relative = folder == "." ? path : String(path.dropFirst(folder.count+1))
                files[relative] = text
            }
        }
        return files
    }

    static func prepare(_ command: String, args: [String], state: CommandState, input: String?) throws -> ProgramRequest {
        var values = args
        var language: String
        switch command {
        case "run": language = values.first.flatMap { Self.language(for:$0) } ?? ""
        case "python","python3": language = "python"
        case "js","qjs","quickjs": language = "js"
        case "clang","cc": language = "c"
        case "clang++","c++": language = "cpp"
        case "test-python": language = "unittest"
        default: throw UnsupportedCommand(name:command)
        }
        if language == "python" && values.starts(with:["-m","unittest"]) {
            language = "unittest"
            values.removeFirst(2)
        }
        var entry = "", inline: String?
        if language == "unittest" {
            if values.first == "discover" { values.removeFirst() }
            if values.first == "-v" { values.removeFirst() }
            guard values.allSatisfy({ !$0.hasPrefix("-") }) else { throw Failure("支持 python -m unittest [discover] [测试模块名]") }
        } else {
            guard !values.isEmpty, !language.isEmpty else { throw Failure("用法：run main.py | main.js | main.c | main.cpp") }
            let source = values.removeFirst()
            if (source == "-c" && language == "python") || (source == "-e" && language == "js") {
                guard !values.isEmpty else { throw Failure("缺少代码") }
                inline = values.removeFirst()
                entry = language == "python" ? ".sauger-inline.py" : ".sauger-inline.js"
            } else {
                let key = try state.path(source)
                guard !source.hasPrefix("-"),Self.language(for:key) == language,
                      state.folder == "." || key.hasPrefix(state.folder+"/") else {
                    throw Failure("请指定当前工作目录内对应语言的入口文件。C/C++ 将直接编译运行，不支持 -o 等编译参数。")
                }
                entry = state.folder == "." ? key : String(key.dropFirst(state.folder.count+1))
            }
        }
        var sources = [String]()
        if language == "c" || language == "cpp" {
            while let next = values.first, next != "--" {
                let key = try state.path(next)
                guard !next.hasPrefix("-"), Self.language(for:key) == language,
                      state.folder == "." || key.hasPrefix(state.folder+"/"), sources.count < 7 else {
                    throw Failure("编译最多 8 个同语言源文件，例如 run main.c lib.c -- 参数")
                }
                sources.append(state.folder == "." ? key : String(key.dropFirst(state.folder.count+1)))
                values.removeFirst()
            }
            if !values.isEmpty { values.removeFirst() }
        }
        guard values.count <= 128, (input?.utf8.count ?? 0) <= 1048576 else { throw Failure("参数或标准输入过长") }
        var files = try snapshot(state.workspace,folder:state.folder)
        if let inline { files[entry] = inline }
        guard language == "unittest" || files[entry] != nil else { throw Failure("找不到入口文件 \(entry)") }
        guard sources.allSatisfy({ files[$0] != nil }) else { throw Failure("缺少编译所需的源码文件") }
        return Self(language:language,entry:entry,sources:sources,files:files,args:values,stdin:input ?? "")
    }

    static func runFile(folder: URL, entry: String, tests: Bool, stdin: String) async throws -> CommandOutput {
        let state = CommandState(workspace:try Workspace(folder),folder:".",author:GitAuthor())
        let request = try prepare(tests ? "test-python" : "run",args:tests ? [] : [entry],state:state,input:stdin)
        return try await request.execute()
    }

    func execute() async throws -> CommandOutput {
        #if SAUGER_WASI
        try Task.checkCancellation()
        let payload = String(decoding:try JSONEncoder().encode(self),as:UTF8.self)
        let timeout: Int32 = ["c","cpp"].contains(language) ? 180 : 90
        let id = sg_runtime_begin()
        let result: Data = try await withTaskCancellationHandler(operation:{
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos:.userInitiated).async {
                    guard let raw = sg_runtime_execute(id,payload,timeout) else {
                        continuation.resume(throwing:Failure("解释器没有返回结果"))
                        return
                    }
                    defer { sg_runtime_free(raw) }
                    continuation.resume(returning:Data(String(cString:raw).utf8))
                }
            }
        },onCancel:{ sg_runtime_cancel(id) })
        try Task.checkCancellation()
        struct Response: Decodable { let Code: Int32; let Output: String }
        let response = try JSONDecoder().decode(Response.self,from:result)
        return CommandOutput(response.Output,response.Code)
        #else
        throw Failure("当前构建没有链接 WASI 解释器")
        #endif
    }
}
