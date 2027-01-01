import Foundation

/// Shared only by one explicit, interactive delegation tree. The root owns
/// consent, children can only ask questions and address their own peers.
final class WorkerTeam {
    let id = UUID().uuidString
    let channel: WorkerChannel
    let questions: WorkerQuestions
    let approvals: WorkerApprovals
    let validate: () throws -> Void
    private let attention = Attention()
    private actor Attention {
        var shown = Set<String>()
        func announce(_ ids:[String]) -> Bool {
            let fresh = !Set(ids).isSubset(of:shown)
            shown.formUnion(ids)
            return fresh
        }
    }

    init(parent:LocalTools,bot:BotRuntime?) throws {
        channel = WorkerChannel(rootID:id)
        validate = { try bot?.validate() }
        questions = WorkerQuestions(review:parent.operationReview,forwarding:.manual)
        approvals = try WorkerApprovals(project:WorkerApprovals.projectID(for:parent.workspace.root),
            fallbackDelay:.seconds(25),policy:{
                let enabled = await parent.allowCoordinatorReview()
                return .from(coordinatorApprovalEnabled:enabled,parentReadOnly:parent.readOnly,
                    parentIsolated:parent.isolated,parentCanDelegate:bot?.policy.canDelegate ?? true,
                    parentCanWrite:bot?.policy.canWrite ?? true,parentCanExecute:parent.shell.enabled,
                    botPolicy:bot?.policy)
            },review:parent.review)
    }

    func close() async {
        await questions.close()
        await approvals.close()
        await channel.close()
    }

    /// Return control to the model while workers are waiting for a decision.
    /// If the coordinator waits again without answering, forward to the user.
    func wait(_ args:Object,pool:NestedWorkers) async throws -> String {
        let timeout = args["timeout_ms"] as? Int ?? 30000
        guard (0...120000).contains(timeout) else { throw Failure("等待范围为 0 至 120000 毫秒") }
        let clock = ContinuousClock()
        let until = clock.now.advanced(by:.milliseconds(timeout))
        var query = args
        repeat {
            try Task.checkCancellation()
            let questions = await self.questions.drainUnnotified()
            if !questions.isEmpty {
                return try json(["pending":true,"questions":WorkerQuestions.formatPayload(questions,detail:true).rows,
                                 "next":"使用 worker_reply 回答，或转交用户，再调用 wait_agent。"] as Object)
            }
            for item in await self.questions.pending() {
                _ = try? await self.questions.forward(questionID:item.id)
            }
            let needsDecision = await approvals.snapshot(includeResolved:false)
            let actionable = needsDecision.filter { $0.coordinatorApprovable && !$0.userReviewStarted }
            if !actionable.isEmpty {
                if await attention.announce(actionable.map(\.id)) {
                    return try await approvals.run("worker_approvals",[:])
                }
                await approvals.requestUserReview()
            }
            query["timeout_ms"] = min(timeout,400)
            let result = try await pool.run("wait_agent",query)
            if timeout == 0 || clock.now >= until || (try? object(result)["pending"] as? Bool) != true {
                return result
            }
        } while !Task.isCancelled
        throw CancellationError()
    }
}

struct WorkerContext {
    let team: WorkerTeam
    let id: String
    let name: String
    let pool: NestedWorkers

    func run(_ tool:String,_ args:Object) async throws -> String? {
        try team.validate()
        if WorkerChannel.names.contains(tool) { return try await team.channel.run(tool,args,senderID:id) }
        if WorkerQuestions.childNames.contains(tool) {
            return try await team.questions.runChild(tool,args,workerID:id,taskName:name)
        }
        if NestedWorkers.names.contains(tool) { return try await pool.run(tool,args) }
        return nil
    }
}
