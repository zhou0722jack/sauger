import Foundation

/// An immutable receipt survives reuse of a worker's ID for another attempt.
/// It is display history only. It cannot authorize execution or a Git write.
struct BotDeliveryCommit: Codable, Equatable, Sendable {
    let itemID: String
    let origin: BotDelivery.Origin
    let workerID: String
    let attempt: String
    let sha: String
    let paths: [String]

    static func validSHA(_ text: String) -> Bool {
        text.utf8.count == 40 && text.allSatisfy { $0.isASCII && $0.isHexDigit } && text.contains { $0 != "0" }
    }

    init?(_ worker: BotWorker, item: BotItem) {
        guard let data = item.delivery, let origin = data.origin, data.workerIDs.contains(worker.id),
              worker.botID == origin.botID, worker.project == origin.project, worker.endpoint == origin.endpoint,
              worker.originConversationID == origin.chat, worker.rootFingerprint == origin.fingerprint,
              worker.status == .completed, worker.writable, let ac = worker.autoCommit, ac.state == .committed,
              ac.attempt == worker.attempt, !ac.attempt.isEmpty,
              ac.deliveryItemID == nil || ac.deliveryItemID == item.id,
              let sha = ac.commitSHA, Self.validSHA(sha) else { return nil }
        if let permit = data.workerPermits?[worker.id] {
            guard permit.itemID == item.id, permit.workerID == worker.id, permit.origin == origin,
                  permit.attempt == ac.attempt, permit.writable else { return nil }
        } else {
            // Older ledgers may lack permits. Never infer ownership from just
            // a reused worker ID or a matching chat.
            guard ac.deliveryItemID == item.id || data.receipts.contains(ac.attempt) else { return nil }
        }
        self.itemID = item.id
        self.origin = origin
        self.workerID = worker.id
        self.attempt = ac.attempt
        self.sha = sha.lowercased()
        self.paths = ac.committedPaths
    }

    func belongs(to item: BotItem) -> Bool {
        guard let scope = item.delivery?.origin else { return false }
        return itemID == item.id && origin.botID == scope.botID && origin.project == scope.project &&
            origin.endpoint == scope.endpoint && origin.fingerprint == scope.fingerprint &&
            item.delivery?.workerIDs.contains(workerID) == true && Self.validSHA(sha)
    }

    /// Project only a settled, verified ledger entry. Replay is idempotent
    /// even if the process died after the worker save but before the card save.
    static func record(_ worker: BotWorker, store: BotStore) throws {
        guard worker.autoCommit?.state == .committed else { return }
        try store.transaction {
            let candidates: [BotItem]
            if let id = worker.autoCommit?.deliveryItemID {
                candidates = try BotItems.find(id,store:store).map { [$0] } ?? []
            } else {
                candidates = try BotItems.all(store)
            }
            let matches = candidates.compactMap { Self(worker,item:$0) }
            guard matches.count == 1, let receipt = matches.first else { return }
            try BotItems.mutate(receipt.itemID,revision:nil,store:store) { item in
                guard item.verifiedCommits?.contains(where:{
                    $0.workerID == receipt.workerID && $0.attempt == receipt.attempt
                }) != true else { return }
                if item.verifiedCommits == nil { item.verifiedCommits = [] }
                item.verifiedCommits?.append(receipt)
                try item.record(.edit,"已验证本地提交 · \(receipt.sha) · \(worker.taskName.prefix(160))")
            }
        }
    }
}

extension BotItem {
    /// The same resolver is used for item_show, the card and SHA backlinks.
    /// Distinct attempts keep independent receipts even if a manual link
    /// references the same commit. Preserve the manual link order.
    func commitSHAs(workers: [BotWorker]) -> [String] {
        let manual = delivery?.commits ?? []
        let saved = (verifiedCommits ?? []).filter { $0.belongs(to:self) }.map(\.sha)
        let live = workers.compactMap { BotDeliveryCommit($0,item:self)?.sha }
        var seen = Set<String>()
        return (manual + saved + live).map { $0.lowercased() }.filter {
            BotDeliveryCommit.validSHA($0) && seen.insert($0).inserted
        }
    }

    func linksCommit(project: String, sha: String, store: BotStore = .shared) -> Bool {
        guard delivery?.origin?.project == project, BotDeliveryCommit.validSHA(sha) else { return false }
        if commitSHAs(workers:[]).contains(sha.lowercased()) { return true }
        guard delivery?.workerIDs.isEmpty == false else { return false }
        let workers = (try? BotDelivery.relatedWorkers(self,store:store)) ?? []
        return commitSHAs(workers:workers).contains(sha.lowercased())
    }
}
