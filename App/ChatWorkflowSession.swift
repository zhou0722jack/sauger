import Foundation

extension Session {
    /// Buttons and slash submissions share the same guards. A button never
    /// consumes a separate, in-progress draft or its attachments.
    func manageWorkflow(_ command: ChatSlashCommandID, _ argument: String, fromComposer: Bool = false) {
        do {
            var box = try checkedOutbox()
            slashCommandNotice = nil
            let action = argument.lowercased()
            let quotes = fromComposer ? chatHistory.stagedQuotes : []
            func checkLocalAction() throws {
                guard quotes.isEmpty else { throw Failure("此操作不会发送新消息。请先移除引用，或在命令后输入要讨论的内容。") }
            }
            if command == .goal, ["pause","暂停"].contains(action) {
                try checkLocalAction()
                guard busy, box.activeGoal != nil else { throw Failure("当前没有正在推进的目标。") }
                if fromComposer { draft = "" }
                stop()
                return
            }
            guard !busy, workerChat == nil else { throw Failure("请先等待当前任务结束或暂停目标。") }
            if command == .goal, ["clear","清除"].contains(action) {
                try checkLocalAction()
                guard box.goal != nil else { throw Failure("当前没有目标。") }
                if box.activeGoal != nil {
                    guard recovery != nil else { throw Failure("请先处理当前任务。") }
                    dismissResume()
                    guard recovery == nil else { return }
                } else {
                    box.goal = nil
                    try storeOutbox(box)
                }
                if fromComposer { draft = "" }
                return
            }
            let resuming = ["resume","恢复","继续"].contains(action)
            if command == .goal, resuming, box.activeGoal != nil, recovery != nil {
                try checkLocalAction()
                guard !box.requiresCheck else { throw Failure("请先在恢复面板核对未确认的工具结果或插话，再续接目标。") }
                resumeOrdinary(verified:false)
                if busy && fromComposer { draft = "" }
                return
            }
            guard recovery == nil, box.active == nil else { throw Failure("请先处理待恢复任务。") }
            guard box.waiting.isEmpty else { throw Failure("请先处理等待队列，避免已有消息切换执行模式。") }
            var prompt: String?
            var goal: ChatGoal?
            switch command {
            case .goal:
                guard box.plan?.active != true else { throw Failure("当前仅规划，请先退出规划模式。") }
                if resuming {
                    guard var saved = box.goal, saved.stage != .done else { throw Failure("暂无可恢复的目标。") }
                    saved.blocked = false
                    saved.corrections = 0
                    goal = saved
                    prompt = saved.continuation
                } else {
                    guard !argument.isEmpty else { throw Failure("请在 /goal 后输入目标，或使用 pause、resume、clear。") }
                    prompt = argument
                }
            case .plan:
                if ["exit","off","退出"].contains(action) {
                    guard box.plan?.active == true else { throw Failure("当前未进入规划模式。") }
                    box.plan?.active = false
                } else if ["clear","清除"].contains(action) {
                    box.plan = nil
                } else if ChatPlan.requestsStart(action) {
                    guard let plan = box.plan else { throw Failure("请先生成计划。") }
                    prompt = try plan.executionPrompt()
                    box.plan?.active = false
                } else if resuming || argument.isEmpty {
                    if resuming && box.plan == nil { throw Failure("暂无可恢复的计划。") }
                    var plan = box.plan ?? ChatPlan()
                    plan.active = true
                    box.plan = plan
                } else {
                    box.plan = ChatPlan(subject:argument)
                    prompt = argument
                }
            default: return
            }
            guard let prompt else {
                try checkLocalAction()
                try storeOutbox(box)
                if fromComposer { draft = "" }
                updateContext()
                return
            }
            let selected = fromComposer ? selectedBuiltInSkills : []
            let quoted = ChatQuoteComposer.composePrompt(quotes:quotes, draft:prompt)
            let text = try ChatSlashSkillSelection.composePrompt(text:quoted,selectedSkillIDs:selected,
                authorizedWorkflowIDs:box.plan?.active == true ? [] : authorizedBuiltInWorkflowIDsForSlashMenu())
            let item = try box.enqueue(text:text,files:fromComposer ? attachments : [],
                                       skills:fromComposer ? selectedChatSkills : [],userText:prompt)
            try box.start(item.id)
            if command == .goal {
                goal?.itemID = item.id
                box.goal = goal ?? ChatGoal(itemID:item.id,objective:argument)
            }
            if fromComposer { try box.stage(files:[],skills:[]) }
            // Mode, active item and draft are committed together by Journal.begin.
            startTurn(box,consumeComposer:fromComposer)
        } catch {
            slashCommandNotice = ChatSlashNotice(tone:.warning,text:error.localizedDescription)
        }
    }
}
