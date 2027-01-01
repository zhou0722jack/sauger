import Foundation

extension Session {
    /// Explicitly scheduled local notices never require a model grant. Model
    /// tasks stay in the existing automatic/manual BotWake consumer.
    func deliverLocalSchedules(_ bot: BotIdentity, workspace: Workspace, project:String, endpoint:String, db:Journal) async throws {
        let queue = BotWake()
        // Local delivery has durable chat and item receipts. Only these
        // idempotent events can be resumed after an interrupted process.
        for event in try queue.list(botID:bot.id) where event.kind == BotAutomation.localKind &&
            event.status == .interrupted && event.matches(project:project,endpoint:endpoint) {
            try queue.retry(event)
        }
        for pending in try queue.list(botID:bot.id).reversed() where pending.kind == BotAutomation.localKind &&
            pending.status == .pending && pending.matches(project:project,endpoint:endpoint) {
            try Task.checkCancellation()
            guard let event = try queue.claim(pending,project:project,endpoint:endpoint) else { continue }
            do { try await deliverSchedule(event,bot:bot,workspace:workspace,db:db,automatic:true) }
            catch {
                try queue.finish(event,success:false,result:error.localizedDescription)
                botIssue = error.localizedDescription
            }
        }
    }

    func deliverSchedule(_ event:BotWake.Event,bot:BotIdentity,workspace:Workspace,db:Journal,automatic:Bool) async throws {
        let queue = BotWake()
        let row = try BotAutomation.resolve(event,workspace:workspace)
        guard let route = row.automation else { throw Failure("定时任务缺少来源") }
        let origin = route.origin
        let validate: @MainActor () throws -> Void = {
            let live = self.resolveBotWorkspace(for:bot.id)
            guard try BotStore.shared.bots().contains(bot), bot.enabled, live.scopeProjectID == origin.project,
                  live.executionRoot?.standardizedFileURL.resolvingSymlinksInPath().path == workspace.root.path,
                  try Connection.resolve(self.endpoint).absoluteString == origin.endpoint,
                  try BotChats.list(db,botID:bot.id).contains(where:{ $0.id == origin.chat }) else {
                throw Failure("原会话、Bot 或授权项目已变化")
            }
            if automatic && route.action == .task {
                guard try queue.automatic(botID:bot.id,project:origin.project,endpoint:origin.endpoint)
                else { throw Failure("自动处理已关闭") }
            }
            _ = try BotAutomation.resolve(event,workspace:workspace)
        }
        try validate()
        let reply: String
        switch route.action {
        case .reminder: reply = row.prompt
        case .task:
            reply = try await readOnlyBotReply(bot:bot,prompt:row.prompt,root:workspace.root,mode:workspace.mode,validate:validate)
        case .patrol:
            let patrol = BotPatrol(origin:origin)
            reply = try await Task.detached(priority:.utility) {
                try patrol.scan(workspace) {
                    _ = try BotAutomation.resolve(event,workspace:workspace)
                    guard let binding = try BotWorkspace.loadBinding(botID:bot.id),
                          binding.directoryFingerprint == origin.fingerprint else { throw Failure("巡视项目绑定已变化") }
                }
            }.value
        }
        try validate()
        let title = (route.action == .reminder ? "提醒 · " : "自动化 · ") + row.title
        let entry = Entry(title,reply,kind:.message)
        try BotStore.shared.transaction {
            try validate()
            if try db.writeScheduled(entry,botID:bot.id,chat:origin.chat,eventID:event.id), currentID == origin.chat {
                entries.append(entry)
            }
            try route.notifyItem(event:event,text:reply)
            try queue.finish(event,success:true,result:String(reply.prefix(1000)))
        }
        refreshBotChats()
        refreshBotSummaries()
    }
}
