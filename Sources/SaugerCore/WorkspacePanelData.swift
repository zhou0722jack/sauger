import Foundation

struct PanelGitStatus: Equatable, Sendable {
    struct File: Identifiable, Equatable, Sendable {
        let path: String
        let index: String
        let work: String
        var id: String { path }
        var staged: Bool { ![" ", "?", "U"].contains(index) }
        var pending: Bool { work != " " }
        var badge: String { work == "?" ? "U" : pending ? work : index }
    }

    let branch: String
    let files: [File]
    var pending: [File] { files.filter(\.pending) }
    var staged: [File] { files.filter(\.staged) }

    init(status: String) throws {
        let lines = status.split(separator:"\n")
        guard let header = lines.first, header.hasPrefix("## "), !status.contains("\u{fffd}") else {
            throw Failure("无法解析 Git 状态")
        }
        branch = String(header.dropFirst(3)).components(separatedBy:" · ").first ?? "HEAD"
        var result = [File]()
        var seen = Set<String>()
        for line in lines.dropFirst() where line != "工作区干净" {
            let prefix = Array(line.utf8.prefix(3))
            let path = String(decoding:line.utf8.dropFirst(3),as:UTF8.self)
            guard prefix.count == 3, prefix[2] == 32, !path.isEmpty,
                  prefix.prefix(2).allSatisfy({ " MADRCTU?!".utf8.contains($0) }),
                  !line.hasPrefix("   "),
                  !path.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains),
                  seen.insert(path).inserted else { throw Failure("状态列表不完整，请打开 Git 查看详情") }
            result.append(File(path:path,index:String(UnicodeScalar(prefix[0])),work:String(UnicodeScalar(prefix[1]))))
        }
        files = result
    }

    #if SAUGER_NATIVE_GIT
    static func load(_ root:URL) throws -> Self {
        try Self(status:RepositoryReport.action(root,"panel-status"))
    }

    func apply(_ root:URL, paths:[String], message:String?, author:GitAuthor) throws -> String {
        try GitOperations.withLock {
            guard try Self.load(root) == self else { throw Failure("工作区已改变，请刷新后重试") }
            if let message {
                guard !staged.isEmpty, !message.isEmpty, !message.contains("\0"),
                      !author.name.isEmpty, author.email.contains("@") else {
                    throw Failure("请填写提交信息，并在设置中填写 Git 姓名与邮箱")
                }
                return try RepositoryReport.action(root,"commit",message,author:author)
            }
            let workspace = try Workspace(root)
            let valid = Set(pending.filter { $0.work != "U" }.map(\.path))
            guard !paths.isEmpty, Set(paths).isSubset(of:valid) else { throw Failure("请先处理冲突或刷新工作区") }
            for path in paths { _ = try workspace.url(path) }
            return try RepositoryReport.action(root,"add",paths.joined(separator:"\n"))
        }
    }
    #endif
}

struct PanelPull: Decodable, Identifiable {
    struct Ref: Decodable { let ref, sha: String }
    let number: Int
    let title: String
    let head: Ref
    let state: String
    var id: Int { number }

    static func fetch(_ repository: GitHubProject, branch:String, number:Int?, api:GitHubAPI) async throws -> [Self] {
        let path = "/repos/\(repository.slug)/pulls"
        if let number {
            guard number > 0 else { throw Failure("请输入有效的 PR 编号") }
            let data = try await api.request(path + "/\(number)")
            let item = try JSONDecoder().decode(Self.self,from:data)
            guard item.number == number, item.state == "open" else { throw Failure("该 PR 已关闭或编号无效") }
            return [item]
        }
        let owner = repository.slug.split(separator:"/")[0]
        guard let head = "\(owner):\(branch)".addingPercentEncoding(withAllowedCharacters:.alphanumerics)
        else { throw Failure("分支名称无效") }
        let data = try await api.request(path + "?state=open&head=" + head)
        return try JSONDecoder().decode([Self].self,from:data).filter { $0.head.ref == branch && $0.state == "open" }
    }
}
