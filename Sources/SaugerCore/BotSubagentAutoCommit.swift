import Foundation

/// Persisted auto-commit & exclusive-replica cleanup state stored strictly on
/// Sauger Bot-created subagents (`BotWorker`). Normal project chats never use this.
struct BotWorkerAutoCommit: Codable, Equatable, Sendable {
    enum State: String, Codable, Equatable, Sendable {
        case notApplicable
        case scheduled
        case processing
        case committed
        case skippedNoChanges
        case retained
        case cancelled

        var title: String {
            switch self {
            case .notApplicable: return "不适用"
            case .scheduled: return "等待自动提交"
            case .processing: return "正在本地提交"
            case .committed: return "已自动本地提交"
            case .skippedNoChanges: return "无变更已清理"
            case .retained: return "已保留现场"
            case .cancelled: return "已取消自动提交"
            }
        }
    }

    static let defaultDelaySeconds = 120

    var state: State
    var delaySeconds: Int
    var attempt: String
    var completedAt: Date?
    var deadline: Date?
    var replicaID: UUID?
    var replicaIdentity: String?
    var repoRootPath: String?
    var repoDirectoryFingerprint: String?
    var gitMetadataFingerprint: String?
    var baselineBranch: String?
    var baselineHeadOID: String?
    var touchedPaths: [String]
    /// Key present with non-nil value => expected UTF-8 SHA-256 after merge.
    /// Key present with `nil` => path was deleted by this worker.
    var expectedAfterDigests: [String: String?]
    var commitSHA: String?
    var committedPaths: [String]
    var committedAt: Date?
    var cleanedAt: Date?
    var retentionReason: String?
    var cancelledAt: Date?
    var ownerProcess: String?
    // Prevent a deleted card from turning a delayed commit into a legacy,
    // unscoped worker commit.
    var deliveryItemID: String?

    var isCountdownActive: Bool {
        state == .scheduled && deadline != nil
    }

    var protectsReplica: Bool {
        guard replicaID != nil, cleanedAt == nil else { return false }
        return state == .scheduled || state == .processing || state == .retained || state == .cancelled
    }

    var shortCommitSHA: String? {
        guard let commitSHA, !commitSHA.isEmpty else { return nil }
        return String(commitSHA.prefix(8))
    }

    func remainingSeconds(at now: Date) -> Int {
        guard state == .scheduled, let deadline else { return 0 }
        return max(0, Int(ceil(deadline.timeIntervalSince(now))))
    }

    static func scheduled(
        attempt: String,
        provenance: ParallelWorkspace.AutoCommitProvenance,
        completedAt: Date,
        delaySeconds: Int = defaultDelaySeconds,
        ownerProcess: String? = nil
    ) -> BotWorkerAutoCommit {
        BotWorkerAutoCommit(
            state: .scheduled,
            delaySeconds: max(1, delaySeconds),
            attempt: attempt,
            completedAt: completedAt,
            deadline: completedAt.addingTimeInterval(TimeInterval(max(1, delaySeconds))),
            replicaID: provenance.replicaID,
            replicaIdentity: provenance.replicaIdentity,
            repoRootPath: provenance.repoRootPath,
            repoDirectoryFingerprint: provenance.repoDirectoryFingerprint,
            gitMetadataFingerprint: provenance.gitMetadataFingerprint,
            baselineBranch: provenance.baselineBranch,
            baselineHeadOID: provenance.baselineHeadOID,
            touchedPaths: provenance.touchedPaths,
            expectedAfterDigests: provenance.expectedAfterDigests,
            commitSHA: nil,
            committedPaths: [],
            committedAt: nil,
            cleanedAt: nil,
            retentionReason: nil,
            cancelledAt: nil,
            ownerProcess: ownerProcess
        )
    }

