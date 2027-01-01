import SwiftUI

/// Context usage & compaction feedback bar displayed at the top of the chat composer.
/// Shows used & remaining ratios, formatted token counts with explicit estimation marking,
/// approaching-limit warning with quick `/compact` trigger, and never fabricates unknown values.
struct ChatContextUsageStrip: View {
    @EnvironmentObject private var app: Session
    let compact: Bool
    @State private var showDetails = false

    private var snapshot: ChatContextUsageSnapshot {
        app.currentContextUsageSnapshot()
    }

    private var accentColor: Color {
        if snapshot.isCompacting {
            return Color.accentColor
        }
        switch snapshot.level {
        case .critical: return Color.red
        case .approachingLimit: return Color.orange
        case .normal: return mint
        case .unknown: return muted
        }
    }

    private var shouldShowStrip: Bool {
        // Always show when a model or conversation exists so users can check status or see unknown notice honestly.
        app.currentID != nil || !app.activeModel.isEmpty || snapshot.isCompacting
    }

    private var showsCompactAction: Bool {
        !snapshot.isCompacting
            && !app.busy
            && snapshot.canCompact
            && (snapshot.isApproachingLimit || snapshot.usedTokens != nil)
    }

    var body: some View {
        if shouldShowStrip {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Button {
                        showDetails = true
                    } label: {
                        HStack(spacing: 7) {
                            ringIndicator
                            ViewThatFits(in: .horizontal) {
                                Text(verbatim: snapshot.composerSummary)
                                    .lineLimit(1)
                                Text(verbatim: snapshot.compactComposerSummary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            .font(.system(size: compact ? 11.5 : 12, weight: snapshot.isApproachingLimit ? .semibold : .medium))
                            .foregroundStyle(snapshot.isApproachingLimit ? accentColor : Color(white: 0.34))
                            .monospacedDigit()
                        }
                        .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("上下文用量详情")
                    .accessibilityValue(snapshot.composerSummary)
                    .accessibilityIdentifier("composer-context-usage")

                    if snapshot.isCompacting && app.compacting {
                        Button("取消") {
                            app.stop()
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.red)
                        .frame(minWidth: 36, minHeight: 30)
                        .contentShape(Rectangle())
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("composer-context-cancel-compact")
                    } else if showsCompactAction {
                        Button("压缩") {
                            app.triggerSlashCompact()
                        }
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .frame(minWidth: 40, minHeight: 30)
                        .contentShape(Rectangle())
                        .buttonStyle(.plain)
                        .accessibilityLabel("压缩对话上下文")
                        .accessibilityIdentifier("composer-context-compact")
                    }
                }

                if !snapshot.isCompacting, snapshot.compaction.phase != .idle {
                    HStack(spacing: 5) {
                        Image(systemName: compactionStatusIcon)
                            .font(.system(size: 10.5))
                            .foregroundStyle(compactionStatusColor)
                        Text(verbatim: snapshot.compaction.composerStatusText)
                            .font(.system(size: 11))
                            .foregroundStyle(compactionStatusColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                    }
                    .accessibilityIdentifier("composer-context-compaction-feedback")
                }
                if let hint = snapshot.approachingLimitHint, !snapshot.isCompacting {
                    Text(verbatim: hint)
                        .font(.system(size: 11))
                        .foregroundStyle(accentColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .accessibilityIdentifier("composer-context-warning")
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 5)
            .padding(.bottom, 3)
            .background(
                snapshot.isApproachingLimit
                    ? accentColor.opacity(0.065)
                    : Color.clear,
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .sheet(isPresented: $showDetails) {
                ContextDetails()
                    .environmentObject(app)
            }
        }
    }

    @ViewBuilder
    private var ringIndicator: some View {
        if snapshot.isCompacting {
            ProgressView()
                .controlSize(.mini)
                .frame(width: 15, height: 15)
        } else if let fraction = snapshot.usedFraction {
            ZStack {
                Circle()
                    .stroke(Color.black.opacity(0.12), lineWidth: 2.3)
                Circle()
                    .trim(from: 0, to: max(0.02, min(1.0, fraction)))
                    .stroke(accentColor, style: StrokeStyle(lineWidth: 2.3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 14, height: 14)
            .accessibilityHidden(true)
        } else {
            Circle()
                .strokeBorder(style: StrokeStyle(lineWidth: 1.6, dash: [2.5, 2.5]))
                .foregroundStyle(muted.opacity(0.65))
                .frame(width: 14, height: 14)
                .accessibilityHidden(true)
        }
    }

    private var compactionStatusIcon: String {
        switch snapshot.compaction.phase {
        case .completed: return "arrow.down.right.and.arrow.up.left"
        case .failed: return "exclamationmark.circle"
        case .cancelled, .noOp: return "info.circle"
        case .running: return "sparkles"
        case .idle: return "info.circle"
        }
    }

    private var compactionStatusColor: Color {
        switch snapshot.compaction.phase {
        case .failed: return Color.orange
        case .completed: return mint
        default: return muted
        }
    }
}

/// Centered horizontal timeline divider matching the compaction progress & result banners
/// shown in the conversation feed (`正在压缩上下文…` / `上下文压缩 · 约 735.4k → 94k tokens（估算）`).
struct ChatCompactionDivider: View {
    let feedback: ChatCompactionFeedback
    let fallbackText: String?

    private var displayText: String {
        let primary = feedback.timelineText
        if !primary.isEmpty { return primary }
        return fallbackText ?? "上下文已压缩（前后用量未知）"
    }

    var body: some View {
        HStack(spacing: 10) {
            line
            HStack(spacing: 6) {
                if feedback.phase == .running {
                    ProgressView()
                        .controlSize(.mini)
                    Image(systemName: "sparkles")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(muted)
                } else if feedback.phase == .failed {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.orange)
                } else {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(muted)
                }
                Text(verbatim: displayText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(feedback.phase == .failed ? Color.orange : muted)
                    .monospacedDigit()
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .fixedSize(horizontal: false, vertical: true)
            line
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(feedback.phase == .running ? "compaction-running-divider" : "compaction-result-divider")
    }

    private var line: some View {
        Rectangle()
            .fill(Color.black.opacity(0.08))
            .frame(height: 0.75)
            .frame(minWidth: 18, maxWidth: .infinity)
            .accessibilityHidden(true)
    }
}
