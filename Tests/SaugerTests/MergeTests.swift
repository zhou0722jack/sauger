#if SAUGER_NATIVE_GIT
import XCTest
@testable import SaugerCore

final class MergeTests: XCTestCase {
    private let author = GitAuthor(name: "Tester", email: "test@example.invalid")

    private func commit(_ root: URL, _ file: String, _ text: String) throws {
        try text.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        _ = try RepositoryReport.action(root, "add", file)
        _ = try RepositoryReport.action(root, "commit", text, author: author)
    }

    private func remoteTip(in git: URL, from branch: String) throws {
        let refs = git.appendingPathComponent("refs")
        let origin = refs.appendingPathComponent("remotes/origin")
        try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: refs.appendingPathComponent("heads/" + branch),
                                         to: origin.appendingPathComponent("main"))
    }

    func testFastForwardUnbornProtectsUntrackedFile() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let repo = try await ProjectStore(documents: dir).create("first").url
        try commit(repo, "README.md", "remote")
        let git = try XCTUnwrap(ProjectLayout.descriptor(for: repo).gitDirURL)
        try remoteTip(in: git, from: "main")
        try fm.removeItem(at: git.appendingPathComponent("refs/heads/main"))
        try fm.removeItem(at: git.appendingPathComponent("index"))
        let readme = repo.appendingPathComponent("README.md")
        try "keep".write(to: readme, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try GitOperations.run(repo, "ff-only", "origin/main"))
        XCTAssertEqual(try String(contentsOf: readme, encoding: .utf8), "keep")
        try fm.removeItem(at: readme)
        _ = try GitOperations.run(repo, "ff-only", "origin/main")
        XCTAssertEqual(try String(contentsOf: readme, encoding: .utf8), "remote")
        XCTAssertEqual(try GitOperations.run(repo, "current"), "main")
        XCTAssertTrue(try RepositoryReport.action(repo, "log").contains("remote"))
    }

    func testDivergenceAndCleanMerge() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let repo = try await ProjectStore(documents: dir).create("merge").url
        try commit(repo, "README.md", "base")
        _ = try GitOperations.run(repo, "create", "side")
        _ = try GitOperations.run(repo, "switch", "side")
        try commit(repo, "incoming", "from-side")
        let git = try XCTUnwrap(ProjectLayout.descriptor(for: repo).gitDirURL)
        try remoteTip(in: git, from: "side")
        _ = try GitOperations.run(repo, "switch", "main")
        try commit(repo, "local", "from-main")
        XCTAssertThrowsError(try GitOperations.run(repo, "ff-only", "origin/main"))
        XCTAssertThrowsError(try GitOperations.run(repo, "merge", "side"))
        XCTAssertFalse(fm.fileExists(atPath: repo.appendingPathComponent("incoming").path))
        _ = try GitOperations.run(repo, "merge", "side", author: author)
        let history = try RepositoryReport.action(repo, "log")
        XCTAssertTrue(history.contains("from-side") && history.contains("from-main"))
        XCTAssertEqual(try GitOperations.run(repo, "state"), "none")
        _ = try GitOperations.run(repo, "merge", "side")
        XCTAssertEqual(try RepositoryReport.action(repo, "log"), history)
    }

    func testConflictedMergeAbortAndContinue() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let repo = try await ProjectStore(documents: dir).create("conflict").url
        let file = "README.md"
        let path = repo.appendingPathComponent(file)
        try commit(repo, file, "base")
        _ = try GitOperations.run(repo, "create", "side")
        _ = try GitOperations.run(repo, "switch", "side")
        try commit(repo, file, "incoming")
        _ = try GitOperations.run(repo, "switch", "main")
        try commit(repo, file, "current")
        try "draft".write(to: path, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try GitOperations.run(repo, "merge", "side", author: author))
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "draft")
        try "current".write(to: path, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try GitOperations.run(repo, "merge", "side", author: author))
        XCTAssertEqual(try GitOperations.run(repo, "state"), "merge")
        XCTAssertThrowsError(try GitOperations.run(repo, "merge-continue", author: author))
        _ = try GitOperations.run(repo, "merge-abort")
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "current")
        XCTAssertEqual(try GitOperations.run(repo, "state"), "none")
        XCTAssertThrowsError(try GitOperations.run(repo, "merge", "side", author: author))
        _ = try GitOperations.run(repo, "resolve-theirs", file)
        _ = try GitOperations.run(repo, "merge-continue", author: author)
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "incoming")
        XCTAssertEqual(try GitOperations.run(repo, "state"), "none")
    }
}
#endif
