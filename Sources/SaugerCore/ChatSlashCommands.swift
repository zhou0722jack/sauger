import Foundation

/// Commands exposed in the `/` chat slash menu and unified command router.
/// External connector entries (such as `/mcp`) and redacted screenshot items
/// are deliberately excluded.
enum ChatSlashCommandID: String, CaseIterable, Identifiable, Codable, Sendable {
    case fork
    case new
    case clear
    case compact
    case goal
    case plan
    case btw

    enum MenuTapBehavior: Equatable, Sendable {
        /// Tapping the row in the `/` menu runs the command immediately.
        case executeImmediately
        /// Tapping the row inserts `/<name> ` so the user can enter arguments before sending.
        case insertWithTrailingSpace
    }

    var id: String { rawValue }

    var commandName: String { "/" + rawValue }

    var symbol: String {
        switch self {
        case .fork: return "arrow.triangle.branch"
        case .new: return "plus.message"
        case .clear: return "eraser"
        case .compact: return "arrow.down.right.and.arrow.up.left"
        case .goal: return "target"
        case .plan: return "list.bullet.clipboard"
        case .btw: return "text.bubble"
        }
    }

    var chineseDescription: String {
        switch self {
        case .fork: return "从最新回复为此聊天创建分支"
        case .new: return "开始新聊天"
        case .clear: return "清除当前对话上下文（保留可见历史）"
        case .compact: return "压缩当前对话上下文"
        case .goal: return "设定并推进当前对话目标"
        case .plan: return "先拆解执行计划再开始"
        case .btw: return "顺便提问，不打断当前上下文"
        }
    }

    var keywords: [String] {
        switch self {
        case .fork: return ["fork", "分支", "复制", "分叉", "最新回复", "branch"]
        case .new: return ["new", "新建", "新聊天", "新对话", "会话", "chat"]
        case .clear: return ["clear", "清除", "清空", "上下文", "重置", "context"]
        case .compact: return ["compact", "压缩", "摘要", "整理", "token", "上下文", "compress"]
        case .goal: return ["goal", "目标", "推进", "任务", "持续"]
        case .plan: return ["plan", "计划", "规划", "步骤", "拆解"]
        case .btw: return ["btw", "顺便", "插问", "旁白", "提问", "side"]
        }
    }

    var menuTapBehavior: MenuTapBehavior {
        switch self {
        case .fork, .new, .clear, .compact:
            return .executeImmediately
        case .goal, .plan, .btw:
            return .insertWithTrailingSpace
        }
    }

    var supportsCustomArguments: Bool {
        switch self {
        case .goal, .plan, .btw, .compact:
            return true
        case .fork, .new, .clear:
            return false
        }
    }

    var isConnectedByDefault: Bool { true }

    func matches(query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let normalized = trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
        guard !normalized.isEmpty else { return true }
        if rawValue.localizedCaseInsensitiveContains(normalized) { return true }
        if commandName.localizedCaseInsensitiveContains(trimmed) { return true }
        if chineseDescription.localizedCaseInsensitiveContains(normalized) { return true }
        return keywords.contains { $0.localizedCaseInsensitiveContains(normalized) }
    }
}

/// Built-in workflow skill item displayed under the `技能` section of the `/` menu.
/// Project custom skills (`.agents/skills/*`), component skills, and `orchestration_guide`
/// are intentionally not listed here.
struct ChatSlashBuiltInSkill: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let title: String
    let chineseDescription: String
    let symbol: String
    let keywords: [String]
    let botOnly: Bool

    var builtinKey: String { "builtin:" + id }

    init(
        id: String,
        title: String? = nil,
        chineseDescription: String,
        symbol: String,
        keywords: [String] = [],
        botOnly: Bool = false
    ) {
        self.id = id
        self.title = title ?? id
        self.chineseDescription = chineseDescription
        self.symbol = symbol
        self.keywords = keywords
        self.botOnly = botOnly
    }

    func matches(query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let normalized = trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
        guard !normalized.isEmpty else { return true }
        if id.localizedCaseInsensitiveContains(normalized) { return true }
        if title.localizedCaseInsensitiveContains(normalized) { return true }
        if chineseDescription.localizedCaseInsensitiveContains(normalized) { return true }
        return keywords.contains { $0.localizedCaseInsensitiveContains(normalized) }
    }
}

