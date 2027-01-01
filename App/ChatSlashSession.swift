import Foundation

/// Extensible execution hooks for the unified `/` slash command entry point.
/// Handlers receive the parsed invocation and the live session. A handler that
/// switches chats is responsible for any draft it wants to retain.
@MainActor
struct ChatSlashCommandHandlers {
    typealias Handler = @MainActor (ChatSlashCommandInvocation, Session) -> ChatSlashCommandExecutionOutcome

    var onNew: Handler?
    var onClear: Handler?
    var onCompact: Handler?
    var onFork: Handler?
    var onGoal: Handler?
    var onPlan: Handler?
    var onBtw: Handler?

    /// Optional Bot menu entries. Both retained and extra IDs must pass the turn's tool filter.
    var extraAuthorizedBotWorkflowIDs: (@MainActor (Session) -> Set<String>)?

    func handler(for command: ChatSlashCommandID) -> Handler? {
        switch command {
        case .new: return onNew
        case .clear: return onClear
        case .compact: return onCompact
        case .fork: return onFork
        case .goal: return onGoal
        case .plan: return onPlan
        case .btw: return onBtw
        }
    }
}

extension Session {
    /// Current session's permission snapshot for `/` menu skill filtering and re-validation.
    var slashSessionPermissions: ChatSlashSessionPermissions {
        let nativeGit: Bool
        #if SAUGER_NATIVE_GIT
        nativeGit = true
        #else
        nativeGit = false
        #endif

        let browserAvailable: Bool
        #if canImport(WebKit) && os(iOS)
        browserAvailable = true
        #else
        browserAvailable = false
        #endif

        if let bot = currentBot {
            let resolution = resolveBotWorkspace(for: bot.id)
            let policy = try? BotGates.policy(botID: bot.id)
            let webEnabled = (try? BotConnectors.load(botID: bot.id).web) ?? false
            return ChatSlashSessionPermissions.bot(
                enabled: bot.enabled && policy != nil && (try? BotStore.shared.bots().contains(bot)) == true,
                hasWorkspace: resolution.executionRoot != nil,
                isStandalone: resolution.workspaceMode == .botIsolated,
                policy: policy ?? botPolicy,
                webConnectorEnabled: webEnabled,
                autonomousSubagentsEnabled: workerCount == 4,
                nativeGitAvailable: nativeGit,
                inAppBrowserAvailable: browserAvailable,
                projectActionsAvailable: storeRoot != nil
            )
        }
        return ChatSlashSessionPermissions.ordinaryProject(
            hasWorkspace: folder != nil,
            autonomousSubagentsEnabled: workerCount == 4,
            nativeGitAvailable: nativeGit,
            inAppBrowserAvailable: browserAvailable,
            projectActionsAvailable: storeRoot != nil
        )
    }

    /// Authorized `builtin:<id>` keys for the active chat, excluding removed external connectors.
    func authorizedBuiltInWorkflowIDsForSlashMenu() -> Set<String> {
        if outbox?.plan?.active == true || outbox?.sideQuestion == true { return [] }
        let permissions = slashSessionPermissions
        if permissions.isBotSession { return authorizedBotBuiltInWorkflowIDs(for: permissions) }
        return permissions.authorizedBuiltInWorkflowIDs()
    }

    /// Filtered `命令` and `技能` sections for the active `/` composer query.
    func slashMenuSections(for query: String) -> ChatSlashMenuSections {
        let workflowIDs = authorizedBuiltInWorkflowIDsForSlashMenu()
        return ChatSlashMenuCatalog.sections(
            query: query,
            authorizedWorkflowIDs: workflowIDs,
            isBotSession: currentBot != nil
        )
    }

    /// Snapshot of current session state used by the unified slash command preflight/router.
    var slashCommandContext: ChatSlashCommandContext {
        ChatSlashCommandContext(
            conversationID: currentID,
            scopeID: activeWorkspaceScopeID,
            botID: currentBot?.id,
            isSecondarySplit: isSecondary,
            isBusy: busy,
            isCompacting: compacting,
            hasActiveWorkspace: activeWorkspaceRoot != nil,
            hasOutboxActive: outbox?.active != nil || recovery != nil,
            canCompact: canCompact && recovery == nil && outbox?.active == nil,
            hasEntries: !entries.isEmpty,
            hasHistory: !ordinaryHistory.isEmpty
        )
    }

