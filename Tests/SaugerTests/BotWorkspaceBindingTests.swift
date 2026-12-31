import Foundation
import XCTest
@testable import SaugerCore

final class BotWorkspaceBindingTests: XCTestCase {
    private var root: URL!
    private var supportDir: URL!
    private var docsDir: URL!
    private var store: BotStore!
    private var projectStore: ProjectStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("sauger-bot-ws-\(UUID().uuidString)", isDirectory: true)
        supportDir = root.appendingPathComponent("Support", isDirectory: true)
        docsDir = root.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        store = BotStore(directory: supportDir)
        projectStore = try ProjectStore(documents: docsDir)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeProjectFolder(_ name: String, gitDir: Bool = false, linkedGitContent: String? = nil) throws -> URL {
        let dir = projectStore.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if gitDir {
            let git = dir.appendingPathComponent(".git", isDirectory: true)
            try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
            try "ref: refs/heads/main\n".write(to: git.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        } else if let linkedGitContent {
            try linkedGitContent.write(to: dir.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        }
        try "# \(name)\n".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        return dir
    }

    // MARK: - 1. Independent Unbound Workspace & Isolation

    func testUnboundBotWorksWithoutAnyProjectAndNeverAppearsInProjectStore() throws {
        let bot = BotIdentity(name: "StandaloneBot", avatar: "mascot:A1", purpose: "独立工作助手")
        try store.upsert(bot)

        // Zero projects exist in Documents/项目.
        XCTAssertTrue(try projectStore.projects().isEmpty)

        // Resolution succeeds in standalone mode using BotFiles' isolated directory.
        let resolution = BotWorkspace.resolve(
            botID: bot.id,
            store: store,
            projectStore: projectStore,
            filesDirectory: supportDir
        )
        guard case .standalone(let botRoot, let resolvedBotID) = resolution else {
            XCTFail("Expected standalone resolution, got \(resolution)")
            return
        }
        XCTAssertEqual(resolvedBotID, bot.id)
        XCTAssertEqual(resolution.workspaceMode, .botIsolated)
        XCTAssertNil(resolution.boundProjectRoot)
        XCTAssertEqual(resolution.scopeProjectID, BotWorkspace.standaloneScopeID(botID: bot.id))
        XCTAssertTrue(BotWorkspace.isStandaloneScopeID(try XCTUnwrap(resolution.scopeProjectID)))

        // Reuses existing BotFiles & BotDocuments.
        let botFiles = try BotFiles(botID: bot.id, directory: supportDir)
        XCTAssertEqual(
            botRoot.standardizedFileURL.resolvingSymlinksInPath().path,
            botFiles.root.standardizedFileURL.resolvingSymlinksInPath().path
        )
        try botFiles.writeFile("SOUL.md", text: "保持简洁")
        XCTAssertEqual(try BotDocuments(botID: bot.id, directory: supportDir).read().soul, "保持简洁")

        // Even when a normal project exists, an unbound Bot does NOT borrow it,
        // and the Bot's directory is NEVER listed as a project in ProjectStore.
        _ = try makeProjectFolder("UserProjectA", gitDir: true)
        let listedProjects = try projectStore.projects().map(\.id)
        XCTAssertEqual(listedProjects, ["UserProjectA"])
        XCTAssertFalse(listedProjects.contains(bot.id))
        XCTAssertFalse(listedProjects.contains(BotWorkspace.standaloneScopeID(botID: bot.id)))

        let afterProject = BotWorkspace.resolve(
            botID: bot.id,
            store: store,
            projectStore: projectStore,
            filesDirectory: supportDir
        )
        XCTAssertTrue(afterProject.isStandalone)
        XCTAssertNil(afterProject.boundProjectRoot)
    }

    func testStandaloneWorkspaceBlocksPrivateConfigCredentialsAndTraversal() async throws {
        let botA = BotIdentity(name: "BotA", avatar: "mascot:A1")
        let botB = BotIdentity(name: "BotB", avatar: "mascot:B1")
        try store.upsert(botA)
        try store.upsert(botB)

        let filesA = try BotFiles(botID: botA.id, directory: supportDir)
        let filesB = try BotFiles(botID: botB.id, directory: supportDir)
        _ = try filesB.createFile("secret.txt", in: ".", initialContent: "top-secret-B")

        let wsA = try Workspace(filesA.root, mode: .botIsolated)

        // Normal file read/write/patch inside Bot A's own directory works.
        let patch = """
        *** Begin Patch
        *** Add File: notes/plan.md
        +hello isolated workspace
        *** End Patch
        """
        let changes = try wsA.prepare(patch)
        try wsA.commit(changes)
        XCTAssertEqual(try wsA.read("notes/plan.md"), "hello isolated workspace\n")
        XCTAssertEqual(try filesA.readFile("notes/plan.md").text, "hello isolated workspace\n")

        // Tools MUST NOT read/write private config, reserved Bot documents, hidden dotfiles,
        // credentials, databases, or escape to another Bot / SaugerBots / Documents.
        let forbiddenPaths = [
            "bot.json",
            "SOUL.md",
            "MEMORY.md",
            "soul.md",
            "memory.md",
            "config.json",
            "bot-config.json",
            "prefs.json",
            "binding.json",
            "bots.json",
            ".env",
            ".env.local",
            ".hidden",
            ".git",
            "auth.json",
            "credentials",
            "credentials.json",
            "secrets/api.txt",
            "app.plist",
            "activity.sqlite",
            "vault.db",
            "key.pem",
            "../\(botB.id)/secret.txt",
            "../../SaugerBots/bots.json",
            "/etc/passwd"
        ]
        for bad in forbiddenPaths {
            XCTAssertThrowsError(try wsA.url(bad), "Expected botIsolated workspace to block \(bad)")
        }

        // Shell with .botIsolated enforces the exact same boundaries.
        let shell = Shell(root: filesA.root, workspaceMode: .botIsolated)
        let ok = try await shell.start("echo isolated-ok > work.txt && cat work.txt", cwd: filesA.root)
        XCTAssertEqual(ok.exitCode, 0)
        XCTAssertEqual(ok.output, "isolated-ok\n")

        let writeBotJSON = try await shell.start("echo hacked > bot.json", cwd: filesA.root)
        XCTAssertNotEqual(writeBotJSON.exitCode, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: filesA.root.appendingPathComponent("bot.json").path))

        let writeSoul = try await shell.start("echo hacked > SOUL.md", cwd: filesA.root)
        XCTAssertNotEqual(writeSoul.exitCode, 0)

        let escapeBotB = try await shell.start("cat ../\(botB.id)/secret.txt", cwd: filesA.root)
        XCTAssertNotEqual(escapeBotB.exitCode, 0)
        XCTAssertFalse(escapeBotB.output.contains("top-secret-B"))

        let escapeStore = try await shell.start("cat ../../SaugerBots/bots.json", cwd: filesA.root)
        XCTAssertNotEqual(escapeStore.exitCode, 0)
        await shell.stopAll()

        // ParallelWorkspace in .botIsolated enforces the same isolation.
        let replica = try ParallelWorkspace(root: filesA.root, mode: .botIsolated)
        defer { replica.cleanup() }
        let replicaWS = try Workspace(replica.root, mode: .botIsolated)
        XCTAssertThrowsError(try replicaWS.url("bot.json"))
        XCTAssertThrowsError(try replicaWS.url("SOUL.md"))
        XCTAssertEqual(try replicaWS.read("work.txt"), "isolated-ok\n")
    }

    func testStandaloneRuntimeFiltersOutProjectOnlyToolsWhileAllowingSafeWorkspaceTools() throws {
        let bot = BotIdentity(name: "SoloBot", avatar: "mascot:D1")
        try store.upsert(bot)
        let files = try BotFiles(botID: bot.id, directory: supportDir)
        let config = try Connection("https://example.invalid", model: "demo", key: "mock")
        let agent = Agent(connection: config)
        let fp = try BotWorkspace.directoryFingerprint(files.root)

        let standaloneRuntime = try BotRuntime(
            bot: bot,
            agent: agent,
            root: files.root,
            store: store,
            documentsDirectory: supportDir,
            scopeProject: BotWorkspace.standaloneScopeID(botID: bot.id),
            workspaceMode: .botIsolated,
            expectedBinding: nil,
            expectedRootFingerprint: fp,
            enforceBinding: true
        )

        // Safe workspace & bot tools remain allowed.
        for allowed in ["list_files", "read_file", "search_text", "apply_patch", "exec_command", "write_stdin", "bot_directory", "run_list"] {
            XCTAssertTrue(standaloneRuntime.permits(allowed), "Expected standalone runtime to permit \(allowed)")
        }
        // Project/Git-only tools are strictly blocked when unbound.
        for blocked in ["git_status", "git_diff", "native_build", "github_push", "actions_runs",
                        "project_list", "project_search", "project_show", "chat_start", "chat_read",
                        "project_chat_batch", "git_worktree_create"] {
            XCTAssertFalse(standaloneRuntime.permits(blocked), "Expected standalone runtime to block \(blocked)")
        }
    }

    func testOnlyInteractiveStandaloneBotCanRequestExplicitProjectDispatch() async throws {
        let bot = BotIdentity(name: "SoloBot", avatar: "mascot:D1")
        try store.upsert(bot)
        let root = try BotFiles(botID: bot.id, directory: supportDir).root
        let agent = Agent(connection: try Connection("https://example.invalid", model: "gpt", key: "mock"))
        let runtime = try BotRuntime(bot: bot, agent: agent, root: root, store: store,
            documentsDirectory: supportDir, conversation: "home", workspaceMode: .botIsolated, enforceBinding: true)
        let all = ProjectDirectoryTools.specs() + ProjectChatCommands.specs() + ProjectChatBatch.specs() + GitWorktrees.specs()
        let names = Set(try runtime.filter(all).compactMap { $0["name"] as? String })
        XCTAssertTrue(names.isSuperset(of: ["project_search", "project_show", "chat_create", "chat_start", "chat_batch"]))
        for name in ["chat_read", "chat_list", "chat_send", "chat_takeover", "git_status", "app_runtime", "worktree_create"] {
            XCTAssertFalse(runtime.permits(name))
        }
        for answer in [nil, "允许", "拒绝", "", "ok"] as [String?] {
            do {
                try await ProjectChatCommands.authorizeBot(Review(title: "dispatch", detail: "wt"), botName: bot.name) { item in
                    XCTAssertTrue(item.needsText)
                    XCTAssertTrue(item.detail.contains("wt"))
                    return answer
                }
                XCTFail("non-explicit approval accepted")
            } catch {}
        }
        XCTAssertNil(try BotWorkspace.loadBinding(botID: bot.id, store: store))
    }

    // MARK: - 2. Binding, Worktree Selection, Restart Persistence, Switching & Unbinding

    func testBindMainWorktreeAndLinkedWorktreePersistAcrossRestartWithoutCrossBotInterference() throws {
        let botA = BotIdentity(name: "CoderA", avatar: "mascot:E1")
        let botB = BotIdentity(name: "ReviewerB", avatar: "mascot:F1")
        try store.upsert(botA)
        try store.upsert(botB)

        let mainURL = try makeProjectFolder("AlphaRepo", gitDir: true)
        let wtURL = try makeProjectFolder("AlphaRepo-wt-fix", linkedGitContent: "gitdir: ../AlphaRepo/.git/worktrees/fix\n")
        _ = try makeProjectFolder("BetaRepo", gitDir: true)

        // Bind Bot A to main worktree of AlphaRepo.
        let mainTarget = BotWorkspaceTarget(
            folderID: "AlphaRepo",
            projectID: "AlphaRepo",
            isMainWorktree: true,
            branch: "main",
            isRepository: true
        )
        let bindingA = try BotWorkspace.bind(botID: botA.id, target: mainTarget, projectStore: projectStore, store: store)
        XCTAssertTrue(bindingA.isMainWorktree)
        XCTAssertEqual(bindingA.folderID, "AlphaRepo")
        XCTAssertEqual(bindingA.displayLocation, "主工作树 · AlphaRepo")

        // Bind Bot B to specific linked worktree of AlphaRepo.
        let wtTarget = BotWorkspaceTarget(
            folderID: "AlphaRepo-wt-fix",
            projectID: "AlphaRepo",
            isMainWorktree: false,
            worktreeAdminName: "fix",
            branch: "fix-login",
            isRepository: true
        )
        let bindingB = try BotWorkspace.bind(botID: botB.id, target: wtTarget, projectStore: projectStore, store: store)
        XCTAssertFalse(bindingB.isMainWorktree)
        XCTAssertEqual(bindingB.projectID, "AlphaRepo")
        XCTAssertEqual(bindingB.folderID, "AlphaRepo-wt-fix")
        XCTAssertEqual(bindingB.worktreeAdminName, "fix")
        XCTAssertEqual(bindingB.displayLocation, "AlphaRepo / 工作树 AlphaRepo-wt-fix")

        // Simulate cold restart with fresh BotStore and ProjectStore instances.
        let freshStore = BotStore(directory: supportDir)
        let freshProjectStore = try ProjectStore(documents: docsDir)

        let resA = BotWorkspace.resolve(botID: botA.id, store: freshStore, projectStore: freshProjectStore, filesDirectory: supportDir)
        guard case .bound(let loadedA, let resolvedMainURL) = resA else {
            XCTFail("Expected bound main worktree after restart, got \(resA)")
            return
        }
        XCTAssertEqual(loadedA, bindingA)
        XCTAssertEqual(resolvedMainURL.standardizedFileURL.resolvingSymlinksInPath().path,
                       mainURL.standardizedFileURL.resolvingSymlinksInPath().path)

        let resB = BotWorkspace.resolve(botID: botB.id, store: freshStore, projectStore: freshProjectStore, filesDirectory: supportDir)
        guard case .bound(let loadedB, let resolvedWTURL) = resB else {
            XCTFail("Expected bound linked worktree after restart, got \(resB)")
            return
        }
        XCTAssertEqual(loadedB, bindingB)
        XCTAssertEqual(resolvedWTURL.standardizedFileURL.resolvingSymlinksInPath().path,
                       wtURL.standardizedFileURL.resolvingSymlinksInPath().path)

        // Switching Bot B to BetaRepo or unbinding Bot B MUST NOT alter Bot A's binding.
        try BotWorkspace.unbind(botID: botB.id, store: freshStore)
        let resBAfterUnbind = BotWorkspace.resolve(botID: botB.id, store: freshStore, projectStore: freshProjectStore, filesDirectory: supportDir)
        XCTAssertTrue(resBAfterUnbind.isStandalone)
        let resAAfterBotBUnbind = BotWorkspace.resolve(botID: botA.id, store: freshStore, projectStore: freshProjectStore, filesDirectory: supportDir)
        XCTAssertEqual(resAAfterBotBUnbind.binding, bindingA)
    }

    // MARK: - 3. Missing Target & Same-Name Replacement (No Silent Fallback)

    func testMissingAndSameNameReplacedBindingNeverSilentlyFallBack() throws {
        let bot = BotIdentity(name: "PinBot", avatar: "mascot:G1")
        try store.upsert(bot)
        let dir = try makeProjectFolder("TargetApp", gitDir: true)
        let target = BotWorkspaceTarget(folderID: "TargetApp", projectID: "TargetApp", isMainWorktree: true, branch: "main", isRepository: true)
        let originalBinding = try BotWorkspace.bind(botID: bot.id, target: target, projectStore: projectStore, store: store)

        // 1. Delete bound folder -> MUST resolve to .missing with nil executionRoot (no silent fallback!).
        try FileManager.default.removeItem(at: dir)
        let missing = BotWorkspace.resolve(botID: bot.id, store: store, projectStore: projectStore, filesDirectory: supportDir)
        guard case .missing(let missingBinding, let missingReason) = missing else {
            XCTFail("Expected .missing, got \(missing)")
            return
        }
        XCTAssertEqual(missingBinding, originalBinding)
        XCTAssertNil(missing.executionRoot)
        XCTAssertNil(missing.scopeProjectID)
        XCTAssertTrue(missing.isBrokenBinding)
        XCTAssertTrue(missingReason.contains("静默回落"))

        // 2. Recreate a DIFFERENT directory at the EXACT same folder name ("TargetApp")!
        //    MUST resolve to .replaced with nil executionRoot (no silent fallback!).
        _ = try makeProjectFolder("TargetApp", gitDir: false)
        let replaced = BotWorkspace.resolve(botID: bot.id, store: store, projectStore: projectStore, filesDirectory: supportDir)
        guard case .replaced(let replacedBinding, _, let replacedReason) = replaced else {
            XCTFail("Expected .replaced on same-name replacement, got \(replaced)")
            return
        }
        XCTAssertEqual(replacedBinding, originalBinding)
        XCTAssertNil(replaced.executionRoot)
        XCTAssertNil(replaced.scopeProjectID)
        XCTAssertTrue(replaced.isBrokenBinding)
        XCTAssertTrue(replacedReason.contains("同名"))

        // 3. Explicit user rebind updates fingerprint and restores healthy .bound state.
        let rebound = try BotWorkspace.rebindReplaced(botID: bot.id, projectStore: projectStore, store: store)
        XCTAssertNotEqual(rebound.directoryFingerprint, originalBinding.directoryFingerprint)
        let healthy = BotWorkspace.resolve(botID: bot.id, store: store, projectStore: projectStore, filesDirectory: supportDir)
        XCTAssertTrue(healthy.isBoundHealthy)
        XCTAssertNotNil(healthy.executionRoot)
    }

    // MARK: - 4. Running-Switch Protection & Old Task Scope Preservation

    func testBindingChangeBlockedWhileActiveWorkExistsAndMidTurnValidationAborts() throws {
        let bot = BotIdentity(name: "WorkerBot", avatar: "mascot:H1")
        try store.upsert(bot)
        let dirA = try makeProjectFolder("ProjA", gitDir: true)
        _ = try makeProjectFolder("ProjB", gitDir: true)

        let targetA = BotWorkspaceTarget(folderID: "ProjA", projectID: "ProjA", isMainWorktree: true, isRepository: true)
        let targetB = BotWorkspaceTarget(folderID: "ProjB", projectID: "ProjB", isMainWorktree: true, isRepository: true)
        let bindingA = try BotWorkspace.bind(botID: bot.id, target: targetA, projectStore: projectStore, store: store)

        // Start a running worker in ProjA -> binding switch & unbind must be rejected!
        let endpoint = "https://relay.example.invalid/v1/responses"
        let workers = BotWorkers(botID: bot.id, project: "ProjA", endpoint: endpoint, store: store)
        let req = AgentPool.Request(id: "w-1", taskName: "Audit", message: "Check ProjA", model: "demo", history: [], writable: true)
        let runningWorker = try workers.begin(req, model: "demo")
        XCTAssertTrue(try BotWorkspace.hasActiveWork(botID: bot.id, store: store))
        XCTAssertThrowsError(try BotWorkspace.bind(botID: bot.id, target: targetB, projectStore: projectStore, store: store))
        XCTAssertThrowsError(try BotWorkspace.unbind(botID: bot.id, store: store))

        // Finish worker cleanly.
        try workers.finish(runningWorker, history: [["role": "assistant", "content": [["type": "output_text", "text": "done"]]]])
        XCTAssertFalse(try BotWorkspace.hasActiveWork(botID: bot.id, store: store))

        // Mid-turn BotRuntime.validate() detects binding change immediately.
        let config = try Connection(endpoint, model: "demo", key: "mock")
        let runtime = try BotRuntime(
            bot: bot,
            agent: Agent(connection: config),
            root: dirA,
            store: store,
            documentsDirectory: supportDir,
            scopeProject: "ProjA",
            workspaceMode: .project,
            expectedBinding: bindingA,
            expectedRootFingerprint: bindingA.directoryFingerprint,
            enforceBinding: true
        )
        XCTAssertNoThrow(try runtime.validate())

        // Rebind Bot to ProjB -> existing runtime MUST fail validation immediately!
        _ = try BotWorkspace.bind(botID: bot.id, target: targetB, projectStore: projectStore, store: store)
        XCTAssertThrowsError(try runtime.validate())

        // Old worker from ProjA CANNOT be continued under ProjB!
        let finishedWorker = try XCTUnwrap(try workers.list().first(where: { $0.id == runningWorker.id }))
        let workersB = BotWorkers(botID: bot.id, project: "ProjB", endpoint: endpoint, store: store)
        let follow = try finishedWorker.followUp(message: "Continue in B?")
        XCTAssertThrowsError(try workersB.begin(follow, model: "demo")) { error in
            XCTAssertTrue(error.localizedDescription.contains("项目、中转站或 Bot 已变化"), "Unexpected error: \(error)")
        }
    }

    func testOldRunScheduleWakeAndGroupKeepOriginalScopeAfterRebind() async throws {
        let bot = BotIdentity(name: "OpsBot", avatar: "mascot:I1")
        let peer = BotIdentity(name: "PeerBot", avatar: "mascot:J1")
        try store.upsert(bot)
        try store.upsert(peer)

        _ = try makeProjectFolder("ProjA", gitDir: true)
        let dirB = try makeProjectFolder("ProjB", gitDir: true)
        let endpoint = "https://relay.example.invalid/v1/responses"

        let targetA = BotWorkspaceTarget(folderID: "ProjA", projectID: "ProjA", isMainWorktree: true, isRepository: true)
        let targetB = BotWorkspaceTarget(folderID: "ProjB", projectID: "ProjB", isMainWorktree: true, isRepository: true)
        _ = try BotWorkspace.bind(botID: bot.id, target: targetA, projectStore: projectStore, store: store)

        // 1. Old BotRun pinned to ProjA + BotRunBinding pinned to ProjA.
        let runs = BotRuns(store: store)
        let runA = try runs.create(botID: bot.id, objective: "Deploy ProjA", scopeProject: "ProjA")
        try runs.update(runA.id) { try $0.add(BotJob(title: "Step 1", spec: "Check ProjA")) }
        _ = try BotRunBinding.bindCreated(runID: runA.id, botID: bot.id, conversation: "chat-1", project: "ProjA", endpoint: endpoint, store: store)

        // 2. Old schedule & wake event pinned to ProjA.
        var schedule = BotSchedule(botID: bot.id, project: "ProjA", endpoint: endpoint)
        schedule.title = "ProjA Patrol"
        schedule.prompt = "Check ProjA status"
        let savedSchedule = try BotSchedules(store: store).save(schedule)
        let wake = BotWake(store: store)
        try wake.setAutomatic(true, botID: bot.id, project: "ProjA", endpoint: endpoint)
        let eventA = try wake.enqueue(botID: bot.id, key: savedSchedule.keyPrefix + "1", kind: "schedule",
                                      prompt: "Run ProjA patrol", project: "ProjA", endpoint: endpoint)

        // 3. Old group chat pinned to ProjA.
        let groupsA = BotGroups(project: "ProjA", endpoint: endpoint, store: store)
        _ = try groupsA.save(nil, name: "ProjA Team", members: [bot.id, peer.id])

        // Now rebind Bot to ProjB!
        let bindingB = try BotWorkspace.bind(botID: bot.id, target: targetB, projectStore: projectStore, store: store)

        // Old run MUST NOT execute in ProjB!
        let config = try Connection(endpoint, model: "demo", key: "mock")
        let runtimeB = try BotRuntime(
            bot: bot,
            agent: Agent(connection: config),
            root: dirB,
            store: store,
            documentsDirectory: supportDir,
            conversation: "chat-1",
            scopeProject: "ProjB",
            workspaceMode: .project,
            expectedBinding: bindingB,
            expectedRootFingerprint: bindingB.directoryFingerprint,
            enforceBinding: true
        )
        let toolsB = LocalTools(workspace: try Workspace(dirB), shell: Shell(root: dirB), review: { _ in "yes" }, emit: { _ in })
        do {
            _ = try await runtimeB.execute(runA.id, parent: toolsB)
            XCTFail("Expected old run from ProjA to be rejected in ProjB")
        } catch {
            // Expected fail-closed rejection.
        }

        // Old wake event from ProjA MUST NOT be claimed in ProjB!
        XCTAssertFalse(try wake.automatic(botID: bot.id, project: "ProjB", endpoint: endpoint))
        XCTAssertNil(try wake.claim(botID: bot.id, project: "ProjB", endpoint: endpoint))
        XCTAssertNil(try wake.claim(eventA, project: "ProjB", endpoint: endpoint))

        // Old group chat from ProjA MUST NOT appear in ProjB!
        XCTAssertTrue(try BotGroups(project: "ProjB", endpoint: endpoint, store: store).list().isEmpty)
        XCTAssertEqual(try groupsA.list().count, 1)
    }

    // MARK: - 5. v2 Bot Chat Scope & Legacy v1 History Isolation / Migration Rules

    func testV2ScopesAreIndependentAndLegacyScopeParsingProtectsCrossProjectContext() throws {
        let botID = UUID().uuidString
        let homeV2 = BotChats.workspaceHomeScope(botID: botID)
        let taskV2 = BotChats.workspaceTaskScope(botID: botID)
        XCTAssertNotEqual(homeV2, taskV2)
        XCTAssertTrue(homeV2.hasPrefix("sauger.bot.v2/"))
        XCTAssertTrue(taskV2.hasPrefix("sauger.bot.v2/"))

        // Parse legacy v1 project-scoped home and task keys accurately.
        let legacyBaseA = "ProjectA\nhttps://relay.example/v1/responses\ngpt-5"
        let legacyHome = BotChats.homeScope(base: legacyBaseA, botID: botID)
        let legacyTask = BotChats.scope(base: legacyBaseA, botID: botID)

        let parsedHome = try XCTUnwrap(BotChats.parseLegacyScope(legacyHome))
        XCTAssertEqual(parsedHome.botID, botID)
        XCTAssertEqual(parsedHome.project, "ProjectA")
        XCTAssertEqual(parsedHome.endpoint, "https://relay.example/v1/responses")
        XCTAssertEqual(parsedHome.model, "gpt-5")
        XCTAssertTrue(parsedHome.isHome)

        let parsedTask = try XCTUnwrap(BotChats.parseLegacyScope(legacyTask))
        XCTAssertEqual(parsedTask.project, "ProjectA")
        XCTAssertFalse(parsedTask.isHome)

        // v2 keys are never misparsed as legacy v1 keys.
        XCTAssertNil(BotChats.parseLegacyScope(homeV2))
        XCTAssertNil(BotChats.parseLegacyScope(taskV2))

        // Migration titles always include project tag and pass checkedTitle validation.
        let migratedHomeTitle = BotChats.legacyMigrationTitle(originalTitle: "主会话", project: "ProjectA", isHome: true)
        XCTAssertTrue(migratedHomeTitle.contains("ProjectA"))
        XCTAssertNoThrow(try BotChats.checkedTitle(migratedHomeTitle))

        // Cross-project warning clearly distinguishes same project vs different project vs standalone.
        let crossWarning = BotChats.legacyCrossProjectWarning(sourceProject: "ProjectA", currentBindingProject: "ProjectB")
        XCTAssertTrue(crossWarning.contains("跨项目"))
        XCTAssertTrue(crossWarning.contains("ProjectA"))
        XCTAssertTrue(crossWarning.contains("ProjectB"))

        let standaloneWarning = BotChats.legacyCrossProjectWarning(sourceProject: "ProjectA", currentBindingProject: nil)
        XCTAssertTrue(standaloneWarning.contains("独立工作空间"))
        XCTAssertTrue(standaloneWarning.contains("ProjectA"))
    }

    #if canImport(SQLite3)
    func testV2BotChatsWorkWithoutProjectAndLosslessLegacyMigrationNeverAutoMixes() throws {
        let bot = BotIdentity(name: "MigrateBot", avatar: "mascot:K2")
        try store.upsert(bot)
        let db = try Journal(directory: supportDir)

        // Seed two legacy v1 project-scoped Bot histories (ProjectA & ProjectB).
        let baseA = "ProjectA\nhttps://relay.example/v1/responses\ngpt-5"
        let baseB = "ProjectB\nhttps://relay.example/v1/responses\ngpt-5"
        let oldHomeA = try BotChats.open(db, base: baseA, botID: bot.id)
        try db.begin("ProjectA secret context", id: oldHomeA.id)
        try db.checkpoint([["role": "user", "content": "ProjectA secret context"]], id: oldHomeA.id, finished: true, draft: "Draft A")

        let oldHomeB = try BotChats.open(db, base: baseB, botID: bot.id)
        try db.begin("ProjectB secret context", id: oldHomeB.id)
        try db.checkpoint([["role": "user", "content": "ProjectB secret context"]], id: oldHomeB.id, finished: true, draft: "Draft B")

        // Opening Bot's v2 Home Chat starts clean and NEVER auto-mixes ProjectA or ProjectB!
        let v2Home = try BotChats.open(db, botID: bot.id)
        XCTAssertTrue(v2Home.entries.isEmpty)
        XCTAssertTrue(v2Home.history.isEmpty)
        XCTAssertEqual(v2Home.draft, "")

        // Saving draft & task chat in v2 works with zero projects and persists across reopen.
        try db.saveDraft("独立主草稿", id: v2Home.id)
        let v2TaskID = try BotChats.create(db, botID: bot.id, title: "独立任务")
        let v2HomeReopened = try BotChats.open(db, botID: bot.id)
        XCTAssertEqual(v2HomeReopened.id, v2Home.id)
        XCTAssertEqual(v2HomeReopened.draft, "独立主草稿")
        XCTAssertEqual(try BotChats.list(db, botID: bot.id).map(\.id), [v2Home.id, v2TaskID])

        // Legacy discovery sees BOTH ProjectA and ProjectB cleanly separated.
        let buckets = try BotChats.legacyBuckets(db, botID: bot.id)
        XCTAssertEqual(Set(buckets.map(\.project)), Set(["ProjectA", "ProjectB"]))
        let bucketA = try XCTUnwrap(buckets.first { $0.project == "ProjectA" })

        // Read-only inspect preserves original state untouched.
        let inspectedA = try BotChats.inspectLegacy(db, botID: bot.id, bucket: bucketA, chatID: oldHomeA.id)
        XCTAssertEqual(inspectedA.draft, "Draft A")
        XCTAssertEqual(inspectedA.entries.map(\.text), ["ProjectA secret context"])

        // Explicit lossless migration clones ProjectA into a separate v2 task chat,
        // leaves v2 Home untouched, and keeps original ProjectA v1 record intact.
        let migratedID = try BotChats.migrateLegacyChat(db, botID: bot.id, bucket: bucketA, chatID: oldHomeA.id, store: store)
        XCTAssertNotEqual(migratedID, oldHomeA.id)
        XCTAssertNotEqual(migratedID, v2Home.id)
        XCTAssertTrue(BotWorkspace.migratedLegacyChatIDs(botID: bot.id, store: store).contains(oldHomeA.id))

        let migratedState = try BotChats.open(db, botID: bot.id, chatID: migratedID)
        XCTAssertEqual(migratedState.draft, "Draft A")
        XCTAssertEqual(migratedState.entries.map(\.text), ["ProjectA secret context"])
        XCTAssertEqual(migratedState.history.first?["content"] as? String, "ProjectA secret context")

        // v2 Home chat STILL has its own untouched draft and ZERO cross-project bleed!
        let homeStillClean = try BotChats.open(db, botID: bot.id)
        XCTAssertEqual(homeStillClean.draft, "独立主草稿")
        XCTAssertTrue(homeStillClean.entries.isEmpty)

        // Original legacy v1 record is still intact (lossless).
        let originalStillIntact = try BotChats.inspectLegacy(db, botID: bot.id, bucket: bucketA, chatID: oldHomeA.id)
        XCTAssertEqual(originalStillIntact.entries.map(\.text), ["ProjectA secret context"])
    }
    #endif
}