/// Thread-safe extension registry for round-2 032–039 Bot built-in skills.
/// External connectors (`mcp`, `github-ci`) are unconditionally rejected.
final class ChatSlashSkillRegistry: @unchecked Sendable {
    static let shared = ChatSlashSkillRegistry()

    private let lock = NSLock()
    private var registeredBotSkills: [ChatSlashBuiltInSkill] = []

    init() {}

    func registerBotBuiltInSkills(_ skills: [ChatSlashBuiltInSkill]) {
        lock.lock()
        defer { lock.unlock() }
        for skill in skills {
            let cleanID = skill.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !cleanID.isEmpty,
                  !ChatSlashMenuCatalog.excludedBuiltInSkillIDs.contains(cleanID),
                  !ChatSlashMenuCatalog.retainedBuiltInSkills.contains(where: { $0.id == cleanID }) else {
                continue
            }
            let normalized = ChatSlashBuiltInSkill(
                id: cleanID,
                title: skill.title,
                chineseDescription: skill.chineseDescription,
                symbol: skill.symbol,
                keywords: skill.keywords,
                botOnly: true
            )
            if let existing = registeredBotSkills.firstIndex(where: { $0.id == cleanID }) {
                registeredBotSkills[existing] = normalized
            } else {
                registeredBotSkills.append(normalized)
            }
        }
    }

    func botBuiltInSkills() -> [ChatSlashBuiltInSkill] {
        lock.lock()
        defer { lock.unlock() }
        return registeredBotSkills
    }
}

/// Parsed `/` menu trigger from the live composer text.
struct ChatSlashMenuQuery: Equatable, Sendable {
    let query: String

    /// Opens the `/` menu only when the composer starts with `/`, has no whitespace
    /// (arguments phase), and has no second `/` (such as a Unix file path `/usr/bin/swift`).
    static func parse(_ draft: String) -> Self? {
        guard draft.hasPrefix("/") else { return nil }
        let body = draft.dropFirst()
        if body.contains("/") { return nil }
        if body.contains(where: \.isWhitespace) { return nil }
        if body.contains(where: \.isNewline) { return nil }
        return Self(query: String(body))
    }
}

/// Structured sections rendered inside the `/` rounded menu.
struct ChatSlashMenuSections: Equatable, Sendable {
    let commands: [ChatSlashCommandID]
    let skills: [ChatSlashBuiltInSkill]

    var isEmpty: Bool { commands.isEmpty && skills.isEmpty }
}

/// Permission snapshot mirroring the active session's real tool authorization.
/// Selecting a skill in the `/` menu strictly follows these permissions and never grants new access.
struct ChatSlashSessionPermissions: Equatable, Sendable {
    let isBotSession: Bool
    let botEnabled: Bool
    let hasWorkspace: Bool
    let isStandaloneBotWorkspace: Bool
    let policy: BotPolicy
    let projectActionsAvailable: Bool
    let botWebConnectorEnabled: Bool
    let autonomousSubagentsEnabled: Bool
    let nativeGitAvailable: Bool
    let inAppBrowserAvailable: Bool
    let linuxEnabled: Bool
    let restrictedLinux: Bool

    static func ordinaryProject(
        hasWorkspace: Bool,
        autonomousSubagentsEnabled: Bool,
        nativeGitAvailable: Bool,
        inAppBrowserAvailable: Bool,
        projectActionsAvailable: Bool = true,
        linuxEnabled: Bool = false,
        restrictedLinux: Bool = false
    ) -> Self {
        Self(
            isBotSession: false,
            botEnabled: true,
            hasWorkspace: hasWorkspace,
            isStandaloneBotWorkspace: false,
            policy: BotPolicy(),
            projectActionsAvailable: projectActionsAvailable,
            botWebConnectorEnabled: true,
            autonomousSubagentsEnabled: autonomousSubagentsEnabled,
            nativeGitAvailable: nativeGitAvailable,
            inAppBrowserAvailable: inAppBrowserAvailable,
            linuxEnabled: linuxEnabled,
            restrictedLinux: restrictedLinux
        )
    }

