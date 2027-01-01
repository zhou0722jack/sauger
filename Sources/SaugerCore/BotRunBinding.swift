import Foundation

/// Per-coordinator durable selection and exclusive mutation authority over a `BotRun`.
/// Each coordinator is scoped by `(botID, conversation, project, endpoint)`.
/// No global selected run exists; all state lives in `BotStore` under `run-bindings-v1`.
enum BotRunBinding {
    private static let storageKey = "run-bindings-v1"
    private static let currentVersion = 1
    private static let maxBindings = 4096
    private static let maxReviewBytes = 128 * 1024

    struct Coordinator: Codable, Hashable, Sendable {
        let botID: String
        let conversation: String
        let project: String
        let endpoint: String

        init(botID: String, conversation: String, project: String, endpoint: String) throws {
            self.botID = try BotRunBinding.validateToken(botID, limit: 256, message: "Bot 标识无效")
            self.conversation = try BotRunBinding.validateToken(conversation, limit: 256, message: "会话标识无效")
            self.project = try BotRunBinding.validateProject(project)
            self.endpoint = try BotRunBinding.validateEndpoint(endpoint)
        }

        var label: String { "\(project) · \(endpoint) · \(conversation)" }
    }

    struct Binding: Codable, Equatable, Sendable {
        let coordinator: Coordinator
        let runID: String
        let boundAt: Date
        let updatedAt: Date

        var botID: String { coordinator.botID }
        var conversation: String { coordinator.conversation }
        var project: String { coordinator.project }
        var endpoint: String { coordinator.endpoint }
    }

    private struct Ledger: Codable, Equatable, Sendable {
        var version: Int = BotRunBinding.currentVersion
        var bindings: [Binding] = []
    }

    private enum RunState: Equatable {
        case missing
        case foreign
        case owned(BotRun)
    }

    private struct Snapshot: Equatable {
        let bot: BotIdentity
        let policy: BotPolicy
        let coordBinding: Binding?
        let targetOwner: Binding?
        let targetRun: BotRun
        let oldRunState: RunState?
    }

    static let readOnlyNames: Set<String> = ["run_current"]
    static let names = Set(specs().compactMap { $0["name"] as? String })

    static func specs() -> [Object] {
        [
            Tools.function(
                "run_current",
                "Inspect the persisted run currently bound to this coordinator conversation. Returns bound=false when unbound."
            ),
            Tools.function(
                "run_use",
                "Bind this coordinator conversation to an existing run of this Bot within the authorized project. Busy runs are refused. A legacy run without a workspace or owner needs a user-selected target.",
                ["run_id": "string"]
            ),
            Tools.function(
                "run_unbind",
                "Clear this coordinator conversation's active run binding without deleting or cancelling the run. Refuses busy runs. Optional run_id checks the expected current binding.",
                ["run_id": "string"],
                optional: ["run_id"]
            )
        ]
    }

    /// True when the durable ledger shows any in-flight job or running dispatch.
    /// Note: `BotDAG.owners` is private, so callers may also enforce live scheduler checks.
    static func isBusy(_ run: BotRun) -> Bool {
        run.jobs.contains { $0.status == .dispatched || $0.activeDispatchID != nil }
            || run.dispatches.contains { $0.status == .running }
    }

    static func current(botID: String, conversation: String, project: String, endpoint: String,
                        store: BotStore = .shared) throws -> Binding? {
        let coordinator = try Coordinator(botID: botID, conversation: conversation, project: project, endpoint: endpoint)
        return try readBindings(store: store).first { $0.coordinator == coordinator }
    }

    static func owner(of runID: String, store: BotStore = .shared) throws -> Binding? {
        let validID = try validateRunID(runID)
        return try readBindings(store: store).first { $0.runID == validID }
    }

    /// Pre-check before `run_create` so callers avoid leaving an orphan run
    /// when the active coordinator is already bound to another run.
    static func ensureUnbound(botID: String, conversation: String, project: String, endpoint: String,
                              store: BotStore = .shared) throws {
        let coordinator = try Coordinator(botID: botID, conversation: conversation, project: project, endpoint: endpoint)
        try store.transaction {
            _ = try authorize(botID: coordinator.botID, requiresWrite: true, requiresDelegate: true, store: store)
            if let existing = try readBindings(store: store).first(where: { $0.coordinator == coordinator }) {
                throw Failure("当前会话已绑定任务组 \(existing.runID)，如需创建新任务组请先调用 run_unbind 或使用 run_use 切换")
            }
        }
    }

