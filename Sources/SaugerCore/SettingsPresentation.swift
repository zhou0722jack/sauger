import Foundation

enum SettingsConnectionState: Equatable, Sendable {
    case configured
    case unsaved
    case unconfigured

    var badgeTitle: String {
        switch self {
        case .configured: return "已连接"
        case .unsaved: return "未保存"
        case .unconfigured: return "未配置"
        }
    }
}

struct SettingsConnectionOverview: Equatable, Sendable {
    let state: SettingsConnectionState
    let modelTitle: String
    let protocolShortTitle: String
    let hostSummary: String
    let contextSummary: String
}

enum SettingsPresentation {
    static let compactBreakpoint: Double = 740
    static let readableColumnWidth: Double = 700

    static func shortProtocolTitle(_ api: ModelProtocol) -> String {
        switch api {
        case .responses: return "Responses"
        case .chat: return "Chat"
        case .anthropic: return "Anthropic"
        }
    }

    static func parseContextLimit(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), ModelOptions.valid.contains(value) else { return nil }
        return value
    }

    static func compactTriggerTokens(limitText: String, threshold: Int) -> Int? {
        guard let limit = parseContextLimit(limitText), (50...95).contains(threshold) else { return nil }
        return limit * threshold / 100
    }

    static func compactTokenCount(_ count: Int) -> String {
        guard count > 0 else { return "0" }
        if count >= 1_000_000, count % 1_000_000 == 0 {
            return "\(count / 1_000_000)M"
        }
        if count >= 1_000, count % 1_000 == 0 {
            return "\(count / 1_000)K"
        }
        return count.formatted()
    }

    static func hasUnsavedModelChanges(
        api: ModelProtocol,
        url: String,
        key: String,
        model: String,
        customPatch: Bool,
        options: ModelOptions,
        limitText: String,
        savedEndpoint: String,
        savedModel: String,
        savedCustomPatch: Bool,
        savedOptions: ModelOptions
    ) -> Bool {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)

        if !trimmedKey.isEmpty { return true }

        let resolvedDraft = (try? Connection.resolve(trimmedURL, using: api).absoluteString) ?? trimmedURL
        let resolvedSaved = (try? Connection.resolve(savedEndpoint).absoluteString) ?? savedEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedDraft != resolvedSaved { return true }

        let savedProtocol = Connection.detect(savedEndpoint) ?? .responses
        if !savedEndpoint.isEmpty && api != savedProtocol { return true }

        if trimmedModel != savedModel.trimmingCharacters(in: .whitespacesAndNewlines) { return true }

        let effectiveDraftPatch = api == .responses && customPatch
        let effectiveSavedPatch = savedProtocol == .responses && savedCustomPatch
        if effectiveDraftPatch != effectiveSavedPatch { return true }

        guard let draftLimit = parseContextLimit(limitText) else { return true }
        var effectiveDraftOptions = options
        effectiveDraftOptions.limit = draftLimit
        if api == .anthropic {
            effectiveDraftOptions.effort = .automatic
        }
        var effectiveSavedOptions = savedOptions
        if savedProtocol == .anthropic {
            effectiveSavedOptions.effort = .automatic
        }
        return effectiveDraftOptions != effectiveSavedOptions
    }

    static func connectionOverview(
        api: ModelProtocol,
        url: String,
        key: String,
        model: String,
        customPatch: Bool,
        options: ModelOptions,
        limitText: String,
        savedEndpoint: String,
        savedModel: String,
        savedCustomPatch: Bool,
        savedOptions: ModelOptions
    ) -> SettingsConnectionOverview {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedTrimmedModel = savedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let configured = !savedEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !savedTrimmedModel.isEmpty
        let dirty = hasUnsavedModelChanges(
            api: api,
            url: url,
            key: key,
            model: model,
            customPatch: customPatch,
            options: options,
            limitText: limitText,
            savedEndpoint: savedEndpoint,
            savedModel: savedModel,
            savedCustomPatch: savedCustomPatch,
            savedOptions: savedOptions
        )

        let state: SettingsConnectionState
        if !configured {
            state = (!url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !trimmedModel.isEmpty || !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                ? .unsaved
                : .unconfigured
        } else {
            state = dirty ? .unsaved : .configured
        }

        let displayModel = !trimmedModel.isEmpty ? trimmedModel : (!savedTrimmedModel.isEmpty ? savedTrimmedModel : "未配置模型")
        let resolvedHost = (try? Connection.resolve(url, using: api).host)
            ?? (try? Connection.resolve(savedEndpoint).host)
        let hostSummary = resolvedHost ?? "尚未设置中转站"

        let limit = parseContextLimit(limitText) ?? options.limit
        let limitLabel = compactTokenCount(limit)
        let compactLabel = options.autoCompact ? "\(options.threshold)% 自动压缩" : "手动压缩"
        var contextParts = [limitLabel, compactLabel]
        if api != .anthropic && options.effort != .automatic {
            contextParts.insert("思考 \(options.effort.title)", at: 0)
        }

        return SettingsConnectionOverview(
            state: state,
            modelTitle: displayModel,
            protocolShortTitle: shortProtocolTitle(api),
            hostSummary: hostSummary,
            contextSummary: contextParts.joined(separator: " · ")
        )
    }

    static func gitIdentitySummary(name: String, email: String) -> String {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let e = email.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty && e.isEmpty { return "未配置" }
        if !n.isEmpty && !e.isEmpty { return "\(n) · \(e)" }
        return n.isEmpty ? e : n
    }

    static func hasUnsavedGitIdentity(
        draftName: String,
        draftEmail: String,
        savedName: String,
        savedEmail: String
    ) -> Bool {
        draftName.trimmingCharacters(in: .whitespacesAndNewlines) != savedName.trimmingCharacters(in: .whitespacesAndNewlines)
            || draftEmail.trimmingCharacters(in: .whitespacesAndNewlines) != savedEmail.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func advancedConnectionSummary(
        api: ModelProtocol,
        customPatch: Bool,
        hasSavedKey: Bool
    ) -> String {
        var parts = [String]()
        if api == .responses && customPatch {
            parts.append("自由格式补丁")
        }
        if hasSavedKey {
            parts.append("已存密钥")
        }
        return parts.isEmpty ? "补丁格式与密钥管理" : parts.joined(separator: " · ")
    }

    static func agentToolsSummary(
        projectName: String?,
        webProvider: WebTools.Provider,
        mcpEnabledCount: Int,
        mcpTotalCount: Int
    ) -> String {
        let mcpText: String
        if mcpTotalCount == 0 {
            mcpText = "MCP 未添加"
        } else {
            mcpText = "MCP \(mcpEnabledCount)/\(mcpTotalCount)"
        }
        let scopeText = projectName.map { "项目 \($0)" } ?? "未选项目"
        return "\(scopeText) · \(webProvider.title) · \(mcpText)"
    }

    static func githubStatusSummary(login: String?) -> String {
        guard let login = login?.trimmingCharacters(in: .whitespacesAndNewlines), !login.isEmpty else {
            return "未登录"
        }
        return "@" + login
    }

    static func relayProfilesSummary(count: Int) -> String {
        count > 0 ? "\(count) 个配置" : "添加或切换"
    }

    /// Returns a centered horizontal margin on wide iPad layouts so inset-grouped
    /// forms stay comfortable to scan, while returning `nil` on narrow screens so
    /// native compact margins apply untouched.
    static func horizontalContentMargin(forWidth width: Double) -> Double? {
        guard width.isFinite, width > compactBreakpoint else { return nil }
        return max(20, ((width - readableColumnWidth) / 2).rounded(.down))
    }
}