    static func retained(
        attempt: String,
        reason: String,
        provenance: ParallelWorkspace.AutoCommitProvenance? = nil,
        at now: Date = Date()
    ) -> BotWorkerAutoCommit {
        BotWorkerAutoCommit(
            state: .retained,
            delaySeconds: defaultDelaySeconds,
            attempt: attempt,
            completedAt: now,
            deadline: nil,
            replicaID: provenance?.replicaID,
            replicaIdentity: provenance?.replicaIdentity,
            repoRootPath: provenance?.repoRootPath,
            repoDirectoryFingerprint: provenance?.repoDirectoryFingerprint,
            gitMetadataFingerprint: provenance?.gitMetadataFingerprint,
            baselineBranch: provenance?.baselineBranch,
            baselineHeadOID: provenance?.baselineHeadOID,
            touchedPaths: provenance?.touchedPaths ?? [],
            expectedAfterDigests: provenance?.expectedAfterDigests ?? [:],
            commitSHA: nil,
            committedPaths: [],
            committedAt: nil,
            cleanedAt: nil,
            retentionReason: reason,
            cancelledAt: nil,
            ownerProcess: nil
        )
    }

    static func notApplicable(attempt: String, reason: String? = nil) -> BotWorkerAutoCommit {
        BotWorkerAutoCommit(
            state: .notApplicable,
            delaySeconds: defaultDelaySeconds,
            attempt: attempt,
            completedAt: nil,
            deadline: nil,
            replicaID: nil,
            replicaIdentity: nil,
            repoRootPath: nil,
            repoDirectoryFingerprint: nil,
            gitMetadataFingerprint: nil,
            baselineBranch: nil,
            baselineHeadOID: nil,
            touchedPaths: [],
            expectedAfterDigests: [:],
            commitSHA: nil,
            committedPaths: [],
            committedAt: nil,
            cleanedAt: nil,
            retentionReason: reason,
            cancelledAt: nil,
            ownerProcess: nil
        )
    }
}

/// Snapshot of a Git repository checked before surgical subagent auto-commit.
struct SubagentGitRepoStatus: Equatable, Sendable {
    let isGitRepository: Bool
    let state: String // "none", "merge", "rebase", etc.
    let branch: String?
    let headOID: String?
    let hasConflicts: Bool
}

enum SubagentGitCommitOutcome: Equatable, Sendable {
    case committed(sha: String)
    case noChanges
}

/// Abstraction over local Git operations so production iOS uses libgit2 (`NativeGit.c`)
/// while Windows/Linux regression tests can execute against isolated real temporary Git repos.
protocol SubagentGitCommitter: Sendable {
    func inspectRepository(root: URL) throws -> SubagentGitRepoStatus
    func commitPaths(root: URL, paths: [String], message: String, author: GitAuthor) throws -> SubagentGitCommitOutcome
    func verifyCommitReachable(root: URL, sha: String) throws -> Bool
}