    static func bot(
        enabled: Bool = true,
        hasWorkspace: Bool,
        isStandalone: Bool,
        policy: BotPolicy,
        webConnectorEnabled: Bool,
        autonomousSubagentsEnabled: Bool,
        nativeGitAvailable: Bool,
        inAppBrowserAvailable: Bool,
        projectActionsAvailable: Bool = true,
        linuxEnabled: Bool = false,
        restrictedLinux: Bool = false
    ) -> Self {
        Self(
            isBotSession: true,
            botEnabled: enabled,
            hasWorkspace: hasWorkspace,
            isStandaloneBotWorkspace: isStandalone,
            policy: policy,
            projectActionsAvailable: projectActionsAvailable,
            botWebConnectorEnabled: webConnectorEnabled,
            autonomousSubagentsEnabled: autonomousSubagentsEnabled,
            nativeGitAvailable: nativeGitAvailable,
            inAppBrowserAvailable: inAppBrowserAvailable,
            linuxEnabled: linuxEnabled,
            restrictedLinux: restrictedLinux
        )
    }

    /// Only schemas that can contribute menu entries are needed. No relay, credentials,
    /// component discovery or writable workspace are required to preview them.
    private static let baseSpecs = Tools.specs(customPatch: false) + ProjectSkills.specs()
    private static let botSpecs = BotRuntime.additionalSpecs()
    private static let projectSpecs: [Object] = DynamicToolsetID.projectChats.toolNames.map { ["name": $0] }

    func workflowIDs(hasConversation: Bool, hasDirectMemoryTurn: Bool, isPlanOnly: Bool) -> Set<String> {
        guard hasWorkspace, botEnabled else { return [] }
        var specs = Self.baseSpecs
        let canDelegate = policy.canDelegate && policy.canWrite
        if projectActionsAvailable && canDelegate {
            specs += Self.projectSpecs
            if nativeGitAvailable && !isStandaloneBotWorkspace { specs += GitWorktrees.specs() }
        }
        if inAppBrowserAvailable && botWebConnectorEnabled && (isBotSession || projectActionsAvailable) {
            specs += BrowserCommands.specs()
        }
        if autonomousSubagentsEnabled && canDelegate && !isPlanOnly {
            specs += AgentPool.specs + WorkerQuestions.coordinatorSpecs + WorkerApprovals.specs
        }
        if isBotSession {
            specs += Self.botSpecs
            specs = specs.filter { spec in
                guard let name = spec["name"] as? String else { return false }
                return BotRuntime.permits(name, policy: policy,
                    workspaceMode: isStandaloneBotWorkspace ? .botIsolated : .project,
                    hasConversation: hasConversation, hasChatID: hasConversation,
                    hasMemoryTurn: hasConversation && hasDirectMemoryTurn, planOnly: isPlanOnly)
            }
        }
        let available = ChatSlashMenuCatalog.authorizedWorkflowIDs(
            from: specs, linuxEnabled: linuxEnabled, restrictedLinux: restrictedLinux
        )
        let menu = ChatSlashMenuCatalog.retainedBuiltInSkills + (isBotSession ? BuiltInWorkflowSkills.slashMenuSkills : [])
        return available.intersection(menu.map(\.builtinKey))
    }

    /// The Bot provider returns the complete filtered set. Never add retained skills
    /// back after it has excluded them for this turn.
    func authorizedBuiltInWorkflowIDs(extraAuthorizedWorkflowIDs: Set<String>? = nil) -> Set<String> {
        guard hasWorkspace, botEnabled else { return [] }
        let available = workflowIDs(hasConversation: true, hasDirectMemoryTurn: true, isPlanOnly: false)
        if isBotSession, let ids = extraAuthorizedWorkflowIDs {
            let known = ChatSlashMenuCatalog.retainedBuiltInSkills + BuiltInWorkflowSkills.slashMenuSkills
            let knownKeys = Set(known.map(\.builtinKey))
            return ids.filter { key in
                guard key.hasPrefix("builtin:") else { return false }
                let normalized = key.lowercased()
                if knownKeys.contains(normalized) { return available.contains(normalized) }
                return !ChatSlashMenuCatalog.excludedBuiltInSkillIDs.contains(String(normalized.dropFirst("builtin:".count)))
            }
        }
        return available.intersection(ChatSlashMenuCatalog.retainedBuiltInSkills.map(\.builtinKey))
    }
}

/// Central catalog for the `/` menu commands and built-in skills.
enum ChatSlashMenuCatalog {
    /// External connector commands removed per latest user requirements.
    static let excludedCommandIDs: Set<String> = ["mcp"]

