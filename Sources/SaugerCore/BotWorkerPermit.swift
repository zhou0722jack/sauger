import Foundation

extension BotItem {
    func unchecked(_ worker: BotWorker, in run: BotRun?) -> Bool {
        guard worker.status == .interrupted else { return false }
        return run?.dispatches.contains(where:{
            $0.workerID == worker.id && $0.status == .interrupted && $0.reviewedInterruptionAt != nil &&
            delivery?.dispatchAttempts?[$0.id] == worker.attempt
        }) != true
    }
}

/// Exact authorization for one attempt of a card-backed worker. The card
/// owns this record so reassignment and revocation need only one atomic save.
struct BotWorkerPermit: Codable, Equatable, Sendable {
    let itemID: String
    let generation: UUID
    let origin: BotDelivery.Origin
    let workerID: String
    let attempt: String
    let model: String
    let writable: Bool
    let runID: String?
    let dispatchID: String?
    let claim: String?
    let binding: BotProjectBinding?
    let policy: BotPolicy

    init(card: BotItem, generation: UUID, origin: BotDelivery.Origin, worker: BotWorker,
         dispatch: BotDispatch?, store: BotStore) throws {
        itemID = card.id
        self.generation = generation
        self.origin = origin
        workerID = worker.id
        attempt = worker.attempt
        model = worker.model
        writable = worker.writable
        runID = card.runID
        dispatchID = dispatch?.id
        claim = card.delivery?.claim
        binding = try BotWorkspace.loadBinding(botID:origin.botID,store:store)
        policy = try BotGates.policy(botID:origin.botID,store:store)
    }

    func validate(store: BotStore, status: BotWorker.Status = .running,
                  committing: Bool = false) throws {
        try store.transaction {
            let workers = BotWorkers(botID:origin.botID,project:origin.project,endpoint:origin.endpoint,store:store)
            guard let card = try BotItems.find(itemID,store:store), card.botID == origin.botID,
                  card.creatorID == card.botID, !card.assignedToMe, card.handoff == nil, card.recipientGrant == nil,
                  !card.status.closed, card.paused != true, card.status != .waiting, card.runID == runID,
                  let data = card.delivery, data.authorized, data.origin == origin, data.wait == nil,
                  data.generation == generation, data.workerPermits?[workerID] == self,
                  data.workerIDs.contains(workerID), committing || data.claim == claim,
                  let worker = try workers.list().first(where:{ $0.id == workerID }),
                  worker.status == status, worker.attempt == attempt, worker.model == model, worker.writable == writable,
                  worker.originConversationID == origin.chat, worker.rootFingerprint == origin.fingerprint,
                  try store.bots().contains(where:{ $0.id == origin.botID && $0.enabled }),
                  try BotGates.policy(botID:origin.botID,store:store) == policy, policy.canDelegate,
                  !writable || policy.canWrite, try BotWorkspace.loadBinding(botID:origin.botID,store:store) == binding
            else { throw Failure("待办已暂停、转交或执行授权批次已改变") }
            if let dispatchID, let runID {
                let run = try BotRunBinding.requireMutation(runID:runID,botID:origin.botID,conversation:origin.chat,
                    project:origin.project,endpoint:origin.endpoint,allowBusy:true,store:store)
                guard data.dispatchAttempts?[dispatchID] == attempt,
                      let dispatch = run.dispatches.first(where:{ $0.id == dispatchID && $0.workerID == workerID }),
                      data.jobs.contains(dispatch.jobID), dispatch.status == (committing ? .succeeded : .running),
                      run.jobs.contains(where:{ job in
                          job.id == dispatch.jobID && (committing ? job.status == .completed : job.activeDispatchID == dispatchID)
                      }) else { throw Failure("原派发已失效") }
            }
        }
    }

    /// A non-card worker has no delivery authorization to check. Never
    /// downgrade a linked worker with a missing receipt to that legacy path.
    static func linked(to worker: BotWorker, store: BotStore) throws -> Self? {
        let linked = try BotItems.all(store).filter {
            $0.delivery?.workerPermits?[worker.id]?.origin.botID == worker.botID ||
                ($0.delivery?.origin?.botID == worker.botID && $0.delivery?.workerIDs.contains(worker.id) == true)
        }
        guard !linked.isEmpty else { return nil }
        guard let permit = linked.compactMap({ $0.delivery?.workerPermits?[worker.id] }).first(where:{
            $0.attempt == worker.attempt
        }) else { throw Failure("缺少本次执行授权记录，请人工核对") }
        return permit
    }

    static func canSettle(_ dispatch: BotDispatch, on card: BotItem, success: Bool, store: BotStore) -> Bool {
        guard let permit = card.delivery?.workerPermits?[dispatch.workerID],
              permit.itemID == card.id, permit.dispatchID == dispatch.id else { return false }
        return (try? permit.validate(store:store,status:success ? .completed : .failed)) != nil
    }

    static func validateCommit(_ expected: BotWorker, store: BotStore) throws {
        let workers = BotWorkers(botID:expected.botID,project:expected.project,endpoint:expected.endpoint,store:store)
        guard let live = try workers.list().first(where:{ $0.id == expected.id }),
              live.status == .completed, live.attempt == expected.attempt, live.autoCommit == expected.autoCommit,
              live.autoCommit?.state == .processing, live.autoCommit?.attempt == live.attempt else {
            throw Failure("自动提交所属执行批次已失效")
        }
        let permit = try linked(to:live,store:store)
        if let itemID = live.autoCommit?.deliveryItemID, permit?.itemID != itemID {
            throw Failure("原待办已删除或关联已变化")
        }
        try permit?.validate(store:store,status:.completed,committing:true)
    }
}
