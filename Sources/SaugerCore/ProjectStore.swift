import Foundation

struct ProjectStore {
    struct Project: Identifiable, Equatable, Sendable {
        let id: String
        /// Working-tree directory opened as `Workspace.root` (`<container>/main` for `.containerGit`; `<container>` otherwise).
        let url: URL
        /// Top-level folder directly under `Documents/项目/<id>`.
        let containerURL: URL
        let layout: ProjectLayout.Kind
        let isRepository: Bool
        let gitDirURL: URL?
        let buildsURL: URL?
        let ipaURL: URL?

        var isContainer: Bool { layout == .containerGit }
        var isLegacyMigratable: Bool { layout == .legacyGit }

        init(descriptor: ProjectLayout.Descriptor) {
            self.id = descriptor.id
            self.url = descriptor.worktreeURL
            self.containerURL = descriptor.containerURL
            self.layout = descriptor.layout
            self.isRepository = descriptor.isRepository
            self.gitDirURL = descriptor.gitDirURL
            self.buildsURL = descriptor.buildsURL
            self.ipaURL = descriptor.ipaURL
        }

        /// Backward-compatible initializer used by fixtures and callers constructing a `Project` from a URL.
        init(url: URL, isRepository: Bool) {
            let desc = ProjectLayout.descriptor(for: url)
            self.id = desc.id
            self.url = desc.layout == .containerGit ? desc.worktreeURL : url
            self.containerURL = desc.layout == .containerGit ? desc.containerURL : url
            self.layout = isRepository ? (desc.isRepository ? desc.layout : .legacyGit) : .plainFolder
            self.isRepository = isRepository
            self.gitDirURL = desc.gitDirURL
            self.buildsURL = desc.buildsURL
            self.ipaURL = desc.ipaURL
        }
    }

    struct CreationResult: Equatable, Sendable {
        let id: String
        let url: URL
        let containerURL: URL
        let report: String
        let initialCommitCreated: Bool

        init(id: String? = nil, url: URL, containerURL: URL? = nil, report: String, initialCommitCreated: Bool) {
            let desc = ProjectLayout.descriptor(for: url)
            self.id = id ?? desc.id
            self.url = url
            self.containerURL = containerURL ?? desc.containerURL
            self.report = report
            self.initialCommitCreated = initialCommitCreated
        }
    }

    typealias InitialCommitHandler = (URL, GitAuthor) throws -> Void

    let root: URL
    private let fm = FileManager.default

    private(set) var migrationRecoveryIssues: [ProjectMigration.RecoveryIssue] = []

    init(documents: URL, botStore: BotStore? = .shared, signingStore: ProjectSigningStore? = .shared) throws {
        // /var and /private/var can refer to the same container on Apple platforms.
        try fm.createDirectory(at: documents, withIntermediateDirectories: true)
        root = documents.standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent("项目", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try checkRoot()
        migrationRecoveryIssues = try ProjectMigration.recoverPending(root: root, botStore: botStore, signingStore: signingStore)
    }

    private func checkRoot() throws {
        guard !ProjectLayout.isSymbolicLink(root) else {
            throw Failure("文稿中的“项目”不能是符号链接")
        }
        let kind = try fm.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType
        guard kind == .typeDirectory else { throw Failure("文稿中的“项目”必须是本地目录") }
    }

    func projects() throws -> [Project] {
        try checkRoot()
        let pending = Set(try ProjectMigration.pendingTransactions(root: root).flatMap { $0.record.folders })
        return try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .compactMap { entry -> Project? in
                // Reconstruct under canonical `root` so iOS `/var` vs `/private/var` prefixes stay consistent
                // without resolving leaf symlinks.
                let containerURL = root.appendingPathComponent(entry.lastPathComponent, isDirectory: true)
                guard !pending.contains(entry.lastPathComponent), !ProjectLayout.isSymbolicLink(containerURL),
                      (try? fm.attributesOfItem(atPath: containerURL.path)[.type] as? FileAttributeType) == .typeDirectory
                else { return nil }
                let desc = ProjectLayout.inspectContainer(containerURL)
                return Project(descriptor: desc)
            }.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    func project(named name: String) throws -> Project {
        if let issue = migrationRecoveryIssues.first(where: { $0.folders.contains(name) }) {
            throw Failure(issue.message)
        }
        guard let matched = try projects().first(where: { $0.id == name }) else {
            throw Failure("项目已移动或删除，请刷新项目列表")
        }
        return matched
    }

    func open(_ name: String) throws -> URL {
        try project(named: name).url
    }

    static func validateNameFormat(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 160, !name.hasPrefix("."), !name.hasSuffix("."),
              name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)) == nil
        else { throw Failure("请输入有效的项目名，不能以点开头或包含路径分隔符") }
        return name
    }

