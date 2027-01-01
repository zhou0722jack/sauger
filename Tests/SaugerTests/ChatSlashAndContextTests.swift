import XCTest
import Foundation
@testable import SaugerCore

final class ChatSlashAndContextTests: XCTestCase {

    // MARK: - `/` Menu Trigger & Collapse

    func testSlashMenuTriggerFilterAndCollapse() {
        XCTAssertEqual(ChatSlashMenuQuery.parse("/"), ChatSlashMenuQuery(query: ""))
        XCTAssertEqual(ChatSlashMenuQuery.parse("/co"), ChatSlashMenuQuery(query: "co"))
        XCTAssertEqual(ChatSlashMenuQuery.parse("/浏览器"), ChatSlashMenuQuery(query: "浏览器"))
        XCTAssertEqual(ChatSlashMenuQuery.parse("/ios-runtime"), ChatSlashMenuQuery(query: "ios-runtime"))

        // Deleting `/` collapses menu immediately.
        XCTAssertNil(ChatSlashMenuQuery.parse(""))
        XCTAssertNil(ChatSlashMenuQuery.parse("compact"))
        XCTAssertNil(ChatSlashMenuQuery.parse(" /compact"))

        // Entering arguments after a space or newline collapses the menu.
        XCTAssertNil(ChatSlashMenuQuery.parse("/ "))
        XCTAssertNil(ChatSlashMenuQuery.parse("/goal 完成第二轮测试"))
        XCTAssertNil(ChatSlashMenuQuery.parse("/btw\n请问这个函数做什么"))

        // Unix filesystem paths must not open the slash menu.
        XCTAssertNil(ChatSlashMenuQuery.parse("/usr/bin/swift"))
        XCTAssertNil(ChatSlashMenuQuery.parse("/Users/demo/App.swift"))
    }

    // MARK: - Command & Built-in Skill Catalog, Exclusions & Filtering

    func testCommandCatalogExcludesMCPAndRedactedItemsAndMatchesChineseOrEnglish() {
        let allCommands = ChatSlashCommandID.allCases
        XCTAssertEqual(
            allCommands.map(\.commandName),
            ["/fork", "/new", "/clear", "/compact", "/goal", "/plan", "/btw"]
        )
        for cmd in allCommands {
            XCTAssertFalse(cmd.symbol.isEmpty, cmd.rawValue)
            XCTAssertFalse(cmd.chineseDescription.isEmpty, cmd.rawValue)
        }
        XCTAssertFalse(allCommands.map(\.rawValue).contains("mcp"))
        XCTAssertTrue(ChatSlashMenuCatalog.excludedCommandIDs.contains("mcp"))

        let perms = ChatSlashSessionPermissions.ordinaryProject(
            hasWorkspace: true,
            autonomousSubagentsEnabled: true,
            nativeGitAvailable: true,
            inAppBrowserAvailable: true
        )
        let byCompact = ChatSlashMenuCatalog.sections(query: "压缩", permissions: perms)
        XCTAssertEqual(byCompact.commands, [.compact])

        let byBranch = ChatSlashMenuCatalog.sections(query: "分支", permissions: perms)
        XCTAssertEqual(byBranch.commands, [.fork])
        XCTAssertEqual(byBranch.skills.map(\.id), ["worktrees"])

        let byBrowser = ChatSlashMenuCatalog.sections(query: "内置浏览器", permissions: perms)
        XCTAssertTrue(byBrowser.commands.isEmpty)
        XCTAssertEqual(byBrowser.skills.map(\.id), ["browser"])

        // External connector queries yield no external connector rows.
        let byMCP = ChatSlashMenuCatalog.sections(query: "mcp", permissions: perms)
        XCTAssertTrue(byMCP.commands.isEmpty)
        XCTAssertTrue(byMCP.skills.isEmpty)

        let byGitHubCI = ChatSlashMenuCatalog.sections(query: "github-ci", permissions: perms)
        XCTAssertTrue(byGitHubCI.commands.isEmpty)
        XCTAssertTrue(byGitHubCI.skills.isEmpty)
    }

