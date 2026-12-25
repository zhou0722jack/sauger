import Foundation

/// Only local operations are exposed through the interpreter. GitHub credentials
/// and the network transport are deliberately unavailable to scripts and models.
struct LocalGitCommand: Equatable {
    let op: String
    let arg: String

    init(_ op: String, _ arg: String = "") {
        self.op = op
        self.arg = arg
    }

    var writes: Bool { !["branches", "conflicts", "stash-list"].contains(op) }

    static func parse(_ args: [String]) throws -> Self? {
        guard let verb = args.first else { return nil }
        let rest = Array(args.dropFirst())
        func valid(_ value: String) -> Bool {
            !value.isEmpty && value.utf8.count <= 4096 &&
            value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
        }
        func branch(_ value: String) -> Bool {
            valid(value) && !value.hasPrefix("-") && !value.contains(where: \.isWhitespace)
        }
        switch verb {
        case "branch":
            if rest == ["--show-current"] { return nil }
            if rest.isEmpty || rest == ["-a"] || rest == ["--all"] { return Self("branches") }
            if rest.count == 1, branch(rest[0]) { return Self("create", rest[0]) }
            if rest.count == 2, rest[0] == "-d", branch(rest[1]) { return Self("delete", rest[1]) }
            throw Failure("用法：git branch [-a | 分支名 | -d 已合并的分支名]")
        case "switch", "checkout":
            if rest.count == 1, branch(rest[0]) { return Self("switch", rest[0]) }
            if rest.count == 2, rest[0] == "--track", rest[1].hasPrefix("origin/"),
               branch(String(rest[1].dropFirst(7))) { return Self("track", rest[1]) }
            throw Failure("用法：git switch 分支名 或 git switch --track origin/分支名")
        case "merge", "rebase":
            if rest == ["--continue"] { return Self(verb + "-continue") }
            if rest == ["--abort"] { return Self(verb + "-abort") }
            if rest.count == 1, branch(rest[0]) { return Self(verb, rest[0]) }
            throw Failure("用法：git \(verb) 分支名 | --continue | --abort")
        case "conflicts" where rest.isEmpty:
            return Self("conflicts")
        case "resolve":
            guard rest.count == 2, ["--ours", "--theirs", "--working", "--delete"].contains(rest[0]),
                  valid(rest[1]) else {
                throw Failure("用法：git resolve --ours|--theirs|--working|--delete 文件")
            }
            return Self("resolve-" + rest[0].dropFirst(2), rest[1])
        case "stash":
            if rest == ["list"] { return Self("stash-list") }
            if rest.isEmpty || rest == ["push"] || rest == ["save"] { return Self("stash-save") }
            if (rest.count == 3 && rest.starts(with: ["push", "-m"])) ||
               (rest.count == 2 && rest.first == "save") {
                if let message = rest.last, valid(message) { return Self("stash-save", message) }
            }
            if let action = rest.first, ["apply", "pop", "drop"].contains(action), rest.count <= 2 {
                var key = rest.count == 2 ? rest[1] : "0"
                if key.hasPrefix("stash@{"), key.hasSuffix("}") {
                    key = String(key.dropFirst(7).dropLast())
                }
                if let index = UInt32(key), String(index) == key { return Self("stash-" + action, key) }
            }
            throw Failure("用法：git stash push [-m 说明] | list | apply|pop|drop [序号]")
        case "clone", "remote", "pull", "fetch", "push":
            throw Failure("请在应用界面中进行 GitHub 网络操作。不要在命令中填写令牌。")
        default:
            return nil
        }
    }
}

#if SAUGER_NATIVE_GIT
extension CommandState {
    func localGit(_ command: LocalGitCommand) async throws -> CommandOutput {
        let root = workspace.root
        let op = command.op
        let arg = op.hasPrefix("resolve-") ? try path(command.arg) : command.arg
        func run(_ action: String, _ argument: String = "") throws -> String {
            try GitOperations.run(root, action, argument, author: author)
        }
        let text: String
        if command.writes {
            guard directLiteralCommand, let io = programIO else {
                throw Failure("请直接输入本地 Git 操作，使用固定参数。脚本、变量和通配符不可用于此操作。")
            }
            // Compare the reviewed state again after the user answers. In particular
            // a stash index can move, and continuing a merge may commit the index.
            func preview() throws -> String {
                var details = ["本地 Git 操作 · \(op) \(arg)", try RepositoryReport.action(root, "status")]
                if op.hasPrefix("stash-") && op != "stash-save" { details.append(try run("stash-list")) }
                if op.hasSuffix("-continue") {
                    let diff = try RepositoryReport.action(root, "cached")
                    guard !diff.hasSuffix("[输出已截断]\n") else { throw Failure("暂存内容过大，无法完整预览") }
                    details.append(diff)
                }
                if op.hasPrefix("resolve-") {
                    details.append("解决后立即暂存。变基时 ours 为基底，theirs 为正在重放的提交。")
                    if op == "resolve-working" { details.append(try workspace.read(arg)) }
                }
                if op == "stash-save" { details.append("储藏包含未跟踪的文件，并会清理相应工作区更改。") }
                if op == "stash-drop" { details.append("将移除此储藏记录。") }
                if op.hasSuffix("-abort") { details.append("将放弃当前操作中的冲突解决和相关修改。") }
                else if op.hasPrefix("merge") || op.hasPrefix("rebase") {
                    details.append("可能修改工作区并创建或重写本地提交。\(author.name) <\(author.email)>")
                }
                return details.joined(separator: "\n\n")
            }
            let before = try GitOperations.withLock { try preview() }
            guard await io.approve(before) else { throw Failure("未批准本地 Git 操作") }
            try Task.checkCancellation()
            text = try GitOperations.withLock {
                guard try preview().utf8.elementsEqual(before.utf8) else {
                    throw Failure("等待确认期间仓库已变化，请重新检查")
                }
                return try run(op, arg)
            }
        } else {
            text = try run(op, arg)
        }
        return CommandOutput(text.isEmpty || text.hasSuffix("\n") ? text : text + "\n")
    }
}
#endif
