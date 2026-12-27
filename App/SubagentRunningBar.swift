import SwiftUI

/// Compact white running bar displayed directly above the chat composer inside the
/// real originating conversation (normal project chats AND Bot Home/Task chats).
/// Matches the clean pill card geometry of the user's reference screenshots.
@MainActor
struct SubagentRunningBar: View {
    @EnvironmentObject var app: Session
    var compact: Bool = false
    @State private var showingSheet = false

    private var items: [ConversationSubagent] {
        app.currentConversationSubagents
    }

    private var activeItems: [ConversationSubagent] {
        items.filter { $0.isRunning || $0.isCountdownActive }
    }

    private var primaryItem: ConversationSubagent? {
        activeItems.first ?? items.first(where: \.isRetainedWithNotice) ?? items.first
    }

    private var shouldDisplay: Bool {
        !items.isEmpty
    }

    var body: some View {
        if shouldDisplay, let lead = primaryItem {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let now = context.date
                let runningCount = items.filter(\.isRunning).count
                let countdownCount = items.filter(\.isCountdownActive).count
                Button {
                    showingSheet = true
                } label: {
                    HStack(spacing: 9) {
                        ZStack(alignment: .bottomTrailing) {
                            ModelFamilyIcon(modelID: lead.model, accented: true)
                                .frame(width: 18, height: 18)
                            if lead.isRunning {
                                Circle()
                                    .fill(Color.orange)
                                    .frame(width: 6, height: 6)
                                    .overlay(Circle().stroke(Color.white, lineWidth: 1))
                                    .offset(x: 2, y: 2)
                            } else if lead.isCountdownActive {
                                Circle()
                                    .fill(mint)
                                    .frame(width: 6, height: 6)
                                    .overlay(Circle().stroke(Color.white, lineWidth: 1))
                                    .offset(x: 2, y: 2)
                            } else if lead.isRetainedWithNotice {
                                Circle()
                                    .fill(Color.orange)
                                    .frame(width: 6, height: 6)
                                    .overlay(Circle().stroke(Color.white, lineWidth: 1))
                                    .offset(x: 2, y: 2)
                            }
                        }
                        .frame(width: 22, height: 22)

                        HStack(spacing: 6) {
                            Text(verbatim: lead.taskName)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Color.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            Text(verbatim: statusText(lead: lead, runningCount: runningCount, countdownCount: countdownCount))
                                .font(.system(size: 13))
                                .foregroundStyle(lead.isRetainedWithNotice ? Color.orange : muted)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        if items.count > 1 {
                            Text(runningCount > 1 ? "\(runningCount) 个运行中" : "共 \(items.count) 项")
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(runningCount > 0 ? Color.primary : muted)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(surface, in: Capsule())
                        }

                        Text(verbatim: lead.formattedTimer(at: now))
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(lead.isCountdownActive ? mint : muted)
                            .fixedSize()
                    }
                    .padding(.horizontal, 13)
                    .frame(height: 44)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .stroke(Color.black.opacity(0.085), lineWidth: 0.9)
                    )
                    .shadow(color: Color.black.opacity(0.03), radius: 4, y: 1)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, compact ? 8 : 15)
                .padding(.top, 4)
                .accessibilityIdentifier("subagent-running-bar")
                .accessibilityLabel("子代理运行条，\(lead.taskName)，\(lead.compactStatusLabel)")
            }
            .sheet(isPresented: $showingSheet) {
                SubagentRunningSheet(session: app)
            }
        }
    }

    private func statusText(lead: ConversationSubagent, runningCount: Int, countdownCount: Int) -> String {
        if lead.isRunning {
            return "工作中"
        }
        if lead.isCountdownActive {
            return "自动提交倒计时"
        }
        if runningCount > 0 {
            return "工作中"
        }
        if countdownCount > 0 {
            return "等待自动提交"
        }
        return lead.compactStatusLabel
    }
}

/// Bottom sheet matching the user's second reference screenshot ("正在运行" / "工作者").
@MainActor
struct SubagentRunningSheet: View {
    @ObservedObject var session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var selectedItem: ConversationSubagent?

    private var activeItems: [ConversationSubagent] {
        session.currentConversationSubagents.filter { $0.isRunning || $0.isCountdownActive }
    }