    func testBuiltInSkillCatalogRetainsExactSevenAndExcludesExternalConnectorsAndCustomSkills() {
        XCTAssertEqual(
            ChatSlashMenuCatalog.retainedBuiltInSkills.map(\.id),
            ["project-chats", "worktrees", "bot-operations", "workers", "browser", "ios-runtime", "files-terminal"]
        )
        for skill in ChatSlashMenuCatalog.retainedBuiltInSkills {
            XCTAssertFalse(skill.symbol.isEmpty, skill.id)
            XCTAssertFalse(skill.chineseDescription.isEmpty, skill.id)
        }

        // Even when raw tool schemas include MCP, GitHub CI, and orchestration_guide,
        // authorizedWorkflowIDs strips external connectors and the menu never lists custom/component skills or orchestration_guide.
        let fullSpecs = ProjectSkills.specs()
            + Tools.specs(customPatch: false, shellEnabled: true)
            + GitWorktrees.specs()
            + MCPTools.definitions
            + GitHubTools.specs()
            + BuildTools.specs()
            + ProjectDirectoryTools.specs()
            + OrchestrationGuide.specs()
            + BrowserCommands.specs()
            + AgentPool.specs
            + BotItemTools.specs()

        let workflowIDs = ChatSlashMenuCatalog.authorizedWorkflowIDs(from: fullSpecs)
        XCTAssertFalse(workflowIDs.contains("builtin:mcp"))
        XCTAssertFalse(workflowIDs.contains("builtin:github-ci"))
        XCTAssertTrue(workflowIDs.contains("builtin:project-chats"))
        XCTAssertTrue(workflowIDs.contains("builtin:worktrees"))
        XCTAssertTrue(workflowIDs.contains("builtin:bot-operations"))
        XCTAssertTrue(workflowIDs.contains("builtin:workers"))
        XCTAssertTrue(workflowIDs.contains("builtin:browser"))
        XCTAssertTrue(workflowIDs.contains("builtin:ios-runtime"))
        XCTAssertTrue(workflowIDs.contains("builtin:files-terminal"))

        let sections = ChatSlashMenuCatalog.sections(
            query: "",
            authorizedWorkflowIDs: workflowIDs,
            isBotSession: true,
            additionalBotSkills: []
        )
        XCTAssertEqual(
            sections.skills.map(\.id),
            ["project-chats", "worktrees", "bot-operations", "workers", "browser", "ios-runtime", "files-terminal"]
        )
        XCTAssertFalse(sections.skills.map(\.id).contains("mcp"))
        XCTAssertFalse(sections.skills.map(\.id).contains("github-ci"))
        XCTAssertFalse(sections.skills.map(\.id).contains("orchestration_guide"))
        XCTAssertFalse(sections.skills.map(\.id).contains("file-share"))
    }

    func testNewBotBuiltInSkillsExtensionSlotRespectsBotScopePermissionsAndDenylist() {
        let extraBotSkills = [
            ChatSlashBuiltInSkill(
                id: "bot-delivery-check",
                chineseDescription: "按 032–039 规范核验 Bot 交付与证据",
                symbol: "checkmark.seal",
                keywords: ["交付", "验收"],
                botOnly: true
            ),
            // Attempting to smuggle removed connectors through the extension slot must be ignored.
            ChatSlashBuiltInSkill(
                id: "mcp",
                chineseDescription: "不应出现",
                symbol: "bolt",
                botOnly: true
            ),
            ChatSlashBuiltInSkill(
                id: "github-ci",
                chineseDescription: "不应出现",
                symbol: "hammer",
                botOnly: true
            )
        ]

        let botPerms = ChatSlashSessionPermissions.bot(
            hasWorkspace: true,
            isStandalone: false,
            policy: BotPolicy(mode: .fullAccess),
            webConnectorEnabled: true,
            autonomousSubagentsEnabled: true,
            nativeGitAvailable: true,
            inAppBrowserAvailable: true
        )
        let botSections = ChatSlashMenuCatalog.sections(
            query: "",
            permissions: botPerms,
            extraAuthorizedWorkflowIDs: ["builtin:bot-delivery-check", "builtin:mcp", "builtin:github-ci"],
            additionalBotSkills: extraBotSkills
        )
        XCTAssertTrue(botSections.skills.map(\.id).contains("bot-delivery-check"))
        XCTAssertFalse(botSections.skills.map(\.id).contains("mcp"))
        XCTAssertFalse(botSections.skills.map(\.id).contains("github-ci"))

        // Ordinary non-Bot chat never sees Bot-only 032–039 skills even if passed in authorized IDs.
        let ordinaryPerms = ChatSlashSessionPermissions.ordinaryProject(
            hasWorkspace: true,
            autonomousSubagentsEnabled: true,
            nativeGitAvailable: true,
            inAppBrowserAvailable: true
        )
        let ordinarySections = ChatSlashMenuCatalog.sections(
            query: "",
            permissions: ordinaryPerms,
            extraAuthorizedWorkflowIDs: ["builtin:bot-delivery-check"],
            additionalBotSkills: extraBotSkills
        )
        XCTAssertFalse(ordinarySections.skills.map(\.id).contains("bot-delivery-check"))
        XCTAssertFalse(ordinarySections.skills.map(\.id).contains("bot-operations"))
    }

