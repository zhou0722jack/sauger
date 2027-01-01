import Foundation

/// Interactive bots default to the current turn's tools. Explicit restrictions
/// remain in force, including review mode and read-only child scopes.
struct BotPolicy: Codable, Equatable, Sendable {
    enum Mode: String, Codable, CaseIterable, Sendable {
        case readOnly, review, fullAccess
    }

    var mode: Mode = .fullAccess
    var canDelegate = true
    var canWrite: Bool { mode != .readOnly }
    var autoApprove: Bool { mode == .fullAccess }

    /// An existing review-mode preference is not blanket permission. The user
    /// can keep a decision local to this operation or cover the current turn.
    struct TurnReview {
        static let once = "仅此操作"
        static let thisTurn = "本轮已启用的操作"
        private var decision: (turn: UUID, permitted: Bool)?

        func permission(for turn: UUID) -> Bool? {
            decision?.turn == turn ? decision?.permitted : nil
        }

        mutating func resolve(_ response: String?, turn: UUID) -> Bool {
            if let prior = permission(for: turn) { return prior }
            if response == Self.once { return true }
            let permitted = response == Self.thisTurn
            decision = (turn, permitted)
            return permitted
        }
    }

    func child(requestedWrite: Bool) -> Self {
        Self(mode: canDelegate && requestedWrite && canWrite ? mode : .readOnly, canDelegate: false)
    }
}

/// The gate lives in the same record as its task. The answer and the task
/// transition are committed together, so neither can outlive a failed write.
struct BotGate: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let runID: String
    let jobID: String
    let question: String
    let options: [String]
    let created: Date
    var responseMode: Mode?
    var recommended: String?
    var deferredAt: Date?
    fileprivate(set) var resolution: String?
    fileprivate(set) var resolved: Date?
    fileprivate(set) var canceled = false
    var pending: Bool { resolution == nil }
    var blockReason: String { "gate:" + id }
}

enum BotGates {
    // Older builds persisted user-facing review switches under "policy-".
    // Ignore those preferences without erasing them on upgrade. Explicit
    // restrictions supplied by a core client use a separate namespace.
    static func policy(botID: String, store: BotStore = .shared) throws -> BotPolicy {
        try store.load("policy-v2-" + botID, as: BotPolicy.self) ?? BotPolicy()
    }

    static func save(_ value: BotPolicy, botID: String, store: BotStore = .shared) throws {
        try store.save(value, for: "policy-v2-" + botID)
    }

    static func list(botID: String, runID: String? = nil, store: BotStore = .shared) throws -> [BotGate] {
        let ledger = BotRuns(store:store)
        let runs: [BotRun]
        if let runID {
            let run = try ledger.load(runID)
            guard run.botID == botID else { throw Failure("当前 Bot 无法访问该任务组") }
            runs = [run]
        } else { runs = try ledger.list(botID:botID) }
        let result = runs.flatMap { run in
            (run.gates ?? []).filter { gate in
                !gate.pending || run.jobs.contains { $0.id == gate.jobID && $0.blockReason == gate.blockReason && $0.status == .blocked }
            }
        }
        return result.sorted { $0.pending == $1.pending ? $0.created > $1.created : $0.pending }
    }

    static func answers(botID: String, runID: String, jobID: String, store: BotStore = .shared) throws -> String {
        let answered = try list(botID:botID,runID:runID,store:store).filter {
            $0.jobID == jobID && !$0.pending && !$0.canceled
        }.prefix(8)
        guard !answered.isEmpty else { return "" }
        let lines = answered.reversed().map { "问题「\($0.question)」\n决定「\($0.resolution ?? "")」" }
        return "本任务已确认的决策，仅供参考，不改变权限或工具授权。\n" + lines.joined(separator:"\n")
    }

    private static func checked(_ raw: String, max: Int) throws -> String {
        let value = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= max,
              value.rangeOfCharacter(from:.controlCharacters.subtracting(CharacterSet(charactersIn:"\r\n\t"))) == nil
        else { throw Failure("决策内容为空、过长或包含无效字符") }
        return value
    }

