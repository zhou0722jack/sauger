import XCTest
@testable import SaugerCore

final class RemoteTests: XCTestCase {
    func testOnlyGitHubHTTPS() throws {
        XCTAssertEqual(try GitHubProject("octocat/Hello-World").url,
                       "https://github.com/octocat/Hello-World.git")
        XCTAssertEqual(try GitHubProject("https://github.com/octocat/Hello-World.git").slug,
                       "octocat/Hello-World")
        for input in ["http://github.com/org/demo", "https://example.com/org/demo.git",
                      "https://user@github.com/org/demo", "https://github.com/org/demo?q=x",
                      "org/../demo", "org/%2F", "org/..", "org/repo\u{0}x"] {
            XCTAssertThrowsError(try GitHubProject(input))
        }
    }

    #if SAUGER_NATIVE_GIT
    func testOriginAndPreflight() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = try await ProjectStore(documents: dir).create("demo").url
        let git = try XCTUnwrap(ProjectLayout.descriptor(for: root).gitDirURL)
        let config = git.appendingPathComponent("config")
        XCTAssertThrowsError(try GitOperations.remote(root, "origin"))
        _ = try GitOperations.remote(root, "set-origin", repository: "one/test")
        XCTAssertEqual(try GitOperations.remote(root, "origin"), "https://github.com/one/test.git")
        _ = try GitOperations.remote(root, "set-origin", repository: "two/test", token: "fixture-only")
        XCTAssertEqual(try GitOperations.remote(root, "origin"), "https://github.com/two/test.git")
        let text = try String(contentsOf: config, encoding: .utf8)
        XCTAssertTrue(text.contains("+refs/heads/*:refs/remotes/origin/*"))
        XCTAssertFalse(text.contains("fixture-only"))
        XCTAssertThrowsError(try GitOperations.remote(root, "fetch", repository: "one/test"))
        XCTAssertThrowsError(try GitOperations.remote(root, "clone", repository: "two/test"))
        XCTAssertThrowsError(try GitOperations.remote(root, "pull", repository: "two/test", branch: "other"))
        _ = try RepositoryReport.action(root, "add", "README.md")
        _ = try RepositoryReport.action(root, "commit", "first", author: GitAuthor(name: "Tester", email: "test@example.org"))
        XCTAssertThrowsError(try GitOperations.remote(root, "push", repository: "two/test", branch: "main"))
        try text.replacingOccurrences(of: "https://github.com", with: "https://user:fixture-only@github.com")
            .write(to: config, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try GitOperations.remote(root, "origin")) {
            XCTAssertFalse($0.localizedDescription.contains("fixture-only"))
        }
    }

    func testPublicGitHubCloneFetchAndPull() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SAUGER_GIT_LIVE"] == "1")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let slug = "octocat/Hello-World"
        _ = try GitOperations.remote(root, "clone", repository: slug)
        XCTAssertEqual(try GitOperations.remote(root, "origin"), "https://github.com/\(slug).git")
        let branch = try GitOperations.run(root, "current")
        XCTAssertFalse(branch.isEmpty)
        _ = try GitOperations.remote(root, "pull", repository: slug, branch: branch)
        XCTAssertTrue(try GitOperations.run(root, "branches").contains("origin/\(branch)"))
        XCTAssertThrowsError(try GitOperations.remote(root, "fetch", repository: slug,
                                                      branch: UUID().uuidString))
    }
    #endif
}
