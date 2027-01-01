import Foundation

/// The persistent dispatch history is the retry budget. There is no timer
/// that replays work and no separate counter that could drift on a crash.
struct BotRetries: Sendable {
    struct Plan: Identifiable, Equatable, Sendable {
        let botID: String
        let runID: String
        let objective: String
        let job: BotJob
        let dispatch: BotDispatch
        var id: String { dispatch.id }
        var uncertain: Bool { dispatch.status == .interrupted }
        var exhausted: Bool { dispatch.attempt >= BotRun.maxAttempts }
        var summary: String {
            let state = uncertain ? "中断，结果未确认" : "失败"
            let attempt = "第 \(dispatch.attempt) 次派发\(state)，共允许 \(BotRun.maxAttempts) 次。"
            let reminder = exhausted ? "已熔断。请检查失败原因并修正任务说明后另建任务。" :
                "请先核对项目文件、Git 和远端操作。重新排队后需另行启动任务组。"
            return "\(objective)\n\(job.title)\n\(job.spec)\n\n\(attempt)\n\(dispatch.result ?? "")\n\n\(reminder)"
        }
    }

    let botID: String
    private let store: BotStore
    private var ledger: BotRuns { BotRuns(store:store) }

    init(botID: String, store: BotStore = .shared) {
        self.botID = botID
        self.store = store
    }

    private func plan(_ run: BotRun, _ job: BotJob) throws -> Plan {
        guard run.botID == botID, job.status == .failed, job.activeDispatchID == nil,
              let dispatch = run.dispatches.last(where:{ $0.jobID == job.id }),
              dispatch.status == .failed || dispatch.status == .interrupted,
              dispatch.finished != nil else { throw Failure("仅支持当前 Bot 已失败或中断的任务") }
        return Plan(botID:botID, runID:run.id, objective:run.objective, job:job, dispatch:dispatch)
    }

    func preview(runID: String, jobID: String) throws -> Plan {
        let run = try ledger.load(runID)
        guard let job = run.jobs.first(where:{ $0.id == jobID }) else { throw Failure("任务不存在") }
        return try plan(run,job)
    }

    func failures() throws -> [Plan] {
        try ledger.list(botID:botID).flatMap { run in
            try run.jobs.filter { $0.status == .failed }.map { try plan(run,$0) }
        }
    }

    /// Interrupted work may already have had side effects. Only the manual
    /// review UI can attest to checking those effects. Never start a run here.
    func requeue(_ approved: Plan, checkedInterrupted: Bool = false) throws {
        try Task.checkCancellation()
        guard approved.botID == botID, !approved.exhausted else { throw Failure("任务不属于此 Bot 或已熔断") }
        guard !approved.uncertain || checkedInterrupted else { throw Failure("结果未知，请先手动核对上次操作") }
        try ledger.update(approved.runID) { run in
            guard let current = run.jobs.first(where:{ $0.id == approved.job.id }),
                  try plan(run,current) == approved else { throw Failure("派发记录已改变，请重新确认") }
            guard !run.dispatches.contains(where:{ $0.status == .running }) else {
                throw Failure("请等待本组其余任务结束后再重新排队")
            }
            try run.retry(jobID:current.id,reviewed:approved.uncertain ? approved.dispatch : nil)
        }
    }

    /// Keep unresolved gates, blocked work, unknown outcomes and any remaining
    /// retry budget. Clearing a run must never silently reset an active job.
    private func canRemove(_ run: BotRun) -> Bool {
        guard run.botID == botID, !run.jobs.isEmpty,
              !(run.gates ?? []).contains(where:{ $0.pending }),
              !run.dispatches.contains(where:{ $0.status == .running }) else { return false }
        return run.jobs.allSatisfy { job in
            switch job.status {
            case .completed,.cancelled: return true
            case .failed:
                guard let last = run.dispatches.last(where:{ $0.jobID == job.id }) else { return false }
                return last.status == .failed && last.attempt >= BotRun.maxAttempts
            default: return false
            }
        }
    }

    func finishedRuns() throws -> [BotRun] {
        try ledger.list(botID:botID).filter(canRemove)
    }

    func removeRun(_ reviewed: BotRun) throws {
        try store.transaction {
            let current = try ledger.load(reviewed.id)
            guard canRemove(current), current == reviewed else {
                throw Failure("任务组仍有待处理工作或记录已改变，请刷新")
            }
            try ledger.remove(current.id)
        }
    }

    private func availableWorkers(project: String, endpoint: String) throws -> [BotWorker] {
        guard !project.isEmpty && !endpoint.isEmpty else { return [] }
        let retained = Set(try ledger.list(botID:botID).filter { !canRemove($0) }
            .flatMap { $0.dispatches.map(\.workerID) })
        let owner = BotWorkers(botID:botID, project:project, endpoint:endpoint, store:store)
        return try owner.list().filter { ($0.status == .completed || $0.status == .failed) && !retained.contains($0.id) }
    }

    func finishedWorkers(project: String, endpoint: String) throws -> [BotWorker] {
        try store.transaction { try availableWorkers(project:project,endpoint:endpoint) }
    }

    func removeWorker(_ reviewed: BotWorker, project: String, endpoint: String) throws {
        try store.transaction {
            guard reviewed.botID == botID, reviewed.project == project, reviewed.endpoint == endpoint,
                  try availableWorkers(project:project,endpoint:endpoint).contains(reviewed) else {
                throw Failure("子代理记录已变化、仍在使用或不属于当前项目与中转站")
            }
            try BotWorkers(botID:botID,project:project,endpoint:endpoint,store:store).remove(reviewed)
        }
    }
}