    private func destination(_ raw: String) throws -> URL {
        let name = try Self.validateNameFormat(raw)
        guard try !ProjectMigration.pendingTransactions(root: root).contains(where: {
            $0.record.folders.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
        }) else { throw Failure("此名称关联到尚未恢复的迁移，请先恢复原项目") }
        let dest = root.appendingPathComponent(name, isDirectory: true)
        guard !ProjectLayout.entryExists(dest),
              try !projects().contains(where: { $0.id.caseInsensitiveCompare(name) == .orderedSame })
        else { throw Failure("该名称已存在，请换一个名称") }
        return dest
    }

    /// Assembles a standard checked-out Git repository (`<checkout>/.git/` + worktree files)
    /// into Sauger's visible container structure (`<container>/{git/, main/, Builds/, IPA/}`
    /// with `main/.git` containing `gitdir: ../git\n`).
    static func assembleContainer(fromCheckedOutRepo checkout: URL, into container: URL) throws {
        let fm = FileManager.default
        let sourceGit = checkout.appendingPathComponent(".git", isDirectory: true)
        guard !ProjectLayout.isSymbolicLink(checkout), ProjectLayout.isDirectory(checkout),
              !ProjectLayout.isSymbolicLink(sourceGit), ProjectLayout.isDirectory(sourceGit),
              ProjectLayout.isRegularSingleLinkFile(sourceGit.appendingPathComponent("HEAD"), maxBytes: 4096) else {
            throw Failure("克隆后的 Git 仓库元数据异常，无法组装项目容器")
        }
        let gitDir = container.appendingPathComponent(ProjectLayout.containerGitName, isDirectory: true)
        let mainDir = container.appendingPathComponent(ProjectLayout.containerMainName, isDirectory: true)
        let buildsDir = container.appendingPathComponent(ProjectLayout.containerBuildsName, isDirectory: true)
        let ipaDir = container.appendingPathComponent(ProjectLayout.containerIPAName, isDirectory: true)

        try fm.createDirectory(at: container, withIntermediateDirectories: false)
        try fm.createDirectory(at: buildsDir, withIntermediateDirectories: false)
        try fm.createDirectory(at: ipaDir, withIntermediateDirectories: false)

        try fm.moveItem(at: sourceGit, to: gitDir)
        let configURL = gitDir.appendingPathComponent("config", isDirectory: false)
        if let configText = ProjectLayout.readSmallUTF8File(configURL, maxBytes: 1 << 20),
           ProjectLayout.readCoreWorktree(from: configText) != nil {
            let cleaned = ProjectLayout.stripCoreWorktree(from: configText)
            try Data(cleaned.utf8).write(to: configURL, options: .atomic)
        }

        try fm.moveItem(at: checkout, to: mainDir)
        try Data(ProjectLayout.containerGitPointer.utf8).write(
            to: mainDir.appendingPathComponent(".git", isDirectory: false),
            options: .atomic
        )
        guard ProjectLayout.inspectContainer(container).layout == .containerGit else {
            throw Failure("组装项目容器结构校验失败")
        }
    }

    func clone(_ repository: GitHubProject, as name: String, token: String) throws -> URL {
        try checkRoot()
        let dest = try destination(name)
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        let checkout = scratch.appendingPathComponent("checkout", isDirectory: true)
        _ = try GitOperations.remote(checkout, "clone", repository: repository.slug, token: token)
        try Task.checkCancellation()
        let container = scratch.appendingPathComponent("container", isDirectory: true)
        try Self.assembleContainer(fromCheckedOutRepo: checkout, into: container)
        try Task.checkCancellation()
        try checkRoot()
        try fm.moveItem(at: container, to: dest)
        return try open(dest.lastPathComponent)
    }