    /// Snapshot of context usage and compaction feedback shown alongside the composer.
    func currentContextUsageSnapshot() -> ChatContextUsageSnapshot {
        let hasModel = !chatEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !composerModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let feedback: ChatCompactionFeedback
        if compacting && compactionFeedback.phase != .running {
            feedback = .running(
                beforeTokens: estimatedTokens > 0 ? estimatedTokens : nil,
                source: estimatedTokens > 0 ? .estimated : .unknown
            )
        } else {
            feedback = compactionFeedback
        }
        return ChatContextUsageSnapshot.make(
            hasModelConfiguration: hasModel,
            hasConversation: currentID != nil,
            hasHistory: !ordinaryHistory.isEmpty,
            estimatedTokens: estimatedTokens,
            limitTokens: options.limit,
            reportedLimit: options.reportedLimit,
            autoCompactThreshold: options.threshold,
            lastUsage: lastUsage,
            canCompact: canCompact && recovery == nil && outbox?.active == nil,
            compaction: feedback
        )
    }

    /// Unified composer submit entry used by Send, Queue, Steer, and `⌘Return`.
    /// Always parses `/` commands BEFORE anything can enter the chat queue or reach the model.
    func submitComposerInput(delivery: Delivery = .normal) {
        let rawDraft = draft
        switch ChatSlashCommandParser.parseSubmission(rawDraft) {
        case .command(let invocation):
            executeSlashCommand(invocation, clearDraftOnNonExecuted: false)
            return
        case .removedConnectorCommand(let name):
            applySlashOutcome(
                ChatSlashCommandRouter.removedOutcome(name: name),
                clearDraft: false
            )
            return
        case .passThroughBuiltInSyntax, .notACommand:
            break
        }

        if outbox?.plan?.active == true, ChatPlan.requestsStart(rawDraft) {
            manageWorkflow(.plan,"start",fromComposer:true)
            return
        }
        let stagedQuotes = chatHistory.stagedQuotes
        let draftWithQuotes = ChatQuoteComposer.composePrompt(quotes: stagedQuotes, draft: rawDraft)
        let allowedWorkflows = selectedBuiltInSkills.isEmpty ? [] : authorizedBuiltInWorkflowIDsForSlashMenu()
        let composedText: String
        do {
            composedText = try ChatSlashSkillSelection.composePrompt(
                text: draftWithQuotes,
                selectedSkillIDs: selectedBuiltInSkills,
                authorizedWorkflowIDs: allowedWorkflows
            )
        } catch {
            slashCommandNotice = ChatSlashNotice(tone: .warning, text: error.localizedDescription)
            return
        }

        slashCommandNotice = nil
        if currentBot != nil {
            let trimmed = composedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty || !attachments.isEmpty else { return }
            guard !busy else { return }
            let previousBuiltIn = selectedBuiltInSkills
            selectedBuiltInSkills = []
            startTurn(botInput:BotChatInput(userText:rawDraft,modelPrompt:composedText))
            if !busy {
                // Restore staged selection if `startTurn()` rejected early (e.g. broken binding or missing relay).
                selectedBuiltInSkills = previousBuiltIn
            }
            return
        }

        let previousBuiltIn = selectedBuiltInSkills
        let previousRevision = outbox?.revision
        selectedBuiltInSkills = []
        submitChat(
            composedText,
            files: attachments,
            skills: selectedChatSkills,
            delivery: delivery,
            consumeDraft: true
        )
        if outbox?.revision == previousRevision {
            // Quotes remain staged until the outbox write succeeds.
            if !previousBuiltIn.isEmpty {
                selectedBuiltInSkills = previousBuiltIn
            }
        }
    }

    /// Handles tapping a command row in the `/` menu.
    /// Returns `true` when focus should remain in the input field (for argument-taking commands).
    @discardableResult
    func selectSlashMenuCommand(_ command: ChatSlashCommandID) -> Bool {
        switch command.menuTapBehavior {
        case .insertWithTrailingSpace:
            draft = command.commandName + " "
            slashCommandNotice = nil
            return true
        case .executeImmediately:
            let invocation = ChatSlashCommandInvocation(
                command: command,
                rawName: command.rawValue,
                arguments: "",
                rawInput: command.commandName
            )
            executeSlashCommand(invocation, clearDraftOnNonExecuted: true)
            return false
        }
    }

