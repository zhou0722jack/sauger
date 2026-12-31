import Foundation
import XCTest
@testable import SaugerCore

final class SidebarWorkspaceTests: XCTestCase {
    private var baseDir: URL!
    private var defaultsSuite: String!
    private var prefs: UserDefaults!
    private let shaA = String(repeating: "a", count: 40)
    private let shaB = String(repeating: "b", count: 40)

    override func setUpWithError() throws {
        baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("SidebarTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        defaultsSuite = "SidebarWorkspaceTests." + UUID().uuidString
        prefs = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
    }

    override func tearDownWithError() throws {
        if let baseDir, FileManager.default.fileExists(atPath: baseDir.path) {
            try? FileManager.default.removeItem(at: baseDir)
        }
        if let defaultsSuite {
            prefs?.removePersistentDomain(forName: defaultsSuite)
        }
    }

    private func makeGitDir(_ store: ProjectStore, name: String, branch: String = "main") throws -> ProjectStore.Project {
        let dir = store.root.appendingPathComponent(name, isDirectory: true)
        let git = dir.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try "ref: refs/heads/\(branch)\n".write(
            to: git.appendingPathComponent("HEAD"),
            atomically: true,
            encoding: .utf8
        )
        return ProjectStore.Project(url: dir, isRepository: true)
    }

    private func makeLinkedWorktreeStub(
        _ store: ProjectStore,
        main: ProjectStore.Project,
        folderName: String,
        adminName: String
    ) throws -> (project: ProjectStore.Project, adminDir: URL) {
        let dir = store.root.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let adminDir = main.url
            .appendingPathComponent(".git", isDirectory: true)
            .appendingPathComponent("worktrees", isDirectory: true)
            .appendingPathComponent(adminName, isDirectory: true)
        try FileManager.default.createDirectory(at: adminDir, withIntermediateDirectories: true)
        let gitFile = dir.appendingPathComponent(".git")
        try "gitdir: \(adminDir.path)\n".write(to: gitFile, atomically: true, encoding: .utf8)
        return (ProjectStore.Project(url: dir, isRepository: true), adminDir)
    }

    private func makePlainFolder(_ store: ProjectStore, name: String) throws -> ProjectStore.Project {
        let dir = store.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return ProjectStore.Project(url: dir, isRepository: false)
    }

    // MARK: - 1. Trusted Grouping & Anomaly Protection

    func testTrustedGroupingNestsVerifiedWorktreesWithoutTopLevelDuplication() throws {
        let store = try ProjectStore(documents: baseDir)
        let agent = try makeGitDir(store, name: "agent", branch: "main")
        let (sauger, saugerAdmin) = try makeLinkedWorktreeStub(
            store, main: agent, folderName: "sauger", adminName: "sauger-wt-1"
        )
        let (featUI, featAdmin) = try makeLinkedWorktreeStub(
            store, main: agent, folderName: "feat-ui", adminName: "sauger-wt-2"
        )
        _ = try makePlainFolder(store, name: "notes")
        let projects = try store.projects()
        XCTAssertEqual(Set(projects.map(\.id)), Set(["agent", "sauger", "feat-ui", "notes"]))

        let probe = ProjectWorktreeGrouper.Probe(
            listWorktrees: { repo, _ in
                guard repo.lastPathComponent == "agent" else { return [] }
                return [
                    GitWorktrees.Entry(
                        name: "sauger-wt-1", folderName: "sauger", branch: "feat/sauger",
                        detached: false, headSHA: self.shaA, locked: false, valid: true,
                        appCreated: true, isSiblingProject: true, clean: true, url: sauger.url
                    ),
                    GitWorktrees.Entry(
                        name: "sauger-wt-2", folderName: "feat-ui", branch: "feat/ui",
                        detached: false, headSHA: self.shaB, locked: false, valid: true,
                        appCreated: true, isSiblingProject: true, clean: true, url: featUI.url
                    )
                ]
            },
            validateMetadata: { url in
                if url.lastPathComponent == "sauger" { return saugerAdmin }
                if url.lastPathComponent == "feat-ui" { return featAdmin }
                throw Failure("unexpected")
            },
            readBranch: { url in
                if url.lastPathComponent == "agent" { return ("main", false) }
                return (nil, false)
            }
        )

        let groups = ProjectWorktreeGrouper.group(projects: projects, projectsRoot: store.root, probe: probe)

        // Linked worktrees must NOT be duplicated as top-level projects.
        XCTAssertEqual(groups.map(\.id), ["agent", "notes"])

        let agentGroup = try XCTUnwrap(groups.first { $0.id == "agent" })
        XCTAssertEqual(agentGroup.worktrees.map(\.folderID), ["agent", "feat-ui", "sauger"])
        XCTAssertEqual(agentGroup.mainWorktree.displayName, "main")
        XCTAssertEqual(agentGroup.mainWorktree.actualBranch, "main")
        XCTAssertTrue(agentGroup.mainWorktree.isMain)
        XCTAssertEqual(agentGroup.worktree(folderID: "sauger")?.displayName, "sauger")
        XCTAssertEqual(agentGroup.worktree(folderID: "sauger")?.actualBranch, "feat/sauger")
        XCTAssertEqual(agentGroup.worktree(folderID: "sauger")?.isMain, false)

        let notesGroup = try XCTUnwrap(groups.first { $0.id == "notes" })
        XCTAssertEqual(notesGroup.worktrees.count, 1)
        XCTAssertEqual(notesGroup.mainWorktree.displayName, "本地目录")
        XCTAssertFalse(notesGroup.mainWorktree.isRepository)
    }

    func testUntrustedMetadataAndListFailureKeepAllOriginalFoldersAccessible() throws {
        let store = try ProjectStore(documents: baseDir)
        let mainA = try makeGitDir(store, name: "alpha")
        let mainB = try makeGitDir(store, name: "beta")
        let (untrusted, _) = try makeLinkedWorktreeStub(
            store, main: mainA, folderName: "foreign-wt", adminName: "foreign-admin"
        )
        let (spoofedOwner, betaAdmin) = try makeLinkedWorktreeStub(
            store, main: mainB, folderName: "spoofed-wt", adminName: "beta-admin"
        )
        let projects = try store.projects()

        // Case 1: list throws -> every directory remains accessible at top level.
        let failingProbe = ProjectWorktreeGrouper.Probe(
            listWorktrees: { _, _ in throw Failure("libgit2 error") },
            validateMetadata: { _ in throw Failure("metadata error") },
            readBranch: { _ in ("main", false) }
        )
        let fallbackGroups = ProjectWorktreeGrouper.group(
            projects: projects, projectsRoot: store.root, probe: failingProbe
        )
        XCTAssertEqual(Set(fallbackGroups.map(\.id)), Set(["alpha", "beta", "foreign-wt", "spoofed-wt"]))

        // Case 2: untrusted appCreated=false or metadata pointing to a different main repo -> not grouped.
        let strictProbe = ProjectWorktreeGrouper.Probe(
            listWorktrees: { repo, _ in
                guard repo.lastPathComponent == "alpha" else { return [] }
                return [
                    GitWorktrees.Entry(
                        name: "foreign-admin", folderName: "foreign-wt", branch: "x",
                        detached: false, headSHA: self.shaA, locked: false, valid: true,
                        appCreated: false, isSiblingProject: true, clean: true, url: untrusted.url
                    ),
                    GitWorktrees.Entry(
                        name: "beta-admin", folderName: "spoofed-wt", branch: "y",
                        detached: false, headSHA: self.shaB, locked: false, valid: true,
                        appCreated: true, isSiblingProject: true, clean: true, url: spoofedOwner.url
                    )
                ]
            },
            validateMetadata: { url in
                if url.lastPathComponent == "spoofed-wt" { return betaAdmin }
                throw Failure("rejected")
            },
            readBranch: { _ in ("main", false) }
        )
        let strictGroups = ProjectWorktreeGrouper.group(
            projects: projects, projectsRoot: store.root, probe: strictProbe
        )
        XCTAssertEqual(Set(strictGroups.map(\.id)), Set(["alpha", "beta", "foreign-wt", "spoofed-wt"]))
    }

    func testGroupingWithRealVerifyMetadataAndLibgit2AbsoluteCommondirAndColdRestartProvisionalCache() throws {
        let store = try ProjectStore(documents: baseDir)
        let main = try makeGitDir(store, name: "1", branch: "main")
        let independent = try makeGitDir(store, name: "standalone", branch: "main")
        let (proton, protonAdmin) = try makeLinkedWorktreeStub(
            store, main: main, folderName: "Proton", adminName: "sauger-proton-a1b2c3d4e5f6"
        )
        // Simulate libgit2 1.9.8 metadata format on iOS (absolute commondir with trailing slash + trailing slash in .git).
        let commonDir = main.url.appendingPathComponent(".git", isDirectory: true)
        try "gitdir: \(protonAdmin.path)/\n".write(
            to: proton.url.appendingPathComponent(".git"), atomically: true, encoding: .utf8
        )
        try "\(commonDir.path)/\n".write(
            to: protonAdmin.appendingPathComponent("commondir"), atomically: true, encoding: .utf8
        )
        try "\(proton.url.appendingPathComponent(".git").path)\n".write(
            to: protonAdmin.appendingPathComponent("gitdir"), atomically: true, encoding: .utf8
        )

        let projects = try store.projects()
        let entry = GitWorktrees.Entry(
            name: "sauger-proton-a1b2c3d4e5f6", folderName: "Proton", branch: nil,
            detached: true, headSHA: shaA, locked: false, valid: true,
            appCreated: true, isSiblingProject: true, clean: true, url: proton.url
        )
        let listFn: @Sendable (URL, URL) throws -> [GitWorktrees.Entry] = { repo, _ in
            repo.lastPathComponent == "1" ? [entry] : []
        }
        let probe = ProjectWorktreeGrouper.Probe(
            listWorktrees: listFn,
            validateMetadata: { url in try GitWorktrees.verifyMetadata(url, listWorktrees: listFn) },
            readBranch: { url in
                url.lastPathComponent == "Proton" ? (nil, true) : ("main", false)
            }
        )

        let groups = ProjectWorktreeGrouper.group(projects: projects, projectsRoot: store.root, probe: probe)
        XCTAssertEqual(groups.map(\.id), ["1", "standalone"])
        let group1 = try XCTUnwrap(groups.first { $0.id == "1" })
        XCTAssertEqual(group1.worktrees.map(\.folderID), ["1", "Proton"])
        XCTAssertTrue(group1.worktree(folderID: "Proton")?.detached == true)
        XCTAssertNil(group1.worktree(folderID: "Proton")?.actualBranch)

        // Cold restart provisional grouping uses cached parent ONLY for linked `.git` files,
        // and NEVER merges an independent `.git` directory even if stale cache points to another project.
        WorkspaceModelDefaults.updateParentCache(from: groups, defaults: prefs)
        WorkspaceModelDefaults.setCachedParentProject("1", for: independent.id, defaults: prefs)
        let cached = WorkspaceModelDefaults.allCachedParentProjects(defaults: prefs)
        let coldProvisional = ProjectWorktreeGrouper.provisionalGroups(
            projects: projects, previous: [], branches: ["1": "main", "standalone": "main"], cachedParents: cached
        )
        XCTAssertEqual(coldProvisional.map(\.id), ["1", "standalone"])
        XCTAssertEqual(coldProvisional.first { $0.id == "1" }?.worktrees.map(\.folderID), ["1", "Proton"])
    }

    // MARK: - 2. Project Creation & Initial README Commit Safety

    func testProjectCreationUnbornVsValidatedInitialReadmeCommit() async throws {
        let store = try ProjectStore(documents: baseDir)

        // Missing Git identity -> unborn main repo with visible git/main/Builds/IPA container layout.
        let unborn = try await store.createProject("agent", initialCommitAuthor: nil)
        XCTAssertFalse(unborn.initialCommitCreated)
        XCTAssertEqual(unborn.id, "agent")
        XCTAssertTrue(unborn.report.contains("main"))
        XCTAssertTrue(unborn.report.contains("尚无提交"))
        XCTAssertEqual(
            try String(contentsOf: unborn.containerURL.appendingPathComponent("git/HEAD"), encoding: .utf8),
            "ref: refs/heads/main\n"
        )
        XCTAssertEqual(
            try String(contentsOf: unborn.url.appendingPathComponent(".git"), encoding: .utf8),
            "gitdir: ../git\n"
        )
        XCTAssertEqual(
            try String(contentsOf: unborn.url.appendingPathComponent("README.md"), encoding: .utf8),
            "# agent\n"
        )

        // Invalid author must fail cleanly without leaving partial project folder.
        for badAuthor in [
            GitAuthor(name: "", email: "a@b.com"),
            GitAuthor(name: "Alice", email: "invalid-email"),
            GitAuthor(name: "Alice\nBad", email: "a@b.com")
        ] {
            do {
                _ = try await store.createProject("bad-author-proj", initialCommitAuthor: badAuthor)
                XCTFail("Invalid Git author must be rejected")
            } catch {
                XCTAssertTrue(error is Failure)
            }
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: store.root.appendingPathComponent("bad-author-proj").path
            ))
        }

