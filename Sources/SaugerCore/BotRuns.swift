import Foundation

/// A job is durable. A dispatch is a single, non-reusable attempt at that job.
struct BotJob: Codable, Identifiable, Equatable, Sendable {
    enum Status: String, Codable, Sendable, CaseIterable {
        case pending, ready, dispatched, completed, failed, blocked, cancelled
    }
    let id: String
    let title: String
    let spec: String
    let dependencies: [String]
    fileprivate(set) var status: Status
    fileprivate(set) var activeDispatchID: String?
    fileprivate(set) var result: String?
    /// Only an explicit hold sets this field. An upstream failure is derived.
    fileprivate(set) var blockReason: String?

    init(title: String, spec: String, dependencies: [String] = []) {
        id = UUID().uuidString
        self.title = title.trimmingCharacters(in:.whitespacesAndNewlines)
        self.spec = spec
        self.dependencies = dependencies
        status = dependencies.isEmpty ? .ready : .pending
    }
}

struct BotDispatch: Codable, Identifiable, Equatable, Sendable {
    enum Status: String, Codable, Sendable, CaseIterable {
        case running, succeeded, failed, interrupted, cancelled
    }
    let id: String
    let jobID: String
    let workerID: String
    let attempt: Int
    let started: Date
    fileprivate(set) var status: Status
    fileprivate(set) var result: String?
    fileprivate(set) var finished: Date?
    fileprivate(set) var reviewedInterruptionAt: Date?
    var uncheckedInterruption: Bool { status == .interrupted && reviewedInterruptionAt == nil }

    fileprivate init(jobID: String, workerID: String, attempt: Int) {
        id = UUID().uuidString
        self.jobID = jobID
        self.workerID = workerID
        self.attempt = attempt
        started = Date()
        status = .running
    }
}

struct BotRun: Codable, Identifiable, Equatable, Sendable {
    static let maxAttempts = 3
    let id: String
    let botID: String
    let objective: String
    let scopeProject: String?
    let created: Date
    fileprivate(set) var updated: Date
    private(set) var jobs = [BotJob]()
    private(set) var dispatches = [BotDispatch]()
    var gates: [BotGate]?

    init(botID: String, objective: String, scopeProject: String? = nil) {
        id = UUID().uuidString
        self.botID = botID
        self.objective = objective.trimmingCharacters(in:.whitespacesAndNewlines)
        self.scopeProject = scopeProject
        created = Date()
        updated = created
    }

    var ready: [BotJob] { jobs.filter { $0.status == .ready } }

    private static func valid(_ value: String, limit: Int) -> Bool {
        value.utf8.count <= limit && !value.contains("\0") &&
            !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
    }

    private static func validateJob(_ job: BotJob, preceding: Set<String>) throws {
        guard UUID(uuidString:job.id) != nil, !preceding.contains(job.id),
              valid(job.title,limit:512), valid(job.spec,limit:16384),
              job.dependencies.count <= preceding.count,
              Set(job.dependencies).count == job.dependencies.count,
              job.dependencies.allSatisfy(preceding.contains) else {
            throw Failure("任务名称、说明或依赖无效。依赖必须是本次运行内已创建且不重复的任务。")
        }
    }

    /// Dependencies point only to earlier jobs, so this one pass also rejects
    /// cycles and propagates a newly failed or retried task to every descendant.
    private static func state(of job: BotJob, previous: [String:BotJob.Status]) -> BotJob.Status {
        if job.blockReason != nil { return .blocked }
        var waiting = false
        for id in job.dependencies {
            switch previous[id] {
            case .failed, .cancelled, .blocked, nil: return .blocked
            case .completed: break
            default: waiting = true
            }
        }
        return waiting ? .pending : .ready
    }

    private mutating func refresh() {
        var previous = [String:BotJob.Status]()
        for i in jobs.indices {
            let job = jobs[i]
            if [.ready,.blocked,.pending].contains(job.status) {
                jobs[i].status = Self.state(of:job,previous:previous)
            }
            previous[job.id] = jobs[i].status
        }
        updated = Date()
    }

    private func index(_ id: String) throws -> Int {
        guard let i = jobs.firstIndex(where:{ $0.id == id }) else { throw Failure("当前运行没有此任务") }
        return i
    }

    mutating func add(_ job: BotJob) throws {
        guard jobs.count < 256, job.result == nil, job.activeDispatchID == nil, job.blockReason == nil,
              [.ready,.pending].contains(job.status) else { throw Failure("任务已开始或本次运行已达到 256 个任务") }
        try Self.validateJob(job,preceding:Set(jobs.map(\.id)))
        jobs.append(job)
        refresh()
    }