    /// Atomically bind a newly created, idle, unbound run owned by `botID`
    /// to an unbound coordinator. Retrying the same pair is a no-op.
    @discardableResult
    static func bindCreated(runID: String, botID: String, conversation: String,
                            project: String, endpoint: String,
                            store: BotStore = .shared) throws -> Binding {
        let coordinator = try Coordinator(botID: botID, conversation: conversation, project: project, endpoint: endpoint)
        let validRunID = try validateRunID(runID)
        return try store.transaction {
            _ = try authorize(botID: coordinator.botID, requiresWrite: true, requiresDelegate: true, store: store)
            let runs = try readRuns(store: store)
            guard let run = runs.first(where: { $0.id == validRunID }) else {
                throw Failure("找不到刚创建的任务组 \(validRunID)，无法完成绑定")
            }
            guard run.botID == coordinator.botID else {
                throw Failure("此任务组不属于当前 Bot，无法绑定")
            }
            guard !isBusy(run) else {
                throw Failure("此任务组已有执行中的派发，无法自动绑定")
            }
            var bindings = try readBindings(store: store)
            if let existing = bindings.first(where: { $0.coordinator == coordinator }) {
                if existing.runID == validRunID {
                    return existing
                }
                throw Failure("当前会话已绑定其他任务组 \(existing.runID)，无法自动绑定新任务组 \(validRunID)")
            }
            if bindings.contains(where: { $0.runID == validRunID }) {
                throw Failure("任务组 \(validRunID) 已绑定到其他会话，无法自动绑定")
            }
            guard bindings.count < maxBindings else {
                throw Failure("运行绑定记录已达上限（\(maxBindings)），请先解绑不再使用的会话")
            }
            let now = Date()
            let binding = Binding(coordinator: coordinator, runID: validRunID, boundAt: now, updatedAt: now)
            bindings.append(binding)
            try saveBindings(bindings, store: store)
            return binding
        }
    }

    /// Enforce mutation authority for tools that modify or execute an existing run.
    /// Fails closed for unbound runs, runs bound to another coordinator, wrong bot,
    /// revoked policy, or busy runs (unless `allowBusy` is explicitly true).
    @discardableResult
    static func requireMutation(runID: String, botID: String, conversation: String,
                                project: String, endpoint: String,
                                requiresDelegate: Bool = true,
                                allowBusy: Bool = false,
                                store: BotStore = .shared) throws -> BotRun {
        let coordinator = try Coordinator(botID: botID, conversation: conversation, project: project, endpoint: endpoint)
        let validRunID = try validateRunID(runID)
        return try store.transaction {
            _ = try authorize(botID: coordinator.botID, requiresWrite: true, requiresDelegate: requiresDelegate, store: store)
            let runs = try readRuns(store: store)
            guard let run = runs.first(where: { $0.id == validRunID }) else {
                throw Failure("找不到运行记录")
            }
            guard run.botID == coordinator.botID else {
                throw Failure("此任务组不属于当前 Bot")
            }
            let bindings = try readBindings(store: store)
            let coordBinding = bindings.first { $0.coordinator == coordinator }
            let runOwner = bindings.first { $0.runID == validRunID }
            guard let runOwner else {
                throw Failure("此任务组尚未绑定到当前会话，请先调用 run_use 绑定后再修改或执行")
            }
            guard runOwner.coordinator == coordinator else {
                throw Failure("此任务组已绑定到其他会话，当前会话无权修改或执行。如已获授权接管，请先调用 run_use")
            }
            guard coordBinding?.runID == validRunID else {
                throw Failure("当前会话已绑定其他任务组，不能直接修改此任务组")
            }
            if !allowBusy && isBusy(run) {
                throw Failure("此任务组有正在执行的派发，暂不允许修改或接管")
            }
            return run
        }
    }

