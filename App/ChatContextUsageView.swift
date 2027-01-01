import SwiftUI

/// The full usage, compaction feedback and actions live in ContextDetails.
struct ChatContextUsageIndicator: View {
    @EnvironmentObject private var app: Session
    let snapshot: ChatContextUsageSnapshot
    @State private var showDetails = false

    private var accentColor: Color {
        switch snapshot.level {
        case .critical: return .red
        case .approachingLimit: return .orange
        case .normal: return mint
        case .unknown: return muted
        }
    }

    var body: some View {
        Button { showDetails = true } label: {
            HStack(spacing: 5) {
                ringIndicator
                Text(verbatim: snapshot.usedPercent.map { "\($0)%" } ?? "—%")
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(snapshot.isApproachingLimit ? accentColor : muted)
            }
            .fixedSize()
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("上下文用量详情")
        .accessibilityValue(snapshot.composerSummary)
        .accessibilityIdentifier("composer-context-usage")
        .sheet(isPresented: $showDetails) {
            ContextDetails().environmentObject(app)
        }
    }

    @ViewBuilder private var ringIndicator: some View {
        if snapshot.isCompacting {
            ProgressView().controlSize(.mini).frame(width: 14, height: 14)
        } else if let fraction = snapshot.usedFraction {
            ZStack {
                Circle().stroke(Color.black.opacity(0.12), lineWidth: 2)
                Circle().trim(from: 0, to: fraction)
                    .stroke(accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }.frame(width: 14, height: 14)
        } else {
            Circle()
                .strokeBorder(style: StrokeStyle(lineWidth: 1.6, dash: [2.5, 2.5]))
                .foregroundStyle(muted.opacity(0.65))
                .frame(width: 14, height: 14)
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
