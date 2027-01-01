import Foundation

/// Connects round-2 032–039 Bot built-in workflow skills into 005's `/` slash menu
/// extension slot (`ChatSlashSkillRegistry` + `extraAuthorizedBotWorkflowIDs`).
///
/// Menu scope invariant:
/// - Preserves 005's exact command list and retained 7 built-in skills.
/// - Never adds external connectors (`mcp`, `github-ci`), custom project skills,
///   component skills, or `orchestration_guide` to the `/` menu.
/// - Ordinary project chats never expose Bot-only 032–039 rows in the `/` menu.
@MainActor
extension Session {
    func configureBuiltInWorkflowSlashSkills() {
        ChatSlashSkillRegistry.shared.registerBotBuiltInSkills(BuiltInWorkflowSkills.slashMenuSkills)
        if slashCommandHandlers.extraAuthorizedBotWorkflowIDs == nil {
            let registered = Set(BuiltInWorkflowSkills.slashMenuSkills.map(\.builtinKey))
            slashCommandHandlers.extraAuthorizedBotWorkflowIDs = { _ in registered }
        }
    }

    func authorizedBotBuiltInWorkflowIDs(for permissions: ChatSlashSessionPermissions) -> Set<String> {
        let hasConversation = (currentID?.isEmpty == false)
        let hasDirectMemoryTurn = currentID.flatMap(Foundation.UUID.init(uuidString:)) != nil
        let isPlanOnly = BotItemTools.planningOnly(draft)
        let offered = BuiltInWorkflowSkills.authorizedSlashWorkflowIDs(
            for: permissions,
            hasConversation: hasConversation,
            hasDirectMemoryTurn: hasDirectMemoryTurn,
            isPlanOnly: isPlanOnly
        )
        let extra = slashCommandHandlers.extraAuthorizedBotWorkflowIDs?(self) ?? []
        return offered.intersection(extra.union(ChatSlashMenuCatalog.retainedBuiltInSkills.map(\.builtinKey)))
    }
}
