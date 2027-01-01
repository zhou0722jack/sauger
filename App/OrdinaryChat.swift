import Foundation

extension Session {
    enum Delivery { case normal, queue, steer }

    func send() {
        submitComposerInput(delivery: .normal)
    }

    /// Shared entry for the composer, goal/plan actions and slash commands.
    /// Asynchronous callers pass the captured conversation ID to fence stale UI.
    func submitChat(_ text: String, files: [ChatAttachment] = [], skills: [String] = [],
                    delivery: Delivery = .normal, conversation: String? = nil, consumeDraft: Bool = false) {
        do {
            guard workerChat == nil, conversation == nil || conversation == currentID else {
                throw Failure("目标会话已变化，请回到原会话发送")
            }
            var box = try checkedOutbox()
            guard delivery != .steer || acceptingSteering else { throw Failure("已过本轮插话时机，请排队发送") }
            let startNow = delivery == .normal && !busy && box.active == nil && box.waiting.isEmpty
            let item = try box.enqueue(text:text,files:files,skills:skills,steer:delivery == .steer,
                                       userText:consumeDraft ? draft : text)
            try storeOutbox(box,clearing:consumeDraft)
            if consumeDraft { chatHistory.didEnqueue(item, conversationID:box.conversation) }
            if startNow { sendWaiting() }
        } catch { self.error = error.localizedDescription }
    }

    func sendWaiting(_ only: UUID? = nil) {
        do {
            var box = try checkedOutbox()
            guard recovery == nil || box.active == nil, let id = only ?? box.waiting.first?.id else { return }
            if busy {
                guard let only, box.active != nil else { return }
                try box.prioritizeSingle(only)
                try storeOutbox(box)
            } else {
                try box.start(id,single:only != nil)
                startTurn(box)
            }
        } catch { self.error = error.localizedDescription }
    }

    func changeWaiting(_ edit: (inout ChatOutbox) throws -> Void) {
        do {
            var box = try checkedOutbox()
            try edit(&box)
            try storeOutbox(box)
            chatHistory.reconcileQueue(box)
        } catch { self.error = error.localizedDescription }
    }

    func steerQueued(_ id: UUID) {
        guard acceptingSteering else { error = "已过本轮插话时机，消息仍在队列中"; return }
        changeWaiting { try $0.steer(id) }
    }

    func mergeWaiting(_ ids: Set<UUID>) {
        do {
            var box = try checkedOutbox()
            let sources = box.waiting.filter { ids.contains($0.id) }.map(\.id)
            let merged = try box.merge(ids)
            if recovery == nil { box.singleWaiting = merged.id }
            try storeOutbox(box)
            chatHistory.didMerge(sources, into:merged, conversationID:box.conversation)
            if recovery == nil { sendWaiting(merged.id) }
        } catch { self.error = error.localizedDescription }
    }

    func resumeOrdinary(verified: Bool) {
        guard !busy, let recovery else { return }
        do {
            var box = try checkedOutbox()
            try box.resume(recovery,history:ordinaryHistory,verified:verified)
            startTurn(box)
        } catch { self.error = error.localizedDescription }
    }
}
