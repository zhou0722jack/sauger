import Foundation
import XCTest
@testable import SaugerCore

final class GitWorktreesTests: XCTestCase {
    private let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let commit = String(repeating: "a", count: 40)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: baseDir.path) {
            try FileManager.default.removeItem(at: baseDir)
        }
    }

    private func makeProject(_ name: String = "demo") async throws -> (store: ProjectStore, workspace: Workspace) {
        let store = try ProjectStore(documents: baseDir)
        let created = try await store.create(name)
        return (store, try Workspace(created.url))
    }

    func testToolSpecsAndValidationRejectUnsafeArgs() async throws {
        let (_, ws) = try await makeProject()
        let specs = GitWorktrees.specs()
        XCTAssertEqual(specs.count, 3)
        XCTAssertEqual(Set(specs.compactMap { $0["name"] as? String }), GitWorktrees.toolNames)

        var ops = GitWorktrees.Operations()
        ops.list = { _, _ in XCTFail("Unexpected list"); return [] }
        ops.baseOID = { _, _, _ in XCTFail("Unexpected baseOID"); return self.commit }
        ops.create = { _, _, _, _, _ in XCTFail("Unexpected create"); throw Failure("unexpected") }
        ops.remove = { _, _, _ in XCTFail("Unexpected remove"); throw Failure("unexpected") }

        let invalid: [(String, Object)] = [
            ("worktree_create", ["folder_name": "../escape", "branch": "feat/a"]),
            ("worktree_create", ["folder_name": ".hidden", "branch": "feat/a"]),
            ("worktree_create", ["folder_name": "demo", "branch": "feat/a"]),
            ("worktree_create", ["folder_name": "wt-a", "branch": "refs/heads/feat"]),
            ("worktree_create", ["folder_name": "wt-a", "branch": "feat/a", "base_branch": ""]),
            ("worktree_create", ["folder_name": "wt-a", "branch": "feat/a", "path": "/tmp/x"]),
            ("worktree_create", ["folder_name": "wt-a", "branch": "feat/a", "force": true]),
            ("worktree_remove", ["name": "../bad"]),
            ("worktree_remove", ["name": "sauger-wt-1", "force": true]),
            ("worktree_remove", ["name": "sauger-wt-1", "delete_branch": true]),
            ("worktree_list", ["path": "/"])
        ]
        for (tool, args) in invalid {
            do {
                _ = try await GitWorktrees.run(tool, args, workspace: ws, review: { _ in
                    XCTFail("Invalid args should never prompt: \(tool) \(args)")
                    return ""
                }, ops: ops)
                XCTFail("Expected failure for \(tool) \(args)")
            } catch {
                // expected
            }
        }
    }

    func testReviewedCreateAndRemoveHideAbsolutePaths() async throws {
        let (store, ws) = try await makeProject()
        let sibling = store.root.appendingPathComponent("demo-wt", isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
        var events: [String] = []
        let entry = GitWorktrees.Entry(
            name: "sauger-demo-wt-123456789abc",
            folderName: "demo-wt",
            branch: "feat/wt",
            detached: false,
            headSHA: commit,
            locked: false,
            valid: true,
            appCreated: true,
            isSiblingProject: true,
            clean: true,
            url: sibling
        )
        var ops = GitWorktrees.Operations()
        ops.baseOID = { _, _, base in
            XCTAssertNil(base)
            return self.commit
        }
        ops.create = { repo, root, folder, branch, base in
            events.append("create")
            XCTAssertEqual(repo, ws.root)
            XCTAssertEqual(root, store.root)
            XCTAssertEqual(folder, "demo-wt")
            XCTAssertEqual(branch, "feat/wt")
            XCTAssertNil(base)
            return GitWorktrees.Created(name: entry.name, folderName: folder,
                                        branch: branch, baseSHA: self.commit, url: sibling)
        }
        ops.list = { _, _ in
            events.append("list")
            return [entry]
        }
        ops.remove = { _, _, name in
            events.append("remove")
            XCTAssertEqual(name, entry.name)
            return GitWorktrees.Removed(name: name, folderName: "demo-wt", branchRetained: true)
        }

        let createdJSON = try await GitWorktrees.run(
            "worktree_create", ["folder_name": "demo-wt", "branch": "feat/wt"],
            workspace: ws, review: { item in
                events.append("review-create")
                XCTAssertFalse(item.detail.contains(store.root.path))
                XCTAssertTrue(item.detail.contains(self.commit))
                return "ok"
            }, ops: ops
        )
        XCTAssertFalse(createdJSON.contains(store.root.path))
        XCTAssertTrue(createdJSON.contains("\"folder_name\":\"demo-wt\"") || createdJSON.contains("\"folder_name\" : \"demo-wt\""))

        let listJSON = try await GitWorktrees.run(
            "worktree_list", [:], workspace: ws, review: { item in
                events.append("review-list")
                XCTAssertFalse(item.detail.contains(store.root.path))
                return "ok"
            }, ops: ops
        )
        XCTAssertFalse(listJSON.contains(store.root.path))

        let removedJSON = try await GitWorktrees.run(
            "worktree_remove", ["name": entry.name], workspace: ws, review: { item in
                events.append("review-remove")
                XCTAssertFalse(item.detail.contains(store.root.path))
                XCTAssertTrue(item.detail.contains("保留分支"))
                return "ok"
            }, ops: ops
        )
        XCTAssertFalse(removedJSON.contains(store.root.path))
        XCTAssertTrue(removedJSON.contains("branch_retained"))
        XCTAssertEqual(events, ["review-create", "create", "list", "review-list", "list", "review-remove", "list", "remove"])
    }

    func testRemoveRejectsNonAppLockedDirtyOrChangedWorktree() async throws {
        let (store, ws) = try await makeProject()
        let sibling = store.root.appendingPathComponent("demo-wt", isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)

        func makeEntry(appCreated: Bool = true, locked: Bool = false, clean: Bool? = true,
                       isSibling: Bool = true, url: URL? = nil) -> GitWorktrees.Entry {
            GitWorktrees.Entry(
                name: "sauger-demo-wt-123456789abc",
                folderName: isSibling ? "demo-wt" : nil,
                branch: "feat/wt",
                detached: false,
                headSHA: commit,
                locked: locked,
                valid: true,
                appCreated: appCreated,
                isSiblingProject: isSibling,
                clean: clean,
                url: url
            )
        }

        let blocked: [GitWorktrees.Entry] = [
            makeEntry(appCreated: false, url: sibling),
            makeEntry(locked: true, url: sibling),
            makeEntry(clean: false, url: sibling),
            makeEntry(clean: nil, url: sibling),
            makeEntry(isSibling: false, url: nil)
        ]
        for entry in blocked {
            var ops = GitWorktrees.Operations()
            ops.list = { _, _ in [entry] }
            ops.remove = { _, _, _ in XCTFail("Must not remove blocked entry"); throw Failure("bad") }
            do {
                _ = try await GitWorktrees.run("worktree_remove", ["name": entry.name],
                                               workspace: ws, review: { _ in
                    XCTFail("Blocked worktree must fail before review")
                    return "ok"
                }, ops: ops)
                XCTFail("Expected refusal")
            } catch {
                // expected
            }
        }

        let validEntry = makeEntry(url: sibling)
        var changed = false
        var ops = GitWorktrees.Operations()
        ops.list = { _, _ in
            changed ? [makeEntry(clean: false, url: sibling)] : [validEntry]
        }
        ops.remove = { _, _, _ in XCTFail("Must not remove after state changed"); throw Failure("bad") }
        do {
            _ = try await GitWorktrees.run("worktree_remove", ["name": validEntry.name],
                                           workspace: ws, review: { _ in
                changed = true
                return "ok"
            }, ops: ops)
            XCTFail("Expected state-change abort")
        } catch {
            XCTAssertTrue(changed)
            XCTAssertTrue(error.localizedDescription.contains("变化"))
        }
    }

    func testDenialAndBaseChangeAbortCreate() async throws {
        let (store, ws) = try await makeProject()
        let otherSHA = String(repeating: "b", count: 40)
        var moved = false
        var ops = GitWorktrees.Operations()
        ops.baseOID = { _, _, _ in moved ? otherSHA : self.commit }
        ops.create = { _, _, _, _, _ in XCTFail("Must not create"); throw Failure("bad") }

        do {
            _ = try await GitWorktrees.run("worktree_create", ["folder_name": "wt-one", "branch": "feat/one"],
                                           workspace: ws, review: { _ in nil }, ops: ops)
            XCTFail("Expected denial")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("拒绝"))
        }

        do {
            _ = try await GitWorktrees.run("worktree_create", ["folder_name": "wt-one", "branch": "feat/one", "base_branch": "main"],
                                           workspace: ws, review: { _ in
                moved = true
                return "ok"
            }, ops: ops)
            XCTFail("Expected base change abort")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("变化"))
        }
        _ = store
    }

    #if !SAUGER_NATIVE_GIT
    func testStubThrowsWithoutNativeGit() async throws {
        let (store, ws) = try await makeProject()
        XCTAssertThrowsError(try GitWorktrees.list(repository: ws.root, projectsRoot: store.root))
        XCTAssertThrowsError(try GitWorktrees.create(repository: ws.root, projectsRoot: store.root,
                                                     folderName: "wt-one", branch: "feat/one"))
        XCTAssertThrowsError(try GitWorktrees.remove(repository: ws.root, projectsRoot: store.root,
                                                     name: "sauger-wt-123456789abc"))
    }
    #endif

    #if SAUGER_NATIVE_GIT
    func testNativeWorktreeLifecycleAndSafety() async throws {
        let (store, ws) = try await makeProject("main-app")
        let author = GitAuthor(name: "Tester", email: "test@example.invalid")
        _ = try RepositoryReport.action(ws.root, "add", "README.md")
        _ = try RepositoryReport.action(ws.root, "commit", "initial", author: author)

        let headSHA = try RepositoryReport.action(ws.root, "head-oid")
        let created = try GitWorktrees.create(repository: ws.root, projectsRoot: store.root,
                                              folderName: "wt-feature", branch: "feat/worktree")
        XCTAssertEqual(created.baseSHA, headSHA)
        XCTAssertEqual(created.url.lastPathComponent, "wt-feature")
        XCTAssertTrue(try store.projects().contains(where: { $0.id == "wt-feature" && $0.isRepository }))

        // Duplicate folder or branch must fail.
        XCTAssertThrowsError(try GitWorktrees.create(repository: ws.root, projectsRoot: store.root,
                                                     folderName: "wt-feature", branch: "feat/other"))
        XCTAssertThrowsError(try GitWorktrees.create(repository: ws.root, projectsRoot: store.root,
                                                     folderName: "wt-other", branch: "feat/worktree"))

        let entries = try GitWorktrees.list(repository: ws.root, projectsRoot: store.root)
        XCTAssertEqual(entries.count, 1)
        XCTAssertTrue(entries[0].canSafelyRemove)
        XCTAssertEqual(entries[0].branch, "feat/worktree")

        // Untracked file must block safe cleanup.
        let extra = created.url.appendingPathComponent("note.txt")
        try "keep".write(to: extra, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try GitWorktrees.remove(repository: ws.root, projectsRoot: store.root,
                                                     name: created.name))
        try FileManager.default.removeItem(at: extra)

        // Modified tracked file must block safe cleanup.
        let readme = created.url.appendingPathComponent("README.md")
        let original = try String(contentsOf: readme, encoding: .utf8)
        try "modified".write(to: readme, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try GitWorktrees.remove(repository: ws.root, projectsRoot: store.root,
                                                     name: created.name))
        try original.write(to: readme, atomically: true, encoding: .utf8)

        // Clean removal succeeds and retains the branch.
        let removed = try GitWorktrees.remove(repository: ws.root, projectsRoot: store.root, name: created.name)
        XCTAssertTrue(removed.branchRetained)
        XCTAssertFalse(FileManager.default.fileExists(atPath: created.url.path))
        XCTAssertTrue(try GitOperations.run(ws.root, "branches").contains("feat/worktree"))
    }
    #endif
}
