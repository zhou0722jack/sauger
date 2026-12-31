import Foundation
#if os(iOS)
import os
#endif
#if canImport(DeviceShell)
import DeviceShell
#endif

// liveRoot is optional host-side authorization. Never pass it into the guest.
struct ProgramRequest: Codable, Sendable {
    let language: String
    let entry: String
    let sources: [String]
    let files: [String:String]
    let args: [String]
    let stdin: String
    var interactive = false
    var writable = false
    var buildOnly = false
    var liveRoot: String? = nil
    var compileFlags = [String:[String]]()
    var objectsOnly = false

    static let sourceTypes = ["py","js","mjs","cjs","c","cc","cpp","cxx","go","rs","swift","m","mm"]
    static let dependencies = Set(sourceTypes + ["h","hpp","hh","inc","json","csv","txt","tsv"])
    static let commands = ["python","python3","js","qjs","quickjs","run","cc","clang","c++","clang++","test-python","go","rust","swift","objc","node","cargo"]

    static func language(for name: String) -> String? {
        switch (name as NSString).pathExtension.lowercased() {
        case "go": return "go"
        case "rs": return "rust"
        case "swift": return "swift"
        case "m": return "objc"
        case "mm": return "objcpp"
        case "cjs": return "node"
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
        if let project = try LanguageProject.prepare(command,args:args,state:state,input:input) { return project }
        var values = args
        var language: String
        switch command {
        case "go":
            language = "go"
            if values.first == "run" { values.removeFirst() }
        case "node","swift","rust","objc": language = command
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
            if (source == "-c" && language == "python") || (source == "-e" && ["node","js"].contains(language)) {
                guard !values.isEmpty else { throw Failure("缺少代码") }
                inline = values.removeFirst()
                entry = language == "python" ? ".sauger-inline.py" : ".sauger-inline.js"
            } else {
                let key = try state.path(source)
                guard !source.hasPrefix("-"),(Self.language(for:key) == language || (language == "node" && key.hasSuffix(".js"))),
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
        var files = [String:String]()
        if state.programIO?.liveRoot != nil && ["js","node","python"].contains(language) {
            if inline == nil && !entry.isEmpty { files[entry] = try state.workspace.read(entry) }
        } else {
            files = try snapshot(state.workspace,folder:state.folder)
        }
        try Packages.inject(language:language,workspace:state.workspace,folder:state.folder,files:&files)
        if let inline { files[entry] = inline }
        guard language == "unittest" || files[entry] != nil else { throw Failure("找不到入口文件 \(entry)") }
        guard sources.allSatisfy({ files[$0] != nil }) else { throw Failure("缺少编译所需的源码文件") }
        return Self(language:language,entry:entry,sources:sources,files:files,args:values,stdin:input ?? "",interactive:input == nil && language != "unittest")
    }

    struct Response: Decodable { let Code: Int32; let Output: String; let Changes: [String:String]? }

    func perform(
        io: ProgramIO?,
        projectKey: String? = nil,
        botID: String? = nil,
        componentCore: ComponentCore = .shared
    ) async throws -> Response {
        componentCore.syncEngineAssets(projectKey: projectKey, botID: botID)
        #if SAUGER_WASI
        try Task.checkCancellation()
        #if os(iOS) && !targetEnvironment(simulator)
        let reserve: Int
        switch language {
        case "swift": reserve = 4400
        case "objc","objcpp","rust","go": reserve = 2050
        case "cpp","c": reserve = 1350
        case "python","unittest": reserve = 680
        default: reserve = 180
        }
        let available = os_proc_available_memory() / 1_048_576
        guard available == 0 || available >= reserve else {
            throw Failure("当前应用可用内存约 \(available) MiB。此运行环境预计需要 \(reserve) MiB，已暂停启动。")
        }
        #endif
        let payload = String(decoding:try JSONEncoder().encode(self),as:UTF8.self)
        let timeout: Int32 = ["python","unittest","js","node"].contains(language) ? 90 : 180
        let id = sg_runtime_begin()
        await io?.start(id)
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
        return try JSONDecoder().decode(Response.self,from:result)
        #else
        throw Failure("当前构建没有链接 WASI 解释器")
        #endif
    }
}