    // MARK: - Session Permission Inheritance for Built-in Skills

    func testSessionPermissionsStrictlyGateSkillsAcrossModes() {
        // 1. Ordinary project chat with single-agent mode (workerCount = 0)
        let ordinarySingle = ChatSlashSessionPermissions.ordinaryProject(
            hasWorkspace: true,
            autonomousSubagentsEnabled: false,
            nativeGitAvailable: true,
            inAppBrowserAvailable: true
        )
        let singleIDs = ChatSlashMenuCatalog.sections(query: "", permissions: ordinarySingle, additionalBotSkills: []).skills.map(\.id)
        XCTAssertEqual(singleIDs, ["project-chats", "worktrees", "browser", "ios-runtime", "files-terminal"])

        // 2. Ordinary project chat with autonomous collaboration (workerCount = 4)
        let ordinaryAuto = ChatSlashSessionPermissions.ordinaryProject(
            hasWorkspace: true,
            autonomousSubagentsEnabled: true,
            nativeGitAvailable: true,
            inAppBrowserAvailable: true
        )
        let autoIDs = ChatSlashMenuCatalog.sections(query: "", permissions: ordinaryAuto, additionalBotSkills: []).skills.map(\.id)
        XCTAssertEqual(autoIDs, ["project-chats", "worktrees", "workers", "browser", "ios-runtime", "files-terminal"])

        // 3. Project-bound Bot with full access + web enabled
        let boundFullBot = ChatSlashSessionPermissions.bot(
            hasWorkspace: true,
            isStandalone: false,
            policy: BotPolicy(mode: .fullAccess),
            webConnectorEnabled: true,
            autonomousSubagentsEnabled: true,
            nativeGitAvailable: true,
            inAppBrowserAvailable: true
        )
        let boundFullIDs = ChatSlashMenuCatalog.sections(query: "", permissions: boundFullBot, additionalBotSkills: []).skills.map(\.id)
        XCTAssertEqual(
            boundFullIDs,
            ["project-chats", "worktrees", "bot-operations", "workers", "browser", "ios-runtime", "files-terminal"]
        )

        // 4. Standalone Bot with web disabled: no worktrees, no ios-runtime, no browser
        let standaloneNoWeb = ChatSlashSessionPermissions.bot(
            hasWorkspace: true,
            isStandalone: true,
            policy: BotPolicy(mode: .fullAccess),
            webConnectorEnabled: false,
            autonomousSubagentsEnabled: true,
            nativeGitAvailable: true,
            inAppBrowserAvailable: true
        )
        let standaloneIDs = ChatSlashMenuCatalog.sections(query: "", permissions: standaloneNoWeb, additionalBotSkills: []).skills.map(\.id)
        XCTAssertEqual(standaloneIDs, ["project-chats", "bot-operations", "workers", "files-terminal"])

        // 5. Read-only Bot: only bot-operations (read-only) is permitted; write/exec/browser skills are excluded
        let readOnlyBot = ChatSlashSessionPermissions.bot(
            hasWorkspace: true,
            isStandalone: false,
            policy: BotPolicy(mode: .readOnly),
            webConnectorEnabled: true,
            autonomousSubagentsEnabled: false,
            nativeGitAvailable: true,
            inAppBrowserAvailable: true
        )
        let readOnlyIDs = ChatSlashMenuCatalog.sections(query: "", permissions: readOnlyBot, additionalBotSkills: []).skills.map(\.id)
        XCTAssertEqual(readOnlyIDs, ["bot-operations"])

        // 6. Paused Bot or broken binding (hasWorkspace = false): zero skills authorized
        let pausedBot = ChatSlashSessionPermissions.bot(
            enabled: false,
            hasWorkspace: true,
            isStandalone: false,
            policy: BotPolicy(mode: .fullAccess),
            webConnectorEnabled: true,
            autonomousSubagentsEnabled: true,
            nativeGitAvailable: true,
            inAppBrowserAvailable: true
        )
        XCTAssertTrue(ChatSlashMenuCatalog.sections(query: "", permissions: pausedBot, additionalBotSkills: []).skills.isEmpty)

        let brokenBinding = ChatSlashSessionPermissions.bot(
            enabled: true,
            hasWorkspace: false,
            isStandalone: false,
            policy: BotPolicy(mode: .fullAccess),
            webConnectorEnabled: true,
            autonomousSubagentsEnabled: true,
            nativeGitAvailable: true,
            inAppBrowserAvailable: true
        )
        XCTAssertTrue(ChatSlashMenuCatalog.sections(query: "", permissions: brokenBinding, additionalBotSkills: []).skills.isEmpty)
    }

