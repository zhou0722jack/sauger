#if SAUGER_NATIVE_GIT
import Foundation
#if canImport(DeviceShell)
import DeviceShell
#endif

enum RepositoryReport {
    static func read(_ root: URL, includeDiff: Bool) async throws -> String {
        try action(root,includeDiff ? "report" : "status")
    }

    private static let readOnlyOps: Set<String> = [
        "status", "panel-status", "report", "branch", "current", "head-oid",
        "state", "branches", "log", "diff", "diff-stat", "cached", "cached-stat",
        "conflicts", "stash-list", "verify-commit"
    ]

    static func action(_ root: URL, _ op: String, _ arg: String = "", author: GitAuthor = GitAuthor()) throws -> String {
        try Task.checkCancellation()
        _ = try GitWorktrees.metadata(root)
        let capacity = 256 * 1024
        var chars = [CChar](repeating: 0, count: capacity)
        let runAction: () throws -> Int32 = {
            sg_git_action(root.path,op,arg,author.name,author.email,&chars,capacity)
        }
        let result = readOnlyOps.contains(op)
            ? try GitOperations.withWaitingLock(runAction)
            : try GitOperations.withLock(runAction)
        try Task.checkCancellation()
        let text = String(cString: chars)
        guard result == 0 else { throw Failure("Git 操作失败 · \(text)") }
        return text
    }
}

extension CommandState {
    func git(_ args: [String]) throws -> CommandOutput {
        let root = workspace.root
        guard let verb = args.first else { throw Failure("请指定 Git 子命令") }
        let rest = Array(args.dropFirst())
        let value: String
        switch verb {
        case "status" where rest.allSatisfy(["-s","-sb","--short","--branch"].contains):
            value = try RepositoryReport.action(root,"status")
        case "branch" where rest.isEmpty || rest == ["--show-current"]:
            let label = try RepositoryReport.action(root,"branch")
            let name = String(label.dropFirst(3)).components(separatedBy:" · ").first ?? ""
            value = (rest.isEmpty ? "* " : "") + name.trimmingCharacters(in:.newlines) + "\n"
        case "log" where rest.isEmpty || rest == ["--oneline"]:
            value = try RepositoryReport.action(root,"log")
        case "diff" where rest.allSatisfy(["--cached","--staged","--stat"].contains):
            let staged = rest.contains("--cached") || rest.contains("--staged")
            value = try RepositoryReport.action(root,(staged ? "cached" : "diff") + (rest.contains("--stat") ? "-stat" : ""))
        case "add":
            let files = rest.first == "--" ? Array(rest.dropFirst()) : rest
            guard !files.isEmpty, files.count <= 128 else { throw Failure("请指定要暂存的文件") }
            var paths = [String]()
            var visited = 0
            var recursive = false
            func collect(_ key: String) throws {
                try Task.checkCancellation()
                if key == Packages.lockName { return }
                visited += 1
                guard visited <= 3000, paths.count <= 1024, !key.contains("\n"), !key.contains("\r") else {
                    throw Failure("路径无效或文件过多")
                }
                var directory: ObjCBool = false
                guard FileManager.default.fileExists(atPath:try workspace.url(key).path,isDirectory:&directory)
                else { throw Failure("找不到文件 \(key)") }
                if directory.boolValue {
                    recursive = true
                    if key != ".", FileManager.default.fileExists(atPath:try workspace.url(key).appendingPathComponent(".git").path) {
                        throw Failure("不支持嵌套仓库")
                    }
                    for child in try workspace.list(key) {
                        try collect(child.hasSuffix("/") ? String(child.dropLast()) : child)
                    }
                } else {
                    _ = try workspace.read(key)
                    paths.append(key)
                }
            }
            for file in files { try collect(path(file)) }
            guard !paths.isEmpty else { throw Failure("没有可暂存的文件") }
            value = try RepositoryReport.action(root,recursive ? "add-dir" : "add",paths.joined(separator:"\n"))
        case "commit" where rest.count == 2 && rest[0] == "-m":
            guard let approvedDiff, !approvedDiff.isEmpty,
                  try RepositoryReport.action(root,"cached") == approvedDiff else {
                throw Failure("请单独运行 git commit -m 并确认当前暂存内容")
            }
            guard !author.name.isEmpty, author.email.contains("@") else { throw Failure("请在设置中填写 Git 作者姓名和邮箱") }
            guard !rest[1].trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { throw Failure("提交说明不能为空") }
            value = try RepositoryReport.action(root,"commit",rest[1],author:author)
        default: throw UnsupportedCommand(name:"git "+verb)
        }
        return CommandOutput(value)
    }
}
#endif
