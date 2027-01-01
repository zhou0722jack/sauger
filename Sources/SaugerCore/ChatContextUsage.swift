import Foundation

/// Compaction progress and before/after token telemetry for both the composer bar
/// and the conversation feed dividers. Unknown counts are never fabricated.
struct ChatCompactionFeedback: Equatable, Sendable {
    enum Phase: String, Equatable, Sendable {
        case idle
        case running
        case completed
        case noOp
        case cancelled
        case failed
    }

    enum MeasurementSource: String, Equatable, Sendable {
        case estimated
        case serverReported
        case unknown
    }

    let phase: Phase
    let beforeTokens: Int?
    let afterTokens: Int?
    let source: MeasurementSource
    let detail: String?

    static let idle = ChatCompactionFeedback(
        phase: .idle,
        beforeTokens: nil,
        afterTokens: nil,
        source: .unknown,
        detail: nil
    )

    static func running(beforeTokens: Int? = nil, source: MeasurementSource = .estimated) -> Self {
        let validBefore = beforeTokens.flatMap { $0 > 0 ? $0 : nil }
        let resolvedSource: MeasurementSource = validBefore == nil ? .unknown : source
        return Self(
            phase: .running,
            beforeTokens: validBefore,
            afterTokens: nil,
            source: resolvedSource,
            detail: nil
        )
    }

    static func completed(
        beforeTokens: Int?,
        afterTokens: Int?,
        source: MeasurementSource
    ) -> Self {
        let validBefore = beforeTokens.flatMap { $0 >= 0 ? $0 : nil }
        let validAfter = afterTokens.flatMap { $0 >= 0 ? $0 : nil }
        let hasValidPair = validBefore != nil && validAfter != nil && source != .unknown
        return Self(
            phase: .completed,
            beforeTokens: hasValidPair ? validBefore : nil,
            afterTokens: hasValidPair ? validAfter : nil,
            source: hasValidPair ? source : .unknown,
            detail: nil
        )
    }

    static func noOp(_ detail: String = "没有可缩短的内容，原上下文已保留") -> Self {
        Self(phase: .noOp, beforeTokens: nil, afterTokens: nil, source: .unknown, detail: detail)
    }

    static func cancelled(_ detail: String = "已取消压缩，原上下文已保留") -> Self {
        Self(phase: .cancelled, beforeTokens: nil, afterTokens: nil, source: .unknown, detail: detail)
    }

    static func failed(_ reason: String) -> Self {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self(
            phase: .failed,
            beforeTokens: nil,
            afterTokens: nil,
            source: .unknown,
            detail: trimmed.isEmpty ? nil : trimmed
        )
    }

    var isEstimated: Bool { source == .estimated }

    /// Compact, honest progress or result text shown inside the conversation timeline divider.
    var timelineText: String {
        switch phase {
        case .idle:
            return ""
        case .running:
            if let before = beforeTokens, before > 0 {
                let prefix = source == .estimated ? "约 " : ""
                let suffix = source == .estimated ? "，估算" : ""
                return "正在压缩上下文…（当前\(prefix)\(ChatContextUsageSnapshot.formatTokens(before)) tokens\(suffix)）"
            }
            return "正在压缩上下文…"
        case .completed:
            if let before = beforeTokens, let after = afterTokens, source != .unknown {
                let b = ChatContextUsageSnapshot.formatTokens(before)
                let a = ChatContextUsageSnapshot.formatTokens(after)
                if source == .estimated {
                    return "上下文压缩 · 约 \(b) → \(a) tokens（估算）"
                }
                return "上下文压缩 · \(b) → \(a) tokens"
            }
            return "上下文已压缩（前后用量未知）"
        case .noOp:
            return detail ?? "没有可缩短的内容，原上下文已保留"
        case .cancelled:
            return detail ?? "已取消压缩，原上下文已保留"
        case .failed:
            if let detail, !detail.isEmpty {
                return "压缩失败，原上下文已保留 · \(detail)"
            }
            return "压缩失败，原上下文已保留"
        }
    }