    func testSkillSelectionAndPromptCompositionRevalidatePermissions() throws {
        let browser = try XCTUnwrap(ChatSlashMenuCatalog.skill(forID: "browser"))
        let allowed: Set<String> = ["builtin:browser", "builtin:files-terminal"]

        let applied = ChatSlashSkillSelection.applyMenuSelection(
            skill: browser,
            draft: "/bro",
            selectedSkillIDs: [],
            authorizedWorkflowIDs: allowed
        )
        XCTAssertTrue(applied.accepted)
        XCTAssertEqual(applied.draft, "")
        XCTAssertEqual(applied.selectedSkillIDs, ["browser"])

        // Selecting an unauthorized skill is rejected without modifying draft or staged list.
        let worktrees = try XCTUnwrap(ChatSlashMenuCatalog.skill(forID: "worktrees"))
        let rejected = ChatSlashSkillSelection.applyMenuSelection(
            skill: worktrees,
            draft: "/work",
            selectedSkillIDs: ["browser"],
            authorizedWorkflowIDs: allowed
        )
        XCTAssertFalse(rejected.accepted)
        XCTAssertEqual(rejected.draft, "/work")
        XCTAssertEqual(rejected.selectedSkillIDs, ["browser"])
        XCTAssertNotNil(rejected.rejectionReason)

        // Composing prompt references builtin:<id> and preserves user body without elevating permissions.
        let prompt = try ChatSlashSkillSelection.composePrompt(
            text: "打开 https://example.com 检查标题",
            selectedSkillIDs: ["browser", "worktrees"],
            authorizedWorkflowIDs: allowed
        )
        XCTAssertTrue(prompt.contains("builtin:browser"))
        XCTAssertFalse(prompt.contains("builtin:worktrees"))
        XCTAssertTrue(prompt.contains("打开 https://example.com 检查标题"))

        // If all staged skills become unauthorized and no prompt text exists, sending fails cleanly.
        XCTAssertThrowsError(
            try ChatSlashSkillSelection.composePrompt(
                text: "",
                selectedSkillIDs: ["worktrees"],
                authorizedWorkflowIDs: allowed
            )
        )
    }

    // MARK: - Unified Slash Command Parser & Router