    /// External connector built-in skills removed per latest user requirements.
    static let excludedBuiltInSkillIDs: Set<String> = ["mcp", "github-ci"]

    /// Original 7 retained built-in skills with concise Chinese functional descriptions.
    static let retainedBuiltInSkills: [ChatSlashBuiltInSkill] = [
        ChatSlashBuiltInSkill(
            id: "project-chats",
            chineseDescription: "跨项目会话管理，按授权查询项目并创建或派发普通聊天",
            symbol: "bubble.left.and.bubble.right",
            keywords: ["project", "chats", "跨项目", "项目", "聊天", "派发", "会话"]
        ),
        ChatSlashBuiltInSkill(
            id: "worktrees",
            chineseDescription: "查看、创建与管理当前仓库的 Git 工作树与分支",
            symbol: "folder.badge.gearshape",
            keywords: ["worktree", "worktrees", "git", "工作树", "分支", "仓库"]
        ),
        ChatSlashBuiltInSkill(
            id: "bot-operations",
            chineseDescription: "管理 Bot 待办、任务组、决策门控与协作进度",
            symbol: "checklist",
            keywords: ["bot", "operations", "待办", "任务组", "编排", "决策", "门控"],
            botOnly: true
        ),
        ChatSlashBuiltInSkill(
            id: "workers",
            chineseDescription: "分派只读或隔离副本子代理并行协作并汇总结果",
            symbol: "person.2",
            keywords: ["workers", "worker", "subagent", "子代理", "并行", "协作"]
        ),
        ChatSlashBuiltInSkill(
            id: "browser",
            chineseDescription: "使用内置浏览器打开公开网页、读取快照并交互核验",
            symbol: "globe",
            keywords: ["browser", "web", "浏览器", "内置浏览器", "网页", "快照"]
        ),
        ChatSlashBuiltInSkill(
            id: "ios-runtime",
            chineseDescription: "使用 iOS 内置模拟器、原生运行、编译与签名验证",
            symbol: "apps.iphone",
            keywords: ["ios", "runtime", "simulator", "build", "模拟器", "编译", "签名", "运行", "ipa"]
        ),
        ChatSlashBuiltInSkill(
            id: "files-terminal",
            chineseDescription: "读写工作区文件、搜索代码并在受控终端运行命令",
            symbol: "terminal",
            keywords: ["files", "terminal", "shell", "linux", "文件", "终端", "命令", "代码"]
        )
    ]

    /// Extracts authorized built-in workflow keys from a permission-filtered tool schema list,
    /// stripping excluded external connectors (`mcp`, `github-ci`).
    static func authorizedWorkflowIDs(
        from specs: [Object],
        linuxEnabled: Bool = false,
        restrictedLinux: Bool = false,
        isolated: Bool = false
    ) -> Set<String> {
        let keys = Set(
            ProjectSkills.workflows(
                for: specs,
                linuxEnabled: linuxEnabled,
                restrictedLinux: restrictedLinux,
                isolated: isolated
            ).keys
        )
        return keys.filter { key in
            guard key.hasPrefix("builtin:") else { return false }
            let id = String(key.dropFirst("builtin:".count)).lowercased()
            return !excludedBuiltInSkillIDs.contains(id)
        }
    }

    /// Returns all known built-in skill definitions (retained 7 + registered 032–039 Bot skills),
    /// strictly excluding `mcp` and `github-ci`.
    static func allKnownSkills(
        additionalBotSkills: [ChatSlashBuiltInSkill] = ChatSlashSkillRegistry.shared.botBuiltInSkills()
    ) -> [ChatSlashBuiltInSkill] {
        var result = retainedBuiltInSkills
        var seen = Set(result.map(\.id))
        for skill in additionalBotSkills {
            let cleanID = skill.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !cleanID.isEmpty,
                  !excludedBuiltInSkillIDs.contains(cleanID),
                  seen.insert(cleanID).inserted else { continue }
            result.append(
                ChatSlashBuiltInSkill(
                    id: cleanID,
                    title: skill.title,
                    chineseDescription: skill.chineseDescription,
                    symbol: skill.symbol,
                    keywords: skill.keywords,
                    botOnly: true
                )
            )
        }
        return result
    }

