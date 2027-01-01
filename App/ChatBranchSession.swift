import Foundation

extension Session {
    var supportsChatHistory: Bool { workerChat == nil && currentBot == nil && outbox != nil }

    var branchReplyIndices: Set<Int> {
        guard supportsChatHistory, let db = botJournal, let id = currentID else { return [] }
        return (try? db.completedReplies(id:id,entries:entries,unfinished:outbox?.active != nil)) ?? []
    }

    private func branchTitle(_ label: String, _ text: String) -> String {
        let clean = text.components(separatedBy:ProjectChatCommands.forbiddenTitle).joined(separator:" ")
        let suffix = String(clean.split(whereSeparator:\.isWhitespace).joined(separator:" ").prefix(40))
        return suffix.isEmpty || suffix.utf8.count > 450 ? label : label + " · " + suffix
    }

    func askOnSide(_ question: String) {
        do {
            let box = try checkedOutbox()
            guard supportsChatHistory, !isSecondary, let db = botJournal, currentRightPaneState == .none else {
                throw Failure("请先关闭已有的分屏，再从主聊天打开旁支。")
            }
            guard !question.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
                throw Failure("请在 /btw 后输入问题。")
            }
            let config = try connection()
            let id = try db.branch(scope:scope,id:box.conversation,replyAt:nil,expected:entries,
                                   title:branchTitle("旁支",question))
            let side: Session
            do {
                side = try mountSideQuestion(db.inspectDetached(scope:scope,id:id),config:config)
            } catch {
                try? db.remove(id)
                throw error
            }
            // Only the question crosses panes. No parent send, steer, stop,
            // draft attachment, approval or active task handle crosses with it.
            side.submitChat(question,conversation:id)
            guard side.busy || side.outbox?.waiting.isEmpty == false else {
                throw Failure(side.error ?? "旁支未能发送，问题已保留在主输入框。")
            }
            draft = ""
            slashCommandNotice = ChatSlashNotice(tone:.info,text:"旁支可独立追问，回答不会写入主聊天。")
        } catch { slashCommandNotice = ChatSlashNotice(tone:.warning,text:error.localizedDescription) }
    }

    func forkReply(_ entry: Entry? = nil, fromComposer: Bool = false) {
        do {
            let box = try checkedOutbox()
            guard supportsChatHistory, let db = botJournal else { throw Failure("请打开普通项目聊天。") }
            let selected: Int?
            if let entry { selected = entries.firstIndex(where:{ $0.id == entry.id }) }
            else { selected = branchReplyIndices.max() }
            guard let index = selected else { throw Failure("暂无可创建分支的完整回复。") }
            let id = try db.branch(scope:scope,id:box.conversation,replyAt:index,expected:entries,
                                   title:branchTitle("分支",currentTitle))
            chatHistory.copyQuotesForFork(from: box.conversation, to: id, throughEntryIndex: index)
            if !activeModel.isEmpty {
                WorkspaceModelDefaults.setChatModelOverride(activeModel,chatID:id)
                ConversationEffort.save(options.effort,chat:id,model:activeModel)
            }
            if fromComposer { draft = "" }
            try refreshBranchedChats()
            if !isSecondary && !busy {
                switchChat(id)
            } else {
                slashCommandNotice = ChatSlashNotice(tone:.info,text:"已创建独立分支，可从侧栏打开。当前任务继续运行。")
            }
        } catch { slashCommandNotice = ChatSlashNotice(tone:.warning,text:error.localizedDescription) }
    }

    func prepareRewind(_ prompt: Entry) throws -> ChatRewind {
        let box = try checkedOutbox()
        guard supportsChatHistory, let db = botJournal, !busy, recovery == nil,
              let index = entries.firstIndex(where:{ $0.id == prompt.id }) else {
            throw Failure("请等待本轮结束并处理恢复记录后再回退。")
        }
        guard draft.isEmpty, selectedBuiltInSkills.isEmpty, editingQueuedMessage == nil else {
            throw Failure("请先保存或移走输入框中的草稿和技能选择。")
        }
        flushDraft()
        return try db.prepareRewind(scope:scope,id:box.conversation,position:index,expected:entries,revision:box.revision)
    }

    var rewindFilesAllowed: Bool {
        guard let project = activeProjectID, !peerRunning, outbox?.sideQuestion != true,
              outbox?.plan?.active != true else { return false }
        return !ProjectChatStatus.shared.hasRunning(project:project)
    }

    func rewind(_ request: ChatRewind, files: TurnUndo?) throws {
        let box = try checkedOutbox()
        guard let db = botJournal, !busy, recovery == nil, supportsChatHistory,
              box.conversation == request.conversation, scope == request.scope, box.revision == request.revision,
              draft.isEmpty, selectedBuiltInSkills.isEmpty, editingQueuedMessage == nil,
              ChatBranch.matches(entries,request.entries) else { throw Failure("会话已变化，未回退。") }
        if let files {
            guard rewindFilesAllowed, files.root.standardizedFileURL == folder?.standardizedFileURL
            else { throw Failure("项目已变化、只读或有其他任务运行，无法恢复文件。") }
        }
        try db.rewind(request,files:files)
        chatHistory.pruneQuotesAfterRewind(conversationID: request.conversation, keptCount: request.position)
        try refreshBranchedChats(reload:true)
        slashCommandNotice = ChatSlashNotice(tone:.info,text:"已回退。请检查并编辑输入框中的消息，需要的附件请重新添加。")
    }
}
