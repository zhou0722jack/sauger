import Foundation

/// Each operation goes through the interactive review callback, independent of
/// full access. The caller cannot supply a token, force flag or push URL.
enum GitHubTools {
    static func specs() -> [Object] {
        [
            Tools.function("github_head","Read exact current local branch and full commit SHA before comparing with CI. No network request."),
            Tools.function("github_repo", "Read GitHub metadata. Optional repository is owner/repo, defaulting to this project's origin. Requires GitHub sign-in.", ["repository":"string"], optional:["repository"]),
            Tools.function("github_branches", "List GitHub branches and commit IDs, 30 per page. Defaults to origin and page 1. Requires GitHub sign-in.", ["repository":"string","page":"integer"], optional:["repository","page"]),
            Tools.function("github_clone", "Clone owner/repo into a NEW sibling project without switching the current conversation. Optional project_name is a single folder name.", ["repository":"string","project_name":"string"], optional:["project_name"]),
            Tools.function("github_fetch", "Fetch branches from this project's existing GitHub origin without changing the working tree."),
            Tools.function("github_pull", "Fetch origin and fast-forward the current branch from the same branch name only. Aborts on divergence."),
            Tools.function("github_push", "Push the current committed branch and its history to the same branch of the configured GitHub origin. No force push.")
        ]
    }

    struct Operations {
        var origin: (URL) throws -> String = { try GitOperations.remote($0,"origin") }
        var branch: (URL) throws -> String = { try GitOperations.run($0,"current") }
        var head: (URL) throws -> String = { root in
            #if SAUGER_NATIVE_GIT
            return try RepositoryReport.action(root,"head-oid")
            #else
            throw Failure("当前构建未启用 libgit2")
            #endif
        }
        var transfer: (URL,String,String,String,String) throws -> String = {
            try GitOperations.remote($0,$1,repository:$2,branch:$3,token:$4)
        }
        var clone: (ProjectStore,GitHubProject,String,String) throws -> URL = {
            try $0.clone($1,as:$2,token:$3)
        }
        var get: (String,String) async throws -> Data = { path,key in
            try await GitHubAPI(token:key).request(path)
        }
    }

    private struct Target: Equatable {
        let repository: GitHubProject
        let branch: String
        let head: String

        init(root: URL, op: String, git: Operations) throws {
            repository = try GitHubProject(git.origin(root))
            if op == "fetch" {
                branch = ""
                head = ""
                return
            }
            branch = try git.branch(root)
            head = try git.head(root)
            guard !branch.isEmpty, branch.utf8.count <= 960, GitHubTools.visible(branch),
                  (op == "pull" && head.isEmpty) || (head.utf8.count == 40 && head.utf8.allSatisfy({
                      (48...57).contains($0) || (97...102).contains($0)
                  })) else { throw Failure("请先切换到有效的本地分支，推送前至少需要一次提交") }
        }

        static func == (a: Self, b: Self) -> Bool {
            a.repository == b.repository && a.branch.utf8.elementsEqual(b.branch.utf8) && a.head == b.head
        }
    }