    static func run(_ name: String, _ args: Object,
                    botID: String, conversation: String,
                    project: String, endpoint: String,
                    review: @escaping (Review) async -> String?,
                    store: BotStore = .shared) async throws -> String {
        guard let schema = specs().first(where: { $0["name"] as? String == name }) else {
            throw Failure("未知运行绑定工具")
        }
        try Tools.validate(args, against: schema)
        let coordinator = try Coordinator(botID: botID, conversation: conversation, project: project, endpoint: endpoint)
        switch name {
        case "run_current":
            return try handleCurrent(coordinator: coordinator, store: store)
        case "run_unbind":
            let expected = try args["run_id"].map { raw -> String in
                guard let id = raw as? String else { throw Failure("无效的工具参数 run_id") }
                return try validateRunID(id)
            }
            return try handleUnbind(coordinator: coordinator, expectedRunID: expected, store: store)
        case "run_use":
            guard let rawID = args["run_id"] as? String else {
                throw Failure("请指定任务组 run_id")
            }
            let targetRunID = try validateRunID(rawID)
            return try await handleUse(coordinator: coordinator, targetRunID: targetRunID, review: review, store: store)
        default:
            throw Failure("未知运行绑定工具")
        }
    }

    // MARK: - Tool Handlers

    private static func handleCurrent(coordinator: Coordinator, store: BotStore) throws -> String {
        try store.transaction {
            _ = try authorize(botID: coordinator.botID, requiresWrite: false, requiresDelegate: false, store: store)
            guard let binding = try readBindings(store: store).first(where: { $0.coordinator == coordinator }) else {
                return try json([
                    "bound": false,
                    "stale": false,
                    "conversation": coordinator.conversation,
                    "project": coordinator.project,
                    "endpoint": coordinator.endpoint
                ] as Object)
            }
            switch runState(id: binding.runID, botID: coordinator.botID, in: try readRuns(store: store)) {
            case .missing:
                return try json([
                    "bound": false,
                    "stale": true,
                    "stale_run_id": binding.runID,
                    "reason": "绑定的任务组已不存在，请调用 run_unbind 解除或使用 run_use 重新绑定",
                    "conversation": coordinator.conversation,
                    "project": coordinator.project,
                    "endpoint": coordinator.endpoint
                ] as Object)
            case .foreign:
                throw Failure("当前绑定的任务组不属于此 Bot，请调用 run_unbind 解除无效绑定")
            case .owned(let run):
                var response = summary(run)
                response["bound"] = true
                response["stale"] = false
                response["busy"] = isBusy(run)
                response["bound_at"] = binding.boundAt.timeIntervalSince1970
                response["updated_at"] = binding.updatedAt.timeIntervalSince1970
                response["conversation"] = coordinator.conversation
                response["project"] = coordinator.project
                response["endpoint"] = coordinator.endpoint
                return try json(response)
            }
        }
    }

    private static func handleUnbind(coordinator: Coordinator, expectedRunID: String?,
                                     store: BotStore) throws -> String {
        try store.transaction {
            _ = try authorize(botID: coordinator.botID, requiresWrite: true, requiresDelegate: true, store: store)
            var bindings = try readBindings(store: store)
            guard let index = bindings.firstIndex(where: { $0.coordinator == coordinator }) else {
                if expectedRunID != nil {
                    throw Failure("当前会话未绑定该任务组，未执行解绑")
                }
                return try json([
                    "bound": false,
                    "changed": false,
                    "stale": false,
                    "conversation": coordinator.conversation,
                    "project": coordinator.project,
                    "endpoint": coordinator.endpoint
                ] as Object)
            }
            let existing = bindings[index]
            if let expectedRunID, existing.runID != expectedRunID {
                throw Failure("当前会话绑定的任务组已变化（当前为 \(existing.runID)），未执行解绑")
            }
            let state = runState(id: existing.runID, botID: coordinator.botID, in: try readRuns(store: store))
            var stale = false
            var reason: String?
            switch state {
            case .owned(let run):
                guard !isBusy(run) else {
                    throw Failure("当前绑定的任务组有正在执行的派发，暂不允许解绑")
                }
            case .missing:
                stale = true
                reason = "原绑定任务组已不存在"
            case .foreign:
                stale = true
                reason = "原绑定任务组不属于当前 Bot"
            }
            bindings.remove(at: index)
            try saveBindings(bindings, store: store)
            var response: Object = [
                "bound": false,
                "changed": true,
                "stale": stale,
                "unbound_run_id": existing.runID,
                "conversation": coordinator.conversation,
                "project": coordinator.project,
                "endpoint": coordinator.endpoint
            ]
            if let reason { response["reason"] = reason }
            return try json(response)
        }
    }

