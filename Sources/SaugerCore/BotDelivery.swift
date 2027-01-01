import Foundation

/// Durable delivery data lives in the card's atomic record. Runs, gates and
/// workers remain the authorities for dispatch state, decisions and results.
struct BotDelivery: Codable, Equatable, Sendable {
    struct Origin: Codable, Equatable, Sendable {
        let botID: String
        let chat: String
        let project: String
        let endpoint: String
        let model: String
        let fingerprint: String?
    }

    struct Wait: Codable, Equatable, Sendable {
        let reason: String
        let wake: String
    }

    enum Level: String, Codable, Sendable {
        case inspection, build, test, simulation, device
        var title: String {
            switch self {
            case .inspection: return "检查"
            case .build: return "编译"
            case .test: return "测试"
            case .simulation: return "模拟"
            case .device: return "真机"
            }
        }
    }

    struct File: Codable, Hashable, Sendable {
        let path: String
        let size: Int64
        let modified: Date
        // Older records and ordinary workspace files have no external artifact authority.
        let artifact: FileShareLink.Target?

        init(_ path: String, in workspace: Workspace) throws {
            let url = try workspace.url(path)
            let attrs = try FileManager.default.attributesOfItem(atPath:url.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  let bytes = attrs[.size] as? NSNumber, let date = attrs[.modificationDate] as? Date else {
                throw Failure("交付文件不可用")
            }
            self.path = path
            size = bytes.int64Value
            modified = date
            artifact = nil
        }

        private init(_ target: FileShareLink.Target, size: Int64, modified: Date) {
            path = target.path
            self.size = size
            self.modified = modified
            artifact = target
        }

        private static func permitsIPA(_ path: String, in workspace: Workspace) -> Bool {
            let parts = path.components(separatedBy: "/")
            guard workspace.mode == .project, parts.count == 3, parts[0] == ProjectLayout.containerIPAName,
                  parts[1].hasPrefix("NativeBuild-"), UUID(uuidString:String(parts[1].dropFirst("NativeBuild-".count))) != nil,
                  parts[2].lowercased().hasSuffix(".ipa") else { return false }
            let layout = ProjectLayout.descriptor(for:workspace.root)
            return layout.layout == .containerGit && layout.worktreeURL.path == workspace.root.path
        }

        /// Only explicit delivery operations can resolve an IPA outside main/.
        /// Patrol and ordinary files keep using Workspace.url exclusively.
        static func evidence(_ path: String, in workspace: Workspace, expectedSHA256: String? = nil) throws -> File {
            guard permitsIPA(path,in:workspace) else {
                guard expectedSHA256 == nil else { throw Failure("expected_sha256 仅用于本项目 IPA/NativeBuild-<UUID>/<文件>.ipa") }
                return try File(path,in:workspace)
            }
            let token = try FileShareLink.workspaceToken(for:workspace)
            let verified = try FileShareLink.resolveFile(path,in:workspace)
            guard verified.isBuildArtifact, verified.relativePath == path, verified.byteCount > 0,
                  let date = try FileManager.default.attributesOfItem(atPath:verified.url.path)[.modificationDate] as? Date,
                  try FileShareLink.workspaceToken(for:workspace) == token else { throw Failure("构建产物或工作树已变化") }
            if let expectedSHA256,
               try FileShareLink.validateHex(expectedSHA256,exactLength:64,label:"预期 SHA-256") != verified.sha256 {
                throw Failure("交付产物 SHA-256 与预期不符，请重新核验")
            }
            let target = FileShareLink.Target(path:path, scope:FileShareLink.scopeID(for:workspace),
                                              workspaceToken:token, sha256:verified.sha256)
            return File(target,size:verified.byteCount,modified:date)
        }

        private func matches(_ target: FileShareLink.Target, in workspace: Workspace) -> Bool {
            target.path == path && Self.permitsIPA(path,in:workspace) &&
            target.scope == FileShareLink.scopeID(for:workspace) &&
            target.workspaceToken == (try? FileShareLink.workspaceToken(for:workspace))
        }

        func snapshot(in workspace: Workspace) throws -> FileShareLink.Snapshot {
            guard let artifact, matches(artifact,in:workspace) else { throw Failure("原项目或构建产物不可用") }
            let copy = try FileShareLink.createSnapshot(for:artifact,in:workspace)
            guard copy.byteCount == size else { throw Failure("交付文件大小不符") }
            return copy
        }

        func current(in workspace: Workspace?) -> Bool {
            guard let workspace else { return false }
            if let artifact {
                guard matches(artifact,in:workspace),
                      let actual = try? FileShareLink.resolveFile(path,in:workspace) else { return false }
                return actual.isBuildArtifact && actual.byteCount == size && actual.sha256 == artifact.sha256
            }
            return (try? File(path,in:workspace)) == self
        }
    }

    struct Check: Codable, Equatable, Sendable {
        let date: Date
        let level: Level
        let passed: Bool
        let evidence: String
        let file: File?
    }

