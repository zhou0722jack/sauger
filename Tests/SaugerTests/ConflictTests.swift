#if SAUGER_NATIVE_GIT && os(macOS)
import Foundation
import XCTest
@testable import SaugerCore

final class ConflictTests: XCTestCase {
    private let fm = FileManager.default
    private let author = GitAuthor(name: "Tester", email: "test@example.invalid")
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    @discardableResult
    private func git(_ args: String..., status: Int32 = 0) throws -> String {
        // Generate and independently inspect an unmerged index with macOS Git.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-c", "user.name=Tester", "-c", "user.email=test@example.invalid",
                             "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + args
        process.currentDirectoryURL = root
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, status, output)
        return output
    }

    @discardableResult
    private func resolve(_ operation: String, _ path: String = "") throws -> String {
        try GitOperations.run(root, operation, path, author: author)
    }

    private func prepare(_ files: [String]) throws {
        try fm.createDirectory(at: root.appendingPathComponent("dir"), withIntermediateDirectories: true)
        try git("init", "-b", "main")
        func commit(_ version: String) throws {
            for file in files {
                try (version + "\n").write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
            }
            try git("add", "-A")
            try git("commit", "-m", version)
        }
        try commit("base")
        try git("checkout", "-b", "feature")
        try commit("theirs")
        try git("checkout", "main")
        try commit("ours")
        try git("merge", "feature", status: 1)
    }

    override func tearDownWithError() throws {
        if fm.fileExists(atPath: root.path) { try fm.removeItem(at: root) }
    }

    func testExactPathsAndAllResolutionStrategies() throws {
        let names = ["dir/a[1].txt", "dir/a1.txt", "two words.txt", "delete.txt"]
        try prepare(names)
        let paths = try resolve("conflicts").split(separator: "\n").map(String.init)
        XCTAssertEqual(Set(paths), Set(names))
        try resolve("resolve-ours", names[0])
        XCTAssertEqual(try git("show", ":\(names[0])"), "ours\n")
        XCTAssertTrue(try resolve("conflicts").contains(names[1]))
        try resolve("resolve-theirs", names[1])
        XCTAssertEqual(try git("show", ":\(names[1])"), "theirs\n")
        try "manual\n".write(to: root.appendingPathComponent(names[2]), atomically: true, encoding: .utf8)
        try resolve("resolve-working", names[2])
        XCTAssertEqual(try git("show", ":\(names[2])"), "manual\n")
        try resolve("resolve-delete", names[3])
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(names[3]).path))
        XCTAssertTrue(try resolve("conflicts").isEmpty)
        XCTAssertTrue(try git("ls-files", "-u").isEmpty)
        XCTAssertTrue(try git("diff").isEmpty)
        XCTAssertThrowsError(try resolve("resolve-delete", names[0]))
    }

    func testFailedIndexWriteAndUnsafePathDoNotChangeFiles() throws {
        let name = "dir/file.txt"
        try prepare([name])
        let file = root.appendingPathComponent(name)
        let before = try Data(contentsOf: file)
        let lock = root.appendingPathComponent(".git/index.lock")
        try Data().write(to: lock)
        XCTAssertThrowsError(try resolve("resolve-theirs", name))
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertThrowsError(try resolve("resolve-delete", name))
        XCTAssertEqual(try Data(contentsOf: file), before)
        try fm.removeItem(at: lock)
        for bad in ["../file.txt", ".git/index", "/dir/file.txt", "dir/*.txt", "dir/FILE.txt"] {
            XCTAssertThrowsError(try resolve("resolve-ours", bad))
        }
        let directory = root.appendingPathComponent("dir")
        let other = root.appendingPathComponent("other")
        try fm.moveItem(at: directory, to: other)
        try fm.createSymbolicLink(at: directory, withDestinationURL: other)
        XCTAssertThrowsError(try resolve("resolve-ours", name))
        try fm.removeItem(at: directory)
        try fm.moveItem(at: other, to: directory)
        try fm.moveItem(at: file, to: other)
        try fm.createSymbolicLink(at: file, withDestinationURL: other)
        XCTAssertThrowsError(try resolve("resolve-working", name))
        XCTAssertThrowsError(try resolve("resolve-delete", name))
        XCTAssertEqual(try Data(contentsOf: other), before)
        XCTAssertTrue(try resolve("conflicts").contains(name))
    }
}
#endif
