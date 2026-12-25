import XCTest
@testable import SaugerCore

final class GitCommandsTests: XCTestCase {
    func testLocalGitGrammar() throws {
        let examples: [([String], LocalGitCommand)] = [
            (["branch"], .init("branches")),
            (["branch", "feature/ui"], .init("create", "feature/ui")),
            (["branch", "-d", "done"], .init("delete", "done")),
            (["switch", "--track", "origin/new"], .init("track", "origin/new")),
            (["switch", "main"], .init("switch", "main")),
            (["merge", "origin/main"], .init("merge", "origin/main")),
            (["rebase", "--abort"], .init("rebase-abort")),
            (["merge", "--continue"], .init("merge-continue")),
            (["resolve", "--working", "a b"], .init("resolve-working", "a b")),
            (["conflicts"], .init("conflicts")),
            (["stash", "push", "-m", "a b"], .init("stash-save", "a b")),
            (["stash", "apply", "stash@{3}"], .init("stash-apply", "3")),
            (["stash", "pop"], .init("stash-pop", "0")),
            (["stash", "drop", "4"], .init("stash-drop", "4"))
        ]
        for (argv, expected) in examples {
            XCTAssertEqual(try LocalGitCommand.parse(argv), expected)
        }
        for argv in [["branch", "--show-current"], ["commit", "-m", "x"], ["add", "."]] {
            XCTAssertNil(try LocalGitCommand.parse(argv))
        }
    }

    func testRejectUnsafeOrUnsupportedForms() {
        for argv in [["branch", "-D", "main"], ["switch", "--track", "other/branch"],
                     ["merge", "--abort", "x"], ["rebase", "--onto"], ["stash", "drop", "-1"],
                     ["stash", "drop", "stash@{}"], ["resolve", "--ours", "a\nb"],
                     ["stash", "clear"], ["push"], ["pull"], ["clone"], ["fetch"], ["remote"]] {
            XCTAssertThrowsError(try LocalGitCommand.parse(argv), argv.description)
        }
    }

    #if SAUGER_NATIVE_GIT
    func testWriteApprovalAndReadOnlyListing() async throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: documents) }
        let root = try await ProjectStore(documents: documents).create("test").url
        let shell = Shell(root: root, author: GitAuthor(name: "Tester", email: "test@example.invalid"))
        for cmd in ["git add README.md", "git commit -m first"] {
            let result = try await shell.start(cmd, cwd: root, wait: 5000) { _ in true }
            XCTAssertEqual(result.exitCode, 0, result.text)
        }
        let denied = try await shell.start("git branch denied", cwd: root, wait: 5000) { _ in false }
        XCTAssertNotEqual(denied.exitCode, 0)
        for cmd in ["bash -c 'git branch hidden'", "name=hidden; git branch \"$name\"",
                    "git resolve --working ../outside"] {
            let result = try await shell.start(cmd, cwd: root, wait: 5000) { _ in
                XCTFail("Unexpected approval request"); return false
            }
            XCTAssertNotEqual(result.exitCode, 0, result.text)
        }
        let granted = try await shell.start("git branch visible", cwd: root, wait: 5000) {
            $0.hasPrefix("本地 Git 操作") && $0.contains("visible")
        }
        XCTAssertEqual(granted.exitCode, 0, granted.text)
        let list = try await shell.start("git branch -a", cwd: root, wait: 5000)
        XCTAssertEqual(list.exitCode, 0, list.text)
        XCTAssertTrue(list.output.contains("visible"))
        XCTAssertFalse(list.output.contains("denied") || list.output.contains("hidden"))
    }
    #endif
}
