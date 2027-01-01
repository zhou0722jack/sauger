import Foundation

/// Hooks belong only to the foreground parent turn. Child agents and Bot tasks
/// never inherit the inbox or acknowledge its messages.
struct ChatTurnControl {
    struct Input {
        let id: UUID
        let prompt: String
        let files: [ChatAttachment]
        var item: Object { ["role":"user","content":ChatAttachment.display(prompt,files)] }
    }

    /// When ending is true, returning an empty batch must also close admission.
    let take: @MainActor (_ ending: Bool) throws -> [Input]
    let received: @MainActor ([UUID], [Object]) async throws -> Void
    let before: @MainActor (ChatOutbox.Tool) throws -> Bool
    let checkpoint: @MainActor (ChatOutbox.Tool?, [Object]) async throws -> Void
    var completedCalls = Set<String>()
    var planning = false
    var goal: ChatGoal?
    var advanceGoal: (@MainActor (ChatGoal, [Object]) async throws -> Void)?

    var receipts = [String:ChatOutbox.Tool]()
    let legacy = ChatLegacyReceipts()

    func wouldReplay(_ call: Object, history: [Object]) -> Bool {
        guard !completedCalls.isEmpty, let operation = ChatOutbox.Tool.identity(call) else { return false }
        if receipts.values.contains(where: {
            completedCalls.contains($0.id) && $0.failed == false && $0.operation == operation
        }) { return true }
        let missing = completedCalls.subtracting(receipts.keys)
        return !missing.isEmpty && legacy.matches(operation,completed:missing,history:history)
    }

    /// Keep all call/output pairs valid even if the app exits between two tools.
    /// These placeholders are used only for recovery or explicitly skipped work.
    static func placeholders(_ calls: ArraySlice<Object>, skipped: Bool = false) -> [Object] {
        let status = skipped ? "Not executed. Re-evaluate against the latest user request and actual project state."
                             : "No confirmed output at this checkpoint. Verify actual state before continuing. Never assume a write failed."
        return calls.map { call in
            let kind = call["type"] as? String ?? "function_call"
            return ["type":kind + "_output","call_id":call["call_id"] as? String ?? "",
                    "output":status]
        }
    }

    static func request(_ history: [Object], inputs: [Input]) throws -> [Object] {
        guard inputs.contains(where: { !$0.files.isEmpty }) else { return history }
        var items = history
        let users = history.indices.filter { history[$0]["role"] as? String == "user" }.suffix(inputs.count)
        guard users.count == inputs.count else { throw Failure("附件所属消息已被压缩，请核对后续接") }
        for (index, input) in zip(users, inputs) where !input.files.isEmpty {
            items = try ChatAttachment.requestItems(items,prompt:input.prompt,files:input.files,at:index)
        }
        return items
    }
}
