#if SAUGER_NATIVE_GIT
import XCTest
@testable import SaugerCore

final class BranchTests: XCTestCase {
    private let author = GitAuthor(name: "Tester", email: "test@example.invalid")

    private func commit(_ repo: URL, _ message: String) throws {
        _ = try RepositoryReport.action(repo, "add", "README.md")
        _ = try RepositoryReport.action(repo, "commit", message, author: author)
    }

    func testSwitchAndMergedDeletionProtectWork() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = try await ProjectStore(documents: dir).create("demo").url
        let file = repo.appendingPathComponent("README.md")
        func run(_ op: String, _ arg: String = "") throws -> String {
            try GitOperations.run(repo, op, arg, author: author)
        }
        XCTAssertTrue(try run("branches").contains("* main · 尚无提交"))
        XCTAssertThrowsError(try run("create", "empty"))
        try commit(repo, "initial")
        XCTAssertThrowsError(try run("create", "../bad"))
        _ = try run("create", "topic/feature")
        XCTAssertThrowsError(try run("create", "topic/feature"))
        XCTAssertTrue(try run("branches").contains("* main\n"))
        _ = try run("switch", "topic/feature")
        XCTAssertThrowsError(try run("delete", "topic/feature"))
        try "feature".write(to: file, atomically: true, encoding: .utf8)
        try commit(repo, "feature")
        _ = try run("switch", "main")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "# demo\n")
        XCTAssertThrowsError(try run("delete", "topic/feature"))
        try "dirty".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try run("switch", "topic/feature"))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "dirty")
        XCTAssertTrue(try run("branches").contains("* main\n"))
        try "# demo\n".write(to: file, atomically: true, encoding: .utf8)
        let git = try XCTUnwrap(ProjectLayout.descriptor(for: repo).gitDirURL)
        let lock = git.appendingPathComponent("HEAD.lock")
        try Data().write(to: lock)
        XCTAssertThrowsError(try run("switch", "topic/feature"))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "# demo\n")
        try FileManager.default.removeItem(at: lock)
        _ = try run("switch", "topic/feature")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "feature")
        _ = try run("delete", "main")
        XCTAssertEqual(try run("branches"), "* topic/feature\n")
    }

    func testTrackRemoteWithoutNetwork() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = try await ProjectStore(documents: dir).create("demo").url
        try commit(repo, "initial")
        let git = try XCTUnwrap(ProjectLayout.descriptor(for: repo).gitDirURL)
        let config = git.appendingPathComponent("config")
        var text = try String(contentsOf: config, encoding: .utf8)
        text += "[remote \"origin\"]\n\turl = https://github.com/example/demo.git\n"
        text += "\tfetch = +refs/heads/*:refs/remotes/origin/*\n"
        try text.write(to: config, atomically: true, encoding: .utf8)
        let path = git.appendingPathComponent("refs/remotes/origin/topic")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: git.appendingPathComponent("refs/heads/main"),
                                         to: path.appendingPathComponent("demo"))
        XCTAssertTrue(try GitOperations.run(repo, "branches").contains("  remotes/origin/topic/demo\n"))
        _ = try GitOperations.run(repo, "track", "origin/topic/demo", author: author)
        XCTAssertTrue(try GitOperations.run(repo, "branches").contains("* topic/demo\n"))
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8).contains("refs/heads/topic/demo"))
        XCTAssertThrowsError(try GitOperations.run(repo, "track", "origin/topic/demo", author: author))
    }
}
#endif