    func testCommandParserInterceptsAllMenuCommandsAndProtectsAnswerAndPaths() {
        // Known menu commands (case-insensitive, with or without arguments, even with leading spaces)
        XCTAssertEqual(
            ChatSlashCommandParser.parseSubmission("/new"),
            .command(.init(command: .new, rawName: "new", arguments: "", rawInput: "/new"))
        )
        XCTAssertEqual(
            ChatSlashCommandParser.parseSubmission("  /CLEAR  "),
            .command(.init(command: .clear, rawName: "CLEAR", arguments: "", rawInput: "/CLEAR"))
        )
        XCTAssertEqual(
            ChatSlashCommandParser.parseSubmission("/compact"),
            .command(.init(command: .compact, rawName: "compact", arguments: "", rawInput: "/compact"))
        )
        XCTAssertEqual(
            ChatSlashCommandParser.parseSubmission("/compact 保留接口定义"),
            .command(.init(command: .compact, rawName: "compact", arguments: "保留接口定义", rawInput: "/compact 保留接口定义"))
        )
        XCTAssertEqual(
            ChatSlashCommandParser.parseSubmission("/fork"),
            .command(.init(command: .fork, rawName: "fork", arguments: "", rawInput: "/fork"))
        )
        XCTAssertEqual(
            ChatSlashCommandParser.parseSubmission("/goal 修复所有测试"),
            .command(.init(command: .goal, rawName: "goal", arguments: "修复所有测试", rawInput: "/goal 修复所有测试"))
        )
        XCTAssertEqual(
            ChatSlashCommandParser.parseSubmission("/plan 重构路由"),
            .command(.init(command: .plan, rawName: "plan", arguments: "重构路由", rawInput: "/plan 重构路由"))
        )
        XCTAssertEqual(
            ChatSlashCommandParser.parseSubmission("/btw 这个字段是干嘛的"),
            .command(.init(command: .btw, rawName: "btw", arguments: "这个字段是干嘛的", rawInput: "/btw 这个字段是干嘛的"))
        )

        // Removed external connector command is blocked from reaching the model.
        XCTAssertEqual(
            ChatSlashCommandParser.parseSubmission("/mcp"),
            .removedConnectorCommand(name: "mcp")
        )
        XCTAssertEqual(
            ChatSlashCommandParser.parseSubmission("/MCP list"),
            .removedConnectorCommand(name: "mcp")
        )

        // Existing Bot gate `/answer` syntax must pass through untouched.
        XCTAssertEqual(
            ChatSlashCommandParser.parseSubmission("/answer gate-123 方案A"),
            .passThroughBuiltInSyntax(name: "answer")
        )

        // Normal messages and filesystem paths must NOT be intercepted.
        XCTAssertEqual(ChatSlashCommandParser.parseSubmission("你好"), .notACommand)
        XCTAssertEqual(ChatSlashCommandParser.parseSubmission("/usr/bin/swift --version"), .notACommand)
        XCTAssertEqual(ChatSlashCommandParser.parseSubmission("/tmp 目录里有什么"), .notACommand)
        XCTAssertEqual(ChatSlashCommandParser.parseSubmission("/"), .notACommand)
    }

