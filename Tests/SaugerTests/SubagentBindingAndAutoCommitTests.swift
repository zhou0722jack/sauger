import XCTest
import Foundation
@testable import SaugerCore

// MARK: - Deterministic Simulated Clock & Isolated Real Git CLI Committer (Tests Only)

private final class SimulatedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        self.current = start
    }

    var now: Date {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private struct GitCLIResult {
    let status: Int32
    let stdout: String
    let stderr: String
}

private func runGit(_ args: [String], in dir: URL, env: [String: String] = [:]) throws -> GitCLIResult {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: findGitExecutable())
    proc.arguments = args
    proc.currentDirectoryURL = dir
    var environment = ProcessInfo.processInfo.environment
    for (k, v) in env { environment[k] = v }
    proc.environment = environment
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    try proc.run()
    proc.waitUntilExit()
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    return GitCLIResult(
        status: proc.terminationStatus,
        stdout: String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
        stderr: String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    )
}

private func findGitExecutable() -> String {
    #if os(Windows)
    let candidates = [
        "C:\\Program Files\\Git\\cmd\\git.exe",
        "C:\\Program Files\\Git\\bin\\git.exe",
        "C:\\Program Files (x86)\\Git\\cmd\\git.exe"
    ]
    for path in candidates where FileManager.default.fileExists(atPath: path) {
        return path
    }
    return "C:\\Program Files\\Git\\cmd\\git.exe"
    #else
    for path in ["/usr/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git"]
    where FileManager.default.fileExists(atPath: path) {
        return path
    }
    return "/usr/bin/git"
    #endif
}

/// Real local Git committer operating strictly on isolated temporary test repositories.
/// Mirrors `NativeGit.c`'s `commit-paths` algorithm using a temporary `GIT_INDEX_FILE`
/// populated from `HEAD` so unrelated user staged & unstaged changes are NEVER bundled!
private final class IsolatedTempGitCommitter: SubagentGitCommitter, @unchecked Sendable {
    var forceCommitError: String?
    var forceReachableResult: Bool?
    var commitCalls = 0
    private let lock = NSLock()

    func inspectRepository(root: URL) throws -> SubagentGitRepoStatus {
        let gitPath = root.appendingPathComponent(".git")
        guard FileManager.default.fileExists(atPath: gitPath.path) else {
            return SubagentGitRepoStatus(isGitRepository: false, state: "non-git", branch: nil, headOID: nil, hasConflicts: false)
        }
        let mergeHead = gitPath.appendingPathComponent("MERGE_HEAD")
        let rebaseMerge = gitPath.appendingPathComponent("rebase-merge")
        let state: String
        if FileManager.default.fileExists(atPath: mergeHead.path) { state = "merge" }
        else if FileManager.default.fileExists(atPath: rebaseMerge.path) { state = "rebase" }
        else { state = "none" }

        let branchRes = try runGit(["symbolic-ref", "--short", "HEAD"], in: root)
        let branch = branchRes.status == 0 ? branchRes.stdout : nil
        let headRes = try runGit(["rev-parse", "HEAD"], in: root)
        let head = headRes.status == 0 ? headRes.stdout : nil
        let unmergedRes = try runGit(["ls-files", "-u"], in: root)
        let hasConflicts = unmergedRes.status == 0 && !unmergedRes.stdout.isEmpty
        return SubagentGitRepoStatus(isGitRepository: true, state: state, branch: branch, headOID: head, hasConflicts: hasConflicts)
    }

    func commitPaths(root: URL, paths: [String], message: String, author: GitAuthor) throws -> SubagentGitCommitOutcome {
        lock.lock()
        commitCalls += 1
        let forcedErr = forceCommitError
        lock.unlock()
        if let forcedErr { throw Failure(forcedErr) }
        guard !paths.isEmpty else { return .noChanges }

        let tempIndex = FileManager.default.temporaryDirectory
            .appendingPathComponent("sauger-test-idx-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempIndex) }
        let env = [
            "GIT_INDEX_FILE": tempIndex.path,
            "GIT_AUTHOR_NAME": author.name,
            "GIT_AUTHOR_EMAIL": author.email,
            "GIT_COMMITTER_NAME": author.name,
            "GIT_COMMITTER_EMAIL": author.email
        ]

        let headRes = try runGit(["rev-parse", "HEAD"], in: root)
        guard headRes.status == 0 else { throw Failure("无法读取测试仓库 HEAD") }
        let parentOID = headRes.stdout
        let oldTree = try runGit(["rev-parse", "HEAD^{tree}"], in: root).stdout

        // Load ONLY HEAD tree into temp index (ignoring real .git/index staged user edits!)
        let readRes = try runGit(["read-tree", parentOID], in: root, env: env)
        guard readRes.status == 0 else { throw Failure("read-tree 失败：\(readRes.stderr)") }

        // Apply ONLY the subagent's exact paths
        for rel in paths {
            let full = root.appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: full.path) {
                let hashRes = try runGit(["hash-object", "-w", full.path], in: root)
                guard hashRes.status == 0 else { throw Failure("hash-object 失败：\(hashRes.stderr)") }
                let upd = try runGit(["update-index", "--add", "--cacheinfo", "100644", hashRes.stdout, rel], in: root, env: env)
                guard upd.status == 0 else { throw Failure("update-index 失败：\(upd.stderr)") }
            } else {
                _ = try runGit(["update-index", "--force-remove", rel], in: root, env: env)
            }
        }

        let treeRes = try runGit(["write-tree"], in: root, env: env)
        guard treeRes.status == 0 else { throw Failure("write-tree 失败：\(treeRes.stderr)") }
        let newTree = treeRes.stdout
        if newTree == oldTree { return .noChanges }

        let commitRes = try runGit(["commit-tree", newTree, "-p", parentOID, "-m", message], in: root, env: env)
        guard commitRes.status == 0 else { throw Failure("commit-tree 失败：\(commitRes.stderr)") }
        let newSHA = commitRes.stdout

        let branchRes = try runGit(["symbolic-ref", "HEAD"], in: root)
        guard branchRes.status == 0 else { throw Failure("无法定位 HEAD 分支引用") }
        let refUpdate = try runGit(["update-ref", branchRes.stdout, newSHA, parentOID], in: root)
        guard refUpdate.status == 0 else { throw Failure("update-ref 失败：\(refUpdate.stderr)") }

        // Surgically refresh ONLY the committed paths in the REAL .git/index
        for rel in paths {
            let full = root.appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: full.path) {
                _ = try runGit(["add", "--", rel], in: root)
            } else {
                _ = try runGit(["rm", "--cached", "--ignore-unmatch", "--", rel], in: root)
            }
        }
        return .committed(sha: newSHA)
    }

    func verifyCommitReachable(root: URL, sha: String) throws -> Bool {
        if let forced = forceReachableResult { return forced }
        let cat = try runGit(["cat-file", "-t", sha], in: root)
        guard cat.status == 0 && cat.stdout == "commit" else { return false }
        let anc = try runGit(["merge-base", "--is-ancestor", sha, "HEAD"], in: root)
        return anc.status == 0
    }
}

