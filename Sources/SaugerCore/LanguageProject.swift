import Foundation

/// Manifest selection happens inside the same working directory as program
/// execution. Only a relative guest path and validated files cross this boundary.
enum LanguageProject {
    static let manifests = ["go.mod":"go", "Cargo.toml":"rust", "Package.swift":"swift"]

    static func prepare(_ command: String, args: [String], state: CommandState, input: String?) throws -> ProgramRequest? {
        var values = args
        let file: String
        switch command {
        case "cargo":
            guard values.first == "run" else { throw Failure("支持 cargo run [--bin 名称] [-- 程序参数]，仅本地源码及路径依赖") }
            values.removeFirst()
            file = "Cargo.toml"
        case "swift" where values.first == "run":
            values.removeFirst()
            file = "Package.swift"
        case "go" where values.first == "run" && !(values.dropFirst().first?.hasSuffix(".go") ?? false):
            values.removeFirst()
            guard let path = values.first, path == "." || path.hasPrefix("./") else {
                throw Failure("支持 go run .、go run ./cmd/工具 或 go run main.go")
            }
            file = "go.mod"
        case "run":
            guard let name = values.first, manifests[(name as NSString).lastPathComponent] != nil else { return nil }
            file = values.removeFirst()
        default: return nil
        }
        guard values.count <= 128, (input?.utf8.count ?? 0) <= 1_048_576 else { throw Failure("参数或标准输入过长") }
        let path = try state.path(file)
        guard state.folder == "." || path.hasPrefix(state.folder + "/"),
              let language = manifests[(path as NSString).lastPathComponent] else { throw Failure("清单必须在当前目录下") }
        let key = state.folder == "." ? path : String(path.dropFirst(state.folder.count + 1))
        let files = try ProgramRequest.snapshot(state.workspace, folder:state.folder,
                                               types:ProgramRequest.dependencies.union(["mod","toml"]))
        guard files[key] != nil else { throw Failure("找不到项目清单 \(file)，请进入项目目录后重试") }
        return ProgramRequest(language:language,entry:key,sources:[],files:files,args:values,stdin:input ?? "",interactive:input == nil)
    }
}