    /// Concise single-line text for the composer strip while running or right after compaction.
    var composerStatusText: String {
        switch phase {
        case .idle:
            return ""
        case .running:
            if let before = beforeTokens, before > 0 {
                let prefix = source == .estimated ? "约 " : ""
                return "正在压缩上下文…（\(prefix)\(ChatContextUsageSnapshot.formatTokens(before))）"
            }
            return "正在压缩上下文…"
        case .completed:
            if let before = beforeTokens, let after = afterTokens, source != .unknown {
                let b = ChatContextUsageSnapshot.formatTokens(before)
                let a = ChatContextUsageSnapshot.formatTokens(after)
                return source == .estimated ? "已压缩 · 约 \(b) → \(a)（估算）" : "已压缩 · \(b) → \(a)"
            }
            return "上下文已压缩（用量未知）"
        case .noOp:
            return detail ?? "无可压缩内容"
        case .cancelled:
            return detail ?? "已取消压缩"
        case .failed:
            return "压缩失败，已保留原上下文"
        }
    }

    /// Parses legacy and current compaction notes stored in `Entry("上下文", text)` or `contextNote`.
    static func parseNote(_ text: String) -> Self? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("正在压缩") {
            return .running(beforeTokens: nil, source: .unknown)
        }
        if trimmed.hasPrefix("已取消压缩") {
            return .cancelled(trimmed)
        }
        if trimmed.hasPrefix("没有可缩短") || trimmed.hasPrefix("摘要没有缩短") {
            return .noOp(trimmed)
        }
        if trimmed.hasPrefix("压缩失败") {
            let suffix = trimmed.components(separatedBy: " · ").dropFirst().joined(separator: " · ")
            return .failed(suffix)
        }
        if trimmed.contains("→") && (trimmed.contains("压缩") || trimmed.contains("上下文")) {
            let parts = trimmed.components(separatedBy: "→")
            if parts.count == 2,
               let before = parseTokenToken(parts[0], fromEnd: true),
               let after = parseTokenToken(parts[1], fromEnd: false) {
                let isEst = trimmed.contains("约") || trimmed.contains("估算") || trimmed.contains("≈")
                return .completed(
                    beforeTokens: before,
                    afterTokens: after,
                    source: isEst ? .estimated : .serverReported
                )
            }
            return .completed(beforeTokens: nil, afterTokens: nil, source: .unknown)
        }
        if trimmed.contains("上下文已压缩") {
            return .completed(beforeTokens: nil, afterTokens: nil, source: .unknown)
        }
        return nil
    }

    private static func parseTokenToken(_ fragment: String, fromEnd: Bool) -> Int? {
        let tokens = fragment.split { ch in
            !(ch.isNumber || ch == "." || ch == "k" || ch == "K" || ch == "m" || ch == "M" || ch == ",")
        }
        let ordered = fromEnd ? Array(tokens.reversed()) : Array(tokens)
        for raw in ordered {
            let clean = raw.replacingOccurrences(of: ",", with: "")
            guard !clean.isEmpty else { continue }
            let lower = clean.lowercased()
            if lower.hasSuffix("k"), let value = Double(lower.dropLast()), value.isFinite, value >= 0 {
                return Int(exactly:(value * 1_000.0).rounded())
            }
            if lower.hasSuffix("m"), let value = Double(lower.dropLast()), value.isFinite, value >= 0 {
                return Int(exactly:(value * 1_000_000.0).rounded())
            }
            if let value = Int(clean), value >= 0 {
                return value
            }
        }
        return nil
    }
}

/// Snapshot of active conversation context usage shown alongside the chat composer.
/// Enforces two strict invariants:
/// 1. Estimated values are always explicitly labeled (`估算` / `约`), never presented as exact API usage.
/// 2. Unknown values are never fabricated (no fake `0%`, `100%`, or `0 / 128k` when unmeasured or unconfigured).
struct ChatContextUsageSnapshot: Equatable, Sendable {
    enum ValueSource: String, Equatable, Sendable {
        case estimated
        case serverReported
        case unknown
    }

    enum LimitSource: String, Equatable, Sendable {
        case serverReported
        case localBudget
        case unknown
    }

    enum Level: String, Equatable, Sendable {
        case unknown
        case normal
        case approachingLimit
        case critical
    }