// MARK: - Regression Test Suite

final class SubagentBindingAndAutoCommitTests: XCTestCase {
    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sauger-subagent-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testWorkerRouteAndFollowUpPreserveActualHistoryAcrossRestart() throws {
        let dir = try makeTempDir("routing")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ProjectSubagentStore(directory: dir)
        let endpoint = "https://relay.invalid/v1/responses"
        let now = Date(timeIntervalSince1970: 9_000_000)
        let longReply = String(repeating: "a", count: 4500)
        for origin in ["first", "second"] {
            let record = try store.begin(id: "same", originConversationID: origin, project: "wt",
                endpoint: endpoint, taskName: "check", model: "gpt", effort: nil, writable: false,
                message: origin, rootFingerprint: "A")
            XCTAssertThrowsError(try record.followUp("next"))
            let history: [Object] = [
                ["role":"user", "content":origin],
                ["type":"function_call", "name":"read_file", "call_id":"c1", "arguments":"{}"],
                ["type":"function_call_output", "call_id":"c1", "output":"read \(origin)"],
                ["type":"reasoning", "encrypted_content":"opaque"],
                ["role":"assistant", "content":longReply]
            ]
            try store.finish(id: record.id, originConversationID: origin, history: history, now: now)
        }
        let fresh = ProjectSubagentStore(directory: dir)
        let groups = ConversationSubagentQuery.byConversationForProject(project: "wt", projectStore: fresh)
        let item = try XCTUnwrap(groups["first"]?.first)
        let route = try JSONDecoder().decode(SubagentRoute.self, from: JSONEncoder().encode(item.route))
        XCTAssertNil(route.resolve(in: groups["second"] ?? []))
        XCTAssertEqual(route.resolve(in: ConversationSubagentQuery.flatten(groups)), item)
        XCTAssertTrue(route.permitsSend(origin: "first", botID: nil, project: "wt", endpoint: endpoint))
        XCTAssertFalse(route.permitsSend(origin: "first", botID: "bot", project: "wt", endpoint: endpoint))
        XCTAssertFalse(route.permitsSend(origin: "first", botID: nil, project: "main", endpoint: endpoint))
        XCTAssertFalse(route.permitsSend(origin: "first", botID: nil, project: "wt", endpoint: "new"))
        XCTAssertEqual(try item.chatEntries().map(\.text), ["first", "read first", longReply])
        guard case .project(let record) = item.source else { return XCTFail() }
        let next = try record.followUp("next")
        XCTAssertEqual(next.history[3]["encrypted_content"] as? String, "opaque")
        XCTAssertFalse(next.writable)
        XCTAssertFalse(next.inheritContext)
        XCTAssertThrowsError(try fresh.begin(id: record.id, originConversationID: "first", project: "wt",
            endpoint: endpoint, taskName: "check", model: "gpt", effort: nil, writable: false,
            message: "next", rootFingerprint: "B", expected: record))
        let running = try fresh.begin(id: record.id, originConversationID: "first", project: "wt",
            endpoint: endpoint, taskName: "check", model: "gpt", effort: nil, writable: false,
            message: "next", rootFingerprint: "A", expected: record)
        XCTAssertNil(ConversationSubagent(source: .project(running)).turnEndedAt)
        XCTAssertEqual(item.turnEndedAt, now)
    }

    func testOnlyRealTurnEndsHaveMinuteLabels() throws {
        let now = Date()
        XCTAssertNil(SidebarRelativeTime.sinceEnd(nil, now: now))
        for age in [-10.0, 0, 59.99] {
            XCTAssertNil(SidebarRelativeTime.sinceEnd(now.addingTimeInterval(-age), now: now))
        }
        for (age, label) in [(60.0,"1分钟"), (3599,"59分钟"), (3600,"1小时"), (86400,"1天")] {
            XCTAssertEqual(SidebarRelativeTime.sinceEnd(now.addingTimeInterval(-age), now: now), label)
        }
    }

