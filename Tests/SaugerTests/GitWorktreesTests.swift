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
            ("worktree_create", ["folder_name": "wt-a", "branch": ""]),
            ("worktree_create", ["folder_name": "wt-a", "branch": "feat/a", "base_branch": ""]),
            ("worktree_create", ["folder_name": "wt-a", "base_commit": "not-a-sha"]),
            ("worktree_create", ["folder_name": "wt-a", "base_branch": "main", "base_commit": self.commit]),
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
                                        branch: branch, detached: false, baseSHA: self.commit, url: sibling)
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
                XCTAssertTrue(item.detail.contains("也不会删除分支"))
                return "ok"
            }, ops: ops
        )
        XCTAssertFalse(removedJSON.contains(store.root.path))
        XCTAssertTrue(removedJSON.contains("branch_retained"))
        XCTAssertEqual(events, ["review-create", "create", "list", "review-list", "list", "review-remove", "list", "remove"])
    }

    func testDetachedWorktreeCreateToolDoesNotRequireBranchAndSupportsLinkedSource() async throws {
        let (store, ws) = try await makeProject("demo")
        let linked = store.root.appendingPathComponent("demo-wt1", isDirectory: true)
        try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: false)
        try "gitdir: /placeholder\n".write(to: linked.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        let linkedWS = try Workspace(linked)
        let secondCommit = String(repeating: "b", count: 40)

        var capturedMain: URL?
        var capturedBranch: String? = "sentinel"
        var capturedBase: String?
        var ops = GitWorktrees.Operations()
        ops.resolveMainRepo = { root in
            XCTAssertEqual(root, linked)
            return ws.root
        }
        ops.worktreeHeadOID = { root in
            XCTAssertEqual(root, linked)
            return secondCommit
        }
        ops.baseOID = { repo, _, base in
            XCTAssertEqual(repo, ws.root)
            XCTAssertEqual(base, secondCommit)
            return secondCommit
        }
        ops.create = { repo, root, folder, branch, base in
            capturedMain = repo
            capturedBranch = branch
            capturedBase = base
            return GitWorktrees.Created(
                name: "sauger-demo-wt2-1234",
                folderName: folder,
                branch: nil,
                detached: true,
                baseSHA: secondCommit,
                url: root.appendingPathComponent(folder, isDirectory: true)
            )
        }

        let createdJSON = try await GitWorktrees.run(
            "worktree_create",
            ["folder_name": "demo-wt2"],
            workspace: linkedWS,
            review: { item in
                XCTAssertTrue(item.detail.contains("分离 HEAD"))
                XCTAssertTrue(item.detail.contains("不创建新分支"))
                XCTAssertTrue(item.detail.contains(secondCommit))
                return "ok"
            },
            ops: ops
        )
        XCTAssertEqual(capturedMain, ws.root)
        XCTAssertNil(capturedBranch)
        XCTAssertEqual(capturedBase, secondCommit)
        XCTAssertTrue(createdJSON.contains("\"detached\":true") || createdJSON.contains("\"detached\" : true"))
        XCTAssertFalse(createdJSON.contains("\"branch\""))
    }

    func testVerifyMetadataAcceptsRelativeAndLibgit2AbsoluteCommondirAndRejectsTampering() throws {
        let store = try ProjectStore(documents: baseDir)
        let mainDir = store.root.appendingPathComponent("alpha", isDirectory: true)
        let commonDir = mainDir.appendingPathComponent(".git", isDirectory: true)
        let adminName = "sauger-wt-aabbcc112233"
        let adminDir = commonDir.appendingPathComponent("worktrees/\(adminName)", isDirectory: true)
        let wtDir = store.root.appendingPathComponent("Proton", isDirectory: true)
        try FileManager.default.createDirectory(at: adminDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wtDir, withIntermediateDirectories: true)
        try "ref: refs/heads/main\n".write(to: commonDir.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)

        let entry = GitWorktrees.Entry(
            name: adminName,
            folderName: "Proton",
            branch: nil,
            detached: true,
            headSHA: commit,
            locked: false,
            valid: true,
            appCreated: true,
            isSiblingProject: true,
            clean: true,
            url: wtDir
        )

        // Format 1: libgit2 1.9.8 writes absolute commondir with trailing slash and trailing slash on gitdir:
        try "gitdir: \(adminDir.path)/\n".write(to: wtDir.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        try "\(commonDir.path)/\n".write(to: adminDir.appendingPathComponent("commondir"), atomically: true, encoding: .utf8)
        try "\(wtDir.appendingPathComponent(".git").path)\n".write(to: adminDir.appendingPathComponent("gitdir"), atomically: true, encoding: .utf8)

        let verifiedAbs = try GitWorktrees.verifyMetadata(wtDir) { repo, root in
            XCTAssertEqual(repo.standardizedFileURL.resolvingSymlinksInPath().path, mainDir.standardizedFileURL.resolvingSymlinksInPath().path)
            XCTAssertEqual(root.standardizedFileURL.resolvingSymlinksInPath().path, store.root.standardizedFileURL.resolvingSymlinksInPath().path)
            return [entry]
        }
        XCTAssertEqual(verifiedAbs.standardizedFileURL.resolvingSymlinksInPath().path, adminDir.standardizedFileURL.resolvingSymlinksInPath().path)

        // Format 2: standard Git relative commondir "../..".
        try "../..\n".write(to: adminDir.appendingPathComponent("commondir"), atomically: true, encoding: .utf8)
        let verifiedRel = try GitWorktrees.verifyMetadata(wtDir) { _, _ in [entry] }
        XCTAssertEqual(verifiedRel.standardizedFileURL.resolvingSymlinksInPath().path, adminDir.standardizedFileURL.resolvingSymlinksInPath().path)

        // Tampered commondir pointing elsewhere must be rejected.
        let otherGit = store.root.appendingPathComponent("other/.git", isDirectory: true)
        try FileManager.default.createDirectory(at: otherGit, withIntermediateDirectories: true)
        try "\(otherGit.path)\n".write(to: adminDir.appendingPathComponent("commondir"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try GitWorktrees.verifyMetadata(wtDir) { _, _ in [entry] })

        // Tampered gitdir traversal must be rejected.
        try "../..\n".write(to: adminDir.appendingPathComponent("commondir"), atomically: true, encoding: .utf8)
        try "gitdir: \(adminDir.path)/../\(adminName)\n".write(to: wtDir.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try GitWorktrees.verifyMetadata(wtDir) { _, _ in [entry] })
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

    func testNativeDetachedWorktreeLeavesBranchesUnchangedAndProtectsUnbranchedCommits() async throws {
        let (store, ws) = try await makeProject("main-app")
        let author = GitAuthor(name: "Tester", email: "test@example.invalid")
        _ = try RepositoryReport.action(ws.root, "add", "README.md")
        _ = try RepositoryReport.action(ws.root, "commit", "initial", author: author)

        let branchesBefore = try GitOperations.run(ws.root, "branches")
        let headSHA = try RepositoryReport.action(ws.root, "head-oid")

        // Create detached worktree with branch == nil.
        let wt1 = try GitWorktrees.create(
            repository: ws.root,
            projectsRoot: store.root,
            folderName: "wt-detached-1",
            branch: nil,
            baseCommit: headSHA
        )
        XCTAssertNil(wt1.branch)
        XCTAssertTrue(wt1.detached)
        XCTAssertEqual(wt1.baseSHA, headSHA)
        XCTAssertEqual(try GitOperations.run(ws.root, "branches"), branchesBefore)

        // Make a detached commit in wt1 and create wt2 directly from wt1's detached HEAD.
        try "detached change\n".write(
            to: wt1.url.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )
        _ = try RepositoryReport.action(wt1.url, "add", "README.md")
        _ = try RepositoryReport.action(wt1.url, "commit", "detached work", author: author)
        let detachedSHA = try RepositoryReport.action(wt1.url, "head-oid")
        XCTAssertNotEqual(detachedSHA, headSHA)
        XCTAssertEqual(try GitOperations.run(ws.root, "branches"), branchesBefore)

        let wt2 = try GitWorktrees.create(
            repository: ws.root,
            projectsRoot: store.root,
            folderName: "wt-detached-2",
            branch: nil,
            baseCommit: detachedSHA
        )
        XCTAssertTrue(wt2.detached)
        XCTAssertEqual(wt2.baseSHA, detachedSHA)
        XCTAssertEqual(try GitOperations.run(ws.root, "branches"), branchesBefore)

        // Removing detached worktree with unbranched commits must be blocked for safety.
        let listed = try GitWorktrees.list(repository: ws.root, projectsRoot: store.root)
        let entry1 = try XCTUnwrap(listed.first { $0.folderName == "wt-detached-1" })
        XCTAssertTrue(entry1.detached)
        XCTAssertNil(entry1.branch)
        XCTAssertFalse(entry1.canSafelyRemove)
        XCTAssertThrowsError(try GitWorktrees.remove(repository: ws.root, projectsRoot: store.root, name: wt1.name))

        // Saving detached commits to a local branch makes cleanup safe again.
        _ = try GitOperations.run(wt1.url, "create", "save-detached")
        let removed2 = try GitWorktrees.remove(repository: ws.root, projectsRoot: store.root, name: wt2.name)
        XCTAssertTrue(removed2.branchRetained)
        let removed1 = try GitWorktrees.remove(repository: ws.root, projectsRoot: store.root, name: wt1.name)
        XCTAssertTrue(removed1.branchRetained)
    }
    #endif
}