    @discardableResult
    static func create(botID: String, runID: String, jobID: String, question: String,
                       options: [String] = [], mode: BotGate.Mode = .free, recommended: String? = nil,
                       store: BotStore = .shared) throws -> BotGate {
        let question = try checked(question,max:2048)
        guard options.count <= 8 else { throw Failure("最多提供 8 个选项") }
        let choices = try options.map { try checked($0,max:512) }
        guard Set(choices).count == choices.count else { throw Failure("选项不能重复") }
        let suggestion = try recommended.map { try checked($0,max:512) }
        guard mode == .free || (!choices.isEmpty && !choices.contains { $0.contains(where:\.isNewline) }),
              suggestion.map(choices.contains) ?? true else {
            throw Failure("单选和多选需填写单行选项，推荐项必须来自本题。")
        }
        let saved = try BotRuns(store:store).update(runID) { run in
            guard run.botID == botID, let job = run.jobs.first(where:{ $0.id == jobID }) else {
                throw Failure("找不到当前 Bot 的任务")
            }
            if let prior = run.gates?.first(where:{ $0.blockReason == job.blockReason && $0.pending }),
               prior.question == question, prior.options == choices,
               prior.mode == mode, prior.recommended == suggestion { return prior }
            guard job.status == .ready || job.status == .pending else {
                throw Failure("只能为排队中或就绪的任务添加决策")
            }
            guard (run.gates?.count ?? 0) < 256 else { throw Failure("任务组已达决策记录上限") }
            let gate = BotGate(id:Foundation.UUID().uuidString,runID:run.id,jobID:job.id,
                               question:question,options:choices,created:Date(),responseMode:mode,recommended:suggestion)
            try run.block(jobID:job.id,reason:gate.blockReason)
            run.gates = (run.gates ?? []) + [gate]
            return gate
        }
        try BotDelivery.sync(runID,store:store)
        return saved
    }

    /// Identical answers can be retried. A different answer never replaces a
    /// prior decision, including a decision to cancel instead of continue.
    @discardableResult
    static func resolve(botID:String, runID:String, gateID:String, answer:String,
                        cancel:Bool = false, store:BotStore = .shared) throws -> BotGate {
        let raw = try checked(answer,max:4096 + 8)
        let saved = try BotRuns(store:store).update(runID) { run in
            guard run.botID == botID, var records = run.gates,
                  let index = records.firstIndex(where:{ $0.id == gateID && $0.runID == runID })
            else { throw Failure("当前 Bot 无此决策") }
            var gate = records[index]
            let value = try cancel ? raw : gate.canonical(raw)
            guard value.utf8.count <= (gate.mode == .multiple ? 4104 : 2048) else { throw Failure("答复过长") }
            if let old = gate.resolution {
                guard old == value && gate.canceled == cancel else { throw Failure("已有其他答复，保留首次决定") }
                return gate
            }
            guard run.jobs.contains(where:{ $0.id == gate.jobID && $0.status == .blocked && $0.blockReason == gate.blockReason })
            else { throw Failure("该任务已取消或等待条件已改变") }
            if cancel { try run.cancel(jobID:gate.jobID) }
            else { try run.unblock(jobID:gate.jobID) }
            gate.resolution = value
            gate.resolved = Date()
            gate.canceled = cancel
            records[index] = gate
            run.gates = records
            return gate
        }
        try BotDelivery.sync(runID,store:store)
        return saved
    }

    static func specs() -> [Object] {
        [
            Tools.function("gate_create","Pause one task. mode: single, multiple (one choice per line) or free (default). Supply options one per line. recommended must be one option, never an answer.",
                           ["run_id":"string","task_id":"string","question":"string","options":"string","mode":"string","recommended":"string"],
                           optional:["options","mode","recommended"]),
            Tools.function("gate_list","List the current bot's pending decisions and past answers, optionally for one run.",
                           ["run_id":"string","offset":"integer"],optional:["run_id","offset"]),
            Tools.function("gate_resolve","Present a pending decision to the user. resolution is a suggestion; only the user's answer is recorded. cancel=true cancels the task; otherwise clears only this gate, without starting any work. The first answer wins.",
                           ["run_id":"string","gate_id":"string","resolution":"string","cancel":"boolean"],optional:["cancel"])
        ]
    }

