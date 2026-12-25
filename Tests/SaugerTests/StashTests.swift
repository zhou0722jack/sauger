#if SAUGER_NATIVE_GIT
import XCTest
@testable import SaugerCore

final class StashTests: XCTestCase {
    private let author = GitAuthor(name:"Tester", email:"test@example.invalid")

    private func repository() async throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at:dir) }
        let root = try await ProjectStore(documents:dir).create("demo").url
        _ = try RepositoryReport.action(root, "add", "README.md")
        _ = try RepositoryReport.action(root, "commit", "initial", author:author)
        return root
    }

    private func stash(_ root: URL, _ operation: String, _ arg: String = "") throws -> String {
        try GitOperations.run(root, "stash-" + operation, arg, author:author)
    }

    func testSaveListApplyPopAndDrop() async throws {
        let root = try await repository()
        let tracked = root.appendingPathComponent("README.md")
        let new = root.appendingPathComponent("new.txt")
        XCTAssertEqual(try stash(root, "list"), "")
        XCTAssertThrowsError(try stash(root, "save"))
        try "first edit".write(to:tracked, atomically:true, encoding:.utf8)
        try "untracked".write(to:new, atomically:true, encoding:.utf8)
        _ = try stash(root, "save", "第一份")
        XCTAssertEqual(try String(contentsOf:tracked, encoding:.utf8), "# demo\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath:new.path))
        try "second edit".write(to:tracked, atomically:true, encoding:.utf8)
        _ = try stash(root, "save", "第二份")
        let entries = try stash(root, "list")
        let rows = entries.split(separator:"\n")
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.first?.hasPrefix("stash@{0}: ") == true)
        XCTAssertTrue(rows.first?.contains("第二份") == true)
        XCTAssertTrue(rows.last?.contains("第一份") == true)
        for invalid in ["", "-1", "0?", " 0", "18446744073709551616", "2"] {
            XCTAssertThrowsError(try stash(root, "drop", invalid))
        }
        XCTAssertEqual(try stash(root, "list"), entries)
        _ = try stash(root, "apply", "1")
        XCTAssertEqual(try stash(root, "list"), entries)
        XCTAssertEqual(try String(contentsOf:tracked, encoding:.utf8), "first edit")
        XCTAssertEqual(try String(contentsOf:new, encoding:.utf8), "untracked")
        _ = try stash(root, "drop", "1")
        try "# demo\n".write(to:tracked, atomically:true, encoding:.utf8)
        _ = try stash(root, "pop", "0")
        XCTAssertEqual(try String(contentsOf:tracked, encoding:.utf8), "second edit")
        XCTAssertEqual(try stash(root, "list"), "")
    }

    func testConflictingPopKeepsStash() async throws {
        let root = try await repository()
        let file = root.appendingPathComponent("README.md")
        try "from stash\n".write(to:file, atomically:true, encoding:.utf8)
        _ = try stash(root, "save", "keep")
        try "from commit\n".write(to:file, atomically:true, encoding:.utf8)
        _ = try RepositoryReport.action(root, "add", "README.md")
        _ = try RepositoryReport.action(root, "commit", "diverged", author:author)
        XCTAssertThrowsError(try stash(root, "pop", "0"))
        XCTAssertTrue(try stash(root, "list").contains("keep"))
    }

    func testUntrackedFileNowTrackedCannotBeOverwritten() async throws {
        let root = try await repository()
        let file = root.appendingPathComponent("new.txt")
        try "saved".write(to:file, atomically:true, encoding:.utf8)
        _ = try stash(root, "save", "keep")
        try "other".write(to:file, atomically:true, encoding:.utf8)
        _ = try RepositoryReport.action(root, "add", "new.txt")
        _ = try RepositoryReport.action(root, "commit", "added file", author:author)
        XCTAssertThrowsError(try stash(root, "pop", "0"))
        XCTAssertTrue(try stash(root, "list").contains("keep"))
        XCTAssertEqual(try String(contentsOf:file, encoding:.utf8), "other")
    }
}
#endif
