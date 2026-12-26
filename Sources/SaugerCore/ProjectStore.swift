import Foundation

struct ProjectStore {
    struct Project: Identifiable, Equatable, Sendable {
        let url: URL
        let isRepository: Bool
        var id: String { url.lastPathComponent }
    }

    struct CreationResult: Equatable, Sendable {
        let url: URL
        let report: String
        let initialCommitCreated: Bool
    }

    typealias InitialCommitHandler = (URL, GitAuthor) throws -> Void

    let root: URL
    private let fm = FileManager.default

    init(documents: URL) throws {
        // /var and /private/var can refer to the same container on Apple platforms.
        try fm.createDirectory(at:documents,withIntermediateDirectories:true)
        root = documents.standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent("项目", isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:true)
        try checkRoot()
    }

    private func checkRoot() throws {
        let kind = try fm.attributesOfItem(atPath:root.path)[.type] as? FileAttributeType
        guard kind == .typeDirectory else { throw Failure("文稿中的“项目”必须是本地目录") }
    }

    func projects() throws -> [Project] {
        try checkRoot()
        return try fm.contentsOfDirectory(at:root,includingPropertiesForKeys:nil,options:[.skipsHiddenFiles])
            .compactMap { entry -> Project? in
                // Reconstruct under canonical `root` so iOS `/var` vs `/private/var` prefixes stay consistent
                // without resolving leaf symlinks.
                let url = root.appendingPathComponent(entry.lastPathComponent, isDirectory: true)
                guard (try? fm.attributesOfItem(atPath:url.path)[.type] as? FileAttributeType) == .typeDirectory
                else { return nil }
                let git = url.appendingPathComponent(".git")
                let kind = try? fm.attributesOfItem(atPath:git.path)[.type] as? FileAttributeType
                let repo = kind == .typeRegular || (kind == .typeDirectory && fm.fileExists(atPath:git.appendingPathComponent("HEAD").path))
                return Project(url:url,isRepository:repo)
            }.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    func open(_ name: String) throws -> URL {
        guard let url = try projects().first(where:{ $0.id == name })?.url else {
            throw Failure("项目已移动或删除，请刷新项目列表")
        }
        return url
    }

    static func validateNameFormat(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 160, !name.hasPrefix("."), !name.hasSuffix("."),
              name.rangeOfCharacter(from:CharacterSet(charactersIn:"/\\:").union(.controlCharacters)) == nil
        else { throw Failure("请输入有效的项目名，不能以点开头或包含路径分隔符") }
        return name
    }

    private func destination(_ raw: String) throws -> URL {
        let name = try Self.validateNameFormat(raw)
        let dest = root.appendingPathComponent(name,isDirectory:true)
        guard !fm.fileExists(atPath:dest.path),
              try !projects().contains(where: { $0.id.caseInsensitiveCompare(name) == .orderedSame })
        else { throw Failure("该名称已存在，请换一个名称") }
        return dest
    }

    func clone(_ repository: GitHubProject, as name: String, token: String) throws -> URL {
        try checkRoot()
        let dest = try destination(name)
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:scratch,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:scratch) }
        let checkout = scratch.appendingPathComponent("checkout",isDirectory:true)
        _ = try GitOperations.remote(checkout,"clone",repository:repository.slug,token:token)
        try Task.checkCancellation()
        try checkRoot()
        try fm.moveItem(at:checkout,to:dest)
        return try open(dest.lastPathComponent)
    }

    // Create only an unborn main branch. No identity, remote or commit is invented.
    private func initializeEmpty(at dir: URL) throws {
        let git = dir.appendingPathComponent(".git",isDirectory:true)
        try fm.createDirectory(at:git,withIntermediateDirectories:false)
        for path in ["objects/info","objects/pack","refs/heads","refs/tags","info","hooks"] {
            try fm.createDirectory(at:git.appendingPathComponent(path),withIntermediateDirectories:true)
        }
        let options = "[core]\n\trepositoryformatversion = 0\n\tbare = false\n\tfilemode = true\n"
        try options.write(to:git.appendingPathComponent("config"),atomically:true,encoding:.utf8)
        try "ref: refs/heads/main\n".write(to:git.appendingPathComponent("HEAD"),atomically:true,encoding:.utf8)
    }

    func create(_ raw: String) async throws -> (url: URL, report: String) {
        let result = try await createProject(raw, initialCommitAuthor: nil)
        return (result.url, result.report)
    }

    /// Creates a new local Git project on branch `main` with a generated `README.md`.
    /// When `initialCommitAuthor` is provided, validates the real user identity and commits
    /// ONLY the freshly generated `README.md` inside an isolated temporary directory before
    /// moving the project into place, so existing user files can never be committed and no
    /// identity is ever fabricated.
    func createProject(
        _ raw: String,
        initialCommitAuthor: GitAuthor? = nil,
        commitReadme: InitialCommitHandler? = nil
    ) async throws -> CreationResult {
        try checkRoot()
        let dest = try destination(raw)
        let validatedAuthor: GitAuthor?
        if let author = initialCommitAuthor {
            guard author.isValid else {
                throw Failure("请填写有效的 Git 姓名和邮箱，不能虚构或包含非法字符")
            }
            validatedAuthor = author.normalized
        } else {
            validatedAuthor = nil
        }

        // Stage in the app's private temporary storage, outside Files' shared view.
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:scratch,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:scratch) }
        let project = scratch.appendingPathComponent("native",isDirectory:true)
        try fm.createDirectory(at:project,withIntermediateDirectories:false)
        try initializeEmpty(at:project)
        try Task.checkCancellation()
        try ("# " + dest.lastPathComponent + "\n").write(
            to:project.appendingPathComponent("README.md"),
            atomically:true,
            encoding:.utf8
        )

        var committed = false
        let report: String
        if let author = validatedAuthor {
            // Strictly verify only .git and the newly generated README.md exist before committing.
            let contents = try fm.contentsOfDirectory(atPath: project.path).sorted()
            guard contents == [".git", "README.md"] else {
                throw Failure("初始化目录状态异常，已中止首次提交")
            }
            if let commitReadme {
                try commitReadme(project, author)
            } else {
                #if SAUGER_NATIVE_GIT
                _ = try RepositoryReport.action(project, "add", "README.md")
                _ = try RepositoryReport.action(project, "commit", "Initial commit", author: author)
                #else
                throw Failure("当前构建未启用本地 Git 提交")
                #endif
            }
            committed = true
            report = "已创建本地 Git 仓库 · main · 已完成首次提交（README.md），可直接创建工作树"
        } else {
            report = "已创建本地 Git 仓库 · main · 尚无提交。请在设置中填写 Git 身份并提交 README.md 后，再创建工作树。"
        }

        try Task.checkCancellation()
        try checkRoot()
        try fm.moveItem(at:project,to:dest)
        return CreationResult(url: try open(dest.lastPathComponent), report: report, initialCommitCreated: committed)
    }
}
