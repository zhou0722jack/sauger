import SwiftUI

extension Session {
    func previewRecipientWork(_ item: BotItem, bot: BotIdentity) throws -> BotRecipientGrant.Preview {
        guard !isSecondary, !busy else { throw Failure("请在空闲的主会话中授权") }
        let target = resolveBotWorkspace(for:bot.id)
        guard let root = target.executionRoot else { throw Failure("接收方工作空间不可用") }
        return try BotRecipientGrant.Preview(item:item,bot:bot,workspace:Workspace(root,mode:target.workspaceMode),
                                             connection:botConnection(bot))
    }

    func approveRecipientWork(_ preview: BotRecipientGrant.Preview, instruction: String) throws -> BotItem {
        guard !busy, !isSecondary, botJournal != nil else { throw Failure("请在空闲的主会话中授权") }
        let live = try previewRecipientWork(preview.item,bot:preview.bot)
        guard live.project == preview.project, live.fingerprint == preview.fingerprint,
              live.endpoint == preview.endpoint, live.model == preview.model else { throw Failure("接收方环境已更改，请重新核对") }
        let card = try preview.approve(instruction:instruction)
        guard let grant = card.recipientGrant else { throw Failure("授权未保存") }
        do {
            if let handoff = card.handoff {
                // Manually consume the same event. It still performs only a
                // read-only review before the separately approved execution.
                try consumeEvent(handoff.enqueue(card,store:.shared))
            } else {
                startRecipientWork(grant)
            }
            return card
        } catch {
            try grant.revoke("未能开始接手续办，请核对事件。")
            throw error
        }
    }

    func startRecipientWork(_ grant: BotRecipientGrant) {
        task = Task {
            defer { task = nil; refreshBots() }
            await continueRecipientWork(grant)
        }
    }

    func continueRecipientWork(_ grant: BotRecipientGrant) async {
        do {
            let bot = grant.bot
            let config = try botConnection(bot)
            let target = resolveBotWorkspace(for:bot.id)
            guard let root = target.executionRoot, let db = botJournal,
                  let chat = try BotItems.find(grant.itemID)?.linkedChatID else { throw Failure("请先打开接收方会话") }
            let workspace = try Workspace(root,mode:target.workspaceMode)
            let result = try await BotRecipientExecution.execute(grant,agent:Agent(connection:config),workspace:workspace) {
                let live = self.resolveBotWorkspace(for:bot.id)
                let connection = try self.botConnection(bot)
                guard connection.endpoint == config.endpoint, connection.model == config.model,
                      live.executionRoot == root, live.scopeProjectID == grant.project,
                      try BotChats.list(db,botID:bot.id).contains(where:{ $0.id == chat })
                else { throw Failure("接收方会话、模型或工作空间已变化") }
            }
            let entry = Entry("接续执行",String(result.prefix(4000)),kind:.message)
            try db.write(entry,id:chat)
            if currentID == chat { entries.append(entry) }
        } catch {
            // Only abandon an unclaimed grant here. A competing caller's
            // running receipt and any newer approval must remain intact.
            try? BotStore.shared.transaction {
                if try BotItems.find(grant.itemID)?.recipientGrant == grant {
                    try grant.revoke("未能开始接续执行，请重新核对授权和工作空间。")
                }
            }
            botIssue = error.localizedDescription
        }
    }
}

struct BotRecipientAuthorization: View {
    @ObservedObject var session: Session
    let bot: BotIdentity
    @Binding var item: BotItem
    @Binding var issue: String
    @State private var preview: BotRecipientGrant.Preview?
    @State private var instruction = ""

    var body: some View {
        if let grant = item.recipientGrant {
            Button("撤销接续授权",role:.destructive) {
                do { item = try grant.revoke("用户撤销接续授权，请核对已完成的步骤和文件。") }
                catch { issue = error.localizedDescription }
            }.accessibilityIdentifier("bot-item-revoke-recipient")
        } else {
            Button("授权接收方继续执行",systemImage:"person.badge.key") {
                do {
                    instruction = ""
                    preview = try session.previewRecipientWork(item,bot:bot)
                } catch { issue = error.localizedDescription }
            }.disabled(session.busy || item.paused == true)
                .accessibilityIdentifier("bot-item-authorize-recipient")
                .sheet(item:$preview) { plan in
                    NavigationStack {
                        Form {
                            Section("本次接收方") {
                                Text(verbatim:plan.item.title)
                                LabeledContent("Bot",value:plan.bot.name)
                                LabeledContent("工作空间",value:plan.binding?.displayLocation ?? "此 Bot 的独立空间")
                                LabeledContent("模型",value:plan.model)
                                Text(verbatim:plan.endpoint).font(.caption)
                            }
                            Section {
                                if plan.run == nil {
                                    TextField("填写本次允许执行的具体步骤",text:$instruction,axis:.vertical).lineLimit(3...12)
                                } else {
                                    ForEach(plan.steps) { step in
                                        VStack(alignment:.leading) {
                                            Text(verbatim:step.title).bold()
                                            Text(verbatim:step.spec)
                                        }
                                    }
                                }
                            } header: { Text("仅授权以下步骤一次") }
                            footer: {
                                Text("将调用接收方模型，在隔离副本中修改文本并合并无冲突的变更。派发结果会写入原任务组和待办。不执行命令、不自动提交。已有的只读接手事件会先完成复核。")
                            }
                            Button("确认并继续执行") {
                                do { item = try session.approveRecipientWork(plan,instruction:instruction) }
                                catch { issue = error.localizedDescription }
                                preview = nil
                            }.disabled(plan.run == nil && instruction.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                            .accessibilityIdentifier("bot-item-confirm-recipient")
                        }.navigationTitle("接续授权").navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement:.cancellationAction) { Button("取消") { preview = nil } } }
                    }
                }
        }
    }
}