    func testBotWorkerRouteAndTimestampSurviveLifecycleChanges() throws {
        let dir = try makeTempDir("bot-route")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BotStore(directory: dir)
        let bot = BotIdentity(name: "A", avatar: "mascot:D1")
        try store.upsert(bot)
        let ledger = BotWorkers(botID: bot.id, project: "wt", endpoint: "https://relay.invalid/v1/responses", store: store)
        let request = AgentPool.Request(id: "agent", taskName: "worker", message: "task",
            model: "gpt", history: [], writable: false)
        let record = try ledger.begin(request, model: "gpt", originConversationID: "home", rootFingerprint: "A")
        try ledger.finish(record, history: makeSampleHistory(task: "task", reply: "reply"))
        let settled = try XCTUnwrap(ledger.list().first)
        let date = try XCTUnwrap(settled.completedAt)
        let kept = try ledger.keepOpen(settled)
        let item = ConversationSubagent(source: .bot(kept, botName: bot.name))
        XCTAssertEqual(item.turnEndedAt, date)
        XCTAssertEqual(try item.chatEntries().map(\.text), ["task","reply"])
        let next = try kept.followUp(message: "again")
        XCTAssertThrowsError(try ledger.begin(next, model: "gpt", originConversationID: "other", rootFingerprint: "A"))
        XCTAssertThrowsError(try ledger.begin(next, model: "gpt", originConversationID: "home", rootFingerprint: "B"))
        let running = try ledger.begin(next, model: "gpt", originConversationID: "home", rootFingerprint: "A")
        XCTAssertNil(running.completedAt)
        XCTAssertEqual(item.route.resolve(in: [.init(source: .bot(running, botName: bot.name))])?.status, .running)
    }