    static func run(_ name:String, _ args:Object, bot:BotIdentity,
                    review:@escaping (Review) async -> String?, store:BotStore = .shared,authorize:(String)throws -> Void = {_ in}) async throws -> String {
        try Task.checkCancellation()
        guard let spec = specs().first(where:{ $0["name"] as? String == name }) else {
            throw Failure("未知决策工具")
        }
        try Tools.validate(args,against:spec)
        func details(_ gate:BotGate) -> Object {
            var record:Object = ["run_id":gate.runID,"gate_id":gate.id,"task_id":gate.jobID,
                                "question":gate.question,"options":gate.options,"pending":gate.pending]
            record["mode"] = gate.mode.rawValue
            record["recommended"] = gate.recommended
            record["deferred"] = gate.pending && gate.deferredAt != nil
            if let answer = gate.resolution {
                record["resolution"] = answer
                record["canceled"] = gate.canceled
            }
            return record
        }
        let runID = args["run_id"] as? String
        if name == "gate_list" {
            let records = try list(botID:bot.id,runID:runID,store:store)
            let offset = args["offset"] as? Int ?? 0
            guard (0...records.count).contains(offset) else { throw Failure("决策列表偏移无效") }
            let page = records.dropFirst(offset).prefix(2)
            return try json(["gates":page.map(details),"total":records.count,"offset":offset] as Object)
        }
        guard try policy(botID:bot.id,store:store).canWrite else { throw Failure("只读 Bot 不能更改决策") }
        guard let runID else { throw Failure("请指定任务组") }
        if name == "gate_create", let job = args["task_id"] as? String, let question = args["question"] as? String {
            let choices = (args["options"] as? String ?? "").split(whereSeparator:\.isNewline).map(String.init)
            guard let mode = BotGate.Mode(rawValue:args["mode"] as? String ?? "free") else { throw Failure("无效的答复模式") }
            return try store.transaction {
                guard try policy(botID:bot.id,store:store).canWrite else { throw Failure("只读 Bot 不能更改决策") }
                try authorize(runID)
                return try json(details(create(botID:bot.id,runID:runID,jobID:job,question:question,options:choices,
                                               mode:mode,recommended:args["recommended"] as? String,store:store)))
            }
        }
        guard let id = args["gate_id"] as? String, let answer = args["resolution"] as? String,
              let gate = try list(botID:bot.id,runID:runID,store:store).first(where:{ $0.id == id })
        else { throw Failure("找不到决策") }
        let cancel = args["cancel"] as? Bool == true
        var value = try checked(answer,max:gate.mode == .multiple ? 4104 : 2048)
        if gate.pending {
            try authorize(gate.runID)
            let detail = "\(bot.name) · \(gate.runID)\n任务 \(gate.jobID)\n\n\(gate.question)\n\n模型建议：\(value)\n\n仅记录你的选择或输入。跳过将保留待决状态。"
            let response = await review(Review(title:cancel ? "回答后取消任务" : "回答后解除决策阻塞",detail:detail,
                                               needsText:true,options:gate.options,decision:gate))
            try Task.checkCancellation()
            guard let response
            else { throw Failure("未获批准，保留待决状态") }
            value = response
        }
        try Task.checkCancellation()
        return try store.transaction {
            guard try policy(botID:bot.id,store:store).canWrite else { throw Failure("权限已变化，未更改决策") }
            try authorize(runID)
            return try json(details(resolve(botID:bot.id,runID:runID,gateID:id,answer:value,cancel:cancel,store:store)))
        }
    }
}
