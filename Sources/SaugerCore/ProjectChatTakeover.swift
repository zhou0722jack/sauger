import Foundation

/// Guarded takeover of an existing ordinary project conversation for a detached
/// follow-up turn. Verifies scope, title, prompt, idle state, and explicit user
/// consent before calling `Journal.beginDetached`. Does not switch `active`,
/// overwrite `draft`, or execute the model turn.
enum ProjectChatTakeover {
    static let maxTitleLength = 80
    static let maxTitleBytes = 512
    static let maxReviewBytes = 128 * 1024
    private static let botScopePrefix = "sauger.bot.v1/"

    struct Preview: Equatable {
        let scope: String
        let id: String
        let title: String
        let modified: Date
        let entryCount: Int
        let historyCount: Int
        let draftBytes: Int
        let legacy: Bool
        let prompt: String
        let review: Review

        static func == (lhs: Preview, rhs: Preview) -> Bool {
            lhs.scope == rhs.scope
                && lhs.id == rhs.id
                && lhs.title == rhs.title
                && lhs.modified == rhs.modified
                && lhs.entryCount == rhs.entryCount
                && lhs.historyCount == rhs.historyCount
                && lhs.draftBytes == rhs.draftBytes
                && lhs.legacy == rhs.legacy
                && lhs.prompt == rhs.prompt
                && lhs.review.title == rhs.review.title
                && lhs.review.detail == rhs.review.detail
                && lhs.review.needsText == rhs.review.needsText
                && lhs.review.options == rhs.review.options
        }
    }

    static func validateScope(_ scope: String) throws -> String {
        let allowedControls = CharacterSet(charactersIn:"\n")
        let forbiddenControls = CharacterSet.controlCharacters.subtracting(allowedControls)
        guard !scope.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              scope.rangeOfCharacter(from:forbiddenControls) == nil,
              !scope.lowercased().hasPrefix(botScopePrefix),
              !scope.lowercased().hasPrefix("sauger.bot.v2/") else {
            throw Failure("仅支持接管当前项目的普通会话，不能接管 Bot 会话或无效作用域")
        }
        return scope
    }

    static func validateConversationID(_ id: String) throws -> String {
        guard !id.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              !id.contains("\0") else {
            throw Failure("会话标识无效")
        }
        return id
    }

    static func validateTitle(_ title: String) throws -> String {
        let trimmed = title.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == title,
              title.count <= maxTitleLength,
              title.utf8.count <= maxTitleBytes,
              title.rangeOfCharacter(from:ProjectChatCommands.forbiddenTitle) == nil else {
            throw Failure("会话标题无效，请先将标题修改为 1 至 80 个字符的单行名称")
        }
        return title
    }

    static func validatePrompt(_ prompt: String) throws -> String {
        guard !prompt.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              !prompt.contains("\0") else {
            throw Failure("接管跟进消息不能为空或包含空字符")
        }
        return prompt
    }

    static func makeReview(scope: String, id: String, title: String,
                           entryCount: Int, historyCount: Int, draftBytes: Int,
                           legacy: Bool, prompt: String) throws -> Review {
        let validScope = try validateScope(scope)
        let validID = try validateConversationID(id)
        let validTitle = try validateTitle(title)
        let validPrompt = try validatePrompt(prompt)
        guard entryCount >= 0, historyCount >= 0, draftBytes >= 0 else {
            throw Failure("会话统计信息无效")
        }
        let scopeSummary = validScope
            .components(separatedBy:"\n")
            .filter { !$0.isEmpty }
            .joined(separator:" · ")
        let historyKind = legacy ? "历史迁移会话（无原始工具调用记录）" : "完整会话上下文"
        let draftNote = draftBytes == 0 ? "当前无草稿" : "保留现有草稿（\(draftBytes) 字节）"
        let detail = """
        作用域：\(scopeSummary)
        会话标题：「\(validTitle)」
        会话标识：\(validID)
        现有记录：\(entryCount) 条记录，\(historyCount) 条上下文，\(historyKind)
        草稿处理：\(draftNote)
        说明：不会切换当前活跃会话，接管后将以非激活方式开始此跟进轮次。

        接管后将发送的跟进消息：
        \(validPrompt)
        """
        guard detail.utf8.count <= maxReviewBytes else {
            throw Failure("审批内容超过 128 KiB，请缩短跟进消息后重试")
        }
        return Review(title:"接管并继续现有会话？",detail:detail)
    }

    #if canImport(SQLite3)
    private struct EntryStamp: Equatable {
        let kind: Entry.Kind
        let failure: Bool?
        let reasoningTokens: Int?
        let title: String
        let text: String
        let created: Date?
        let command: String?
        let files: [PatchSummary]
        let thinkingSeconds: Int?