    private static func handleUse(coordinator: Coordinator, targetRunID: String,
                                  review: @escaping (Review) async -> String?,
                                  store: BotStore) async throws -> String {
        let before = try store.transaction {
            try captureSnapshot(coordinator: coordinator, targetRunID: targetRunID, store: store)
        }
        // Already bound to the target run and idle: no-op without approval.
        if before.coordBinding?.runID == targetRunID,
           before.targetOwner?.coordinator == coordinator,
           let existing = before.coordBinding {
            var response = summary(before.targetRun)
            response["bound"] = true
            response["changed"] = false
            response["took_over"] = false
            response["busy"] = false
            response["bound_at"] = existing.boundAt.timeIntervalSince1970
            response["updated_at"] = existing.updatedAt.timeIntervalSince1970
            response["conversation"] = coordinator.conversation
            response["project"] = coordinator.project
            response["endpoint"] = coordinator.endpoint
            return try json(response)
        }
        let prompt = try makeReview(coordinator: coordinator, snapshot: before)
        guard await review(prompt) != nil else {
            throw Failure("用户未批准绑定或接管任务组，未做任何修改")
        }
        try Task.checkCancellation()
        return try store.transaction {
            let after = try captureSnapshot(coordinator: coordinator, targetRunID: targetRunID, store: store)
            guard after.bot == before.bot, after.policy == before.policy else {
                throw Failure("审批期间 Bot 配置或权限已变化，未做任何修改，请刷新后重试")
            }
            guard after.coordBinding == before.coordBinding,
                  after.targetOwner == before.targetOwner,
                  after.targetRun == before.targetRun,
                  after.oldRunState == before.oldRunState else {
                throw Failure("审批期间任务组状态或绑定关系已变化，未做任何修改，请刷新后重试")
            }
            var bindings = try readBindings(store: store)
            let replacedRunID = after.coordBinding.flatMap { $0.runID == targetRunID ? nil : $0.runID }
            let previousOwner = after.targetOwner.flatMap { $0.coordinator == coordinator ? nil : $0.coordinator }
            bindings.removeAll { $0.coordinator == coordinator || $0.runID == targetRunID }
            guard bindings.count < maxBindings else {
                throw Failure("运行绑定记录已达上限（\(maxBindings)），请先解绑不再使用的会话")
            }
            let now = Date()
            let binding = Binding(coordinator: coordinator, runID: targetRunID, boundAt: now, updatedAt: now)
            bindings.append(binding)
            try saveBindings(bindings, store: store)
            var response = summary(after.targetRun)
            response["bound"] = true
            response["changed"] = true
            response["took_over"] = previousOwner != nil
            response["busy"] = false
            response["bound_at"] = binding.boundAt.timeIntervalSince1970
            response["updated_at"] = binding.updatedAt.timeIntervalSince1970
            response["conversation"] = coordinator.conversation
            response["project"] = coordinator.project
            response["endpoint"] = coordinator.endpoint
            if let replacedRunID { response["replaced_run_id"] = replacedRunID }
            if let previousOwner {
                response["previous_owner"] = [
                    "conversation": previousOwner.conversation,
                    "project": previousOwner.project,
                    "endpoint": previousOwner.endpoint
                ] as Object
            }
            return try json(response)
        }
    }

    // MARK: - Snapshot & Review

    private static func captureSnapshot(coordinator: Coordinator, targetRunID: String,
                                        store: BotStore) throws -> Snapshot {
        let (bot, policy) = try authorize(botID: coordinator.botID, requiresWrite: true, requiresDelegate: true, store: store)
        let runs = try readRuns(store: store)
        guard let targetRun = runs.first(where: { $0.id == targetRunID }) else {
            throw Failure("找不到目标任务组")
        }
        guard targetRun.botID == coordinator.botID else {
            throw Failure("此任务组不属于当前 Bot")
        }
        guard !isBusy(targetRun) else {
            throw Failure("目标任务组有正在执行的派发，暂不允许绑定或接管")
        }
        let bindings = try readBindings(store: store)
        let coordBinding = bindings.first { $0.coordinator == coordinator }
        let targetOwner = bindings.first { $0.runID == targetRunID }
        if let project = targetRun.scopeProject, !project.utf8.elementsEqual(coordinator.project.utf8) {
            throw Failure("目标任务组属于其他工作空间，无法接管")
        }
        if let owner = targetOwner,
           !owner.project.utf8.elementsEqual(coordinator.project.utf8) || owner.endpoint != coordinator.endpoint {
            throw Failure("目标任务组绑定于其他工作空间或中转站，无法接管")
        }
        var oldRunState: RunState?
        if let existing = coordBinding, existing.runID != targetRunID {
            let state = runState(id: existing.runID, botID: coordinator.botID, in: runs)
            if case .owned(let oldRun) = state, isBusy(oldRun) {
                throw Failure("当前绑定的任务组有正在执行的派发，暂不允许切换")
            }
            oldRunState = state
        }
        return Snapshot(
            bot: bot,
            policy: policy,
            coordBinding: coordBinding,
            targetOwner: targetOwner,
            targetRun: targetRun,
            oldRunState: oldRunState
        )
    }

