import Foundation
#if canImport(DeviceShell)
import DeviceShell
#endif

/// A repository name is also used in API paths. Never accept arbitrary hosts or URL credentials.
struct GitHubProject: Equatable, Sendable {
    let slug: String
    var url: String { "https://github.com/" + slug + ".git" }
    var name: String { String(slug.split(separator:"/")[1]) }

    init(_ input: String) throws {
        var raw = input.trimmingCharacters(in:.whitespacesAndNewlines)
        let prefix = "https://github.com/"
        if raw.hasPrefix(prefix) {
            raw.removeFirst(prefix.count)
            if raw.hasSuffix("/") { raw.removeLast() }
        }
        if raw.hasSuffix(".git") { raw.removeLast(4) }
        let parts = raw.split(separator:"/",omittingEmptySubsequences:false)
        let valid = CharacterSet(charactersIn:"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        guard parts.count == 2, (1...39).contains(parts[0].count), (1...100).contains(parts[1].count),
              parts[0].unicodeScalars.allSatisfy(valid.contains),
              !parts[0].hasPrefix("-"), !parts[0].hasSuffix("-"),
              parts[1].unicodeScalars.allSatisfy(valid.union(CharacterSet(charactersIn:"._")).contains),
              parts[1] != ".", parts[1] != "..", !raw.hasSuffix(".git")
        else { throw Failure("请输入 GitHub 的 用户名/仓库名 或 HTTPS 仓库地址，不能包含凭据或参数。") }
        slug = raw
    }
}

enum GitOperations {
    // Network sync and local mutations must never run concurrently. Pull keeps the
    // lock across fetch and fast-forward, with the same branch the user approved.
    private static let gate = NSRecursiveLock()
    static func withLock<T>(_ body: () throws -> T) throws -> T {
        guard gate.try() else { throw Failure("另一个 Git 操作正在进行，请稍后再试") }
        defer { gate.unlock() }
        return try body()
    }

    static func withWaitingLock<T>(timeout: TimeInterval = 2.0, _ body: () throws -> T) throws -> T {
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        while !gate.try() {
            try Task.checkCancellation()
            if Date() >= deadline {
                throw Failure("另一个 Git 操作正在进行，请稍后再试")
            }
            Thread.sleep(forTimeInterval: 0.015)
        }
        defer { gate.unlock() }
        return try body()
    }

    static func run(_ root: URL, _ op: String, _ arg: String = "", author: GitAuthor = GitAuthor()) throws -> String {
        guard ["state","current","branches","create","switch","delete","track","conflicts",
               "stash-list","stash-save","stash-pop","stash-apply","stash-drop",
               "merge","ff-only","merge-continue","merge-abort","rebase","rebase-continue","rebase-abort",
               "resolve-ours","resolve-theirs","resolve-working","resolve-delete"].contains(op),
              ![arg,author.name,author.email].contains(where: { $0.utf8.contains(0) })
        else { throw Failure("无效的 Git 操作或参数") }
        #if SAUGER_NATIVE_GIT
        return try RepositoryReport.action(root,op,arg,author:author)
        #else
        throw Failure("当前构建未启用 libgit2")
        #endif
    }

    static func remote(_ root: URL, _ op: String, repository: String = "", branch: String = "",
                       token: String = "") throws -> String {
        guard ["clone","origin","set-origin","fetch","pull","push"].contains(op),
              ![branch,token].contains(where: { $0.rangeOfCharacter(from:.controlCharacters) != nil })
        else { throw Failure("远端操作参数无效") }
        let url = op == "origin" ? "" : try GitHubProject(repository).url
        #if SAUGER_NATIVE_GIT
        return try withLock {
            try Task.checkCancellation()
            if op != "clone" {
                _ = try GitWorktrees.metadata(root)
            }
            if op == "pull" || op == "push" {
                guard !branch.isEmpty, try run(root,"current") == branch, try run(root,"state") == "none"
                else { throw Failure("分支已变化或仍有未完成的合并，请刷新后再试") }
            }
            var buffer = [CChar](repeating:0,count:8192)
            let capacity = buffer.count
            let status = sg_remote(root.path,op == "pull" ? "fetch" : op,url,branch,token,&buffer,capacity)
            let result = String(cString:buffer)
            guard status == 0 else { throw Failure(result.isEmpty ? "远端 Git 操作失败" : result) }
            if op == "pull" {
                guard try run(root,"current") == branch else { throw Failure("已获取更新，当前分支已变化，未快进") }
                return try run(root,"ff-only","origin/" + branch)
            }
            return result
        }
        #else
        throw Failure("当前构建未启用 libgit2")
        #endif
    }
}
