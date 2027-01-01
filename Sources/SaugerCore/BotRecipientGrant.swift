import Foundation

/// Issued only by the recipient's native confirmation sheet. A wake, model
/// argument, sender's delivery authorization or card comment cannot issue it.
struct BotRecipientGrant: Codable, Equatable, Sendable {
    let id: UUID
    let itemID: String
    let bot: BotIdentity
    let binding: BotProjectBinding?
    let project: String
    let fingerprint: String
    let endpoint: String
    let model: String
    let runID: String?
    let runVersion: Date?
    let jobIDs: Set<String>
    let instruction: String?
    let handoffKey: String?
    private(set) var claimed = false

    /// Preview and approval compare both the original card revision and the
    /// authoritative run, including gates and already completed attempts.
    struct Preview: Identifiable {
        let id = UUID()
        let item: BotItem
        let bot: BotIdentity
        let binding: BotProjectBinding?
        let workspace: Workspace
        let fingerprint: String
        let project: String
        let endpoint: String
        let model: String
        let run: BotRun?
        var steps: [BotJob] { run?.jobs.filter { $0.status == .ready || $0.status == .pending } ?? [] }

        init(item: BotItem, bot: BotIdentity, workspace: Workspace, connection: Connection,
             store: BotStore = .shared) throws {
            self.item = item
            self.bot = bot
            self.workspace = workspace
            fingerprint = try BotWorkspace.directoryFingerprint(workspace.root)
            binding = try BotWorkspace.loadBinding(botID:bot.id,store:store)
            project = binding?.folderID ?? BotWorkspace.standaloneScopeID(botID:bot.id)
            endpoint = connection.endpoint.absoluteString
            model = connection.model
            run = try item.runID.map { try BotRuns(store:store).load($0) }
            guard item.botID == bot.id, item.creatorID != bot.id, !item.status.closed, !item.assignedToMe,
                  item.recipientGrant == nil, try BotItemHandoff.ready(item,store:store),
                  try !BotDelivery.relatedWorkers(item,store:store).contains(where:{ item.unchecked($0,in:run) }),
                  run?.ready.isEmpty != true,
                  run?.dispatches.contains(where:\.uncheckedInterruption) != true
            else { throw Failure("暂无可授权步骤。请先核对中断结果、暂停、等待条件和待答问题。") }
            guard item.handoff != nil || item.linkedChatID != nil else {
                throw Failure("请先在原卡点「准备交给 Bot」关联接收方聊天。")
            }
            try grant(instruction:nil).checkScope(item,workspace:workspace,store:store)
        }

        private func grant(instruction: String?) -> BotRecipientGrant {
            BotRecipientGrant(id:id,itemID:item.id,bot:bot,binding:binding,project:project,
                              fingerprint:fingerprint,endpoint:endpoint,model:model,runID:item.runID,
                              runVersion:run?.updated,jobIDs:Set(steps.map(\.id)),instruction:instruction,
                              handoffKey:item.handoff?.key)
        }

        /// Only this host action can supply a standalone instruction. Do not
        /// default to text from the card, a worker report or a model response.
        func approve(instruction: String = "", store: BotStore = .shared) throws -> BotItem {
            let grant = try grant(instruction:run == nil ? BotDelivery.checked(instruction,limit:8192) : nil)
            return try BotItems.mutate(item.id,revision:item.revision,store:store) { current in
                guard current == item, try BotItemHandoff.ready(current,store:store),
                      try current.runID.map({ try BotRuns(store:store).load($0) }) == run
                else { throw Failure("待办或执行计划已变化，未授权") }
                try grant.checkScope(current,workspace:workspace,store:store)
                if let handoff = current.handoff {
                    guard try handoff.enqueue(current,store:store).status == .pending else {
                        throw Failure("请先核对接手事件状态，刷新后再授权")
                    }
                }
                current.recipientGrant = grant
                let scope = grant.instruction ?? steps.map(\.title).joined(separator:"、")
                try current.setStatus(.working,note:"单次授权 \(bot.name) 在 \(project) 执行\n" +
                    String(decoding:scope.utf8.prefix(3000),as:UTF8.self))
            }
        }
    }

    private func checkScope(_ card: BotItem, workspace: Workspace, store: BotStore) throws {
        let policy = try BotGates.policy(botID:bot.id,store:store)
        guard bot.enabled, try store.bots().contains(bot), policy.autoApprove, policy.canDelegate,
              bot.model.isEmpty || bot.model == model, !model.isEmpty, card.botID == bot.id,
              !card.assignedToMe, !card.status.closed, card.paused != true, card.status != .waiting,
              card.runID == runID, card.delivery?.authorized != true, card.delivery?.claim == nil,
              card.delivery?.wait == nil, try BotWorkspace.loadBinding(botID:bot.id,store:store) == binding,
              workspace.mode == (binding == nil ? .botIsolated : .project),
              try BotWorkspace.directoryFingerprint(workspace.root) == fingerprint,
              binding == nil || binding?.directoryFingerprint == fingerprint,
              try binding?.gitFingerprint == nil || BotWorkspace.gitFingerprint(workspace.root) == binding?.gitFingerprint,
              BotItemHandoff.permits(card,project:project,endpoint:endpoint,fingerprint:fingerprint,store:store)
        else { throw Failure("接收方权限、任务或工作树已变化，不能执行") }
    }

    @discardableResult
    func revoke(_ reason: String, store: BotStore = .shared) throws -> BotItem {
        try BotItems.mutate(itemID,revision:nil,store:store) { card in
            guard card.recipientGrant?.id == id else { return }
            card.recipientGrant = nil
            try card.setStatus(.needsYou,note:reason)
        }
    }

    /// Persist the single-use claim before any model request or workspace write.
    /// A second consumer must never clear a claim it failed to acquire.
    func claim(workspace: Workspace, connection: Connection, store: BotStore = .shared) throws -> BotRecipientGrant {
        try store.transaction {
            guard let item = try BotItems.find(itemID,store:store), item.recipientGrant == self, !claimed,
                  item.handoff == nil, item.status == .working else { throw Failure("暂无待领取的接手续办授权") }
            do {
                try checkScope(item,workspace:workspace,store:store)
                if let handoffKey {
                    guard try BotWake(store:store).list(botID:bot.id).contains(where:{
                        $0.key == handoffKey && $0.kind == BotItemHandoff.kind && $0.status == .succeeded
                    }) else { throw Failure("缺少接手复核完成记录，请核对结果后重新授权。") }
                }
                guard connection.model == model, connection.endpoint.absoluteString == endpoint,
                      try BotItemHandoff.ready(item,store:store),
                      try runID.map({ try BotRuns(store:store).load($0).updated }) == runVersion
                else { throw Failure("接手模型、中转站或执行计划已变化，请重新授权") }
                var receipt = self
                receipt.claimed = true
                try BotItems.mutate(item.id,revision:item.revision,store:store) { card in
                    card.recipientGrant = receipt
                    try card.record(.edit,"接收方开始执行已授权步骤 · " + id.uuidString)
                }
                return receipt
            } catch {
                try revoke(error.localizedDescription,store:store)
                throw error
            }
        }
    }

    func validate(workspace: Workspace, store: BotStore) throws {
        try Task.checkCancellation()
        try store.transaction {
            guard claimed, let card = try BotItems.find(itemID,store:store), card.recipientGrant == self,
                  card.handoff == nil, card.status == .working else { throw Failure("接手续办已撤销或转交") }
            try checkScope(card,workspace:workspace,store:store)
        }
    }
}