    private static func makeReview(coordinator: Coordinator, snapshot: Snapshot) throws -> Review {
        let isTakeover = snapshot.targetOwner.map { $0.coordinator != coordinator } ?? false
        let isSwitch = snapshot.coordBinding.map { $0.runID != snapshot.targetRun.id } ?? false
        let title: String
        let action: String
        if isTakeover {
            title = "接管任务组绑定？"
            action = "从其他会话接管目标任务组（原会话将自动解除绑定）"
        } else if isSwitch {
            title = "切换当前绑定任务组？"
            action = "解除当前会话的原有绑定，并改绑至未绑定的目标任务组"
        } else {
            title = "绑定已有任务组？"
            action = "将当前会话绑定至未绑定的已有任务组"
        }

        let target = snapshot.targetRun
        let counts = Dictionary(grouping: target.jobs, by: { $0.status.rawValue }).mapValues(\.count)
        let statusParts = BotJob.Status.allCases.compactMap { status -> String? in
            guard let count = counts[status.rawValue], count > 0 else { return nil }
            return "\(statusTitle(status)) \(count)"
        }
        let statusText = statusParts.isEmpty ? "暂无任务" : statusParts.joined(separator: "、")
        let pendingGates = pendingGateCount(in: target)

        var lines = [
            "操作：\(action)",
            "Bot：\(snapshot.bot.name)（\(snapshot.bot.id)）",
            "当前会话：\(coordinator.label)",
            "",
            "目标任务组：\(target.id)",
            "目标内容：\(target.objective)",
            "任务状态：共 \(target.jobs.count) 项（\(statusText)），派发 \(target.dispatches.count) 次，待决问题 \(pendingGates) 项"
        ]
        if let owner = snapshot.targetOwner, owner.coordinator != coordinator {
            lines.append("原绑定会话：\(owner.coordinator.label)")
        } else {
            lines.append("原绑定状态：未绑定（可作为历史或未绑定任务组接入）")
        }
        if let existing = snapshot.coordBinding, existing.runID != target.id {
            lines.append("")
            switch snapshot.oldRunState {
            case .owned(let oldRun):
                lines.append("将解除的当前绑定：\(oldRun.id)")
                lines.append("原任务组目标：\(oldRun.objective)")
            case .missing:
                lines.append("将解除的当前绑定：\(existing.runID)（原任务组已不存在，将清理失效绑定）")
            case .foreign:
                lines.append("将解除的当前绑定：\(existing.runID)（原绑定归属异常，将清理失效绑定）")
            case nil:
                lines.append("将解除的当前绑定：\(existing.runID)")
            }
        }
        lines.append("")
        lines.append("绑定后仅本会话可修改或执行该任务组。历史记录缺少工作空间信息时，请先核对目标范围。")
        let detail = lines.joined(separator: "\n")
        guard detail.utf8.count <= maxReviewBytes else {
            throw Failure("审批内容超过 128 KiB，无法展示完整接管信息")
        }
        // Only the user can place a legacy unbound run in a new workspace.
        let needsTarget = target.scopeProject == nil && snapshot.targetOwner == nil
        return Review(title: title, detail: detail, needsText: needsTarget,
                      options: needsTarget ? ["绑定到当前工作空间", "拒绝"] : [])
    }

    // MARK: - Persistence & Validation

    private static func authorize(botID: String, requiresWrite: Bool, requiresDelegate: Bool,
                                  store: BotStore) throws -> (bot: BotIdentity, policy: BotPolicy) {
        try Task.checkCancellation()
        guard let bot = try store.bots().first(where: { $0.id == botID }) else {
            throw Failure("Bot 不存在或已移除")
        }
        guard bot.enabled else {
            throw Failure("Bot 已暂停，无法操作任务组绑定")
        }
        let policy = try BotGates.policy(botID: bot.id, store: store)
        if requiresWrite && !policy.canWrite {
            throw Failure("只读 Bot 不能修改任务组绑定或变更任务组")
        }
        if requiresDelegate && !policy.canDelegate {
            throw Failure("此 Bot 的权限不允许编排派发或变更任务组绑定")
        }
        return (bot, policy)
    }