    /// Builds filtered `命令` and `技能` sections for the `/` menu.
    static func sections(
        query: String,
        authorizedWorkflowIDs: Set<String>,
        isBotSession: Bool,
        additionalBotSkills: [ChatSlashBuiltInSkill] = ChatSlashSkillRegistry.shared.botBuiltInSkills()
    ) -> ChatSlashMenuSections {
        let commands = ChatSlashCommandID.allCases.filter { command in
            !excludedCommandIDs.contains(command.rawValue) && command.matches(query: query)
        }

        let cleanAuthorized = Set(authorizedWorkflowIDs.map { $0.lowercased() })
        let skills = allKnownSkills(additionalBotSkills: additionalBotSkills).filter { skill in
            guard !excludedBuiltInSkillIDs.contains(skill.id.lowercased()) else { return false }
            if skill.botOnly && !isBotSession { return false }
            guard cleanAuthorized.contains(skill.builtinKey.lowercased()) else { return false }
            return skill.matches(query: query)
        }

        return ChatSlashMenuSections(commands: commands, skills: skills)
    }

    /// Convenience overload driven directly by `ChatSlashSessionPermissions`.
    static func sections(
        query: String,
        permissions: ChatSlashSessionPermissions,
        extraAuthorizedWorkflowIDs: Set<String>? = nil,
        additionalBotSkills: [ChatSlashBuiltInSkill] = ChatSlashSkillRegistry.shared.botBuiltInSkills()
    ) -> ChatSlashMenuSections {
        let workflowIDs = permissions.authorizedBuiltInWorkflowIDs(
            extraAuthorizedWorkflowIDs: extraAuthorizedWorkflowIDs
        )
        return sections(
            query: query,
            authorizedWorkflowIDs: workflowIDs,
            isBotSession: permissions.isBotSession,
            additionalBotSkills: additionalBotSkills
        )
    }

    static func skill(
        forID id: String,
        additionalBotSkills: [ChatSlashBuiltInSkill] = ChatSlashSkillRegistry.shared.botBuiltInSkills()
    ) -> ChatSlashBuiltInSkill? {
        let clean = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allKnownSkills(additionalBotSkills: additionalBotSkills).first { $0.id == clean }
    }
}

/// Parsed slash command invocation extracted on submission.
struct ChatSlashCommandInvocation: Equatable, Sendable {
    let command: ChatSlashCommandID
    let rawName: String
    let arguments: String
    let rawInput: String
}

/// Unified result of parsing a chat submission before it can reach the model.
enum ChatSlashParseResult: Equatable, Sendable {
    /// Normal prompt text or a filesystem path such as `/usr/bin/swift`.
    case notACommand
    /// Existing host syntax that must continue through the regular pipeline (e.g. Bot `/answer <gateID> <answer>`).
    case passThroughBuiltInSyntax(name: String)
    /// Known slash command handled locally via the unified command router.
    case command(ChatSlashCommandInvocation)
    /// Explicitly removed external connector command (e.g. `/mcp`) blocked from reaching the model.
    case removedConnectorCommand(name: String)
}

enum ChatSlashCommandParser {
    /// Existing built-in slash syntax handled outside the `/` menu (Bot decision answering).
    static let passThroughCommands: Set<String> = ["answer"]

    static func parseSubmission(_ rawInput: String) -> ChatSlashParseResult {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return .notACommand }

        let afterSlash = trimmed.dropFirst()
        guard !afterSlash.isEmpty else { return .notACommand }

        let splitIndex = afterSlash.firstIndex(where: { $0.isWhitespace || $0.isNewline }) ?? afterSlash.endIndex
        let token = String(afterSlash[..<splitIndex])
        guard !token.isEmpty, !token.contains("/") else {
            return .notACommand
        }

        let normalized = token.lowercased()
        let arguments = String(afterSlash[splitIndex...]).trimmingCharacters(in: .whitespacesAndNewlines)

        if passThroughCommands.contains(normalized) {
            return .passThroughBuiltInSyntax(name: normalized)
        }
        if ChatSlashMenuCatalog.excludedCommandIDs.contains(normalized) {
            return .removedConnectorCommand(name: normalized)
        }
        if let command = ChatSlashCommandID(rawValue: normalized) {
            return .command(
                ChatSlashCommandInvocation(
                    command: command,
                    rawName: token,
                    arguments: arguments,
                    rawInput: trimmed
                )
            )
        }
        return .notACommand
    }
}