    func testCommandRouterHandlesNewCompactAndInterceptsUnwiredCommands() {
        let readyContext = ChatSlashCommandContext(
            conversationID: "chat-1",
            scopeID: "proj-a",
            botID: nil,
            isSecondarySplit: false,
            isBusy: false,
            isCompacting: false,
            hasActiveWorkspace: true,
            hasOutboxActive: false,
            canCompact: true,
            hasEntries: true,
            hasHistory: true
        )

        // `/new` runs built-in new chat when idle in primary session.
        XCTAssertEqual(
            ChatSlashCommandRouter.evaluate(.init(command: .new, rawName: "new", arguments: "", rawInput: "/new"), in: readyContext),
            .runBuiltIn(.startNewChat)
        )

        // `/new` is blocked when busy or in split chat.
        let splitContext = ChatSlashCommandContext(
            conversationID: "chat-2",
            scopeID: "proj-a",
            botID: nil,
            isSecondarySplit: true,
            isBusy: false,
            isCompacting: false,
            hasActiveWorkspace: true,
            hasOutboxActive: false,
            canCompact: true,
            hasEntries: true,
            hasHistory: true
        )
        if case .outcome(.blocked(let reason)) = ChatSlashCommandRouter.evaluate(
            .init(command: .new, rawName: "new", arguments: "", rawInput: "/new"),
            in: splitContext
        ) {
            XCTAssertTrue(reason.contains("分屏"))
        } else {
            XCTFail("Expected /new to be blocked in split chat")
        }

        // Bare `/compact` runs built-in compaction when compactable.
        XCTAssertEqual(
            ChatSlashCommandRouter.evaluate(.init(command: .compact, rawName: "compact", arguments: "", rawInput: "/compact"), in: readyContext),
            .runBuiltIn(.compactContext)
        )

        XCTAssertEqual(ChatSlashCommandRouter.evaluate(
            .init(command: .compact, rawName: "compact", arguments: "只保留接口", rawInput: "/compact 只保留接口"),
            in: readyContext
        ), .runBuiltIn(.compactContext))

        // `/compact` blocked when nothing is compactable.
        let noCompactContext = ChatSlashCommandContext(
            conversationID: "chat-1",
            scopeID: "proj-a",
            botID: nil,
            isSecondarySplit: false,
            isBusy: false,
            isCompacting: false,
            hasActiveWorkspace: true,
            hasOutboxActive: false,
            canCompact: false,
            hasEntries: false,
            hasHistory: false
        )
        if case .outcome(.blocked) = ChatSlashCommandRouter.evaluate(
            .init(command: .compact, rawName: "compact", arguments: "", rawInput: "/compact"),
            in: noCompactContext
        ) {
            // Expected
        } else {
            XCTFail("Expected /compact to be blocked when canCompact == false")
        }

        let actions: [ChatSlashCommandID:ChatSlashCommandRouter.BuiltInAction] =
            [.clear:.clearContext,.goal:.manageGoal,.plan:.managePlan,.fork:.forkReply,.btw:.sideQuestion]
        for (command,action) in actions {
            XCTAssertEqual(ChatSlashCommandRouter.evaluate(
                .init(command:command,rawName:command.rawValue,arguments:command == .btw ? "为何" : "",rawInput:command.commandName),
                in:readyContext),.runBuiltIn(action))
        }
        XCTAssertTrue(ChatSlashCommandID.allCases.allSatisfy(\.isConnectedByDefault))
    }

    // MARK: - Context Usage Honesty, Approaching-Limit Warning & Compaction Feedback (Item 67 / 028)

    func testContextUsageNeverFabricatesWhenUnknownOrUnconfigured() {
        // 1. No model configured
        let unconfigured = ChatContextUsageSnapshot.make(
            hasModelConfiguration: false,
            hasConversation: true,
            hasHistory: false,
            estimatedTokens: 0,
            limitTokens: 128_000,
            reportedLimit: nil,
            autoCompactThreshold: 80,
            lastUsage: nil,
            canCompact: false,
            compaction: .idle
        )
        XCTAssertTrue(unconfigured.isUnknown)
        XCTAssertNil(unconfigured.usedTokens)
        XCTAssertNil(unconfigured.remainingTokens)
        XCTAssertNil(unconfigured.limitTokens)
        XCTAssertNil(unconfigured.usedPercent)
        XCTAssertNil(unconfigured.remainingPercent)
        XCTAssertEqual(unconfigured.valueSource, .unknown)
        XCTAssertTrue(unconfigured.composerSummary.contains("未知"))
        XCTAssertFalse(unconfigured.composerSummary.contains("0%"))
        XCTAssertFalse(unconfigured.composerSummary.contains("100%"))

        // 2. Model configured, empty fresh conversation (no estimate and no server usage yet)
        let emptyChat = ChatContextUsageSnapshot.make(
            hasModelConfiguration: true,
            hasConversation: true,
            hasHistory: false,
            estimatedTokens: 0,
            limitTokens: 128_000,
            reportedLimit: nil,
            autoCompactThreshold: 80,
            lastUsage: nil,
            canCompact: false,
            compaction: .idle
        )
        XCTAssertTrue(emptyChat.isUnknown)
        XCTAssertNil(emptyChat.usedTokens)
        XCTAssertNil(emptyChat.usedPercent)
        XCTAssertNil(emptyChat.remainingPercent)
        XCTAssertEqual(emptyChat.limitTokens, 128_000)
        XCTAssertEqual(emptyChat.limitSource, .localBudget)
        XCTAssertTrue(emptyChat.composerSummary.contains("未知"))
        XCTAssertFalse(emptyChat.composerSummary.contains("100%"))

        // 3. Invalid limit (<= 0) treated as unknown
        let badLimit = ChatContextUsageSnapshot.make(
            hasModelConfiguration: true,
            hasConversation: true,
            hasHistory: true,
            estimatedTokens: 5_000,
            limitTokens: 0,
            reportedLimit: nil,
            autoCompactThreshold: 80,
            lastUsage: nil,
            canCompact: false,
            compaction: .idle
        )
        XCTAssertTrue(badLimit.isUnknown)
        XCTAssertNil(badLimit.usedPercent)
    }

