import Foundation

extension BotDelivery {
    /// Cold launch only. A worker can have durably finished just before the
    /// process died, without the scheduler having saved its dispatch result.
    /// IDs alone are insufficient because a worker can have multiple turns.
    static func recoverDispatches(store: BotStore) throws {
        let ledger = BotRuns(store:store)
        let cards = try BotItems.all(store)
        for run in try ledger.list() where run.jobs.contains(where:{ $0.status == .dispatched }) {
            let card = cards.first { $0.runID == run.id }
            let workers = card.flatMap { try? relatedWorkers($0,store:store) } ?? []
            try ledger.update(run.id) { state in
                for dispatch in state.dispatches where dispatch.status == .running {
                    guard let card, let origin = card.delivery?.origin, origin.botID == state.botID,
                          BotWorkerPermit.canSettle(dispatch,on:card,success:true,store:store),
                          let token = card.delivery?.dispatchAttempts?[dispatch.id],
                          let worker = workers.first(where:{ $0.id == dispatch.workerID && $0.attempt == token }),
                          worker.status == .completed, worker.originConversationID == origin.chat,
                          worker.rootFingerprint == origin.fingerprint, worker.model == origin.model,
                          worker.botID == origin.botID, worker.project == origin.project, worker.endpoint == origin.endpoint,
                          let result = try? worker.history.reply, !result.isEmpty else { continue }
                    try state.finish(dispatchID:dispatch.id,workerID:worker.id,success:true,result:result)
                }
                _ = state.recoverInterrupted()
            }
        }
    }

    /// Pause is orthogonal to a pending decision or an external wait. An
    /// in-flight review loses its grant instead of being retried on resume.
    static func pause(_ item: BotItem, _ value: Bool, store: BotStore = .shared) throws -> BotItem {
        try BotItems.mutate(item.id,revision:item.revision,store:store) { card in
            guard !card.status.closed, (card.paused == true) != value else { return }
            card.paused = value
            if value { card.delivery?.generation = nil }
            if value, card.recipientGrant != nil {
                try card.setStatus(.needsYou,note:"已暂停并撤销接收方授权，核对实际结果后方可重新授权。")
            } else if value, card.delivery?.claim != nil {
                card.delivery?.suspend(preserveWait:true)
                try card.setStatus(.needsYou,note:"已暂停正在进行的复核，请核对实际结果后重新授权。")
            } else {
                try card.record(.edit,value ? "暂停自动续办" : "解除暂停，仍需满足原唤醒条件和权限")
            }
        }
    }
}