/// Session state snapshot passed to the unified slash command preflight/router.
struct ChatSlashCommandContext: Equatable, Sendable {
    let conversationID: String?
    let scopeID: String?
    let botID: String?
    let isSecondarySplit: Bool
    let isBusy: Bool
    let isCompacting: Bool
    let hasActiveWorkspace: Bool
    let hasOutboxActive: Bool
    let canCompact: Bool
    let hasEntries: Bool
    let hasHistory: Bool
}

/// Outcome of routing a slash command through the unified entry point.
enum ChatSlashCommandExecutionOutcome: Equatable, Sendable {
    /// Command executed locally; caller clears any transient slash input when appropriate.
    case executed(notice: String?)
    /// Command could not run due to current session state (busy, split pane, no compactable context, etc.).
    case blocked(reason: String)
    /// External connector command removed in this round; never sent to the model.
    case removed(name: String, message: String)
}

/// Pure, testable default routing policy for slash commands.
enum ChatSlashCommandRouter {
    enum BuiltInAction: Equatable, Sendable {
        case startNewChat
        case compactContext
        case clearContext
        case manageGoal
        case managePlan
        case forkReply
        case sideQuestion
    }

    enum Decision: Equatable, Sendable {
        case runBuiltIn(BuiltInAction)
        case outcome(ChatSlashCommandExecutionOutcome)
    }

    static func evaluate(
        _ invocation: ChatSlashCommandInvocation,
        in context: ChatSlashCommandContext
    ) -> Decision {
        switch invocation.command {
        case .new:
            guard !context.isSecondarySplit else {
                return .outcome(.blocked(reason: "分屏会话暂不支持 /new，请在主会话使用或关闭分屏后再新建聊天。"))
            }
            guard !context.isBusy && !context.isCompacting else {
                return .outcome(.blocked(reason: "当前会话正在运行，请等待结束后再执行 /new。"))
            }
            guard context.hasActiveWorkspace || context.botID != nil else {
                return .outcome(.blocked(reason: "请先选择项目或打开 Bot 后再开始新聊天。"))
            }
            guard invocation.arguments.isEmpty else {
                return .outcome(.blocked(reason: "/new 不接受附加参数，请直接发送 /new 开始新聊天。"))
            }
            return .runBuiltIn(.startNewChat)

        case .compact:
            guard !context.isBusy && !context.isCompacting else {
                return .outcome(.blocked(reason: "当前会话正在运行或压缩中，请等待结束后再执行 /compact。"))
            }
            guard context.conversationID != nil else {
                return .outcome(.blocked(reason: "当前没有可压缩的活动会话。"))
            }
            guard !context.hasOutboxActive else {
                return .outcome(.blocked(reason: "请先处理待恢复的任务，以保留工具结果。"))
            }
            guard context.canCompact else {
                return .outcome(.blocked(reason: "当前对话暂无可压缩的较早上下文。"))
            }
            return .runBuiltIn(.compactContext)

        case .clear:
            guard invocation.arguments.isEmpty else { return .outcome(.blocked(reason:"/clear 不接受附加参数。")) }
            guard context.conversationID != nil, !context.isBusy, !context.isCompacting, !context.hasOutboxActive else {
                return .outcome(.blocked(reason:"请先结束当前任务或处理恢复记录，再清除上下文。"))
            }
            return .runBuiltIn(.clearContext)
        case .goal, .plan:
            guard context.botID == nil, context.conversationID != nil, context.hasActiveWorkspace else {
                return .outcome(.blocked(reason:"请在普通项目聊天中使用 \(invocation.command.commandName)。"))
            }
            return .runBuiltIn(invocation.command == .goal ? .manageGoal : .managePlan)
        case .fork, .btw:
            guard context.botID == nil, context.hasActiveWorkspace, context.conversationID != nil else {
                return .outcome(.blocked(reason:"请在普通项目聊天中使用 \(invocation.command.commandName)。"))
            }
            if invocation.command == .fork {
                guard invocation.arguments.isEmpty, context.hasEntries else {
                    return .outcome(.blocked(reason:"请在已有完整回复的聊天中直接使用 /fork。"))
                }
                return .runBuiltIn(.forkReply)
            }
            guard !context.isSecondarySplit, !invocation.arguments.isEmpty else {
                return .outcome(.blocked(reason:"请在主聊天输入 /btw 和要追问的问题。"))
            }
            return .runBuiltIn(.sideQuestion)
        }
    }