    func testContextUsageEstimatedMetricsAndApproachingLimitWarnings() {
        // Normal estimated usage: 32k / 128k -> 25% used, 75% remaining
        let normal = ChatContextUsageSnapshot.make(
            hasModelConfiguration: true,
            hasConversation: true,
            hasHistory: true,
            estimatedTokens: 32_000,
            limitTokens: 128_000,
            reportedLimit: 128_000,
            autoCompactThreshold: 80,
            lastUsage: nil,
            canCompact: true,
            compaction: .idle
        )
        XCTAssertFalse(normal.isUnknown)
        XCTAssertTrue(normal.isEstimated)
        XCTAssertEqual(normal.level, .normal)
        XCTAssertEqual(normal.limitSource, .serverReported)
        XCTAssertEqual(normal.usedPercent, 25)
        XCTAssertEqual(normal.remainingPercent, 75)
        XCTAssertEqual(normal.remainingTokens, 96_000)
        XCTAssertNil(normal.approachingLimitHint)
        XCTAssertTrue(normal.composerSummary.contains("已用 25%"))
        XCTAssertTrue(normal.composerSummary.contains("剩余 75%"))
        XCTAssertTrue(normal.composerSummary.contains("估算"))
        XCTAssertTrue(normal.composerSummary.contains("32k/128k"))

        // Approaching limit: 113.9k / 128k -> 89% used, 11% remaining (matching screenshot!)
        let approaching = ChatContextUsageSnapshot.make(
            hasModelConfiguration: true,
            hasConversation: true,
            hasHistory: true,
            estimatedTokens: 113_920,
            limitTokens: 128_000,
            reportedLimit: nil,
            autoCompactThreshold: 80,
            lastUsage: nil,
            canCompact: true,
            compaction: .idle
        )
        XCTAssertEqual(approaching.level, .approachingLimit)
        XCTAssertTrue(approaching.isApproachingLimit)
        XCTAssertEqual(approaching.usedPercent, 89)
        XCTAssertEqual(approaching.remainingPercent, 11)
        XCTAssertNotNil(approaching.approachingLimitHint)
        XCTAssertTrue(approaching.composerSummary.contains("接近上限"))
        XCTAssertTrue(approaching.composerSummary.contains("剩余 11%"))
        XCTAssertTrue(approaching.composerSummary.contains("已用 89%"))
        XCTAssertTrue(approaching.composerSummary.contains("估算"))

        // Critical / over limit: 135k / 128k -> clamped to 100% used, 0% remaining
        let critical = ChatContextUsageSnapshot.make(
            hasModelConfiguration: true,
            hasConversation: true,
            hasHistory: true,
            estimatedTokens: 135_000,
            limitTokens: 128_000,
            reportedLimit: nil,
            autoCompactThreshold: 80,
            lastUsage: nil,
            canCompact: true,
            compaction: .idle
        )
        XCTAssertEqual(critical.level, .critical)
        XCTAssertEqual(critical.usedPercent, 100)
        XCTAssertEqual(critical.remainingPercent, 0)
        XCTAssertEqual(critical.remainingTokens, 0)
        XCTAssertNotNil(critical.approachingLimitHint)
    }