    private func makeIsolatedGitRepo(at dir: URL) throws -> String {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let env = [
            "GIT_AUTHOR_NAME": "Test User",
            "GIT_AUTHOR_EMAIL": "user@test.local",
            "GIT_COMMITTER_NAME": "Test User",
            "GIT_COMMITTER_EMAIL": "user@test.local"
        ]
        XCTAssertEqual(try runGit(["init", "-b", "main"], in: dir).status, 0)
        try "initial\n".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "dirty-base\n".write(to: dir.appendingPathComponent("user-dirty.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try runGit(["add", "README.md", "user-dirty.txt"], in: dir).status, 0)
        XCTAssertEqual(try runGit(["commit", "-m", "init"], in: dir, env: env).status, 0)
        return try runGit(["rev-parse", "HEAD"], in: dir).stdout
    }

    private func makeSampleHistory(task: String, reply: String) -> [Object] {
        [
            ["role": "user", "content": task],
            ["role": "assistant", "type": "message", "content": [["type": "output_text", "text": reply]]]
        ]
    }

    /// Creates a real retained `ParallelWorkspace` temporary replica and simulates merging `edits`
    /// into `repoDir` while capturing exact provenance (works identically on Windows without libgit2
    /// where `ParallelWorkspace` fails closed on symbolic `.git/HEAD`).
    private func createRetainedReplicaAndMerge(
        into repoDir: URL,
        edits: [String: String?],
        baselineBranch: String?,
        baselineHead: String?,
        scratchBase: URL
    ) throws -> ParallelWorkspace.AutoCommitProvenance {
        let stagingDir = scratchBase.appendingPathComponent("replica-src-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let replica = try ParallelWorkspace(root: stagingDir, mode: .project)
        for (rel, content) in edits {
            let targetInReplica = replica.root.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: targetInReplica.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let content {
                try content.write(to: targetInReplica, atomically: true, encoding: .utf8)
            }
            let targetInRepo = repoDir.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: targetInRepo.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let content {
                try content.write(to: targetInRepo, atomically: true, encoding: .utf8)
            } else if FileManager.default.fileExists(atPath: targetInRepo.path) {
                try FileManager.default.removeItem(at: targetInRepo)
            }
        }
        let plan = try replica.preview()
        let raw = try replica.retainForBotAutoCommit(plan: plan)
        let rawGitFP = try? BotWorkspace.gitFingerprint(repoDir)
        let gitFP = (rawGitFP == nil || rawGitFP == "none") ? nil : rawGitFP
        var digests = [String: String?]()
        for (rel, content) in edits {
            digests[rel] = content.map { NativeZip.digest(Data($0.utf8)) }
        }
        return ParallelWorkspace.AutoCommitProvenance(
            replicaID: raw.replicaID,
            replicaIdentity: raw.replicaIdentity,
            repoRootPath: repoDir.standardizedFileURL.resolvingSymlinksInPath().path,
            repoDirectoryFingerprint: try BotWorkspace.directoryFingerprint(repoDir),
            gitMetadataFingerprint: gitFP,
            baselineBranch: baselineBranch,
            baselineHeadOID: baselineHead,
            touchedPaths: edits.keys.sorted(),
            expectedAfterDigests: digests
        )
    }

    // MARK: - Requirement 3: Persistent Parent Conversation Binding

    func testSubagentParentConversationBindingAcrossSwitchesAndRestart() throws {
        let base = try makeTempDir("binding")
        defer { try? FileManager.default.removeItem(at: base) }

        // 1. Normal project chats: chat-A and chat-B stay strictly isolated across switches & restart
        let projectStore1 = ProjectSubagentStore(directory: base.appendingPathComponent("proj-sub", isDirectory: true), processID: "proc-1")
        _ = try projectStore1.begin(
            id: "w-a1", originConversationID: "chat-A", project: "DemoApp",
            endpoint: "https://relay.invalid/v1/responses", taskName: "ImplementLogin",
            model: "gpt-5", effort: .high, writable: true, message: "Build login screen"
        )
        _ = try projectStore1.begin(
            id: "w-b1", originConversationID: "chat-B", project: "DemoApp",
            endpoint: "https://relay.invalid/v1/responses", taskName: "FixTests",
            model: "gpt-5", effort: .medium, writable: false, message: "Inspect failing test"
        )
        try projectStore1.finish(id: "w-b1", originConversationID: "chat-B", history: makeSampleHistory(task: "Inspect", reply: "Found bug"))

        let chatAList = ConversationSubagentQuery.forConversation(
            conversationID: "chat-A", bot: nil, project: "DemoApp", projectStore: projectStore1
        )
        let chatBList = ConversationSubagentQuery.forConversation(
            conversationID: "chat-B", bot: nil, project: "DemoApp", projectStore: projectStore1
        )
        XCTAssertEqual(chatAList.map(\.rawID), ["w-a1"])
        XCTAssertEqual(chatBList.map(\.rawID), ["w-b1"])

        // Simulate app restart (new processID): bindings stay intact, running worker recovers as interrupted
        let projectStore2 = ProjectSubagentStore(directory: base.appendingPathComponent("proj-sub", isDirectory: true), processID: "proc-2")
        let chatAAfterRestart = ConversationSubagentQuery.forConversation(
            conversationID: "chat-A", bot: nil, project: "DemoApp", projectStore: projectStore2
        )
        let chatBAfterRestart = ConversationSubagentQuery.forConversation(
            conversationID: "chat-B", bot: nil, project: "DemoApp", projectStore: projectStore2
        )
        XCTAssertEqual(chatAAfterRestart.map(\.rawID), ["w-a1"])
        XCTAssertEqual(chatAAfterRestart.first?.status, .interrupted)
        XCTAssertEqual(chatBAfterRestart.map(\.rawID), ["w-b1"])
        XCTAssertEqual(chatBAfterRestart.first?.status, .completed)

        // 2. Bot Home chat vs Bot Task chat: dual entry points resolve to exact same BotWorker record
        let botStore = BotStore(directory: base.appendingPathComponent("bots", isDirectory: true))
        let bot = BotIdentity(name: "BuilderBot")
        try botStore.upsert(bot)
        let botWorkers1 = BotWorkers(
            botID: bot.id, project: "DemoApp", endpoint: "https://relay.invalid/v1/responses",
            store: botStore, process: "bot-proc-1"
        )
        let homeW = try botWorkers1.begin(
            AgentPool.Request(id: "bw-home", taskName: "AuditCode", message: "Audit", model: "gpt-5", history: [], writable: false),
            model: "gpt-5",
            originConversationID: "bot-home-conv",
            originKind: .botHome
        )
        try botWorkers1.finish(homeW, history: makeSampleHistory(task: "Audit", reply: "All clean"))

        let taskW = try botWorkers1.begin(
            AgentPool.Request(id: "bw-task", taskName: "RefactorUI", message: "Refactor", model: "gpt-5", history: [], writable: true),
            model: "gpt-5",
            originConversationID: "bot-task-conv-2",
            originKind: .botTask
        )
        try botWorkers1.finish(taskW, history: makeSampleHistory(task: "Refactor", reply: "Refactored"))

        // Query strictly by originating conversation ID (simulating restart by querying via fresh BotWorkers)
        let homeQuery = ConversationSubagentQuery.forConversation(
            conversationID: "bot-home-conv", bot: bot, project: nil, botStore: botStore
        )
        let taskQuery = ConversationSubagentQuery.forConversation(
            conversationID: "bot-task-conv-2", bot: bot, project: nil, botStore: botStore
        )
        XCTAssertEqual(homeQuery.map(\.rawID), ["bw-home"])
        XCTAssertEqual(taskQuery.map(\.rawID), ["bw-task"])

        // Same underlying records visible from BotWorkers list (dual entry points -> single record)
        let hubRecords = try BotWorkers(botID: bot.id, project: "", endpoint: "", store: botStore, process: "bot-proc-2").list(allScopes: true)
        XCTAssertEqual(Set(hubRecords.map(\.id)), Set(["bw-home", "bw-task"]))
        XCTAssertEqual(hubRecords.first(where: { $0.id == "bw-home" })?.originConversationID, "bot-home-conv")
        XCTAssertEqual(hubRecords.first(where: { $0.id == "bw-task" })?.originConversationID, "bot-task-conv-2")
    }

    // MARK: - Requirement 4: Surgical Bot 120s Auto-Commit & Cleanup

    func testBotSubagentAutoCommitSurgicalOnlyWorkerEditsPreservesUserStagedAndUnstaged() throws {
        let base = try makeTempDir("surgical")
        defer { try? FileManager.default.removeItem(at: base) }
        let repoDir = base.appendingPathComponent("TestRepo", isDirectory: true)
        let initialHead = try makeIsolatedGitRepo(at: repoDir)

        // Create user's unrelated STAGED file, UNSTAGED modification, and UNTRACKED file BEFORE subagent runs
        try "user staged content\n".write(to: repoDir.appendingPathComponent("user-staged.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try runGit(["add", "user-staged.txt"], in: repoDir).status, 0)
        try "user unstaged change\n".write(to: repoDir.appendingPathComponent("user-dirty.txt"), atomically: true, encoding: .utf8)
        try "user untracked\n".write(to: repoDir.appendingPathComponent("user-untracked.txt"), atomically: true, encoding: .utf8)

        // Create a real ParallelWorkspace retained replica, edit ONLY bot-feature.swift, merge into repo
        let provenance = try createRetainedReplicaAndMerge(
            into: repoDir,
            edits: ["bot-feature.swift": "struct BotFeature { static let value = 42 }\n"],
            baselineBranch: "main",
            baselineHead: initialHead,
            scratchBase: base
        )
        XCTAssertTrue(ParallelWorkspace.retainedReplicaExists(id: provenance.replicaID))

        let clock = SimulatedClock()
        let botStore = BotStore(directory: base.appendingPathComponent("bots", isDirectory: true))
        let bot = BotIdentity(name: "AutoCommitBot")
        try botStore.upsert(bot)
        let workers = BotWorkers(botID: bot.id, project: "TestRepo", endpoint: "https://relay.invalid/v1/responses", store: botStore)
        let started = try workers.begin(
            AgentPool.Request(id: "w-bot-1", taskName: "AddFeature", message: "Add BotFeature", model: "gpt-5", history: [], writable: true),
            model: "gpt-5",
            originConversationID: "bot-chat-1",
            originKind: .botHome
        )
        let acPlan = BotSubagentAutoCommitManager.initialPlan(
            attempt: started.attempt,
            writable: true,
            workspaceMode: .project,
            provenance: provenance,
            completedAt: clock.now
        )
        try workers.finish(started, history: makeSampleHistory(task: "Add BotFeature", reply: "Added bot-feature.swift"), autoCommit: acPlan)

        let committer = IsolatedTempGitCommitter()
        let manager = BotSubagentAutoCommitManager(
            store: botStore,
            committer: committer,
            clock: { clock.now }
        )
        let author = GitAuthor(name: "Sauger Test", email: "test@sauger.local")

        // At t + 119s: MUST NOT commit yet, replica MUST remain protected
        clock.advance(by: 119)
        let earlyReport = manager.processDue(botID: bot.id, botName: bot.name, author: author)
        XCTAssertTrue(earlyReport.committed.isEmpty)
        XCTAssertEqual(earlyReport.deferred, ["w-bot-1"])
        XCTAssertEqual(try runGit(["rev-parse", "HEAD"], in: repoDir).stdout, initialHead)
        XCTAssertTrue(ParallelWorkspace.retainedReplicaExists(id: provenance.replicaID))

        // Startup sweeper with protected IDs MUST NOT delete pending replica
        ParallelWorkspace.cleanupAbandoned(protectedReplicaIDs: BotWorkers.allProtectedReplicaIDs(store: botStore))
        XCTAssertTrue(ParallelWorkspace.retainedReplicaExists(id: provenance.replicaID))

        // At t + 120s: executes surgical local commit, verifies reachability, cleans ONLY temp replica
        clock.advance(by: 1)
        let dueReport = manager.processDue(botID: bot.id, botName: bot.name, author: author)
        XCTAssertEqual(dueReport.committed, ["w-bot-1"], "Retained: \(dueReport.retained)")
        XCTAssertEqual(committer.commitCalls, 1)

        // Verify HEAD advanced and commit contains ONLY bot-feature.swift
        let newHead = try runGit(["rev-parse", "HEAD"], in: repoDir).stdout
        XCTAssertNotEqual(newHead, initialHead)
        let committedFiles = try runGit(["show", "--name-only", "--pretty=format:", newHead], in: repoDir).stdout
            .split(whereSeparator: \.isNewline).map(String.init)
        XCTAssertEqual(committedFiles, ["bot-feature.swift"])

        // Verify user's staged file is STILL staged, unstaged file STILL modified, untracked file STILL present!
        let cachedFiles = try runGit(["diff", "--cached", "--name-only"], in: repoDir).stdout
        XCTAssertEqual(cachedFiles, "user-staged.txt")
        let unstagedFiles = try runGit(["diff", "--name-only"], in: repoDir).stdout
        XCTAssertEqual(unstagedFiles, "user-dirty.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("user-untracked.txt").path))

        // Verify BotWorker record & history & SHA are preserved, while exclusive temp replica is cleaned
        let updated = try XCTUnwrap(try workers.list(allScopes: true).first(where: { $0.id == "w-bot-1" }))
        XCTAssertEqual(updated.status, .completed)
        XCTAssertEqual(updated.turns, 1)
        XCTAssertEqual(updated.autoCommit?.state, .committed)
        XCTAssertEqual(updated.autoCommit?.commitSHA, newHead)
        XCTAssertEqual(updated.autoCommit?.committedPaths, ["bot-feature.swift"])
        XCTAssertNotNil(updated.autoCommit?.cleanedAt)
        XCTAssertFalse(ParallelWorkspace.retainedReplicaExists(id: provenance.replicaID))

        // Idempotency: re-running processDue MUST NOT create a duplicate commit!
        clock.advance(by: 600)
        let secondReport = manager.processDue(botID: bot.id, botName: bot.name, author: author)
        XCTAssertTrue(secondReport.committed.isEmpty)
        XCTAssertEqual(committer.commitCalls, 1)
        XCTAssertEqual(try runGit(["rev-parse", "HEAD"], in: repoDir).stdout, newHead)
    }

    func testBotSubagentAutoCommitSkipsEmptyCommitWhenNoChanges() throws {
        let base = try makeTempDir("nochanges")
        defer { try? FileManager.default.removeItem(at: base) }
        let repoDir = base.appendingPathComponent("CleanRepo", isDirectory: true)
        let initialHead = try makeIsolatedGitRepo(at: repoDir)

        let provenance = try createRetainedReplicaAndMerge(
            into: repoDir,
            edits: [:],
            baselineBranch: "main",
            baselineHead: initialHead,
            scratchBase: base
        )

        let clock = SimulatedClock()
        let botStore = BotStore(directory: base.appendingPathComponent("bots", isDirectory: true))
        let bot = BotIdentity(name: "NoChangeBot")
        try botStore.upsert(bot)
        let workers = BotWorkers(botID: bot.id, project: "CleanRepo", endpoint: "https://relay.invalid/v1/responses", store: botStore)
        let w = try workers.begin(
            AgentPool.Request(id: "w-empty", taskName: "CheckOnly", message: "Check", model: "gpt-5", history: [], writable: true),
            model: "gpt-5", originConversationID: "c1", originKind: .botHome
        )
        let ac = BotSubagentAutoCommitManager.initialPlan(
            attempt: w.attempt, writable: true, workspaceMode: .project, provenance: provenance, completedAt: clock.now
        )
        try workers.finish(w, history: makeSampleHistory(task: "Check", reply: "No changes needed"), autoCommit: ac)

        let committer = IsolatedTempGitCommitter()
        let manager = BotSubagentAutoCommitManager(store: botStore, committer: committer, clock: { clock.now })
        clock.advance(by: 120)
        let report = manager.processDue(botID: bot.id, author: GitAuthor(name: "Test", email: "t@local.test"))
        XCTAssertEqual(report.skippedNoChanges, ["w-empty"])
        XCTAssertEqual(committer.commitCalls, 0)
        XCTAssertEqual(try runGit(["rev-parse", "HEAD"], in: repoDir).stdout, initialHead)
        XCTAssertFalse(ParallelWorkspace.retainedReplicaExists(id: provenance.replicaID))

        let saved = try XCTUnwrap(try workers.list(allScopes: true).first)
        XCTAssertEqual(saved.autoCommit?.state, .skippedNoChanges)
        XCTAssertNotNil(saved.autoCommit?.cleanedAt)
    }

    func testBotSubagentAutoCommitFailClosedRetentions() throws {
        let base = try makeTempDir("retentions")
        defer { try? FileManager.default.removeItem(at: base) }
        let author = GitAuthor(name: "Test", email: "t@local.test")

        func setupScenario(
            name: String,
            nonGit: Bool = false,
            modifyAfterMerge: Bool = false,
            pendingGate: Bool = false,
            unfinishedSubtask: Bool = false,
            botBusy: Bool = false,
            forceCommitError: String? = nil,
            forceReachable: Bool? = nil
        ) throws -> (BotWorker, UUID?, BotSubagentAutoCommitManager.ProcessingReport) {
            let sub = base.appendingPathComponent(name, isDirectory: true)
            let repoDir = sub.appendingPathComponent("Repo", isDirectory: true)
            let head: String?
            if nonGit {
                try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
                try "hello\n".write(to: repoDir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
                head = nil
            } else {
                head = try makeIsolatedGitRepo(at: repoDir)
            }
            let prov = try createRetainedReplicaAndMerge(
                into: repoDir,
                edits: ["bot.txt": "from-bot\n"],
                baselineBranch: nonGit ? nil : "main",
                baselineHead: head,
                scratchBase: sub
            )
            if modifyAfterMerge {
                try "user-conflict-edit\n".write(to: repoDir.appendingPathComponent("bot.txt"), atomically: true, encoding: .utf8)
            }

            let clock = SimulatedClock()
            let botStore = BotStore(directory: sub.appendingPathComponent("bots", isDirectory: true))
            let bot = BotIdentity(name: "Bot-" + name)
            try botStore.upsert(bot)
            if pendingGate {
                var run = BotRun(botID: bot.id, objective: "ReviewRun", scopeProject: "Repo")
                let job = BotJob(title: "ReviewJob", spec: "Need approval")
                try run.add(job)
                _ = try BotRuns(store: botStore).create(run)
                _ = try BotGates.create(botID: bot.id, runID: run.id, jobID: job.id, question: "Need review?", store: botStore)
            }
            let workers = BotWorkers(botID: bot.id, project: "Repo", endpoint: "https://relay.invalid/v1/responses", store: botStore)
            let workerID = "w-" + name
            let w = try workers.begin(
                AgentPool.Request(id: workerID, taskName: "Task", message: "Do work", model: "gpt-5", history: [], writable: true),
                model: "gpt-5", originConversationID: "chat-1", originKind: .botHome
            )
            if unfinishedSubtask {
                var run = BotRun(botID: bot.id, objective: "Obj", scopeProject: "Repo")
                let job1 = BotJob(title: "Sub1", spec: "Spec")
                let job2 = BotJob(title: "Sub2", spec: "Spec2", dependencies: [job1.id])
                try run.add(job1)
                try run.add(job2)
                _ = try run.dispatch(jobID: job1.id, workerID: workerID)
                _ = try BotRuns(store: botStore).create(run)
            }
            let ac = BotSubagentAutoCommitManager.initialPlan(
                attempt: w.attempt, writable: true, workspaceMode: .project, provenance: prov, completedAt: clock.now
            )
            try workers.finish(w, history: makeSampleHistory(task: "Do work", reply: "Done"), autoCommit: ac)

            let committer = IsolatedTempGitCommitter()
            committer.forceCommitError = forceCommitError
            committer.forceReachableResult = forceReachable
            let manager = BotSubagentAutoCommitManager(store: botStore, committer: committer, clock: { clock.now })
            clock.advance(by: 130)
            let rep = manager.processDue(botID: bot.id, author: author, botBusy: botBusy)
            let finalW = try XCTUnwrap(try workers.list(allScopes: true).first)
            return (finalW, prov.replicaID, rep)
        }

        // a. Non-Git directory -> retained immediately, replica NOT deleted
        let (nonGitW, nonGitRepID, _) = try setupScenario(name: "nongit", nonGit: true)
        XCTAssertEqual(nonGitW.autoCommit?.state, .retained)
        XCTAssertTrue(nonGitW.autoCommit?.retentionReason?.contains("Git") == true)
        if let id = nonGitRepID {
            XCTAssertTrue(ParallelWorkspace.retainedReplicaExists(id: id))
            _ = try? ParallelWorkspace.releaseRetainedReplica(id: id, expectedIdentity: nonGitW.autoCommit?.replicaIdentity ?? "")
        }

        // b. File edited externally after merge (conflict) -> retained, replica preserved
        let (conflictW, conflictRepID, _) = try setupScenario(name: "conflict", modifyAfterMerge: true)
        XCTAssertEqual(conflictW.autoCommit?.state, .retained)
        XCTAssertTrue(conflictW.autoCommit?.retentionReason?.contains("冲突") == true)
        if let id = conflictRepID {
            XCTAssertTrue(ParallelWorkspace.retainedReplicaExists(id: id))
            _ = try? ParallelWorkspace.releaseRetainedReplica(id: id, expectedIdentity: conflictW.autoCommit?.replicaIdentity ?? "")
        }

        // c. Pending review gate -> retained, replica preserved
        let (gateW, gateRepID, _) = try setupScenario(name: "gate", pendingGate: true)
        XCTAssertEqual(gateW.autoCommit?.state, .retained)
        XCTAssertTrue(gateW.autoCommit?.retentionReason?.contains("待审核") == true)
        if let id = gateRepID {
            XCTAssertTrue(ParallelWorkspace.retainedReplicaExists(id: id))
            _ = try? ParallelWorkspace.releaseRetainedReplica(id: id, expectedIdentity: gateW.autoCommit?.replicaIdentity ?? "")
        }

        // d. Unfinished child subtask -> retained, replica preserved
        let (subtaskW, subRepID, _) = try setupScenario(name: "subtask", unfinishedSubtask: true)
        XCTAssertEqual(subtaskW.autoCommit?.state, .retained)
        XCTAssertTrue(subtaskW.autoCommit?.retentionReason?.contains("未完成子任务") == true)
        if let id = subRepID {
            XCTAssertTrue(ParallelWorkspace.retainedReplicaExists(id: id))
            _ = try? ParallelWorkspace.releaseRetainedReplica(id: id, expectedIdentity: subtaskW.autoCommit?.replicaIdentity ?? "")
        }

        // e. Bot currently busy / in-use -> retained, replica preserved
        let (busyW, busyRepID, _) = try setupScenario(name: "busy", botBusy: true)
        XCTAssertEqual(busyW.autoCommit?.state, .retained)
        XCTAssertTrue(busyW.autoCommit?.retentionReason?.contains("正在使用") == true)
        if let id = busyRepID {
            XCTAssertTrue(ParallelWorkspace.retainedReplicaExists(id: id))
            _ = try? ParallelWorkspace.releaseRetainedReplica(id: id, expectedIdentity: busyW.autoCommit?.replicaIdentity ?? "")
        }

        // f. Commit error -> retained, replica preserved
        let (commitErrW, errRepID, _) = try setupScenario(name: "commiterr", forceCommitError: "模拟提交失败")
        XCTAssertEqual(commitErrW.autoCommit?.state, .retained)
        XCTAssertTrue(commitErrW.autoCommit?.retentionReason?.contains("提交失败") == true)
        if let id = errRepID {
            XCTAssertTrue(ParallelWorkspace.retainedReplicaExists(id: id))
            _ = try? ParallelWorkspace.releaseRetainedReplica(id: id, expectedIdentity: commitErrW.autoCommit?.replicaIdentity ?? "")
        }

        // g. Reachability verification failed -> retained, replica MUST NOT be cleaned!
        let (unreachW, unreachRepID, _) = try setupScenario(name: "unreach", forceReachable: false)
        XCTAssertEqual(unreachW.autoCommit?.state, .retained)
        XCTAssertTrue(unreachW.autoCommit?.retentionReason?.contains("可达性") == true)
        if let id = unreachRepID {
            XCTAssertTrue(ParallelWorkspace.retainedReplicaExists(id: id))
            _ = try? ParallelWorkspace.releaseRetainedReplica(id: id, expectedIdentity: unreachW.autoCommit?.replicaIdentity ?? "")
        }
    }

    func testCancelRedispatchOverdueRestartRecoveryAndNormalChatExclusion() throws {
        let base = try makeTempDir("lifecycle")
        defer { try? FileManager.default.removeItem(at: base) }
        let repoDir = base.appendingPathComponent("Repo", isDirectory: true)
        let initialHead = try makeIsolatedGitRepo(at: repoDir)
        let botStore = BotStore(directory: base.appendingPathComponent("bots", isDirectory: true))
        let bot = BotIdentity(name: "LifecycleBot")
        try botStore.upsert(bot)
        let workers = BotWorkers(botID: bot.id, project: "Repo", endpoint: "https://relay.invalid/v1/responses", store: botStore)
        let clock = SimulatedClock()
        let author = GitAuthor(name: "Test", email: "t@local.test")

        // 1. User cancels before 120s -> never commits after deadline
        let prov1 = try createRetainedReplicaAndMerge(
            into: repoDir,
            edits: ["c.txt": "cancel-me\n"],
            baselineBranch: "main",
            baselineHead: initialHead,
            scratchBase: base
        )
        let w1 = try workers.begin(
            AgentPool.Request(id: "w-cancel", taskName: "Cancelable", message: "Work", model: "gpt-5", history: [], writable: true),
            model: "gpt-5", originConversationID: "c-home", originKind: .botHome
        )
        try workers.finish(w1, history: makeSampleHistory(task: "Work", reply: "Done"),
                           autoCommit: BotSubagentAutoCommitManager.initialPlan(attempt: w1.attempt, writable: true, workspaceMode: .project, provenance: prov1, completedAt: clock.now))

        let committer = IsolatedTempGitCommitter()
        let manager1 = BotSubagentAutoCommitManager(store: botStore, committer: committer, clock: { clock.now })
        let freshW1 = try XCTUnwrap(try workers.list(allScopes: true).first(where: { $0.id == "w-cancel" }))
        _ = try manager1.cancel(botID: bot.id, worker: freshW1)

        clock.advance(by: 200)
        let afterCancel = manager1.processDue(botID: bot.id, author: author)
        XCTAssertTrue(afterCancel.committed.isEmpty)
        XCTAssertEqual(committer.commitCalls, 0)
        XCTAssertEqual(try workers.list(allScopes: true).first(where: { $0.id == "w-cancel" })?.autoCommit?.state, .cancelled)
        _ = try? ParallelWorkspace.releaseRetainedReplica(id: prov1.replicaID, expectedIdentity: prov1.replicaIdentity)

        // 2. Re-dispatch / follow-up automatically cancels pending scheduled countdown
        let w2 = try workers.begin(
            AgentPool.Request(id: "w-redispatch", taskName: "Follow", message: "First", model: "gpt-5", history: [], writable: true),
            model: "gpt-5", originConversationID: "c-home", originKind: .botHome
        )
        let dummyProv = ParallelWorkspace.AutoCommitProvenance(
            replicaID: UUID(), replicaIdentity: "id", repoRootPath: repoDir.path,
            repoDirectoryFingerprint: try BotWorkspace.directoryFingerprint(repoDir),
            gitMetadataFingerprint: try BotWorkspace.gitFingerprint(repoDir),
            baselineBranch: "main", baselineHeadOID: initialHead, touchedPaths: ["c.txt"], expectedAfterDigests: [:]
        )
        try workers.finish(w2, history: makeSampleHistory(task: "First", reply: "OK"),
                           autoCommit: BotSubagentAutoCommitManager.initialPlan(attempt: w2.attempt, writable: true, workspaceMode: .project, provenance: dummyProv, completedAt: clock.now))
        let w2Loaded = try XCTUnwrap(try workers.list(allScopes: true).first(where: { $0.id == "w-redispatch" }))
        XCTAssertEqual(w2Loaded.autoCommit?.state, .scheduled)
        let followReq = try w2Loaded.followUp(message: "Second pass")
        let resumed = try workers.begin(followReq, model: "gpt-5")
        XCTAssertEqual(resumed.autoCommit?.state, .cancelled)

        // 3. Failed worker marks autoCommit retained (never scheduled)
        try workers.fail(resumed, error: Failure("Simulated worker failure"))
        let failedW = try XCTUnwrap(try workers.list(allScopes: true).first(where: { $0.id == "w-redispatch" }))
        XCTAssertEqual(failedW.status, .failed)
        XCTAssertEqual(failedW.autoCommit?.state, .retained)

        // 4. Overdue catch-up after simulated app restart (new manager + processID)
        let prov3 = try createRetainedReplicaAndMerge(
            into: repoDir,
            edits: ["overdue.txt": "overdue-commit\n"],
            baselineBranch: "main",
            baselineHead: initialHead,
            scratchBase: base
        )
        let w3 = try workers.begin(
            AgentPool.Request(id: "w-overdue", taskName: "Overdue", message: "Write overdue", model: "gpt-5", history: [], writable: true),
            model: "gpt-5", originConversationID: "c-home", originKind: .botHome
        )
        try workers.finish(w3, history: makeSampleHistory(task: "Write overdue", reply: "Wrote"),
                           autoCommit: BotSubagentAutoCommitManager.initialPlan(attempt: w3.attempt, writable: true, workspaceMode: .project, provenance: prov3, completedAt: clock.now))

        // App restarts 5 minutes later; protected IDs preserve replica until catch-up commits it
        clock.advance(by: 300)
        ParallelWorkspace.cleanupAbandoned(protectedReplicaIDs: BotWorkers.allProtectedReplicaIDs(store: botStore))
        XCTAssertTrue(ParallelWorkspace.retainedReplicaExists(id: prov3.replicaID))

        let restartedManager = BotSubagentAutoCommitManager(store: botStore, committer: committer, clock: { clock.now }, processID: "restarted-proc")
        let overdueReport = restartedManager.processAllDue(author: author)
        XCTAssertEqual(overdueReport.committed, ["w-overdue"])
        XCTAssertFalse(ParallelWorkspace.retainedReplicaExists(id: prov3.replicaID))

        // 5. Normal project chat subagents are completely excluded from Bot auto-commit
        let normalStore = ProjectSubagentStore(directory: base.appendingPathComponent("normal-sub", isDirectory: true))
        _ = try normalStore.begin(
            id: "normal-1", originConversationID: "normal-chat-1", project: "Repo",
            endpoint: "https://relay.invalid/v1/responses", taskName: "NormalTask",
            model: "gpt-5", effort: nil, writable: true, message: "Normal edit"
        )
        try normalStore.finish(id: "normal-1", originConversationID: "normal-chat-1", history: makeSampleHistory(task: "Normal edit", reply: "Done"))
        let normalItem = try XCTUnwrap(ConversationSubagentQuery.forConversation(
            conversationID: "normal-chat-1", bot: nil, project: "Repo", projectStore: normalStore
        ).first)
        XCTAssertFalse(normalItem.isBotOwned)
        XCTAssertNil(normalItem.autoCommit)
    }
}