struct NativeSubagentGitCommitter: SubagentGitCommitter {
    func inspectRepository(root: URL) throws -> SubagentGitRepoStatus {
        guard ProjectLayout.descriptor(for: root).isRepository else {
            return SubagentGitRepoStatus(isGitRepository: false, state: "non-git", branch: nil, headOID: nil, hasConflicts: false)
        }
        #if SAUGER_NATIVE_GIT
        let state = (try? RepositoryReport.action(root, "state"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "other"
        let branch = try? RepositoryReport.action(root, "current").trimmingCharacters(in: .whitespacesAndNewlines)
        let head = try? RepositoryReport.action(root, "head-oid").trimmingCharacters(in: .whitespacesAndNewlines)
        let conflictsRaw = (try? RepositoryReport.action(root, "conflicts"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasConflicts = !conflictsRaw.isEmpty && !conflictsRaw.contains("没有冲突")
        return SubagentGitRepoStatus(
            isGitRepository: true,
            state: state,
            branch: branch?.isEmpty == true ? nil : branch,
            headOID: head?.isEmpty == true ? nil : head,
            hasConflicts: hasConflicts
        )
        #else
        throw Failure("当前构建未启用 libgit2 原生 Git 提交支持")
        #endif
    }

    func commitPaths(root: URL, paths: [String], message: String, author: GitAuthor) throws -> SubagentGitCommitOutcome {
        #if SAUGER_NATIVE_GIT
        // A user may have staged a different version during the countdown.
        // Refreshing that index entry would silently discard their selection.
        let status = try PanelGitStatus.load(root)
        let targets = Set(paths)
        guard paths.allSatisfy({ $0.rangeOfCharacter(from:.controlCharacters) == nil }),
              targets.isSubset(of:Set(status.pending.map(\.path))),
              !status.files.contains(where:{ targets.contains($0.path) && $0.index != " " && $0.index != "?" }) else {
            throw Failure("目标路径已暂存、被忽略或状态不明确，请手动核对")
        }
        let cleanMsg = message
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanMsg.isEmpty else { throw Failure("提交说明不能为空") }
        let payload = ([cleanMsg] + paths).joined(separator: "\n")
        let output = try RepositoryReport.action(root, "commit-paths", payload, author: author)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if output == "NO_CHANGES" { return .noChanges }
        if output.hasPrefix("COMMITTED ") {
            let sha = String(output.dropFirst("COMMITTED ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sha.isEmpty else { throw Failure("未返回有效提交号") }
            return .committed(sha: sha)
        }
        throw Failure("本地提交返回异常：\(output)")
        #else
        throw Failure("当前构建未启用 libgit2 原生 Git 提交支持")
        #endif
    }

    func verifyCommitReachable(root: URL, sha: String) throws -> Bool {
        #if SAUGER_NATIVE_GIT
        let output = try RepositoryReport.action(root, "verify-commit", sha)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return output == "REACHABLE"
        #else
        return false
        #endif
    }
}

/// Manages 120-second post-success local Git auto-commit and exclusive temporary replica
/// cleanup strictly for Sauger Bot-created subagents.
///
/// Safety invariants:
/// - Applies ONLY to writable Bot subagents (never normal project chats, projects, user worktrees, or branches).
/// - Commits ONLY that subagent's exact verified paths (never bundles unrelated staged/unstaged changes).
/// - Never pushes to any remote.
/// - Verifies commit reachability in the local repo BEFORE releasing the temporary replica.
/// - Never creates empty commits when there are zero changes.
/// - Fails closed (retains replica & files with clear reason) on non-Git, conflict, failure,
///   unclear provenance, in-use, re-dispatch, unfinished subtasks, pending review, or commit error.
/// - Preserves BotWorker record, project entry points, history, artifacts, and commit SHA.
final class BotSubagentAutoCommitManager: @unchecked Sendable {
    static let shared = BotSubagentAutoCommitManager()

    struct ProcessingReport: Equatable, Sendable {
        var committed: [String] = []
        var skippedNoChanges: [String] = []
        var retained: [String: String] = [:]
        var deferred: [String] = []
    }

    private let store: BotStore
    private let committer: any SubagentGitCommitter
    private let clock: @Sendable () -> Date
    private let replicaReleaser: @Sendable (UUID, String) throws -> Bool
    private let directoryFingerprinter: @Sendable (URL) throws -> String
    private let gitFingerprinter: @Sendable (URL) throws -> String?
    private let isWorkerInUse: @Sendable (_ botID: String, _ workerID: String) -> Bool
    private let processID: String
    private let gate = NSLock()
    private var inFlightWorkerIDs = Set<String>()

    init(
        store: BotStore = .shared,
        committer: any SubagentGitCommitter = NativeSubagentGitCommitter(),
        clock: @escaping @Sendable () -> Date = { Date() },
        replicaReleaser: @escaping @Sendable (UUID, String) throws -> Bool = { id, identity in
            try ParallelWorkspace.releaseRetainedReplica(id: id, expectedIdentity: identity)
        },
        directoryFingerprinter: @escaping @Sendable (URL) throws -> String = { url in
            try BotWorkspace.directoryFingerprint(url)
        },
        gitFingerprinter: @escaping @Sendable (URL) throws -> String? = { url in
            try BotWorkspace.gitFingerprint(url)
        },
        isWorkerInUse: @escaping @Sendable (_ botID: String, _ workerID: String) -> Bool = { _, _ in false },
        processID: String = UUID().uuidString
    ) {
        self.store = store
        self.committer = committer
        self.clock = clock
        self.replicaReleaser = replicaReleaser
        self.directoryFingerprinter = directoryFingerprinter
        self.gitFingerprinter = gitFingerprinter
        self.isWorkerInUse = isWorkerInUse
        self.processID = processID
    }

    /// Creates the initial post-completion `BotWorkerAutoCommit` descriptor for a Bot subagent.
    static func initialPlan(
        attempt: String,
        writable: Bool,
        workspaceMode: Workspace.Mode,
        provenance: ParallelWorkspace.AutoCommitProvenance?,
        completedAt: Date,
        delaySeconds: Int = BotWorkerAutoCommit.defaultDelaySeconds,
        ownerProcess: String? = nil
    ) -> BotWorkerAutoCommit {
        guard writable else {
            return .notApplicable(attempt: attempt, reason: "只读子代理不涉及本地提交")
        }
        guard workspaceMode == .project else {
            return .retained(
                attempt: attempt,
                reason: "Bot 独立工作空间未绑定 Git 项目，已保留现场，未自动提交",
                provenance: provenance,
                at: completedAt
            )
        }
        guard let provenance else {
            return .retained(
                attempt: attempt,
                reason: "缺少子代理路径与基线来源信息，已保留现场，未自动提交或清理",
                at: completedAt
            )
        }
        guard let gitFP = provenance.gitMetadataFingerprint, !gitFP.isEmpty, gitFP != "none" else {
            return .retained(
                attempt: attempt,
                reason: "原项目目录不是 Git 仓库，已保留现场，未自动提交或清理",
                provenance: provenance,
                at: completedAt
            )
        }
        if provenance.unsafeBaseline == true {
            return .retained(attempt:attempt, reason:"合并前目标文件已有改动或无法核对，已保留现场，未自动提交",
                             provenance:provenance,at:completedAt)
        }
        return .scheduled(
            attempt: attempt,
            provenance: provenance,
            completedAt: completedAt,
            delaySeconds: delaySeconds,
            ownerProcess: ownerProcess
        )
    }

    /// Recovers any `.processing` entries left over from a prior app process crash without
    /// duplicating commits: if a commit SHA was already written and verified reachable, finishes
    /// replica cleanup; otherwise marks `.retained` for user inspection.
    func recoverInterruptedProcessing(botID: String) {
        let owner = BotWorkers(botID: botID, project: "", endpoint: "", store: store)
        guard let list = try? owner.list(allScopes: true) else { return }
        for worker in list {
            guard let ac = worker.autoCommit, ac.state == .processing, ac.ownerProcess != processID else { continue }
            let scoped = BotWorkers(botID: botID, project: worker.project, endpoint: worker.endpoint, store: store)
            if let sha = ac.commitSHA, BotDeliveryCommit.validSHA(sha),
               worker.status == .completed, worker.attempt == ac.attempt, worker.writable,
               let rootPath = ac.repoRootPath, let fp = ac.repoDirectoryFingerprint,
               worker.rootFingerprint == nil || worker.rootFingerprint == fp,
               let git = ac.gitMetadataFingerprint, git != "none",
               (try? directoryFingerprinter(URL(fileURLWithPath:rootPath))) == fp,
               (try? gitFingerprinter(URL(fileURLWithPath:rootPath))) == git,
               (try? committer.verifyCommitReachable(root: URL(fileURLWithPath: rootPath), sha: sha)) == true {
                var cleanedAt: Date? = ac.cleanedAt
                if cleanedAt == nil, let rid = ac.replicaID, let rIdentity = ac.replicaIdentity {
                    _ = try? replicaReleaser(rid, rIdentity)
                    cleanedAt = clock()
                }
                _ = try? scoped.updateAutoCommit(workerID: worker.id, expectedAttempt: ac.attempt) { w, now in
                    w.autoCommit?.state = .committed
                    w.autoCommit?.cleanedAt = cleanedAt ?? now
                    w.autoCommit?.ownerProcess = nil
                    return true
                }
            } else {
                _ = try? scoped.updateAutoCommit(workerID: worker.id, expectedAttempt: ac.attempt) { w, _ in
                    w.autoCommit?.state = .retained
                    w.autoCommit?.retentionReason = "上次自动提交在应用退出时中断，已保留现场以防重复提交"
                    w.autoCommit?.ownerProcess = nil
                    return true
                }
            }
        }
    }

    /// Cancels a scheduled countdown for a Bot worker before it fires.
    @discardableResult
    func cancel(botID: String, worker: BotWorker, reason: String = "已取消自动提交，保留现场与本地变更") throws -> BotWorker {
        let scoped = BotWorkers(botID: botID, project: worker.project, endpoint: worker.endpoint, store: store)
        return try scoped.cancelAutoCommit(worker, reason: reason, now: clock())
    }

    /// Scans all Bots and processes every overdue Bot subagent auto-commit safely.
    @discardableResult
    func processAllDue(author: GitAuthor, busyBotIDs: Set<String> = []) -> ProcessingReport {
        var combined = ProcessingReport()
        let bots = (try? store.bots()) ?? []
        for bot in bots {
            let sub = processDue(botID: bot.id, botName: bot.name, author: author, botBusy: busyBotIDs.contains(bot.id))
            combined.committed += sub.committed
            combined.skippedNoChanges += sub.skippedNoChanges
            for (k, v) in sub.retained { combined.retained[k] = v }
            combined.deferred += sub.deferred
        }
        return combined
    }

    /// Processes all due Bot subagents belonging to one Bot.
    @discardableResult
    func processDue(
        botID: String,
        botName: String = "Sauger Bot",
        author: GitAuthor,
        botBusy: Bool = false
    ) -> ProcessingReport {
        recoverInterruptedProcessing(botID: botID)
        var report = ProcessingReport()
        let owner = BotWorkers(botID: botID, project: "", endpoint: "", store: store)
        guard let workers = try? owner.list(allScopes: true) else { return report }
        let now = clock()
        for worker in workers {
            guard let ac = worker.autoCommit, ac.state == .scheduled else { continue }
            guard let deadline = ac.deadline, now >= deadline else {
                report.deferred.append(worker.id)
                continue
            }
            processOne(worker: worker, botID: botID, botName: botName, author: author, botBusy: botBusy, report: &report)
        }
        return report
    }

    private func processOne(
        worker: BotWorker,
        botID: String,
        botName: String,
        author: GitAuthor,
        botBusy: Bool,
        report: inout ProcessingReport
    ) {
        gate.lock()
        let acquired = inFlightWorkerIDs.insert(worker.id).inserted
        gate.unlock()
        guard acquired else {
            report.deferred.append(worker.id)
            return
        }
        defer {
            gate.lock()
            inFlightWorkerIDs.remove(worker.id)
            gate.unlock()
        }

        let scoped = BotWorkers(botID: botID, project: worker.project, endpoint: worker.endpoint, store: store)
        guard let expectedAttempt = worker.autoCommit?.attempt else { return }

        // Atomically claim `.scheduled` -> `.processing` so concurrent ticks can never double-commit.
        let claimed: BotWorker?
        do {
            claimed = try scoped.updateAutoCommit(workerID: worker.id, expectedAttempt: expectedAttempt) { record, _ in
                guard var ac = record.autoCommit,
                      ac.state == .scheduled,
                      let deadline = ac.deadline,
                      self.clock() >= deadline else { return false }
                guard record.status == .completed, record.attempt == ac.attempt else {
                    ac.state = .retained
                    ac.retentionReason = "子代理状态非已完成或已被重新派工，已保留现场"
                    record.autoCommit = ac
                    return true
                }
                ac.state = .processing
                ac.ownerProcess = self.processID
                record.autoCommit = ac
                return true
            }
        } catch {
            return
        }
        guard let activeWorker = claimed, let ac = activeWorker.autoCommit else { return }
        if ac.state == .retained {
            report.retained[activeWorker.id] = ac.retentionReason ?? "状态已变更"
            return
        }
        guard ac.state == .processing, ac.ownerProcess == processID else { return }

        func retain(_ reason: String) {
            _ = try? scoped.updateAutoCommit(workerID: activeWorker.id, expectedAttempt: expectedAttempt) { record, _ in
                record.autoCommit?.state = .retained
                record.autoCommit?.retentionReason = reason
                record.autoCommit?.ownerProcess = nil
                return true
            }
            report.retained[activeWorker.id] = reason
        }

        // Guardrail 1: Must not be in use / busy
        do { try BotWorkerPermit.validateCommit(activeWorker,store:store) }
        catch { retain(error.localizedDescription); return }
        if botBusy || isWorkerInUse(botID, activeWorker.id) || activeWorker.status != .completed {
            retain("当前 Bot 或子代理正在使用中，已保留现场，未自动提交或清理")
            return
        }

        // Guardrail 2: Must not have pending review gates
        guard let pendingGates = try? BotGates.list(botID: botID, store: store).filter(\.pending) else {
            retain("无法核对待审核决策，已保留现场")
            return
        }
        if !pendingGates.isEmpty {
            retain("存在 \(pendingGates.count) 项待审核决策，已保留现场，未自动提交或清理")
            return
        }

        // Guardrail 3: Must not have unfinished subtasks / active DAG dispatches
        guard let activeRuns = try? BotRuns(store: store).list(botID: botID) else {
            retain("无法核对任务组，已保留现场")
            return
        }
        let hasUnfinishedSubtasks = activeRuns.contains { run in
            let matchesWorker = run.dispatches.contains { $0.workerID == activeWorker.id }
            guard matchesWorker else { return false }
            return run.jobs.contains { $0.status == .dispatched || $0.status == .pending }
        }
        if hasUnfinishedSubtasks {
            retain("关联任务组仍有未完成子任务，已保留现场，未自动提交或清理")
            return
        }

        // Guardrail 4: Provenance (directory path, directory identity, git metadata identity, baseline)
        guard let rootPath = ac.repoRootPath, !rootPath.isEmpty,
              let expectedDirFP = ac.repoDirectoryFingerprint, !expectedDirFP.isEmpty,
              let expectedGitFP = ac.gitMetadataFingerprint, !expectedGitFP.isEmpty else {
            retain("原任务路径身份或基线来源不明，已保留现场，未自动提交或清理")
            return
        }
        let repoRoot = URL(fileURLWithPath: rootPath, isDirectory: true)
        guard activeWorker.writable, activeWorker.rootFingerprint == nil || activeWorker.rootFingerprint == expectedDirFP,
              let liveDirFP = try? directoryFingerprinter(repoRoot), liveDirFP == expectedDirFP else {
            retain("原项目目录已不存在或被替换，已保留现场，未自动提交或清理")
            return
        }
        guard let liveGitFP = try? gitFingerprinter(repoRoot), liveGitFP != "none", liveGitFP == expectedGitFP else {
            retain("原目录的 Git 仓库结构已变化或非 Git 仓库，已保留现场，未自动提交或清理")
            return
        }

        // Guardrail 5: Live Git repository health, conflicts, branch & HEAD baseline
        let gitStatus: SubagentGitRepoStatus
        do {
            gitStatus = try committer.inspectRepository(root: repoRoot)
        } catch {
            retain("无法检查本地 Git 仓库状态：\(error.localizedDescription)，已保留现场")
            return
        }
        guard gitStatus.isGitRepository else {
            retain("目标目录不是有效 Git 仓库，已保留现场，未自动提交或清理")
            return
        }
        guard gitStatus.state == "none", !gitStatus.hasConflicts else {
            retain("仓库存在未解决冲突或正在合并/变基（状态：\(gitStatus.state)），已保留现场")
            return
        }
        guard let expectedBranch = ac.baselineBranch, !expectedBranch.isEmpty,
              let expectedHead = ac.baselineHeadOID, !expectedHead.isEmpty else {
            retain("分支或基线提交不明确，已保留现场")
            return
        }
        if gitStatus.branch != expectedBranch {
            retain("仓库当前分支已从「\(expectedBranch)」变为「\(gitStatus.branch ?? "分离 HEAD")」，已保留现场")
            return
        }
        if gitStatus.headOID != expectedHead {
            retain("仓库 HEAD 提交已发生外部变更，已保留现场以防覆盖或冲突")
            return
        }

        // Guardrail 6: No changes => do NOT create an empty commit; clean ONLY exclusive temp replica
        if ac.touchedPaths.isEmpty {
            let cleanedAt = releaseExclusiveReplicaIfNeeded(ac)
            _ = try? scoped.updateAutoCommit(workerID: activeWorker.id, expectedAttempt: expectedAttempt) { record, now in
                record.autoCommit?.state = .skippedNoChanges
                record.autoCommit?.cleanedAt = cleanedAt ?? now
                record.autoCommit?.retentionReason = "子代理未产生文件变更，已跳过空提交并清理临时副本"
                record.autoCommit?.ownerProcess = nil
                return true
            }
            report.skippedNoChanges.append(activeWorker.id)
            return
        }

        // Guardrail 7: Verify every touched path still matches THIS subagent's exact post-merge content
        let workspace: Workspace
        do {
            workspace = try Workspace(repoRoot, mode: .project)
        } catch {
            retain("无法校验目标工作区：\(error.localizedDescription)，已保留现场")
            return
        }
        func verifyPaths() throws {
            for path in ac.touchedPaths {
                guard let expectedDigest = ac.expectedAfterDigests[path] else {
                    throw Failure("文件「\(path)」缺少基线摘要，来源不明，已保留现场")
                }
                let fileURL = try workspace.url(path)
                let exists = FileManager.default.fileExists(atPath: fileURL.path)
                if let expectedDigest {
                    guard exists else {
                        throw Failure("文件「\(path)」在子代理完成后已被移除，存在冲突，已保留现场")
                    }
                    let currentText = try workspace.read(path)
                    let currentDigest = NativeZip.digest(Data(currentText.utf8))
                    guard currentDigest == expectedDigest else {
                        throw Failure("文件「\(path)」在子代理完成后已被其他修改改动，存在冲突，已保留现场")
                    }
                } else {
                    guard !exists else {
                        throw Failure("子代理删除的文件「\(path)」已重新出现，存在冲突，已保留现场")
                    }
                }
            }
        }

        // Guardrail 8: Execute surgical local Git commit (ONLY touchedPaths; NEVER push; NEVER sweep unrelated staged/unstaged changes)
        let effectiveAuthor: GitAuthor = {
            let trimmedName = author.trimmedName
            let trimmedEmail = author.trimmedEmail
            if !trimmedName.isEmpty && trimmedEmail.contains("@") {
                return GitAuthor(name: trimmedName, email: trimmedEmail)
            }
            let safeBot = botName.trimmingCharacters(in: .whitespacesAndNewlines)
            return GitAuthor(name: safeBot.isEmpty ? "Sauger Bot" : safeBot, email: "bot@sauger.local")
        }()
        let commitMessage = "bot(\(activeWorker.taskName)): 自动本地提交子代理变更 [worker:\(activeWorker.id.prefix(8))]"

        let outcome: SubagentGitCommitOutcome
        do {
            outcome = try GitOperations.withLock {
                try store.transaction {
                    guard try directoryFingerprinter(repoRoot) == expectedDirFP,
                          try gitFingerprinter(repoRoot) == expectedGitFP,
                          try committer.inspectRepository(root:repoRoot) == gitStatus else {
                        throw Failure("提交前目录或仓库基线发生变化")
                    }
                    try verifyPaths()
                    try BotWorkerPermit.validateCommit(activeWorker,store:store)
                    return try committer.commitPaths(root: repoRoot, paths: ac.touchedPaths, message: commitMessage, author: effectiveAuthor)
                }
            }
        } catch {
            retain("自动本地提交失败：\(error.localizedDescription)，已保留现场与临时副本")
            return
        }

        switch outcome {
        case .noChanges:
            let cleanedAt = releaseExclusiveReplicaIfNeeded(ac)
            _ = try? scoped.updateAutoCommit(workerID: activeWorker.id, expectedAttempt: expectedAttempt) { record, now in
                record.autoCommit?.state = .skippedNoChanges
                record.autoCommit?.cleanedAt = cleanedAt ?? now
                record.autoCommit?.retentionReason = "与 HEAD 无实际差异，未创建空提交，已清理临时副本"
                record.autoCommit?.ownerProcess = nil
                return true
            }
            report.skippedNoChanges.append(activeWorker.id)

        case .committed(let sha):
            // Guardrail 9: Verify commit is reachable in local repo BEFORE cleaning replica!
            let reachable: Bool
            do {
                reachable = try committer.verifyCommitReachable(root: repoRoot, sha: sha)
            } catch {
                reachable = false
            }
            guard reachable, BotDeliveryCommit.validSHA(sha) else {
                retain("本地提交（\(sha.prefix(8))）未能通过可达性验证，已保留现场与临时副本")
                return
            }

            // Persist committed SHA FIRST to make crash recovery idempotent, then clean ONLY exclusive temp replica.
            let committedNow = clock()
            let saved = try? scoped.updateAutoCommit(workerID: activeWorker.id, expectedAttempt: expectedAttempt) { record, _ in
                guard record.autoCommit == ac else { return false }
                record.autoCommit?.state = .committed
                record.autoCommit?.commitSHA = sha
                record.autoCommit?.committedPaths = ac.touchedPaths
                record.autoCommit?.committedAt = committedNow
                record.autoCommit?.retentionReason = nil
                record.autoCommit?.ownerProcess = nil
                return true
            }

            guard saved?.autoCommit?.state == .committed, saved?.autoCommit?.commitSHA == sha else {
                report.retained[activeWorker.id] = "提交已生成但无法保存完整记录，已保留现场，请核对 \(sha)"
                return
            }
            let cleanedAt = releaseExclusiveReplicaIfNeeded(ac)
            _ = try? scoped.updateAutoCommit(workerID: activeWorker.id, expectedAttempt: expectedAttempt) { record, _ in
                record.autoCommit?.cleanedAt = cleanedAt
                return true
            }
            report.committed.append(activeWorker.id)
        }
    }

    private func releaseExclusiveReplicaIfNeeded(_ ac: BotWorkerAutoCommit) -> Date? {
        guard let replicaID = ac.replicaID, let replicaIdentity = ac.replicaIdentity else {
            return clock()
        }
        do {
            _ = try replicaReleaser(replicaID, replicaIdentity)
            return clock()
        } catch {
            // Replica removal failed; commit itself already succeeded & is recorded safely.
            return nil
        }
    }
}
