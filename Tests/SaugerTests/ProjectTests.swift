import XCTest
@testable import SaugerCore

final class ProjectTests: XCTestCase {
    #if SAUGER_NATIVE_GIT
    func testFullAccessCoversGitAndCommitReview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let repo = try await ProjectStore(documents:root).create("approval").url
        let tools = LocalTools(workspace:try Workspace(repo),
            shell:Shell(root:repo,author:GitAuthor(name:"Tester",email:"test@example.invalid")),
            review:{ _ in XCTFail("Unexpected Git approval"); return nil },emit:{_ in},fullAccess:{true})
        _ = try await tools.run("git_status",[:])
        _ = try await tools.run("exec_command",["cmd":"git add README.md"])
        _ = try await tools.run("git_diff",[:])
        let result = try await tools.run("exec_command",["cmd":"git commit -m example"]) as? String
        XCTAssertTrue(result?.contains("已提交") == true)
        let log = try RepositoryReport.action(repo,"log")
        XCTAssertTrue(log.contains("example"))
    }

    func testReadGitWithoutShell() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:dir) }
        let store = try ProjectStore(documents:dir)
        let repo = try await store.create("1").url
        let initial = try await RepositoryReport.read(repo,includeDiff:true)
        XCTAssertTrue(initial.contains("## main · 尚无提交"),initial)
        XCTAssertTrue(initial.contains("?? README.md"),initial)
        let shell = Shell(author:GitAuthor(name:"Tester",email:"test@example.invalid"))
        let stage = try await shell.start("git add README.md && echo unstaged >> README.md",cwd:repo,wait:5000)
        XCTAssertEqual(stage.exitCode,0,stage.text)
        let gitDir = try XCTUnwrap(ProjectLayout.descriptor(for: repo).gitDirURL)
        let before = try Data(contentsOf:gitDir.appendingPathComponent("index"))
        let report = try await RepositoryReport.read(repo,includeDiff:true)
        XCTAssertTrue(report.contains("AM README.md"), report)
        XCTAssertTrue(report.contains("未暂存\n") && report.contains("+unstaged"),report)
        XCTAssertTrue(report.contains("已暂存\n") && report.contains("+# 1"),report)
        XCTAssertEqual(before,try Data(contentsOf:gitDir.appendingPathComponent("index")))
        do {
            _ = try await shell.start("git commit -m first",cwd:repo,wait:5000) { _ in false }
            XCTFail("Should require consent")
        } catch { XCTAssertTrue(error.localizedDescription.contains("未批准")) }
        let commit = try await shell.start("git commit -m first",cwd:repo,wait:5000) {
            $0.contains("+# 1") && !$0.contains("unstaged")
        }
        XCTAssertEqual(commit.exitCode,0,commit.text)
        let log = try await shell.start("git log --oneline",cwd:repo)
        XCTAssertTrue(log.output.contains("first"),log.text)
        let summary = try await shell.start("git status && ls -la && git diff --stat",cwd:repo)
        XCTAssertEqual(summary.exitCode,0,summary.text)
        XCTAssertTrue(summary.output.contains("README.md"))
        let tracked = try await RepositoryReport.read(repo,includeDiff:true)
        XCTAssertFalse(tracked.contains("已暂存\n"),tracked)
        XCTAssertTrue(tracked.contains("+unstaged"),tracked)
        let tools = LocalTools(workspace:try Workspace(repo),shell:Shell(enabled:false),
                               review:{_ in ""},emit:{_ in})
        let status = try await tools.run("git_status",[:]) as? String
        XCTAssertTrue(status?.contains(" M README.md") == true)
        XCTAssertFalse(status?.contains("+unstaged") == true)
        let diff = try await tools.run("git_diff",[:]) as? String
        XCTAssertEqual(diff,tracked)
        XCTAssertThrowsError(try Workspace(repo).url(".git/index"))
        let addAll = try await shell.start("echo ignore.txt > .gitignore && echo secret > ignore.txt && git add . && git diff --cached",cwd:repo)
        XCTAssertEqual(addAll.exitCode,0,addAll.text)
        XCTAssertTrue(addAll.output.contains("+unstaged"),addAll.text)
        XCTAssertFalse(addAll.output.contains("+secret"))
        await shell.stopAll()
    }
    #endif
    func testDocumentProjects() async throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try ProjectStore(documents:documents)
        defer { try? FileManager.default.removeItem(at:documents) }
        let first = try await store.create("我的 Project")
        let fallback = try await store.create("offline")
        for (expectedID, project) in [("我的 Project", first), ("offline", fallback)] {
            let desc = ProjectLayout.descriptor(for: project.url)
            XCTAssertEqual(desc.layout, .containerGit)
            XCTAssertEqual(desc.id, expectedID)
            XCTAssertEqual(project.url.lastPathComponent, "main")
            let gitDir = try XCTUnwrap(desc.gitDirURL)
            XCTAssertEqual(try String(contentsOf:gitDir.appendingPathComponent("HEAD"),encoding:.utf8),"ref: refs/heads/main\n")
            XCTAssertTrue(FileManager.default.fileExists(atPath:gitDir.appendingPathComponent("objects").path))
            XCTAssertEqual(try String(contentsOf:project.url.appendingPathComponent(".git"),encoding:.utf8),"gitdir: ../git\n")
            XCTAssertTrue(FileManager.default.fileExists(atPath:desc.containerURL.appendingPathComponent("Builds").path))
            XCTAssertTrue(FileManager.default.fileExists(atPath:desc.containerURL.appendingPathComponent("IPA").path))
            XCTAssertEqual(try Workspace(project.url).read("README.md"),"# "+expectedID+"\n")
        }
        for bad in ["", " .. ", ".git", "a/b", "abc\\def", "OFFLINE", "offline", "a:b", "a\nb"] {
            do { _ = try await store.create(bad); XCTFail("Invalid name accepted") }
            catch { XCTAssertTrue(error is Failure) }
        }
        XCTAssertEqual(try store.projects().filter(\.isRepository).count,2)
        let reopened = try ProjectStore(documents:documents)
        XCTAssertEqual(try reopened.open("offline").path,fallback.url.path)
        try FileManager.default.createDirectory(at:store.root.appendingPathComponent("Imported"),withIntermediateDirectories:false)
        XCTAssertEqual(try reopened.projects().filter { !$0.isRepository }.count,1)
        XCTAssertThrowsError(try reopened.open("../outside"))
        try FileManager.default.removeItem(at:ProjectLayout.descriptor(for: fallback.url).containerURL)
        XCTAssertThrowsError(try reopened.open("offline"))
    }
}