    struct Goal: Codable, Equatable, Identifiable, Sendable {
        var id = UUID().uuidString
        let name: String
        let criterion: String
        let steps: String
        let required: Level
        var checks = [Check]()

        // Older guides suggested putting the artifact path and hash in prose.
        // That can signal a missing receipt, but never establish a valid version.
        func needsArtifact(for evidence: String) -> Bool {
            evidence.localizedCaseInsensitiveContains("IPA/NativeBuild-") ||
            checks.contains { $0.file?.artifact != nil || $0.evidence.localizedCaseInsensitiveContains("IPA/NativeBuild-") }
        }

        func gap(in workspace: Workspace?) -> String? {
            gap { $0.current(in:workspace) }
        }

        func gap(current: (File) -> Bool) -> String? {
            guard let check = checks.last else { return "尚未检验" }
            guard check.passed else { return "未通过 · " + String(check.evidence.prefix(240)) }
            guard check.level == required else { return "仅有\(check.level.title)证据，缺少\(required.title)验证" }
            if check.file?.artifact == nil && needsArtifact(for:check.evidence) { return "缺少构建 IPA 文件凭据，请用 item_check 的 file 重新核验" }
            if let file = check.file, !current(file) { return "文件失效或已变化 · " + file.path }
            return nil
        }
    }

    var origin: Origin?
    var key: String?
    var goals = [Goal]()
    var files = [File]()
    var commits = [String]()
    var workerIDs = [String]()
    var dispatchAttempts: [String:String]?
    var workerPermits: [String:BotWorkerPermit]?
    var generation: UUID?
    var wait: Wait?
    // Persisted receipts make re-projection after a crash harmless.
    var receipts = Set<String>()
    var gates = Set<String>()
    var authorized = false
    var jobs = Set<String>()
    var claim: String?
    var reviews = 0
    var pendingReview = false

    mutating func suspend(preserveWait: Bool = false) {
        generation = nil
        authorized = false
        jobs = []
        claim = nil
        pendingReview = false
        if !preserveWait { wait = nil }
    }

    static func checked(_ raw: String, limit: Int = 2048) throws -> String {
        let value = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains("\0"), value.utf8.count <= limit else {
            throw Failure("任务字段为空、包含空字符或超过 \(limit) 字节")
        }
        return value
    }

    static func normalized(_ text: String) -> String {
        text.split(whereSeparator:\.isWhitespace).joined(separator:" ").lowercased()
    }

    /// The caller supplies a stable per-request key, independent of tool call
    /// IDs. A run is never associated with two cards, even after reassignment.
    @discardableResult
    static func record(_ origin: Origin, title: String, detail: String = "", key: String,
                       runID: String? = nil, reuseTitle: Bool = true, store: BotStore = .shared) throws -> BotItem {
        try store.transaction {
            let key = try checked(key,limit:256)
            let cards = try BotItems.all(store)
            if let runID {
                let run = try BotRuns(store:store).load(runID)
                guard run.botID == origin.botID, run.scopeProject == nil || run.scopeProject == origin.project else {
                    throw Failure("任务组不属于此 Bot 或工作空间")
                }
                if let card = cards.first(where:{ $0.runID == runID }) {
                    guard card.botID == origin.botID else { throw Failure("此任务已转交，请在接收方任务中心查看") }
                    return card
                }
            }
            if let card = cards.first(where:{ card in
                guard card.creatorID == origin.botID, card.chatID == origin.chat,
                      (card.originalProject ?? card.delivery?.origin?.project) == origin.project else { return false }
                return card.delivery?.key == key ||
                    (reuseTitle && !card.status.closed && normalized(card.title) == normalized(title) && card.runID == nil)
            }) {
                guard card.botID == origin.botID else { throw Failure("原任务已转交，不重复建卡") }
                if let runID, runID != card.runID {
                    guard card.runID == nil, !card.status.closed else { throw Failure("该指令已关联其他任务，请检查原卡片") }
                    return try BotItems.mutate(card.id,revision:card.revision,store:store) {
                        $0.runID = runID
                        try $0.record(.edit,"关联任务组 " + runID)
                    }
                }
                return card
            }
            var card = BotItem(botID:origin.botID,title:title,detail:detail,chatID:origin.chat,runID:runID)
            card.delivery = Self(origin:origin,key:key)
            return try BotItems.create(card,store:store)
        }
    }

    static func runTitle(_ run: BotRun) -> String {
        String(run.objective.split(whereSeparator:\.isWhitespace).joined(separator:" ").prefix(100))
    }