    let usedTokens: Int?
    let remainingTokens: Int?
    let limitTokens: Int?
    let usedPercent: Int?
    let remainingPercent: Int?
    let usedFraction: Double?
    let valueSource: ValueSource
    let limitSource: LimitSource
    let level: Level
    let thresholdPercent: Int
    let lastServerUsage: TokenUsage?
    let canCompact: Bool
    let compaction: ChatCompactionFeedback
    let hasModelConfiguration: Bool
    let hasHistory: Bool

    var isEstimated: Bool { valueSource == .estimated }
    var isUnknown: Bool { level == .unknown || usedTokens == nil || limitTokens == nil }
    var isApproachingLimit: Bool { level == .approachingLimit || level == .critical }
    var isCompacting: Bool { compaction.phase == .running }

    static func make(
        hasModelConfiguration: Bool,
        hasConversation: Bool,
        hasHistory: Bool,
        estimatedTokens: Int,
        limitTokens: Int,
        reportedLimit: Int?,
        autoCompactThreshold: Int,
        lastUsage: TokenUsage?,
        canCompact: Bool,
        compaction: ChatCompactionFeedback
    ) -> Self {
        let clampedThreshold = min(95, max(50, autoCompactThreshold))
        guard hasModelConfiguration, hasConversation, limitTokens > 0 else {
            return Self(
                usedTokens: nil,
                remainingTokens: nil,
                limitTokens: nil,
                usedPercent: nil,
                remainingPercent: nil,
                usedFraction: nil,
                valueSource: .unknown,
                limitSource: .unknown,
                level: .unknown,
                thresholdPercent: clampedThreshold,
                lastServerUsage: lastUsage,
                canCompact: false,
                compaction: compaction,
                hasModelConfiguration: hasModelConfiguration,
                hasHistory: hasHistory
            )
        }

        let resolvedLimitSource: LimitSource = reportedLimit == limitTokens ? .serverReported : .localBudget

        let resolvedUsed: Int?
        let resolvedSource: ValueSource
        if estimatedTokens > 0 {
            resolvedUsed = estimatedTokens
            resolvedSource = .estimated
        } else if let usage = lastUsage, usage.input <= Int.max - usage.output, usage.input + usage.output > 0 {
            resolvedUsed = usage.input + usage.output
            resolvedSource = .serverReported
        } else {
            resolvedUsed = nil
            resolvedSource = .unknown
        }

        guard let used = resolvedUsed else {
            return Self(
                usedTokens: nil,
                remainingTokens: nil,
                limitTokens: limitTokens,
                usedPercent: nil,
                remainingPercent: nil,
                usedFraction: nil,
                valueSource: .unknown,
                limitSource: resolvedLimitSource,
                level: .unknown,
                thresholdPercent: clampedThreshold,
                lastServerUsage: lastUsage,
                canCompact: canCompact,
                compaction: compaction,
                hasModelConfiguration: hasModelConfiguration,
                hasHistory: hasHistory
            )
        }

        let rawRatio = Double(used) / Double(limitTokens)
        let clampedFraction = min(1.0, max(0.0, rawRatio))
        let usedPct: Int
        if used >= limitTokens {
            usedPct = 100
        } else {
            usedPct = min(99, max(0, Int((rawRatio * 100.0).rounded())))
        }
        let remPct = max(0, 100 - usedPct)
        let remTokens = max(0, limitTokens - used)

        let warningCutoff = min(clampedThreshold, 80)
        let resolvedLevel: Level
        if used >= limitTokens || usedPct >= 95 || remPct <= 5 {
            resolvedLevel = .critical
        } else if usedPct >= warningCutoff || remPct <= 20 {
            resolvedLevel = .approachingLimit
        } else {
            resolvedLevel = .normal
        }

        return Self(
            usedTokens: used,
            remainingTokens: remTokens,
            limitTokens: limitTokens,
            usedPercent: usedPct,
            remainingPercent: remPct,
            usedFraction: clampedFraction,
            valueSource: resolvedSource,
            limitSource: resolvedLimitSource,
            level: resolvedLevel,
            thresholdPercent: clampedThreshold,
            lastServerUsage: lastUsage,
            canCompact: canCompact,
            compaction: compaction,
            hasModelConfiguration: hasModelConfiguration,
            hasHistory: hasHistory
        )
    }