    @discardableResult
    mutating func dispatch(jobID: String, workerID: String) throws -> BotDispatch {
        let i = try index(jobID)
        guard jobs[i].status == .ready, jobs[i].activeDispatchID == nil else { throw Failure("只能派发已就绪的任务") }
        guard dispatches.count < 1024, Self.valid(workerID,limit:256),
              !dispatches.contains(where:{ $0.workerID == workerID && $0.status == .running }) else {
            throw Failure("执行者无效、忙碌或派发次数已达上限")
        }
        let attempt = dispatches.lazy.filter { $0.jobID == jobID }.count + 1
        guard attempt <= Self.maxAttempts else { throw Failure("任务已达派发上限") }
        let dispatch = BotDispatch(jobID:jobID,workerID:workerID,attempt:attempt)
        dispatches.append(dispatch)
        jobs[i].status = .dispatched
        jobs[i].activeDispatchID = dispatch.id
        updated = dispatch.started
        return dispatch
    }

    private mutating func settle(_ i: Int, _ j: Int, status: BotDispatch.Status, result: String) {
        let summary = result.utf8.count > 32768
            ? String(decoding:result.utf8.prefix(32740),as:UTF8.self) + "\n[结果已截断]" : result
        dispatches[j].status = status
        dispatches[j].finished = Date()
        dispatches[j].result = summary
        jobs[i].activeDispatchID = nil
        jobs[i].status = status == .succeeded ? .completed : status == .cancelled ? .cancelled : .failed
        jobs[i].result = summary
    }

    mutating func finish(dispatchID: String, workerID: String, success: Bool, result: String) throws {
        guard let j = dispatches.firstIndex(where:{ $0.id == dispatchID }),
              dispatches[j].workerID == workerID, dispatches[j].status == .running else {
            throw Failure("派发已结束或执行者不匹配，未采纳结果")
        }
        let i = try index(dispatches[j].jobID)
        guard jobs[i].activeDispatchID == dispatchID, jobs[i].status == .dispatched else {
            throw Failure("该结果不属于当前派发")
        }
        settle(i,j,status:success ? .succeeded : .failed,result:result)
        refresh()
    }

    mutating func interrupt(_ dispatch: BotDispatch) throws {
        let i = try index(dispatch.jobID)
        guard jobs[i].activeDispatchID == dispatch.id,
              let j = dispatches.firstIndex(where:{ $0 == dispatch && $0.status == .running }) else {
            throw Failure("原派发已结束")
        }
        settle(i,j,status:.interrupted,result:"待办归属、授权或执行批次已变化。请先核对实际结果。")
        refresh()
    }

    mutating func retry(jobID: String, reviewed: BotDispatch? = nil) throws {
        let i = try index(jobID)
        guard jobs[i].status == .failed else { throw Failure("只能重试失败或中断的任务") }
        guard dispatches.lazy.filter({ $0.jobID == jobID }).count < Self.maxAttempts else {
            throw Failure("任务已尝试三次，请检查失败原因后另建任务")
        }
        if let reviewed {
            guard let j = dispatches.lastIndex(where:{ $0.jobID == jobID }),
                  dispatches[j] == reviewed, reviewed.uncheckedInterruption else { throw Failure("中断批次已改变") }
            dispatches[j].reviewedInterruptionAt = Date()
        }
        jobs[i].result = nil
        jobs[i].status = .pending
        refresh()
    }

    mutating func block(jobID: String, reason: String) throws {
        let i = try index(jobID)
        guard [.ready,.pending,.blocked].contains(jobs[i].status), jobs[i].blockReason == nil,
              Self.valid(reason,limit:2048) else { throw Failure("当前任务无法设置新的等待条件") }
        jobs[i].blockReason = reason
        refresh()
    }

    mutating func unblock(jobID: String) throws {
        let i = try index(jobID)
        guard jobs[i].status == .blocked, jobs[i].blockReason != nil else {
            throw Failure("请先解决上游依赖或检查当前等待条件")
        }
        jobs[i].blockReason = nil
        refresh()
    }

    mutating func cancel(jobID: String) throws {
        let i = try index(jobID)
        guard ![.cancelled,.completed,.failed].contains(jobs[i].status) else { throw Failure("任务已结束") }
        if let id = jobs[i].activeDispatchID {
            guard let j = dispatches.firstIndex(where:{ $0.id == id && $0.status == .running }) else {
                throw Failure("当前派发已过期")
            }
            settle(i,j,status:.cancelled,result:"已取消")
        } else {
            jobs[i].blockReason = nil
            jobs[i].status = .cancelled
            jobs[i].result = "已取消"
        }
        refresh()
    }

    /// Called only after the app's previous in-process workers are gone.
    /// Explicit retry is required; a lost connection may have had side effects.
    @discardableResult
    mutating func recoverInterrupted() -> Int {
        var count = 0
        for j in dispatches.indices where dispatches[j].status == .running {
            let id = dispatches[j].id
            if let i = jobs.firstIndex(where:{ $0.activeDispatchID == id }) {
                settle(i,j,status:.interrupted,result:"运行中断，核对文件与远端状态后再重试")
                count += 1
            }
        }
        if count > 0 { refresh() }
        return count
    }