    private var historyItems: [ConversationSubagent] {
        session.currentConversationSubagents.filter { !$0.isRunning && !$0.isCountdownActive }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(white: 0.965).ignoresSafeArea()
                VStack(spacing: 0) {
                    sheetHeader
                    ScrollView {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            let now = context.date
                            VStack(alignment: .leading, spacing: 14) {
                                if !activeItems.isEmpty {
                                    sectionHeader("工作者")
                                    VStack(spacing: 8) {
                                        ForEach(activeItems) { item in
                                            workerCard(item, now: now)
                                        }
                                    }
                                }

                                if !historyItems.isEmpty {
                                    sectionHeader(activeItems.isEmpty ? "工作者" : "已完成与历史")
                                    VStack(spacing: 8) {
                                        ForEach(historyItems) { item in
                                            workerCard(item, now: now)
                                        }
                                    }
                                }

                                if activeItems.isEmpty && historyItems.isEmpty {
                                    Text("当前会话暂无绑定的子代理记录")
                                        .font(.subheadline)
                                        .foregroundStyle(muted)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 36)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 6)
                            .padding(.bottom, 24)
                        }
                    }
                }
            }
            .navigationDestination(item: $selectedItem) { item in
                SubagentDetailContent(item: item, session: session, onCloseSheet: { dismiss() })
            }
        }
        .preferredColorScheme(.light)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .onAppear { session.refreshSubagentBindings() }
    }

    private var sheetHeader: some View {
        ZStack {
            Text("正在运行")
                .font(.system(size: 16.5, weight: .semibold))
                .foregroundStyle(Color.primary)
            HStack {
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(white: 0.25))
                        .frame(width: 30, height: 30)
                        .background(Color.black.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
                .accessibilityIdentifier("subagent-running-sheet-close")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(muted)
            .padding(.horizontal, 4)
    }

    private func workerCard(_ item: ConversationSubagent, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                selectedItem = item
            } label: {
                HStack(spacing: 11) {
                    ModelFamilyIcon(modelID: item.model, accented: true)
                        .frame(width: 24, height: 24)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: item.taskName)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                        Text(verbatim: subtitle(for: item, now: now))
                            .font(.system(size: 12.5))
                            .foregroundStyle(item.isRetainedWithNotice ? Color.orange : (item.status == .failed ? Color.red : muted))
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Text(verbatim: item.formattedTimer(at: now))
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(item.isCountdownActive ? mint : muted)
                        .fixedSize()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("running-sheet-worker-" + item.rawID)

            if case .bot(let botWorker, _) = item.source,
               let ac = botWorker.autoCommit, ac.isCountdownActive {
                HStack(spacing: 8) {
                    Text("120s 后仅自动本地提交本子代理修改并清理临时副本（不推送）")
                        .font(.caption2)
                        .foregroundStyle(muted)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button("取消自动提交") {
                        session.cancelBotWorkerAutoCommit(botWorker)
                    }
                    .font(.caption2.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .accessibilityIdentifier("cancel-autocommit-" + botWorker.id)
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.black.opacity(0.055), lineWidth: 0.8)
        )
    }

    private func subtitle(for item: ConversationSubagent, now: Date) -> String {
        if item.isRunning { return "工作中" }
        if let ac = item.autoCommit {
            switch ac.state {
            case .scheduled:
                return "已完成 · \(ac.remainingSeconds(at: now))s 后自动本地提交"
            case .processing:
                return "正在执行本地提交与可达性校验…"
            case .committed:
                let sha = ac.shortCommitSHA ?? ""
                return "已本地提交 \(sha) · 临时副本已清理（历史已保留）"
            case .skippedNoChanges:
                return "已完成 · 无文件变更，已清理临时副本"
            case .retained:
                return "已保留现场 · \(ac.retentionReason ?? "请检查状态")"
            case .cancelled:
                return "已取消自动提交（现场已保留）"
            case .notApplicable:
                break
            }
        }
        return "\(item.status.title) · \(item.model)"
    }
}

/// Shared detail destination opened from Running Bar sheet, Sidebar expansion,
/// Inspector, and Bot panel — guarantees all entry points refer to the exact same record.
@MainActor
struct SubagentDetailContent: View {
    let item: ConversationSubagent
    @ObservedObject var session: Session
    var onCloseSheet: (() -> Void)? = nil

    var body: some View {
        switch item.source {
        case .bot(let worker, _):
            WorkerConversation(worker: worker, session: session, onOpen: onCloseSheet)
        case .project(let record):
            ProjectSubagentDetailView(record: record)
        }
    }
}

@MainActor
struct SubagentDetailSheet: View {
    let item: ConversationSubagent
    @ObservedObject var session: Session
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SubagentDetailContent(item: item, session: session, onCloseSheet: { dismiss() })
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
        .preferredColorScheme(.light)
    }
}

@MainActor
struct ProjectSubagentDetailView: View {
    let record: ProjectSubagentRecord

    var body: some View {
        List {
            Section("子代理信息") {
                LabeledContent("项目", value: record.project)
                LabeledContent("来源会话", value: String(record.originConversationID.prefix(12)) + "…")
                LabeledContent("模型", value: record.model)
                LabeledContent("执行权限", value: record.writable ? "独立副本改码" : "只读分析")
                LabeledContent("状态", value: record.status.title)
                LabeledContent("轮次", value: "\(record.turns)")
                LabeledContent("更新时间", value: record.updatedAt.formatted(date: .abbreviated, time: .shortened))
                Text("普通项目会话子代理不会触发 Bot 专属的 120 秒自动 Git 提交或清理。")
                    .font(.caption)
                    .foregroundStyle(muted)
            }

            if let issue = record.issue, !issue.isEmpty {
                Section("异常说明") {
                    Text(verbatim: issue)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
            }

            if !record.transcriptLines.isEmpty {
                Section("记录（\(record.transcriptLines.count) 条）") {
                    ForEach(record.transcriptLines) { line in
                        if line.isTool {
                            DisclosureGroup(line.title) {
                                Text(verbatim: line.body)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: line.title)
                                    .font(.caption)
                                    .foregroundStyle(muted)
                                Text(verbatim: line.body)
                                    .font(.callout)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            } else if let report = record.lastReport, !report.isEmpty {
                Section("结果摘要") {
                    Text(verbatim: report).textSelection(.enabled)
                }
            }
        }
        .settingsFormSurface()
        .navigationTitle(record.taskName)
        .navigationBarTitleDisplayMode(.inline)
    }
}