    // /var and /private/var refer to the same directory on Apple devices.
    // Bind the approval to its actual directory identity, including replacement
    // at an unchanged path while a user is reviewing the operation.
    private static func directoryID(_ url: URL) throws -> String {
        let attrs = try FileManager.default.attributesOfItem(atPath:url.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory else { throw Failure("项目目录不可用") }
        #if canImport(Darwin)
        guard let volume = attrs[.systemNumber] as? NSNumber, let file = attrs[.systemFileNumber] as? NSNumber else {
            throw Failure("无法识别项目目录")
        }
        return "\(volume):\(file)"
        #else
        return url.standardizedFileURL.resolvingSymlinksInPath().path
        #endif
    }

    private static func visible(_ value: String) -> Bool {
        value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }

    static func run(_ name: String, _ args: Object, workspace: Workspace,
                    token: @escaping () async throws -> String,
                    review: @escaping (Review) async -> String?,
                    git: Operations = Operations()) async throws -> String {
        guard let spec = specs().first(where: { $0["name"] as? String == name }) else {
            throw Failure("未知的 GitHub 工具")
        }
        do { try Tools.validate(args,against:spec) }
        catch { throw Failure("GitHub 参数无效。请勿传入令牌或强推选项。") }
        let root = workspace.root
        let desc = ProjectLayout.descriptor(for: root)
        let local = desc.id
        guard visible(local) else { throw Failure("项目名称包含不可显示字符") }

        func authorize(_ title: String, _ details: String, requiresLogin: Bool) async throws -> String {
            try Task.checkCancellation()
            let prompt = Review(title:title,detail:details + "\n\n将使用应用中的 GitHub 账号（如已登录）。操作结果会发送给当前模型。")
            let choice = await review(prompt)
            try Task.checkCancellation()
            guard choice != nil else { throw Failure("已拒绝 GitHub 操作，请勿重试") }
            let key: String
            do { key = try await token() }
            catch is CancellationError { throw CancellationError() }
            catch { throw Failure("无法读取 GitHub 登录信息，请在设置中检查 GitHub 账号") }
            try Task.checkCancellation()
            guard !requiresLogin || !key.isEmpty else { throw Failure("请先在设置中登录 GitHub") }
            return key
        }

        if name == "github_head" {
            let value = try GitOperations.withLock {
                let branch = try git.branch(root)
                let head = try git.head(root)
                guard !head.isEmpty else { throw Failure("当前分支尚无提交") }
                return try json(["branch":branch,"head_sha":head])
            }
            guard await review(Review(title:"将本地分支与提交编号发送给模型？",detail:value)) != nil else {
                throw Failure("用户拒绝了本次操作，请勿重试")
            }
            return value
        }
        if name == "github_repo" || name == "github_branches" {
            let repo = try GitHubProject((args["repository"] as? String) ?? git.origin(root))
            let branches = name == "github_branches"
            let page = args["page"] as? Int ?? 1
            guard (1...10000).contains(page) else { throw Failure("分支页码无效") }
            let what = branches ? "分支名、提交编号和保护状态（第 \(page) 页）" : "仓库名称、可见性、默认分支和归档状态"
            let key = try await authorize("允许查询 GitHub？", "\(repo.url)\n读取\(what)",requiresLogin:true)
            let path = "/repos/" + repo.slug + (branches ? "/branches?per_page=30&page=\(page)" : "")
            let data = try await git.get(path,key)
            try Task.checkCancellation()
            return try metadata(data,repo:repo,branches:branches,page:page)
        }

        if name == "github_clone" {
            let repo = try GitHubProject(args["repository"] as? String ?? "")
            let project = args["project_name"] as? String ?? repo.name
            let parent = desc.projectsRootURL
            guard parent.lastPathComponent == "项目", !project.isEmpty, project.utf8.count <= 160,
                  project == project.trimmingCharacters(in:.whitespacesAndNewlines),
                  !project.hasPrefix("."), !project.hasSuffix("."), visible(project),
                  project.rangeOfCharacter(from:CharacterSet(charactersIn:"/\\:")) == nil
            else { throw Failure("克隆目标必须是应用“项目”目录下的一个新项目名称") }
            let parentID = try directoryID(parent)
            let originalID = try directoryID(root)
            let key = try await authorize("允许克隆 GitHub 仓库？",
                "\(repo.url)\n目标为项目 / \(project)\n下载默认分支和仓库历史。当前会话仍在 \(local)。",requiresLogin:false)
            let store = try ProjectStore(documents:parent.deletingLastPathComponent())
            guard try directoryID(store.root) == parentID, try directoryID(store.open(local)) == originalID else {
                throw Failure("项目目录已变化，请刷新")
            }
            try Task.checkCancellation()
            let result = try git.clone(store,repo,project,key)
            let newProjectID = ProjectLayout.projectID(for: result)
            return try json(["operation":"clone","repository":repo.slug,"new_project":newProjectID,
                             "current_project":local])
        }

        let op = String(name.dropFirst("github_".count))
        let target = try GitOperations.withLock { try Target(root:root,op:op,git:git) }
        let title: String
        let notes: String
        switch op {
        case "fetch":
            title = "允许获取远端更新？"
            notes = "更新 origin 的远端跟踪分支，保留工作区。"
        case "pull":
            title = "允许拉取并快进？"
            notes = "origin/\(target.branch) → \(target.branch)\n将更新本地分支和工作区。分叉时停止，已获取的远端引用会保留。"
        case "push":
            title = "允许推送到 GitHub？"
            notes = "\(target.branch) → origin/\(target.branch)\n将向仓库读者提供该提交及其可达历史，可能触发 Actions。不会强制推送。"
        default: throw Failure("不支持该 GitHub 操作")
        }
        let commit = target.head.isEmpty ? "" : "\n当前提交为 \(target.head)"
        let key = try await authorize(title,"项目 \(local)\n\(target.repository.url)\(commit)\n\(notes)",requiresLogin:op == "push")
        return try GitOperations.withLock {
            try Task.checkCancellation()
            guard try Target(root:root,op:op,git:git) == target else {
                throw Failure("授权后 GitHub 目标、分支或提交已变化，操作已取消")
            }
            let status = try git.transfer(root,op,target.repository.slug,target.branch,key)
            var result = ["operation":op,"repository":target.repository.slug,"result":status]
            if op != "fetch" { result["branch"] = target.branch }
            if op == "push" { result["commit"] = target.head }
            return try json(result)
        }
    }

    // Never forward arbitrary response fields, raw API headers or URLs.
    private static func metadata(_ data: Data, repo: GitHubProject, branches: Bool, page: Int) throws -> String {
        struct Repository: Decodable {
            let full_name, default_branch: String
            let archived, isPrivate: Bool
            enum CodingKeys: String, CodingKey { case full_name, default_branch, archived, isPrivate = "private" }
        }
        struct Branch: Decodable {
            struct Commit: Decodable { let sha: String }
            let name: String
            let commit: Commit
            let protected: Bool
        }
        guard data.count <= 512 * 1024 else { throw Failure("仓库信息超过读取上限") }
        let decoder = JSONDecoder()
        if branches {
            guard let list = try? decoder.decode([Branch].self,from:data), list.count <= 30 else {
                throw Failure("GitHub 分支信息格式无效")
            }
            let items: [Object] = list.map { ["name":$0.name,"commit":$0.commit.sha,"protected":$0.protected] }
            return try json(["repository":repo.slug,"branches":items,"page":page,"possibly_more":list.count == 30] as Object)
        }
        guard let info = try? decoder.decode(Repository.self,from:data),
              info.full_name.lowercased() == repo.slug.lowercased() else { throw Failure("GitHub 仓库信息不匹配") }
        return try json(["repository":info.full_name,"default_branch":info.default_branch,
                         "private":info.isPrivate,"archived":info.archived] as Object)
    }
}