        init(_ entry: Entry) {
            kind = entry.kind
            failure = entry.failure
            reasoningTokens = entry.reasoningTokens
            title = entry.title
            text = entry.text
            created = entry.created
            command = entry.command
            files = entry.files
            thinkingSeconds = entry.thinkingSeconds
        }
    }

    private struct Snapshot: Equatable {
        let preview: Preview
        let entries: [EntryStamp]
        let historyJSON: String
        let draft: String
    }

    private static func snapshot(_ db: Journal, scope: String, id: String,
                                 prompt: String, expectedTitle: String?) throws -> Snapshot {
        let validScope = try validateScope(scope)
        let validID = try validateConversationID(id)
        let validPrompt = try validatePrompt(prompt)
        let validExpectedTitle = try expectedTitle.map(validateTitle)
        guard let conversation = try db.list(scope:validScope).first(where:{ $0.id == validID }) else {
            throw Failure("未找到当前项目的普通会话，未做任何修改")
        }
        let validTitle = try validateTitle(conversation.title)
        if let validExpectedTitle, validTitle != validExpectedTitle {
            throw Failure("会话标题已变化，未做任何修改，请刷新后重试")
        }
        let state = try db.inspectDetached(scope:validScope,id:validID)
        guard state.entries.count == conversation.count else {
            throw Failure("会话记录已变化，未做任何修改，请刷新后重试")
        }
        guard !state.interrupted else {
            throw Failure("该会话已有正在运行或中断待恢复的任务，无法接管")
        }
        guard state.recovery == nil else {
            throw Failure("该会话存在待确认的恢复记录，请先打开原会话处理")
        }
        let historyJSON = try json(state.history)
        let review = try makeReview(
            scope:validScope,
            id:validID,
            title:validTitle,
            entryCount:state.entries.count,
            historyCount:state.history.count,
            draftBytes:state.draft.utf8.count,
            legacy:state.legacy,
            prompt:validPrompt
        )
        let preview = Preview(
            scope:validScope,
            id:validID,
            title:validTitle,
            modified:conversation.modified,
            entryCount:state.entries.count,
            historyCount:state.history.count,
            draftBytes:state.draft.utf8.count,
            legacy:state.legacy,
            prompt:validPrompt,
            review:review
        )
        return Snapshot(
            preview:preview,
            entries:state.entries.map(EntryStamp.init),
            historyJSON:historyJSON,
            draft:state.draft
        )
    }

    /// Validates an existing ordinary conversation and builds a review preview
    /// without modifying the journal or switching the active conversation.
    static func prepare(_ db: Journal, scope: String, id: String,
                        prompt: String, expectedTitle: String? = nil) throws -> Preview {
        try snapshot(db,scope:scope,id:id,prompt:prompt,expectedTitle:expectedTitle).preview
    }

    /// Explicitly reviews and begins a detached follow-up turn on an existing
    /// ordinary conversation. Makes no change when consent is denied, cancelled,
    /// or when the conversation changes during review. Returns the validated
    /// `ConversationState` produced by `Journal.beginDetached` for continuation.
    @MainActor static func takeover(_ db: Journal, scope: String, id: String,
                         prompt: String, expectedTitle: String? = nil,
                         review: @escaping (Review) async -> String?) async throws -> ConversationState {
        try await beginAuthorized(db,scope:scope,id:id,prompt:prompt,expectedTitle:expectedTitle) { item in
            guard await review(item) != nil else {
                throw Failure("用户未批准接管该会话，未做任何修改")
            }
        }
    }

    /// Keep the snapshot on both sides of the host's scope decision, even
    /// when the target is already granted and no user interaction is needed.
    @MainActor static func beginAuthorized(_ db: Journal, scope: String, id: String,
                         prompt: String, expectedTitle: String? = nil,
                         authorize: @MainActor (Review) async throws -> Void) async throws -> ConversationState {
        try Task.checkCancellation()
        let before = try snapshot(db,scope:scope,id:id,prompt:prompt,expectedTitle:expectedTitle)
        try await authorize(before.preview.review)
        try Task.checkCancellation()
        let after = try snapshot(db,scope:scope,id:id,prompt:prompt,expectedTitle:expectedTitle)
        guard after == before else {
            throw Failure("审批期间会话状态或内容已变化，未做任何修改，请刷新后重试")
        }
        let started = try db.beginDetached(scope:before.preview.scope,id:before.preview.id,prompt:before.preview.prompt)
        try TaskRecovery.validate(started.history)
        guard started.id == before.preview.id, !started.interrupted else {
            throw Failure("接管后的会话状态异常")
        }
        return started
    }
    #endif
}
