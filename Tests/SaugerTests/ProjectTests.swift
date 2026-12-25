import XCTest
@testable import SaugerCore

final class ProjectTests: XCTestCase {
    #if SAUGER_NATIVE_GIT
    func testReadGitWithoutShell() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:dir) }
        let store = try ProjectStore(documents:dir)
        let repo = try await store.create("1",bash:"/missing/sauger/bash").url
        let initial = try await RepositoryReport.read(repo,includeDiff:true)
        XCTAssertTrue(initial.contains("## main · 尚无提交"),initial)
        XCTAssertTrue(initial.contains("?? README.md"),initial)
        let shell = Shell()
        let stage = try await shell.start("git add README.md && echo unstaged >> README.md",cwd:repo,wait:5000)
        XCTAssertEqual(stage.exitCode,0,stage.text)
        let before = try Data(contentsOf:repo.appendingPathComponent(".git/index"))
        let report = try await RepositoryReport.read(repo,includeDiff:true)
        XCTAssertTrue(report.contains("AM README.md"), report)
        XCTAssertTrue(report.contains("未暂存\n") && report.contains("+unstaged"),report)
        XCTAssertTrue(report.contains("已暂存\n") && report.contains("+# 1"),report)
        XCTAssertEqual(before,try Data(contentsOf:repo.appendingPathComponent(".git/index")))
        let commit = try await shell.start("git -c user.name=test -c user.email=test@example.invalid commit -qm first",cwd:repo,wait:5000)
        XCTAssertEqual(commit.exitCode,0,commit.text)
        let tracked = try await RepositoryReport.read(repo,includeDiff:true)
        XCTAssertFalse(tracked.contains("已暂存\n"),tracked)
        XCTAssertTrue(tracked.contains("+unstaged"),tracked)
        let tools = LocalTools(workspace:try Workspace(repo),shell:Shell(bash:"/missing/bash"),
                               review:{_ in ""},emit:{_ in})
        let status = try await tools.run("git_status",[:]) as? String
        XCTAssertTrue(status?.contains(" M README.md") == true)
        XCTAssertFalse(status?.contains("+unstaged") == true)
        let diff = try await tools.run("git_diff",[:]) as? String
        XCTAssertEqual(diff,tracked)
        XCTAssertThrowsError(try Workspace(repo).url(".git/index"))
        await shell.stopAll()
    }
    #endif
    func testDocumentProjects() async throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try ProjectStore(documents:documents)
        defer { try? FileManager.default.removeItem(at:documents) }
        let first = try await store.create("我的 Project",bash:Shell.defaultPath)
        XCTAssertTrue(first.report.contains("git init"),first.report)
        let fallback = try await store.create("offline",bash:"/missing/sauger/bash")
        XCTAssertTrue(fallback.report.contains("本机文件操作"),fallback.report)
        for project in [first,fallback] {
            let git = Shell()
            let output = try await git.start("git symbolic-ref --short HEAD && git status --short && git add README.md && git -c user.name=test -c user.email=test@example.invalid commit -qm test && git fsck --no-progress",
                                             cwd:project.url,wait:10000)
            XCTAssertEqual(output.exitCode,0,output.text)
            XCTAssertTrue(output.output.contains("main"))
            XCTAssertTrue(output.output.contains("?? README.md"))
            await git.stopAll()
        }
        for bad in ["", " .. ", ".git", "a/b", "abc\\def", "OFFLINE", "offline", "a:b", "a\nb"] {
            do { _ = try await store.create(bad,bash:Shell.defaultPath); XCTFail("Invalid name accepted") }
            catch { XCTAssertTrue(error is Failure) }
        }
        XCTAssertEqual(try store.projects().filter(\.isRepository).count,2)
        let reopened = try ProjectStore(documents:documents)
        XCTAssertEqual(try reopened.open("offline").path,fallback.url.path)
        try FileManager.default.createDirectory(at:store.root.appendingPathComponent("Imported"),withIntermediateDirectories:false)
        XCTAssertEqual(try reopened.projects().filter { !$0.isRepository }.count,1)
        XCTAssertThrowsError(try reopened.open("../outside"))
        try FileManager.default.removeItem(at:fallback.url)
        XCTAssertThrowsError(try reopened.open("offline"))
    }
}