    /// Handles tapping a built-in skill row in the `/` menu while inheriting current session permissions.
    /// Returns `true` when selection succeeded so the composer can keep focus for prompt entry.
    @discardableResult
    func selectSlashMenuSkill(_ skill: ChatSlashBuiltInSkill) -> Bool {
        let allowed = authorizedBuiltInWorkflowIDsForSlashMenu()
        let result = ChatSlashSkillSelection.applyMenuSelection(
            skill: skill,
            draft: draft,
            selectedSkillIDs: selectedBuiltInSkills,
            authorizedWorkflowIDs: allowed
        )
        guard result.accepted else {
            slashCommandNotice = ChatSlashNotice(
                tone: .warning,
                text: result.rejectionReason ?? "当前会话权限不允许使用该技能。"
            )
            return false
        }
        draft = result.draft
        selectedBuiltInSkills = result.selectedSkillIDs
        slashCommandNotice = nil
        return true
    }

    func removeSelectedBuiltInSkill(_ id: String) {
        selectedBuiltInSkills.removeAll { $0 == id }
    }

    /// Triggers manual context compaction via the unified `/compact` entry point
    /// (used by both the `/` menu and the composer context usage strip).
    func triggerSlashCompact() {
        let invocation = ChatSlashCommandInvocation(
            command: .compact,
            rawName: ChatSlashCommandID.compact.rawValue,
            arguments: "",
            rawInput: ChatSlashCommandID.compact.commandName
        )
        executeSlashCommand(invocation, clearDraftOnNonExecuted: false, preserveDraft:true)
    }

    /// Unified execution entry point for all parsed `/` slash commands.
    /// Custom handlers in `slashCommandHandlers` take precedence over the default policy.
    func executeSlashCommand(
        _ invocation: ChatSlashCommandInvocation,
        clearDraftOnNonExecuted: Bool,
        preserveDraft: Bool = false
    ) {
        if let customHandler = slashCommandHandlers.handler(for: invocation.command) {
            let outcome = customHandler(invocation, self)
            let shouldClear: Bool
            if case .executed = outcome {
                shouldClear = true
            } else {
                shouldClear = clearDraftOnNonExecuted
            }
            applySlashOutcome(outcome, clearDraft: shouldClear && !preserveDraft)
            return
        }

        switch ChatSlashCommandRouter.evaluate(invocation, in: slashCommandContext) {
        case .runBuiltIn(.startNewChat):
            let prior = currentID
            let original = draft
            draft = ""
            slashCommandNotice = nil
            newChat()
            if prior == currentID { draft = original }
        case .runBuiltIn(.compactContext):
            if !preserveDraft { draft = "" }
            slashCommandNotice = nil
            compress(focus:invocation.arguments)
        case .runBuiltIn(.clearContext):
            do {
                try clearModelContext()
                slashCommandNotice = nil
            } catch {
                applySlashOutcome(.blocked(reason:error.localizedDescription),clearDraft:clearDraftOnNonExecuted)
            }
        case .runBuiltIn(.manageGoal), .runBuiltIn(.managePlan):
            guard outbox?.sideQuestion != true else {
                slashCommandNotice = ChatSlashNotice(tone:.warning,text:"旁支仅用于只读问答，请在主聊天设定目标或计划。")
                return
            }
            manageWorkflow(invocation.command,invocation.arguments,fromComposer:true)
        case .runBuiltIn(.forkReply):
            forkReply(fromComposer:true)
        case .runBuiltIn(.sideQuestion):
            askOnSide(invocation.arguments)
        case .outcome(let outcome):
            applySlashOutcome(outcome, clearDraft: clearDraftOnNonExecuted)
        }
    }

    private func applySlashOutcome(_ outcome: ChatSlashCommandExecutionOutcome, clearDraft: Bool) {
        if clearDraft {
            draft = ""
        }
        switch outcome {
        case .executed(let notice):
            if let notice, !notice.isEmpty {
                slashCommandNotice = ChatSlashNotice(tone: .info, text: notice)
            } else {
                slashCommandNotice = nil
            }
        case .blocked(let reason):
            slashCommandNotice = ChatSlashNotice(tone: .warning, text: reason)
        case .removed(_, let message):
            slashCommandNotice = ChatSlashNotice(tone: .warning, text: message)
        }
    }
}