    static func removedOutcome(name: String) -> ChatSlashCommandExecutionOutcome {
        .removed(
            name: name,
            message: "本轮已移除外部连接器命令 /\(name)，本次未发送给模型。"
        )
    }
}

/// Inline status notice displayed above the composer for blocked, unwired, or removed slash commands.
struct ChatSlashNotice: Identifiable, Equatable, Sendable {
    enum Tone: String, Equatable, Sendable {
        case info
        case warning
    }

    let id: UUID
    let tone: Tone
    let text: String

    init(id: UUID = UUID(), tone: Tone, text: String) {
        self.id = id
        self.tone = tone
        self.text = text
    }
}

/// Pure helpers for selecting, validating, and composing built-in skills chosen from the `/` menu.
enum ChatSlashSkillSelection {
    struct ApplyResult: Equatable, Sendable {
        let draft: String
        let selectedSkillIDs: [String]
        let accepted: Bool
        let rejectionReason: String?
    }

    /// Applies tapping a built-in skill row from the `/` menu.
    /// Re-checks live session permissions and strips the leading `/query` token from `draft`.
    static func applyMenuSelection(
        skill: ChatSlashBuiltInSkill,
        draft: String,
        selectedSkillIDs: [String],
        authorizedWorkflowIDs: Set<String>
    ) -> ApplyResult {
        let cleanID = skill.id.lowercased()
        let allowed = Set(authorizedWorkflowIDs.map { $0.lowercased() })
        guard !ChatSlashMenuCatalog.excludedBuiltInSkillIDs.contains(cleanID),
              allowed.contains(skill.builtinKey.lowercased()) else {
            return ApplyResult(
                draft: draft,
                selectedSkillIDs: selectedSkillIDs,
                accepted: false,
                rejectionReason: "当前会话权限不允许使用内置技能 \(skill.title)。"
            )
        }

        var nextSelected = selectedSkillIDs
        if !nextSelected.contains(cleanID) {
            nextSelected.append(cleanID)
        }
        let nextDraft = ChatSlashMenuQuery.parse(draft) != nil ? "" : draft
        return ApplyResult(
            draft: nextDraft,
            selectedSkillIDs: nextSelected,
            accepted: true,
            rejectionReason: nil
        )
    }

    /// Re-filters staged built-in skill IDs against the current session's authorized workflow keys.
    static func filterAuthorized(
        _ selectedSkillIDs: [String],
        authorizedWorkflowIDs: Set<String>
    ) -> [String] {
        let allowed = Set(authorizedWorkflowIDs.map { $0.lowercased() })
        var seen = Set<String>()
        var result = [String]()
        for raw in selectedSkillIDs {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !clean.isEmpty,
                  !ChatSlashMenuCatalog.excludedBuiltInSkillIDs.contains(clean),
                  allowed.contains("builtin:" + clean),
                  seen.insert(clean).inserted else {
                continue
            }
            result.append(clean)
        }
        return result
    }

    /// Composes the final user prompt with permission-checked built-in skill hints.
    /// Does not grant any new tools or permissions; instructs the model to consult `read_skill`
    /// only within the current turn's authorized schemas.
    static func composePrompt(
        text: String,
        selectedSkillIDs: [String],
        authorizedWorkflowIDs: Set<String>,
        additionalBotSkills: [ChatSlashBuiltInSkill] = ChatSlashSkillRegistry.shared.botBuiltInSkills()
    ) throws -> String {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selectedSkillIDs.isEmpty else { return body }

        let validIDs = filterAuthorized(selectedSkillIDs, authorizedWorkflowIDs: authorizedWorkflowIDs)
        guard !validIDs.isEmpty else {
            if body.isEmpty {
                throw Failure("所选内置技能在当前会话权限下不可用，已取消发送。")
            }
            return body
        }

        let labels = validIDs.map { id -> String in
            if let skill = ChatSlashMenuCatalog.skill(forID: id, additionalBotSkills: additionalBotSkills) {
                return "\(skill.builtinKey)（\(skill.title)）"
            }
            return "builtin:\(id)"
        }.joined(separator: "、")

        let header = "[已选内置技能：\(labels) · 请沿用当前会话权限先通过 read_skill 读取对应内置说明再执行，不得超出当前授权范围]"
        if body.isEmpty {
            return header + "\n请说明在当前会话权限下可协助完成的操作并等待具体指令。"
        }
        return header + "\n" + body
    }
}