    /// Never trust decoded state to authorize a new job or finish an old one.
    func validate() throws {
        guard UUID(uuidString:id) != nil, Self.valid(botID,limit:256), Self.valid(objective,limit:8192),
              jobs.count <= 256, dispatches.count <= 1024 else { throw Failure("运行标识、目标或规模无效") }
        var attempts = [String:BotDispatch]()
        var ids = Set<String>(), active = Set<String>()
        for d in dispatches {
            guard UUID(uuidString:d.id) != nil, ids.insert(d.id).inserted,
                  Self.valid(d.workerID,limit:256),
                  (1...Self.maxAttempts).contains(d.attempt),
                  d.attempt == (attempts[d.jobID]?.attempt ?? 0) + 1,
                  attempts[d.jobID].map({ [.failed,.interrupted].contains($0.status) }) ?? true,
                  (d.status == .running) == (d.finished == nil),
                  (d.status == .running) == (d.result == nil),
                  d.reviewedInterruptionAt == nil || d.status == .interrupted,
                  (d.result?.utf8.count ?? 0) <= 32768,
                  d.status != .running || active.insert(d.workerID).inserted else {
                throw Failure("派发记录不一致")
            }
            attempts[d.jobID] = d
        }
        var preceding = Set<String>(), prior = [String:BotJob.Status]()
        for job in jobs {
            try Self.validateJob(job,preceding:preceding)
            preceding.insert(job.id)
            let attempt = attempts.removeValue(forKey:job.id)
            let expected = Self.state(of:job,previous:prior)
            guard job.activeDispatchID == (attempt?.status == .running ? attempt?.id : nil),
                  job.blockReason.map({ Self.valid($0,limit:2048) && job.status == .blocked }) ?? true
            else { throw Failure("任务与派发记录不匹配") }
            let valid: Bool
            switch job.status {
            case .dispatched: valid = expected == .ready && attempt?.status == .running && job.result == nil
            case .completed: valid = expected == .ready && attempt?.status == .succeeded && job.result == attempt?.result
            case .failed: valid = expected == .ready && (attempt?.status == .failed || attempt?.status == .interrupted) && job.result == attempt?.result
            case .cancelled: valid = attempt?.status != .running && attempt?.status != .succeeded
            case .pending,.blocked,.ready:
                valid = expected == job.status && job.result == nil &&
                    (attempt.map { $0.status == .failed || $0.status == .interrupted } ?? true)
            }
            guard valid else { throw Failure("任务状态与依赖或派发不匹配") }
            prior[job.id] = job.status
        }
        guard attempts.isEmpty else { throw Failure("存在未关联任务的派发") }
    }
}

/// One snapshot for graph state and attempt history, including decision gates.
/// Keep synchronous transaction closures short. Never run a model inside one.
struct BotRuns: Sendable {
    private let store: BotStore
    private static let key = "runs"

    init(store: BotStore = .shared) { self.store = store }

    private func read() throws -> [BotRun] {
        let all = try store.load(Self.key,as:[BotRun].self) ?? []
        guard Set(all.map(\.id)).count == all.count else { throw Failure("运行标识重复") }
        for run in all { try run.validate() }
        return all
    }

    func list(botID: String? = nil) throws -> [BotRun] {
        try read().filter { botID == nil || $0.botID == botID }.sorted { $0.updated > $1.updated }
    }

    func load(_ runID: String) throws -> BotRun {
        guard let run = try read().first(where:{ $0.id == runID }) else { throw Failure("找不到运行记录") }
        return run
    }

    @discardableResult
    func create(botID: String, objective: String, scopeProject: String? = nil) throws -> BotRun {
        try create(BotRun(botID:botID,objective:objective,scopeProject:scopeProject))
    }

    @discardableResult
    func create(_ run: BotRun) throws -> BotRun {
        try store.transaction {
            try run.validate()
            var all = try read()
            guard !all.contains(where:{ $0.id == run.id }) else { throw Failure("运行记录已存在") }
            all.append(run)
            try store.save(all,for:Self.key)
            return run
        }
    }

    @discardableResult
    func update<T>(_ runID: String, _ body: (inout BotRun) throws -> T) throws -> T {
        try store.transaction {
            var all = try read()
            guard let i = all.firstIndex(where:{ $0.id == runID }) else { throw Failure("找不到运行记录") }
            let before = all[i]
            let result = try body(&all[i])
            guard all[i].id == runID, all[i].botID == before.botID else { throw Failure("禁止更换运行身份") }
            try all[i].validate()
            if before != all[i] {
                all[i].updated = Date()
                try store.save(all,for:Self.key)
            }
            return result
        }
    }

    func remove(_ runID: String) throws {
        try store.transaction {
            var all = try read()
            guard let i = all.firstIndex(where:{ $0.id == runID }) else { throw Failure("找不到运行记录") }
            guard !all[i].jobs.contains(where:{ $0.status == .dispatched }) else { throw Failure("请先停止执行中的任务") }
            all.remove(at:i)
            try store.save(all,for:Self.key)
        }
    }
}
