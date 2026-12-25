import Foundation

struct ProjectStore {
    struct Project: Identifiable {
        let url: URL
        let isRepository: Bool
        var id: String { url.lastPathComponent }
    }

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
            .compactMap { url -> Project? in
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

    private func destination(_ raw: String) throws -> URL {
        let name = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 160, !name.hasPrefix("."), !name.hasSuffix("."),
              name.rangeOfCharacter(from:CharacterSet(charactersIn:"/\\:").union(.controlCharacters)) == nil
        else { throw Failure("请输入有效的项目名，不能以点开头或包含路径分隔符") }
        let dest = root.appendingPathComponent(name,isDirectory:true)
        guard !fm.fileExists(atPath:dest.path),
              try !projects().contains(where: { $0.id.caseInsensitiveCompare(name) == .orderedSame })
        else { throw Failure("该名称已存在，请换一个名称") }
        return dest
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

    func create(_ raw: String, bash: String?) async throws -> (url: URL, report: String) {
        try checkRoot()
        let dest = try destination(raw)
        // Stage in the app's private temporary storage, outside Files' shared view.
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:scratch,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:scratch) }
        var project = scratch.appendingPathComponent("native",isDirectory:true)
        var report = "已创建本地 Git 仓库 · main · 尚无提交"
        if let bash {
            let trial = scratch.appendingPathComponent("cli",isDirectory:true)
            try fm.createDirectory(at:trial,withIntermediateDirectories:false)
            let shell = Shell(bash:bash)
            do {
                let result = try await shell.start("git init -q -b main && git rev-parse --is-inside-work-tree",
                                                   cwd:trial,wait:5000)
                await shell.stopAll()
                guard result.exitCode == 0, result.output.contains("true"),
                      fm.fileExists(atPath:trial.appendingPathComponent(".git/HEAD").path)
                else { throw Failure(String(result.text.prefix(300))) }
                project = trial
                report = "git init 已完成 · main"
            } catch {
                await shell.stopAll()
                try Task.checkCancellation()
                report = "已用本机文件操作创建空 Git 仓库 · main。Git 命令未通过检查。\n" + error.localizedDescription
            }
        }
        if project.lastPathComponent == "native" {
            try fm.createDirectory(at:project,withIntermediateDirectories:false)
            try initializeEmpty(at:project)
        }
        try Task.checkCancellation()
        try ("# " + dest.lastPathComponent + "\n").write(to:project.appendingPathComponent("README.md"),atomically:true,encoding:.utf8)
        try checkRoot()
        try fm.moveItem(at:project,to:dest)
        return (try open(dest.lastPathComponent),report)
    }
}
