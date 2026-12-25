#if SAUGER_NATIVE_GIT
import XCTest
@testable import SaugerCore

final class RebaseTests: XCTestCase {
    private let author = GitAuthor(name: "Tester", email: "tester@example.invalid")

    private func commit(_ repo: URL, file: String, text: String) throws {
        try text.write(to: repo.appendingPathComponent(file), atomically: true, encoding: .utf8)
        _ = try RepositoryReport.action(repo, "add", file)
        _ = try RepositoryReport.action(repo, "commit", text, author: author)
    }

    private func setupBranches(_ documents: URL) async throws -> URL {
        let repo = try await ProjectStore(documents: documents).create("changes").url
        try commit(repo, file: "README.md", text: "base\n")
        _ = try GitOperations.run(repo, "create", "feature")
        try commit(repo, file: "README.md", text: "upstream\n")
        _ = try GitOperations.run(repo, "switch", "feature")
        return repo
    }

    func testRebasePreservesDirtyWorkAndReplaysLocalCommits() async throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: documents) }
        let repo = try await setupBranches(documents)
        try commit(repo, file: "one", text: "first\n")
        let file = repo.appendingPathComponent("one")
        try "draft\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try GitOperations.run(repo, "rebase", "main", author: author))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "draft\n")
        XCTAssertEqual(try GitOperations.run(repo, "state"), "none")
        try commit(repo, file: "one", text: "second\n")
        _ = try GitOperations.run(repo, "rebase", "refs/heads/main", author: author)
        XCTAssertEqual(try GitOperations.run(repo, "current"), "feature")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "second\n")
        let log = try RepositoryReport.action(repo, "log")
        XCTAssertEqual(log.split(separator: "\n").map { String($0.dropFirst(10)) },
                       ["second", "first", "upstream", "base"])
        XCTAssertThrowsError(try GitOperations.run(repo, "rebase-abort"))
    }

    func testRebaseConflictAbortThenResolveAndContinue() async throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: documents) }
        let repo = try await setupBranches(documents)
        try commit(repo, file: "README.md", text: "feature\n")
        try commit(repo, file: "two", text: "after conflict\n")
        let original = try RepositoryReport.action(repo, "log")
        XCTAssertThrowsError(try GitOperations.run(repo, "rebase", "main", author: author))
        XCTAssertEqual(try GitOperations.run(repo, "state"), "rebase")
        XCTAssertThrowsError(try GitOperations.run(repo, "rebase-continue", author: author))
        _ = try GitOperations.run(repo, "rebase-abort")
        XCTAssertEqual(try RepositoryReport.action(repo, "log"), original)
        XCTAssertEqual(try GitOperations.run(repo, "current"), "feature")
        XCTAssertEqual(try Workspace(repo).read("README.md"), "feature\n")

        XCTAssertThrowsError(try GitOperations.run(repo, "rebase", "main", author: author))
        XCTAssertTrue(try GitOperations.run(repo, "conflicts").contains("README.md"))
        _ = try GitOperations.run(repo, "resolve-theirs", "README.md")
        _ = try GitOperations.run(repo, "rebase-continue", author: author)
        XCTAssertEqual(try GitOperations.run(repo, "state"), "none")
        XCTAssertEqual(try GitOperations.run(repo, "current"), "feature")
        XCTAssertEqual(try Workspace(repo).read("README.md"), "feature\n")
        XCTAssertEqual(try Workspace(repo).read("two"), "after conflict\n")
        XCTAssertTrue(try RepositoryReport.action(repo, "log").contains("upstream"))
    }
}
#endif