        // Valid author commits ONLY the freshly generated README inside isolated scratch dir.
        var committedFiles: [String] = []
        var capturedAuthor: GitAuthor?
        let committed = try await store.createProject(
            "ready-repo",
            initialCommitAuthor: GitAuthor(name: "  Ada Lovelace ", email: " ada@example.invalid "),
            commitReadme: { dir, author in
                committedFiles = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
                capturedAuthor = author
            }
        )
        XCTAssertTrue(committed.initialCommitCreated)
        XCTAssertEqual(committedFiles, [".git", "README.md"])
        XCTAssertEqual(capturedAuthor, GitAuthor(name: "Ada Lovelace", email: "ada@example.invalid"))
        XCTAssertTrue(committed.report.contains("首次提交"))
        XCTAssertEqual(
            try String(contentsOf: committed.containerURL.appendingPathComponent("git/HEAD"), encoding: .utf8),
            "ref: refs/heads/main\n"
        )
        // Must never create a separate master branch or folder.
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: store.root.appendingPathComponent("master").path
        ))
    }

    #if SAUGER_NATIVE_GIT
    func testNativeInitialCommitEnablesImmediateWorktreeCreation() async throws {
        let store = try ProjectStore(documents: baseDir)
        let author = GitAuthor(name: "Tester", email: "tester@example.invalid")
        let result = try await store.createProject("agent", initialCommitAuthor: author)
        XCTAssertTrue(result.initialCommitCreated)
        let created = try GitWorktrees.create(
            repository: result.url,
            projectsRoot: store.root,
            folderName: "sauger",
            branch: "sauger",
            baseBranch: "main"
        )
        XCTAssertEqual(created.folderName, "sauger")
        XCTAssertEqual(created.branch, "sauger")
    }
    #endif

    // MARK: - 3. Source Worktree Resolution, Branch Origin & Error Handling

    func testSourceWorktreeResolutionForActiveAndInactiveProjects() throws {
        let store = try ProjectStore(documents: baseDir)
        let mainNode = SidebarWorktreeNode(
            folderID: "agent", url: store.root.appendingPathComponent("agent"),
            projectID: "agent", isMain: true, isRepository: true,
            actualBranch: "main", detached: false, adminName: nil
        )
        let saugerNode = SidebarWorktreeNode(
            folderID: "sauger", url: store.root.appendingPathComponent("sauger"),
            projectID: "agent", isMain: false, isRepository: true,
            actualBranch: "feat/sauger", detached: false, adminName: "sauger-wt-1"
        )
        let group = SidebarProjectGroup(
            id: "agent",
            mainProject: ProjectStore.Project(url: mainNode.url, isRepository: true),
            worktrees: [mainNode, saugerNode]
        )

        // Active project uses currently active worktree (even when it is a linked worktree).
        XCTAssertEqual(
            ProjectWorktreeSelection.sourceWorktree(
                for: group, activeFolderID: "sauger", lastSelectedWorktreeByProject: ["agent": "agent"]
            ).folderID,
            "sauger"
        )

        // Inactive project uses its last selected worktree.
        XCTAssertEqual(
            ProjectWorktreeSelection.sourceWorktree(
                for: group, activeFolderID: "other-proj", lastSelectedWorktreeByProject: ["agent": "sauger"]
            ).folderID,
            "sauger"
        )

        // Inactive project with missing/stale remembered worktree falls back to main worktree.
        XCTAssertEqual(
            ProjectWorktreeSelection.sourceWorktree(
                for: group, activeFolderID: "other-proj", lastSelectedWorktreeByProject: ["agent": "deleted-wt"]
            ).folderID,
            "agent"
        )
    }

    func testWorktreeCreateUsesSelectedWorktreesActualBranchNotMainHEAD() throws {
        let store = try ProjectStore(documents: baseDir)
        let agent = try makeGitDir(store, name: "agent", branch: "main")
        let (sauger, _) = try makeLinkedWorktreeStub(
            store, main: agent, folderName: "sauger", adminName: "sauger-wt-1"
        )

        let mainNode = SidebarWorktreeNode(
            folderID: "agent", url: agent.url, projectID: "agent",
            isMain: true, isRepository: true, actualBranch: "main", detached: false, adminName: nil
        )
        let saugerNode = SidebarWorktreeNode(
            folderID: "sauger", url: sauger.url, projectID: "agent",
            isMain: false, isRepository: true, actualBranch: "feat/sauger", detached: false, adminName: "sauger-wt-1"
        )
        let group = SidebarProjectGroup(id: "agent", mainProject: agent, worktrees: [mainNode, saugerNode])

        final class CaptureBox: @unchecked Sendable {
            var repo: URL?
            var root: URL?
            var folder: String?
            var branch: String? = "sentinel"
            var baseSpec: String?
        }
        let captured = CaptureBox()

        let ops = WorktreeWorkflow.Operations(
            repoState: { _ in "none" },
            headOID: { url in
                url.lastPathComponent == "sauger" ? self.shaB : self.shaA
            },
            currentBranch: { url in
                url.lastPathComponent == "sauger" ? "feat/sauger" : "main"
            },
            localBranches: { _ in ["main", "feat/sauger"] },
            hasUncommittedChanges: { _ in true },
            baseOID: { _, _, base in
                XCTAssertEqual(base, self.shaB)
                return self.shaB
            },
            createWorktree: { repo, root, folder, branch, base in
                captured.repo = repo
                captured.root = root
                captured.folder = folder
                captured.branch = branch
                captured.baseSpec = base
                return GitWorktrees.Created(
                    name: "sauger-next-1234",
                    folderName: folder,
                    branch: branch,
                    detached: branch == nil,
                    baseSHA: self.shaB,
                    url: root.appendingPathComponent(folder, isDirectory: true)
                )
            },
            existingFolderNames: { _ in Set(["agent", "sauger"]) }
        )

        let inspection = WorktreeWorkflow.inspect(group: group, source: saugerNode, projectsRoot: store.root, ops: ops)
        XCTAssertEqual(
            inspection.readiness,
            .ready(branch: "feat/sauger", headSHA: shaB, detached: false, hasUncommittedChanges: true)
        )

        let created = try WorktreeWorkflow.create(
            group: group,
            source: saugerNode,
            projectsRoot: store.root,
            folderInput: "sauger-next",
            ops: ops
        )
        XCTAssertEqual(captured.repo, agent.url)
        XCTAssertEqual(captured.root, store.root)
        XCTAssertEqual(captured.folder, "sauger-next")
        // Default creation MUST NOT create a new branch (detached HEAD at selected worktree's exact HEAD commit).
        XCTAssertNil(captured.branch)
        XCTAssertEqual(captured.baseSpec, shaB)
        XCTAssertTrue(created.detached)
        XCTAssertNil(created.branch)
        XCTAssertEqual(created.baseSHA, shaB)
    }

    func testWorktreeCreateFromDetachedSourceWorktreeSucceedsWithoutCreatingBranch() throws {
        let store = try ProjectStore(documents: baseDir)
        let agent = try makeGitDir(store, name: "agent", branch: "main")
        let (detachedWT, _) = try makeLinkedWorktreeStub(
            store, main: agent, folderName: "wt-detached", adminName: "sauger-wt-det"
        )
        let mainNode = SidebarWorktreeNode(
            folderID: "agent", url: agent.url, projectID: "agent",
            isMain: true, isRepository: true, actualBranch: "main", detached: false, adminName: nil
        )
        let detachedNode = SidebarWorktreeNode(
            folderID: "wt-detached", url: detachedWT.url, projectID: "agent",
            isMain: false, isRepository: true, actualBranch: nil, detached: true, adminName: "sauger-wt-det"
        )
        let group = SidebarProjectGroup(id: "agent", mainProject: agent, worktrees: [mainNode, detachedNode])

        final class CaptureBox: @unchecked Sendable {
            var branch: String? = "sentinel"
            var baseSpec: String?
            var folder: String?
        }
        let captured = CaptureBox()

        let ops = WorktreeWorkflow.Operations(
            repoState: { _ in "none" },
            headOID: { url in url.lastPathComponent == "wt-detached" ? self.shaB : self.shaA },
            currentBranch: { _ in throw Failure("请先切换到本地分支") },
            localBranches: { _ in ["main"] },
            hasUncommittedChanges: { _ in false },
            baseOID: { _, _, spec in
                XCTAssertEqual(spec, self.shaB)
                return self.shaB
            },
            createWorktree: { _, root, folder, branch, baseSpec in
                captured.folder = folder
                captured.branch = branch
                captured.baseSpec = baseSpec
                return GitWorktrees.Created(
                    name: "sauger-wt-chain-1234",
                    folderName: folder,
                    branch: nil,
                    detached: true,
                    baseSHA: self.shaB,
                    url: root.appendingPathComponent(folder, isDirectory: true)
                )
            },
            existingFolderNames: { _ in Set(["agent", "wt-detached"]) }
        )

        let inspection = WorktreeWorkflow.inspect(group: group, source: detachedNode, projectsRoot: store.root, ops: ops)
        XCTAssertEqual(
            inspection.readiness,
            .ready(branch: nil, headSHA: shaB, detached: true, hasUncommittedChanges: false)
        )
        XCTAssertTrue(inspection.readiness.canCreate)

        let created = try WorktreeWorkflow.create(
            group: group,
            source: detachedNode,
            projectsRoot: store.root,
            folderInput: "",
            ops: ops
        )
        XCTAssertEqual(captured.folder, "agent-wt-1")
        XCTAssertNil(captured.branch)
        XCTAssertEqual(captured.baseSpec, shaB)
        XCTAssertTrue(created.detached)
        XCTAssertNil(created.branch)
    }

    func testWorktreeInspectionRejectsNonGitEmptyAndBusyRepos() throws {
        let store = try ProjectStore(documents: baseDir)
        let plain = try makePlainFolder(store, name: "plain")
        let plainNode = SidebarWorktreeNode(
            folderID: "plain", url: plain.url, projectID: "plain",
            isMain: true, isRepository: false, actualBranch: nil, detached: false, adminName: nil
        )
        let plainGroup = SidebarProjectGroup(id: "plain", mainProject: plain, worktrees: [plainNode])

        let baseOps = WorktreeWorkflow.Operations(
            repoState: { _ in "none" },
            headOID: { _ in self.shaA },
            currentBranch: { _ in "main" },
            localBranches: { _ in ["main"] },
            hasUncommittedChanges: { _ in false },
            baseOID: { _, _, _ in self.shaA },
            createWorktree: { _, _, _, _, _ in XCTFail("Must not create"); throw Failure("bad") },
            existingFolderNames: { _ in Set(["plain"]) }
        )

        let nonGit = WorktreeWorkflow.inspect(group: plainGroup, source: plainNode, projectsRoot: store.root, ops: baseOps)
        XCTAssertEqual(nonGit.readiness, .notGitRepository)
        XCTAssertTrue(nonGit.readiness.issueMessage?.contains("不是 Git 仓库") == true)

        let repo = try makeGitDir(store, name: "repo")
        let repoNode = SidebarWorktreeNode(
            folderID: "repo", url: repo.url, projectID: "repo",
            isMain: true, isRepository: true, actualBranch: "main", detached: false, adminName: nil
        )
        let repoGroup = SidebarProjectGroup(id: "repo", mainProject: repo, worktrees: [repoNode])

        // Empty / unborn repo
        var emptyOps = baseOps
        emptyOps.headOID = { _ in "" }
        let empty = WorktreeWorkflow.inspect(group: repoGroup, source: repoNode, projectsRoot: store.root, ops: emptyOps)
        XCTAssertEqual(empty.readiness, .emptyRepository(unbornBranch: "main"))
        XCTAssertTrue(empty.readiness.issueMessage?.contains("尚无提交") == true)

        // Detached HEAD is NOW supported for creating a new detached worktree.
        var detachedOps = baseOps
        detachedOps.currentBranch = { _ in throw Failure("请先切换到本地分支") }
        let detached = WorktreeWorkflow.inspect(group: repoGroup, source: repoNode, projectsRoot: store.root, ops: detachedOps)
        XCTAssertEqual(detached.readiness, .ready(branch: nil, headSHA: shaA, detached: true, hasUncommittedChanges: false))
        XCTAssertTrue(detached.readiness.canCreate)

        // Merging / rebasing repository
        var busyOps = baseOps
        busyOps.repoState = { _ in "merge" }
        let busy = WorktreeWorkflow.inspect(group: repoGroup, source: repoNode, projectsRoot: store.root, ops: busyOps)
        XCTAssertEqual(busy.readiness, .repositoryBusy(state: "merge"))
        XCTAssertFalse(busy.readiness.canCreate)
    }

    func testWorktreeNamingSuggestionsAndValidation() throws {
        // Auto-suggest branch from folder name and avoid case-insensitive collisions.
        XCTAssertEqual(
            WorktreeNaming.suggestBranchName(fromFolderName: "sauger", existingBranches: ["main"]),
            "sauger"
        )
        XCTAssertEqual(
            WorktreeNaming.suggestBranchName(fromFolderName: "Sauger", existingBranches: ["main", "sauger"]),
            "Sauger-2"
        )
        XCTAssertEqual(
            WorktreeNaming.suggestBranchName(fromFolderName: "Fix Login UI", existingBranches: ["main"]),
            "Fix-Login-UI"
        )

        // Blank folder & branch auto-generate valid unique names.
        let auto = try WorktreeNaming.resolveAndValidate(
            folderInput: "",
            branchInput: "",
            projectID: "agent",
            existingFolders: ["agent", "agent-wt-1"],
            existingBranches: ["main", "wt-1"]
        )
        XCTAssertEqual(auto.folderName, "agent-wt-2")
        XCTAssertEqual(auto.branchName, "agent-wt-2")

        // Blank folder with custom editable branch derives safe folder name while keeping branch exact.
        let customBranch = try WorktreeNaming.resolveAndValidate(
            folderInput: "",
            branchInput: "feat/sidebar-ui",
            projectID: "agent",
            existingFolders: ["agent"],
            existingBranches: ["main"]
        )
        XCTAssertEqual(customBranch.folderName, "feat-sidebar-ui")
        XCTAssertEqual(customBranch.branchName, "feat/sidebar-ui")

        // Duplicate folder, main collision, illegal folder, duplicate branch, illegal branch all throw.
        XCTAssertThrowsError(try WorktreeNaming.resolveAndValidate(
            folderInput: "SAUGER", branchInput: "feat/a", projectID: "agent",
            existingFolders: ["agent", "sauger"], existingBranches: ["main"]
        ))
        XCTAssertThrowsError(try WorktreeNaming.resolveAndValidate(
            folderInput: "Agent", branchInput: "feat/a", projectID: "agent",
            existingFolders: ["agent"], existingBranches: ["main"]
        ))
        XCTAssertThrowsError(try WorktreeNaming.resolveAndValidate(
            folderInput: "../escape", branchInput: "feat/a", projectID: "agent",
            existingFolders: ["agent"], existingBranches: ["main"]
        ))
        XCTAssertThrowsError(try WorktreeNaming.resolveAndValidate(
            folderInput: "new-wt", branchInput: "MAIN", projectID: "agent",
            existingFolders: ["agent"], existingBranches: ["main"]
        ))
        XCTAssertThrowsError(try WorktreeNaming.resolveAndValidate(
            folderInput: "new-wt", branchInput: "refs/heads/bad", projectID: "agent",
            existingFolders: ["agent"], existingBranches: ["main"]
        ))
    }

    // MARK: - 4. Model Selection Persistence, Precedence, Scope Safety & Bots Isolation

    func testProjectAndWorktreeModelDefaultsPrecedencePersistenceAndBotIsolation() throws {
        let endpointA = "https://relay-a.example/v1/responses"
        let endpointB = "https://relay-b.example/v1/responses"
        let globalModel = "gpt-4o"

        // Configure project default for "agent" and worktree default for "sauger" under endpointA.
        WorkspaceModelDefaults.setProjectModel("claude-sonnet-4", projectID: "agent", endpoint: endpointA, defaults: prefs)
        WorkspaceModelDefaults.setWorktreeModel("gemini-2.5-pro", folderID: "sauger", endpoint: endpointA, defaults: prefs)
        WorkspaceModelDefaults.setCachedParentProject("agent", for: "sauger", defaults: prefs)
        WorkspaceModelDefaults.setCachedParentProject("agent", for: "wt-inherit", defaults: prefs)

        // Simulate restart by reading through fresh UserDefaults handle for the same suite.
        let reloaded = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))

        // 1. Main worktree of "agent" uses project default.
        XCTAssertEqual(
            WorkspaceModelDefaults.effectiveModel(
                chatID: "chat-main-1", folderID: "agent", projectID: "agent",
                endpoint: endpointA, globalModel: globalModel,
                isBot: false, botModel: nil, defaults: reloaded
            ),
            "claude-sonnet-4"
        )

        // 2. Worktree "sauger" with explicit worktree model overrides project default.
        XCTAssertEqual(
            WorkspaceModelDefaults.effectiveModel(
                chatID: "chat-sauger-1", folderID: "sauger", projectID: "agent",
                endpoint: endpointA, globalModel: globalModel,
                isBot: false, botModel: nil, defaults: reloaded
            ),
            "gemini-2.5-pro"
        )

        // 3. Worktree "wt-inherit" with no worktree override inherits project default (even via parent cache before scan).
        XCTAssertEqual(
            WorkspaceModelDefaults.effectiveModel(
                chatID: "chat-inherit-1", folderID: "wt-inherit", projectID: nil,
                endpoint: endpointA, globalModel: globalModel,
                isBot: false, botModel: nil, defaults: reloaded
            ),
            "claude-sonnet-4"
        )

        // 4. Existing/explicit per-chat override ALWAYS takes precedence (even if overriding back to global model!).
        WorkspaceModelDefaults.setChatModelOverride("o3", chatID: "chat-old-1", defaults: reloaded)
        WorkspaceModelDefaults.setChatModelOverride(globalModel, chatID: "chat-old-global", defaults: reloaded)
        XCTAssertEqual(
            WorkspaceModelDefaults.effectiveModel(
                chatID: "chat-old-1", folderID: "sauger", projectID: "agent",
                endpoint: endpointA, globalModel: globalModel,
                isBot: false, botModel: nil, defaults: reloaded
            ),
            "o3"
        )
        XCTAssertEqual(
            WorkspaceModelDefaults.effectiveModel(
                chatID: "chat-old-global", folderID: "sauger", projectID: "agent",
                endpoint: endpointA, globalModel: globalModel,
                isBot: false, botModel: nil, defaults: reloaded
            ),
            globalModel
        )

        // 5. Endpoint isolation: endpointB does NOT see endpointA's project/worktree model choices.
        XCTAssertEqual(
            WorkspaceModelDefaults.effectiveModel(
                chatID: "chat-b-1", folderID: "sauger", projectID: "agent",
                endpoint: endpointB, globalModel: globalModel,
                isBot: false, botModel: nil, defaults: reloaded
            ),
            globalModel
        )

        // 6. Bots isolation: Bot conversations NEVER inherit project or worktree defaults!
        XCTAssertEqual(
            WorkspaceModelDefaults.effectiveModel(
                chatID: "bot-chat-1", folderID: "sauger", projectID: "agent",
                endpoint: endpointA, globalModel: globalModel,
                isBot: true, botModel: "", defaults: reloaded
            ),
            globalModel
        )
        XCTAssertEqual(
            WorkspaceModelDefaults.effectiveModel(
                chatID: "bot-chat-2", folderID: "sauger", projectID: "agent",
                endpoint: endpointA, globalModel: globalModel,
                isBot: true, botModel: "bot-custom-model", defaults: reloaded
            ),
            "bot-custom-model"
        )
        WorkspaceModelDefaults.setChatModelOverride("bot-chat-override", chatID: "bot-chat-2", defaults: reloaded)
        XCTAssertEqual(
            WorkspaceModelDefaults.effectiveModel(
                chatID: "bot-chat-2", folderID: "sauger", projectID: "agent",
                endpoint: endpointA, globalModel: globalModel,
                isBot: true, botModel: "bot-custom-model", defaults: reloaded
            ),
            "bot-chat-override"
        )

        // 7. Global model & Journal scope keys remain untouched by project/worktree choices.
        let scopeBefore = ["sauger", endpointA, globalModel].joined(separator: "\n")
        WorkspaceModelDefaults.setWorktreeModel("another-model", folderID: "sauger", endpoint: endpointA, defaults: reloaded)
        let scopeAfter = ["sauger", endpointA, globalModel].joined(separator: "\n")
        XCTAssertEqual(scopeBefore, scopeAfter)
    }

    // MARK: - 5. Visual Classification & Relative Time Helpers

    func testDynamicMonogramModelIconsAndRelativeTime() {
        XCTAssertEqual(ProjectMonogram.label(for: "agent"), "AG")
        XCTAssertEqual(ProjectMonogram.label(for: "my-workspace"), "MW")
        XCTAssertEqual(ProjectMonogram.label(for: "中文项目"), "中文")
        XCTAssertEqual(
            ProjectMonogram.paletteIndex(for: "agent", paletteCount: 6),
            ProjectMonogram.paletteIndex(for: "AGENT", paletteCount: 6)
        )

        XCTAssertEqual(ModelIconFamily.classify("gpt-5.4"), .openai)
        XCTAssertEqual(ModelIconFamily.classify("o3-mini"), .openai)
        XCTAssertEqual(ModelIconFamily.classify("gemini-4-neon"), .gemini)
        XCTAssertEqual(ModelIconFamily.classify("claude-sonnet-4"), .claude)
        XCTAssertEqual(ModelIconFamily.classify("deepseek-r1"), .deepseek)
        XCTAssertEqual(ModelIconFamily.classify("qwen3-coder"), .qwen)
        XCTAssertEqual(ModelIconFamily.classify(""), .generic)

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(SidebarRelativeTime.format(now.addingTimeInterval(-15), relativeTo: now), "刚刚")
        XCTAssertEqual(SidebarRelativeTime.format(now.addingTimeInterval(-7 * 60), relativeTo: now), "7分钟")
        XCTAssertEqual(SidebarRelativeTime.format(now.addingTimeInterval(-3600), relativeTo: now), "1小时")
        XCTAssertEqual(SidebarRelativeTime.format(now.addingTimeInterval(-3 * 86_400), relativeTo: now), "3天")
    }
}