    func testContextUsageFallsBackToServerReportedUsageWhenAvailable() throws {
        let usage = try XCTUnwrap(TokenUsage(["input_tokens": 20_000, "output_tokens": 5_600]))
        let snap = ChatContextUsageSnapshot.make(
            hasModelConfiguration: true,
            hasConversation: true,
            hasHistory: true,
            estimatedTokens: 0,
            limitTokens: 128_000,
            reportedLimit: 128_000,
            autoCompactThreshold: 80,
            lastUsage: usage,
            canCompact: false,
            compaction: .idle
        )
        XCTAssertEqual(snap.valueSource, .serverReported)
        XCTAssertFalse(snap.isEstimated)
        XCTAssertEqual(snap.usedTokens, 25_600)
        XCTAssertEqual(snap.usedPercent, 20)
        XCTAssertEqual(snap.remainingPercent, 80)
        XCTAssertFalse(snap.composerSummary.contains("估算"))
    }

    func testTokenFormattingAndCompactionFeedbackParsing() {
        XCTAssertEqual(ChatContextUsageSnapshot.formatTokens(0), "0")
        XCTAssertEqual(ChatContextUsageSnapshot.formatTokens(850), "850")
        XCTAssertEqual(ChatContextUsageSnapshot.formatTokens(1_000), "1k")
        XCTAssertEqual(ChatContextUsageSnapshot.formatTokens(94_000), "94k")
        XCTAssertEqual(ChatContextUsageSnapshot.formatTokens(735_400), "735.4k")
        XCTAssertEqual(ChatContextUsageSnapshot.formatTokens(1_000_000), "1M")
        XCTAssertEqual(ChatContextUsageSnapshot.formatTokens(1_250_000), "1.25M")

        // Running compaction with known estimate
        let running = ChatCompactionFeedback.running(beforeTokens: 735_400, source: .estimated)
        XCTAssertTrue(running.timelineText.contains("正在压缩上下文"))
        XCTAssertTrue(running.timelineText.contains("735.4k"))
        XCTAssertTrue(running.timelineText.contains("估算"))

        // Running compaction with unknown token count
        let runningUnknown = ChatCompactionFeedback.running(beforeTokens: nil, source: .unknown)
        XCTAssertEqual(runningUnknown.timelineText, "正在压缩上下文…")

        // Completed compaction (estimated)
        let doneEst = ChatCompactionFeedback.completed(beforeTokens: 735_400, afterTokens: 94_000, source: .estimated)
        XCTAssertEqual(doneEst.timelineText, "上下文压缩 · 约 735.4k → 94k tokens（估算）")

        // Completed compaction (server reported)
        let doneExact = ChatCompactionFeedback.completed(beforeTokens: 735_400, afterTokens: 94_000, source: .serverReported)
        XCTAssertEqual(doneExact.timelineText, "上下文压缩 · 735.4k → 94k tokens")

        // Completed compaction (unknown counts) never fabricates 0 -> 0
        let doneUnknown = ChatCompactionFeedback.completed(beforeTokens: nil, afterTokens: nil, source: .unknown)
        XCTAssertEqual(doneUnknown.timelineText, "上下文已压缩（前后用量未知）")
        XCTAssertFalse(doneUnknown.timelineText.contains("0 → 0"))

        // Parsing legacy `Compaction.note` format from older SQLite entries
        let parsedLegacy = ChatCompactionFeedback.parseNote("已压缩上下文 · 约 735400 → 94000 tokens")
        XCTAssertEqual(parsedLegacy, doneEst)

        // Parsing new compact k-token format
        let parsedCompact = ChatCompactionFeedback.parseNote("上下文压缩 · 约 735.4k → 94k tokens（估算）")
        XCTAssertEqual(parsedCompact, doneEst)

        // Parsing server-reported format without estimation markers
        let parsedServer = ChatCompactionFeedback.parseNote("上下文压缩 · 735.4k → 94k tokens")
        XCTAssertEqual(parsedServer, doneExact)
    }
}