    private static func readRuns(store: BotStore) throws -> [BotRun] {
        try BotRuns(store: store).list()
    }

    private static func runState(id: String, botID: String, in runs: [BotRun]) -> RunState {
        guard let run = runs.first(where: { $0.id == id }) else { return .missing }
        return run.botID == botID ? .owned(run) : .foreign
    }

    private static func readBindings(store: BotStore) throws -> [Binding] {
        guard let ledger = try store.load(storageKey, as: Ledger.self) else { return [] }
        guard ledger.version == currentVersion, ledger.bindings.count <= maxBindings else {
            throw Failure("运行绑定记录版本或规模无效")
        }
        var seenCoordinators = Set<Coordinator>()
        var seenRuns = Set<String>()
        for binding in ledger.bindings {
            _ = try Coordinator(
                botID: binding.botID,
                conversation: binding.conversation,
                project: binding.project,
                endpoint: binding.endpoint
            )
            _ = try validateRunID(binding.runID)
            guard binding.boundAt.timeIntervalSinceReferenceDate.isFinite,
                  binding.updatedAt.timeIntervalSinceReferenceDate.isFinite,
                  binding.updatedAt >= binding.boundAt,
                  seenCoordinators.insert(binding.coordinator).inserted,
                  seenRuns.insert(binding.runID).inserted else {
                throw Failure("运行绑定记录不一致")
            }
        }
        return ledger.bindings
    }

    private static func saveBindings(_ bindings: [Binding], store: BotStore) throws {
        try store.save(Ledger(version: currentVersion, bindings: bindings), for: storageKey)
    }

    private static func pendingGateCount(in run: BotRun) -> Int {
        (run.gates ?? []).filter { gate in
            gate.pending && run.jobs.contains {
                $0.id == gate.jobID && $0.blockReason == gate.blockReason && $0.status == .blocked
            }
        }.count
    }

    private static func summary(_ run: BotRun) -> Object {
        let counts = Dictionary(grouping: run.jobs, by: { $0.status.rawValue }).mapValues(\.count)
        return [
            "run_id": run.id,
            "objective": String(run.objective.prefix(300)),
            "tasks": run.jobs.count,
            "status_counts": counts,
            "dispatches": run.dispatches.count,
            "pending_gates": pendingGateCount(in: run),
            "all_completed": !run.jobs.isEmpty && counts["completed"] == run.jobs.count
        ]
    }

    private static func statusTitle(_ status: BotJob.Status) -> String {
        switch status {
        case .pending: return "等待前置"
        case .ready: return "就绪"
        case .dispatched: return "执行中"
        case .completed: return "已完成"
        case .failed: return "失败"
        case .blocked: return "阻塞"
        case .cancelled: return "已取消"
        }
    }

    private static func validateToken(_ raw: String, limit: Int, message: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == raw,
              raw.utf8.count <= limit,
              raw.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil else {
            throw Failure(message)
        }
        return raw
    }

    private static func validateProject(_ raw: String) throws -> String {
        let value = try validateToken(raw, limit: 512, message: "项目标识无效")
        guard !value.contains("/"), !value.contains("\\"), value != ".", value != ".." else {
            throw Failure("项目标识无效")
        }
        return value
    }

    private static func validateEndpoint(_ raw: String) throws -> String {
        let value = try validateToken(raw, limit: 2048, message: "中转站地址无效")
        guard let parts = URLComponents(string: value),
              parts.scheme?.lowercased() == "https",
              parts.host?.isEmpty == false,
              parts.user == nil,
              parts.password == nil,
              parts.query == nil,
              parts.fragment == nil else {
            throw Failure("中转站必须是无凭据、无参数的 HTTPS 地址")
        }
        return value
    }

    private static func validateRunID(_ raw: String) throws -> String {
        let value = try validateToken(raw, limit: 64, message: "运行标识无效")
        guard Foundation.UUID(uuidString: value) != nil else {
            throw Failure("运行标识无效")
        }
        return value
    }
}
