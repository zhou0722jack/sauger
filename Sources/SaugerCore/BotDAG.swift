import Foundation

/// The durable ledger is the source of truth. Never dispatch a job based on
/// a stale copy from a previous worker completion or from the UI.
enum BotDAG {
    typealias Worker = @Sendable (BotJob, BotDispatch) async throws -> String

    /// A topological check independent of the order jobs were written to disk.
    /// Reject missing and repeated edges rather than silently dropping work.
    static func validate(_ dependencies: [String:[String]]) throws {
        var degrees = dependencies.mapValues(\.count)
        var edges = [String:[String]]()
        for (id, parents) in dependencies {
            guard !id.isEmpty, Set(parents).count == parents.count else {
                throw Failure("任务标识为空或前置任务重复")
            }
            for parent in parents {
                guard degrees[parent] != nil else { throw Failure("找不到前置任务") }
                edges[parent,default:[]].append(id)
            }
        }
        var ready = degrees.compactMap { key, degree in degree == 0 ? key : nil }
        var visited = 0
        while let job = ready.popLast() {
            visited += 1
            for dependent in edges[job] ?? [] {
                degrees[dependent,default:0] -= 1
                if degrees[dependent] == 0 { ready.append(dependent) }
            }
        }
        guard visited == degrees.count else { throw Failure("检测到循环依赖，请检查前置任务") }
    }

    /// One scheduler owns a run at a time. A second caller must not multiply
    /// its concurrency limit. Only IDs are held while worker tasks are live.
    private final class Owners: @unchecked Sendable {
        private let lock = NSLock()
        private var ids = Set<String>()
        func acquire(_ id: String) throws {
            lock.lock()
            defer { lock.unlock() }
            guard ids.insert(id).inserted else { throw Failure("此任务组正在运行") }
        }
        func release(_ id: String) {
            lock.lock()
            defer { lock.unlock() }
            ids.remove(id)
        }
    }

    private static let owners = Owners()

    private struct Completion: Sendable {
        let dispatch: BotDispatch
        let success: Bool
        let result: String
        let cancelled: Bool
    }

    /// A worker error settles only that job. Descendants are blocked by the
    /// ledger while independent work continues. Storage failures abort the run.
    @discardableResult
    static func execute(runID: String, limit: Int = 3, store: BotStore = .shared,
                        approved: BotRun? = nil, recipient: BotRecipientExecution? = nil, generation: UUID? = nil,
                        worker: @escaping Worker) async throws -> BotRun {
        guard (1...8).contains(limit) else { throw Failure("并发数应为 1 至 8") }
        try Task.checkCancellation()
        try owners.acquire(runID)
        defer { owners.release(runID) }
        let ledger = BotRuns(store:store)
        let initial = try ledger.load(runID)
        guard approved == nil || approved == initial else { throw Failure("已确认的任务组发生变化，未派发") }
        var dependencies = [String:[String]]()
        for job in initial.jobs {
            guard dependencies.updateValue(job.dependencies,forKey:job.id) == nil else {
                throw Failure("任务标识重复")
            }
        }
        try validate(dependencies)
        guard !initial.jobs.contains(where: { $0.activeDispatchID != nil }) else {
            throw Failure("此任务组有未结束的派发，请先检查其状态")
        }
        // Only work the user saw before starting may run in this invocation.
        var remaining = recipient?.grant.jobIDs ?? Set(initial.jobs.map(\.id))
        return try await withThrowingTaskGroup(of:Completion.self) { group in
            var count = 0
            while true {
                if !Task.isCancelled && count < limit {
                    let run = try ledger.load(runID)
                    let candidates = run.ready.filter { remaining.contains($0.id) }
                    for candidate in candidates.prefix(limit-count) {
                        if Task.isCancelled { break }
                        let attempt = try ledger.update(runID) { current -> BotDispatch? in
                            guard current.botID == initial.botID else { throw Failure("任务组所属 Bot 已改变") }
                            if let recipient {
                                try recipient.authorize(candidate,in:current,store:store)
                            } else if let card = try BotItems.all(store).first(where:{ $0.runID == runID }),
                                      approved != nil || card.botID != current.botID || card.assignedToMe {
                                guard card.botID == current.botID, !card.assignedToMe, !card.status.closed,
                                      generation == nil || card.delivery?.generation == generation,
                                      card.paused != true, card.handoff == nil, card.delivery?.authorized == true,
                                      card.delivery?.wait == nil, card.delivery?.jobs.contains(candidate.id) == true
                                else { return nil }
                            }
                            guard current.ready.contains(candidate) else { return nil }
                            return try current.dispatch(jobID:candidate.id,workerID:UUID().uuidString)
                        }
                        guard let attempt else { continue }
                        remaining.remove(candidate.id)
                        count += 1
                        group.addTask {
                            do {
                                try Task.checkCancellation()
                                let result = try await worker(candidate,attempt)
                                return Completion(dispatch:attempt,success:true,result:result,cancelled:false)
                            } catch is CancellationError {
                                return Completion(dispatch:attempt,success:false,result:"已停止",cancelled:true)
                            } catch {
                                return Completion(dispatch:attempt,success:false,result:error.localizedDescription,cancelled:false)
                            }
                        }
                    }
                }
                guard count > 0, let item = try await group.next() else { break }
                count -= 1
                try ledger.update(runID) { run in
                    let attempt = item.dispatch
                    guard run.jobs.contains(where:{ $0.id == attempt.jobID && $0.activeDispatchID == attempt.id }) else {
                        // A late report after an explicit cancellation or
                        // recovery must never settle another dispatch.
                        return
                    }
                    if let recipient {
                        guard let job = run.jobs.first(where:{ $0.id == attempt.jobID }),
                              (try? recipient.authorize(job,in:run,store:store)) != nil else {
                            try run.interrupt(attempt)
                            return
                        }
                    } else if let generation {
                        guard let card = try BotItems.all(store).first(where:{ $0.runID == runID }),
                              card.delivery?.generation == generation,
                              BotWorkerPermit.canSettle(attempt,on:card,success:item.success,store:store) else {
                            try run.interrupt(attempt)
                            return
                        }
                    }
                    if item.cancelled { try run.cancel(jobID:attempt.jobID) }
                    else {
                        try run.finish(dispatchID:attempt.id,workerID:attempt.workerID,
                                       success:item.success,result:item.result)
                    }
                }
                if approved != nil { try BotDelivery.sync(runID,store:store) }
            }
            try Task.checkCancellation()
            return try ledger.load(runID)
        }
    }
}