    /// Formats token counts cleanly (`850`, `94k`, `735.4k`, `1.25M`).
    static func formatTokens(_ count: Int) -> String {
        let safe = max(0, count)
        if safe < 1_000 {
            return String(safe)
        }
        if safe < 1_000_000 {
            let scaled = Double(safe) / 1_000.0
            let tenths = (scaled * 10.0).rounded() / 10.0
            if tenths >= 1_000.0 {
                return "1M"
            }
            if tenths.truncatingRemainder(dividingBy: 1.0) == 0 {
                return "\(Int(tenths))k"
            }
            return String(format: "%.1fk", tenths)
        }
        let scaled = Double(safe) / 1_000_000.0
        let hundredths = (scaled * 100.0).rounded() / 100.0
        if hundredths.truncatingRemainder(dividingBy: 1.0) == 0 {
            return "\(Int(hundredths))M"
        }
        let formatted = String(format: "%.2f", hundredths)
        let trimmed = formatted.hasSuffix("0") ? String(formatted.dropLast()) : formatted
        return trimmed + "M"
    }

    var sourceBadge: String {
        switch valueSource {
        case .estimated: return "估算"
        case .serverReported: return "服务端"
        case .unknown: return "未知"
        }
    }

    var limitSourceDescription: String {
        switch limitSource {
        case .serverReported: return "服务端声明上限"
        case .localBudget: return "本地预算上限"
        case .unknown: return "上下文上限未知"
        }
    }

    /// Warning message shown when context usage approaches or reaches the configured limit.
    var approachingLimitHint: String? {
        switch level {
        case .critical:
            return canCompact ? "即将达到上下文上限，建议立即执行 /compact 压缩或开始新聊天" : "即将达到上下文上限，建议缩短输入或执行 /new"
        case .approachingLimit:
            return canCompact ? "接近上下文上限，可点击压缩或执行 /compact" : "接近上下文上限，请注意剩余空间"
        case .normal, .unknown:
            return nil
        }
    }

    /// Full single-line status label for regular-width composers.
    var composerSummary: String {
        if isCompacting {
            return compaction.composerStatusText
        }
        guard let used = usedTokens, let limit = limitTokens,
              let usedPct = usedPercent, let remPct = remainingPercent else {
            if !hasModelConfiguration {
                return "上下文用量未知（未配置模型）"
            }
            if let limit = limitTokens {
                return hasHistory
                    ? "上下文用量未知 · 上限 \(Self.formatTokens(limit))"
                    : "上下文用量未知 · 尚无对话（上限 \(Self.formatTokens(limit))）"
            }
            return "上下文用量未知"
        }

        let prefix = isEstimated ? "约 " : ""
        let tokenPart = "\(prefix)\(Self.formatTokens(used))/\(Self.formatTokens(limit)) tokens"
        let tag = isEstimated ? "（估算）" : ""
        switch level {
        case .critical:
            return "即将满额 · 剩余 \(remPct)% · 已用 \(usedPct)% · \(tokenPart)\(tag)"
        case .approachingLimit:
            return "接近上限 · 剩余 \(remPct)% · 已用 \(usedPct)% · \(tokenPart)\(tag)"
        case .normal:
            return "已用 \(usedPct)% · 剩余 \(remPct)% · \(tokenPart)\(tag)"
        case .unknown:
            return "上下文用量未知"
        }
    }

    /// Shorter status label for narrow iPhone / split-screen widths.
    var compactComposerSummary: String {
        if isCompacting {
            return "正在压缩上下文…"
        }
        guard let used = usedTokens, let limit = limitTokens,
              let usedPct = usedPercent, let remPct = remainingPercent else {
            return hasModelConfiguration ? "上下文用量未知" : "上下文未知"
        }
        let prefix = isEstimated ? "约" : ""
        let estTag = isEstimated ? "估算 " : ""
        if isApproachingLimit {
            return "\(estTag)剩余 \(remPct)% · 已用 \(usedPct)% · \(prefix)\(Self.formatTokens(used))/\(Self.formatTokens(limit))"
        }
        return "\(estTag)已用 \(usedPct)% · 剩余 \(remPct)% · \(prefix)\(Self.formatTokens(used))/\(Self.formatTokens(limit))"
    }
}