    /// Only a host-approved run_execute or an explicit user start can grant
    /// further execution. An answer or a worker report never enlarges the set.
    @discardableResult
    static func start(_ run: BotRun, origin: Origin, store: BotStore = .shared) throws -> BotItem {
        try store.transaction {
            let item = try record(origin,title:runTitle(run),key:run.id,runID:run.id,store:store)
            guard !item.status.closed, !item.assignedToMe, item.paused != true, item.handoff == nil,
                  !run.jobs.contains(where:{ $0.activeDispatchID != nil }),
                  !run.dispatches.contains(where:\.uncheckedInterruption),
                  item.creatorID == origin.botID,
                  try BotRuns(store:store).load(run.id) == run else { throw Failure("任务已关闭、转交或计划已改变") }
            return try BotItems.mutate(item.id,revision:item.revision,store:store) { card in
                var data = card.delivery ?? Self()
                data.origin = origin
                data.generation = UUID()
                data.authorized = true
                data.jobs = Set(run.jobs.map(\.id))
                data.reviews = 0
                data.pendingReview = true
                data.claim = nil
                data.wait = nil
                card.delivery = data
                try card.setStatus(data.gates.isEmpty ? .working : .needsYou,note:"运行已授权任务组 · " + run.id)
            }
        }
    }

    static func relatedWorkers(_ item: BotItem, store: BotStore) throws -> [BotWorker] {
        guard let data = item.delivery, let origin = data.origin else { return [] }
        let workers = try BotWorkers(botID:origin.botID,project:origin.project,endpoint:origin.endpoint,store:store).list()
        let taken = Set(try BotItems.list(botID:origin.botID,store:store).filter { $0.id != item.id }
            .flatMap { $0.delivery?.workerIDs ?? [] })
        return workers.filter {
            data.workerIDs.contains($0.id) ||
                ($0.originConversationID == origin.chat && $0.status == .running && !taken.contains($0.id))
        }
    }

    /// Re-read live records under the same lock as the final status write.
    static func gaps(_ item: BotItem, workspace: Workspace?, store: BotStore = .shared) throws -> [String] {
        try assessment(item,workspace:workspace,store:store).gaps
    }

    struct Assessment: Sendable {
        var gaps = [String]()
        var goalGaps = [String:String]()
        var current = [File:Bool]()
    }

    /// A linked IPA and its goal usually refer to the same large file. Verify it
    /// once within this read only. Completion always starts a fresh assessment.
    static func assessment(_ item: BotItem, workspace: Workspace?, store: BotStore = .shared) throws -> Assessment {
        let data = item.delivery ?? Self()
        var result = Assessment()
        func current(_ file: File) -> Bool {
            if let cached = result.current[file] { return cached }
            let valid = file.current(in:workspace)
            result.current[file] = valid
            return valid
        }
        var gaps = [String]()
        for goal in data.goals {
            if let gap = goal.gap(current:current) {
                result.goalGaps[goal.id] = gap
                gaps.append(goal.name + " · " + gap)
            }
        }
        if data.goals.isEmpty { gaps.append("缺少交付目标与验收标准") }
        if item.paused == true { gaps.append("待办已暂停") }
        for file in data.files {
            if !current(file) { gaps.append("交付文件失效或已变化 · " + file.path) }
            else if let artifact = file.artifact, !data.goals.contains(where:{ $0.checks.last?.file?.artifact == artifact }) {
                gaps.append("该版本尚无对应的文件验收记录 · " + file.path)
            }
        }
        if let wait = data.wait { gaps.append(wait.reason + " · 等待 " + wait.wake) }
        let run = try item.runID.map { try BotRuns(store:store).load($0) }
        if let run {
            for gate in run.gates ?? [] where gate.pending {
                gaps.append("待答决策 · " + gate.question)
            }
            if run.jobs.isEmpty { gaps.append("任务组尚无执行步骤") }
            for job in run.jobs where job.status != .completed {
                gaps.append(job.title + " · " + (job.blockReason ?? job.status.rawValue))
            }
            if run.dispatches.contains(where:{ $0.status == .running }) { gaps.append("仍有派发等待结果") }
        }
        let workers = try relatedWorkers(item,store:store)
        for worker in workers where worker.status == .running || item.unchecked(worker,in:run) ||
            (worker.status == .failed && item.runID == nil) {
            gaps.append(worker.taskName + " · " + worker.status.title)
        }
        result.gaps = gaps
        return result
    }

    static func requireComplete(_ item: BotItem, workspace: Workspace?, store: BotStore) throws {
        if let fingerprint = item.delivery?.origin?.fingerprint, let workspace {
            guard try BotWorkspace.directoryFingerprint(workspace.root) == fingerprint else {
                throw Failure("原工作空间已更换，请重新检查证据")
            }
        }
        let remaining = try gaps(item,workspace:workspace,store:store)
        guard remaining.isEmpty else { throw Failure("尚不能结单\n" + remaining.prefix(12).joined(separator:"\n")) }
    }

    @discardableResult
    static func complete(_ item: BotItem, workspace: Workspace?, store: BotStore = .shared) throws -> BotItem {
        try BotItems.mutate(item.id,revision:item.revision,store:store) { card in
            guard !card.status.closed, card.status != .planned else { throw Failure("任务尚未启动或已经关闭") }
            try requireComplete(card,workspace:workspace,store:store)
            try card.setStatus(.done,note:"全部目标已逐项核验")
        }
    }
}