    // Create only an unborn main branch inside `<container>/git` with `main/.git -> ../git`,
    // plus visible `Builds/` and `IPA/` directories. No identity, remote or commit is invented.
    private func initializeEmptyContainer(at container: URL) throws -> URL {
        let git = container.appendingPathComponent(ProjectLayout.containerGitName, isDirectory: true)
        let main = container.appendingPathComponent(ProjectLayout.containerMainName, isDirectory: true)
        let builds = container.appendingPathComponent(ProjectLayout.containerBuildsName, isDirectory: true)
        let ipa = container.appendingPathComponent(ProjectLayout.containerIPAName, isDirectory: true)

        try fm.createDirectory(at: git, withIntermediateDirectories: false)
        try fm.createDirectory(at: main, withIntermediateDirectories: false)
        try fm.createDirectory(at: builds, withIntermediateDirectories: false)
        try fm.createDirectory(at: ipa, withIntermediateDirectories: false)

        for path in ["objects/info", "objects/pack", "refs/heads", "refs/tags", "info", "hooks"] {
            try fm.createDirectory(at: git.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        let options = "[core]\n\trepositoryformatversion = 0\n\tbare = false\n\tfilemode = true\n"
        try options.write(to: git.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        try "ref: refs/heads/main\n".write(to: git.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        try ProjectLayout.containerGitPointer.write(
            to: main.appendingPathComponent(".git"),
            atomically: true,
            encoding: .utf8
        )
        return main
    }

    func create(_ raw: String) async throws -> (url: URL, report: String) {
        let result = try await createProject(raw, initialCommitAuthor: nil)
        return (result.url, result.report)
    }

    /// Creates a new local Git project using the visible container layout:
    /// `Documents/项目/<name>/{git/, main/, Builds/, IPA/}` with `main/.git` pointing to `../git`,
    /// an unborn `main` branch, and a generated `main/README.md`.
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
        let projectName = dest.lastPathComponent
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
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        let container = scratch.appendingPathComponent("native", isDirectory: true)
        try fm.createDirectory(at: container, withIntermediateDirectories: false)
        let mainWorktree = try initializeEmptyContainer(at: container)
        try Task.checkCancellation()
        try ("# " + projectName + "\n").write(
            to: mainWorktree.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )

        var committed = false
        let report: String
        if let author = validatedAuthor {
            // Strictly verify only .git and the newly generated README.md exist inside main/.
            let mainContents = try fm.contentsOfDirectory(atPath: mainWorktree.path).sorted()
            let containerContents = try fm.contentsOfDirectory(atPath: container.path).sorted()
            guard mainContents == [".git", "README.md"],
                  containerContents == [
                      ProjectLayout.containerBuildsName,
                      ProjectLayout.containerIPAName,
                      ProjectLayout.containerGitName,
                      ProjectLayout.containerMainName
                  ] else {
                throw Failure("初始化目录状态异常，已中止首次提交")
            }
            if let commitReadme {
                try commitReadme(mainWorktree, author)
            } else {
                #if SAUGER_NATIVE_GIT
                _ = try RepositoryReport.action(mainWorktree, "add", "README.md")
                _ = try RepositoryReport.action(mainWorktree, "commit", "Initial commit", author: author)
                #else
                throw Failure("当前构建未启用本地 Git 提交")
                #endif
            }
            committed = true
            report = "已创建本地 Git 仓库（git / main / Builds / IPA）· main · 已完成首次提交（README.md），可直接创建工作树"
        } else {
            report = "已创建本地 Git 仓库（git / main / Builds / IPA）· main · 尚无提交。请在设置中填写 Git 身份并提交 README.md 后，再创建工作树。"
        }

        try Task.checkCancellation()
        try checkRoot()
        try fm.moveItem(at: container, to: dest)
        let opened = try project(named: projectName)
        return CreationResult(
            id: opened.id,
            url: opened.url,
            containerURL: opened.containerURL,
            report: report,
            initialCommitCreated: committed
        )
    }
}
