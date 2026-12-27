import SwiftUI

/// White light-mode picker sheet for selecting a Bot's optional project/worktree binding
/// (standalone isolated workspace, any project's main worktree, or a specific linked worktree).
/// Changing a Bot's binding never modifies `Session.folder` or normal project selection.
@MainActor
struct BotWorkspacePickerSheet: View {
    @ObservedObject var session: Session
    let selectedFolderID: String?
    let brokenResolution: BotWorkspaceResolution?
    let onSelect: (BotWorkspaceTarget?) -> Void
    var onRebindReplaced: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    private let sheetSurface = Color(red: 0.955, green: 0.955, blue: 0.965)

    private var groupedTargets: [(group: SidebarProjectGroup, targets: [BotWorkspaceTarget])] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return session.botWorkspaceTargets().compactMap { entry in
            guard !q.isEmpty else { return entry }
            if entry.group.id.localizedCaseInsensitiveContains(q) {
                return entry
            }
            let filtered = entry.targets.filter { target in
                target.folderID.localizedCaseInsensitiveContains(q) ||
                    target.projectID.localizedCaseInsensitiveContains(q) ||
                    (target.branch?.localizedCaseInsensitiveContains(q) == true)
            }
            return filtered.isEmpty ? nil : (entry.group, filtered)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !session.projects.isEmpty {
                    searchBar
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let broken = brokenResolution, broken.isBrokenBinding {
                            brokenBanner(broken)
                        }

                        standaloneCard

                        if groupedTargets.isEmpty {
                            VStack(spacing: 6) {
                                Text(session.projects.isEmpty ? "当前还没有本地项目" : "没有匹配的项目或工作树")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(Color.primary)
                                Text(session.projects.isEmpty
                                     ? "无需项目也可以直接使用 Bot 独立工作空间；后续创建或导入项目后随时可绑定。"
                                     : "请修改搜索词后重试。")
                                    .font(.caption)
                                    .foregroundStyle(muted)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                            .padding(.horizontal, 16)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        } else {
                            ForEach(groupedTargets, id: \.group.id) { entry in
                                projectGroupCard(group: entry.group, targets: entry.targets)
                            }
                        }

                        Text("绑定后，该 Bot 在授权范围内默认使用所选目录执行项目工具、终端与派工；主聊天、专属文件、记忆与草稿始终随 Bot 保留。切换普通项目或其他 Bot 不会改变原 Bot 绑定，也不会污染普通项目的选择状态。")
                            .font(.caption)
                            .foregroundStyle(muted)
                            .padding(.horizontal, 6)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 28)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .background(sheetSurface.ignoresSafeArea())
            .navigationTitle("Bot 工作空间")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .accessibilityIdentifier("bot-workspace-picker-close")
                }
            }
        }
        .tint(Color(white: 0.09))
        .preferredColorScheme(.light)
        .onAppear {
            if session.projectGroups.isEmpty && !session.projects.isEmpty {
                session.updateSidebar()
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14))
                .foregroundStyle(muted)
            TextField("搜索项目、工作树或分支", text: $search)
                .font(.system(size: 14.5))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("bot-workspace-picker-search")
            if !search.isEmpty {
                Button { search = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(muted)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Color.white, in: Capsule())
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    @ViewBuilder
    private func brokenBanner(_ resolution: BotWorkspaceResolution) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsNotice(tone: .warning, text: resolution.issueMessage ?? "绑定目录状态异常，已阻止自动访问。")
            if case .replaced(let binding, _, _) = resolution, let onRebindReplaced {
                Button {
                    onRebindReplaced()
                    dismiss()
                } label: {
                    Text("确认重新绑定到当前「\(binding.folderID)」")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                        .background(Color(white: 0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(session.busy)
                .accessibilityIdentifier("bot-workspace-rebind-replaced")
            }
        }
    }

    private var standaloneCard: some View {
        let isSelected = selectedFolderID == nil
        return Button {
            onSelect(nil)
            dismiss()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "tray.full")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Color(white: 0.2))
                    .frame(width: 34, height: 34)
                    .background(sheetSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("不绑定项目（独立工作空间）")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.primary)
                    Text("仅在 Bot 专属隔离目录运行获准工具，不借用任何项目")
                        .font(.caption)
                        .foregroundStyle(muted)
                }
                Spacer(minLength: 6)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.primary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
            .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(session.busy)
        .accessibilityIdentifier("bot-workspace-option-standalone")
    }

    private func projectGroupCard(group: SidebarProjectGroup, targets: [BotWorkspaceTarget]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProjectMonogramBadge(name: group.id)
                Text(verbatim: group.id)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(muted)
            }
            .padding(.horizontal, 6)

            VStack(spacing: 0) {
                ForEach(Array(targets.enumerated()), id: \.element.id) { idx, target in
                    let isSelected = selectedFolderID == target.folderID
                    Button {
                        onSelect(target)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: target.isMainWorktree
                                  ? (target.isRepository ? "house" : "folder")
                                  : "arrow.triangle.branch")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(target.isMainWorktree ? Color(white: 0.2) : mint)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(verbatim: target.isMainWorktree ? "主工作树 · \(target.folderID)" : "工作树 · \(target.folderID)")
                                        .font(.system(size: 15, weight: isSelected ? .semibold : .medium))
                                        .foregroundStyle(Color.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Text(verbatim: subtitle(for: target))
                                    .font(.caption)
                                    .foregroundStyle(muted)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(Color.primary)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(session.busy)
                    .accessibilityIdentifier("bot-workspace-option-" + target.folderID)
                    if idx < targets.count - 1 {
                        Divider().padding(.leading, 50).opacity(0.55)
                    }
                }
            }
            .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private func subtitle(for target: BotWorkspaceTarget) -> String {
        if !target.isRepository {
            return "本地目录 · 项目/\(target.folderID)"
        }
        if let branch = target.branch, !branch.isEmpty {
            return "分支 \(branch) · 项目/\(target.folderID)"
        }
        if target.detached {
            return "分离 HEAD · 项目/\(target.folderID)"
        }
        return "Git 工作树 · 项目/\(target.folderID)"
    }
}

/// Safe, strictly read-only inspection & explicit lossless migration sheet for
/// historical v1 project-scoped Bot conversations.
@MainActor
struct BotLegacyChatRecoverySheet: View {
    let bot: BotIdentity
    let bucket: BotChats.LegacyBucket
    let conversation: Conversation
    let isHome: Bool
    @ObservedObject var session: Session
    let onMigrated: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var state: ConversationState?
    @State private var issue = ""
    @State private var confirmMigrate = false
    @State private var alreadyMigrated = false

    private let sheetSurface = Color(red: 0.955, green: 0.955, blue: 0.965)

    private var currentBoundProject: String? {
        session.resolveBotWorkspace(for: bot.id).binding?.folderID
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        SettingsNotice(
                            tone: .info,
                            text: "原作用域：项目「\(bucket.project.isEmpty ? "未知项目" : bucket.project)」 · \(bucket.endpointHost)" + (bucket.model.isEmpty ? "" : " · \(bucket.model)")
                        )

                        if alreadyMigrated {
                            SettingsNotice(tone: .success, text: "此历史记录已无损迁移过一份到当前 Bot 的任务会话；原始历史档案仍保留。")
                        }

                        if !issue.isEmpty {
                            SettingsNotice(tone: .warning, text: issue)
                        }

                        if let state {
                            if !state.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("保留的草稿（只读）")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(muted)
                                    Text(verbatim: state.draft)
                                        .font(.subheadline)
                                        .textSelection(.enabled)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(14)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }

                            if state.entries.isEmpty {
                                Text("该历史会话没有消息记录。")
                                    .font(.subheadline)
                                    .foregroundStyle(muted)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 24)
                            } else {
                                VStack(alignment: .leading, spacing: 10) {
                                    ForEach(state.entries) { entry in
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack {
                                                Text(verbatim: entry.title)
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(entry.title == "你" ? mint : muted)
                                                Spacer()
                                                if let created = entry.created {
                                                    Text(created.formatted(date: .abbreviated, time: .shortened))
                                                        .font(.caption2)
                                                        .foregroundStyle(muted)
                                                }
                                            }
                                            Text(verbatim: entry.text)
                                                .font(.callout)
                                                .foregroundStyle(Color.primary)
                                                .textSelection(.enabled)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(12)
                                        .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    }
                                }
                            }
                        } else if issue.isEmpty {
                            ProgressView("正在读取历史记录…")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 32)
                        }
                    }
                    .padding(16)
                }

                Divider()

                VStack(spacing: 8) {
                    Button {
                        confirmMigrate = true
                    } label: {
                        Label("无损迁移为独立任务会话", systemImage: "square.and.arrow.down")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                            .background(Color(white: 0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(session.busy || state == nil)
                    .accessibilityIdentifier("bot-legacy-migrate-button")

                    Text("原始按项目分隔的记录保持不变，不会自动混入主聊天上下文。")
                        .font(.caption2)
                        .foregroundStyle(muted)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(Color.white)
            }
            .background(sheetSurface.ignoresSafeArea())
            .navigationTitle(isHome ? "历史主会话 · \(bucket.project)" : conversation.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear { load() }
            .alert("确认迁移历史会话？", isPresented: $confirmMigrate) {
                Button("取消", role: .cancel) {}
                Button("确认迁移并打开") { migrate() }
            } message: {
                Text(BotChats.legacyCrossProjectWarning(
                    sourceProject: bucket.project,
                    currentBindingProject: currentBoundProject
                ))
            }
        }
        .tint(Color(white: 0.09))
        .preferredColorScheme(.light)
    }

    private func load() {
        alreadyMigrated = BotWorkspace.migratedLegacyChatIDs(botID: bot.id).contains(conversation.id)
        guard let db = session.botJournal else {
            issue = "本地会话数据库不可用"
            return
        }
        do {
            state = try BotChats.inspectLegacy(db, botID: bot.id, bucket: bucket, chatID: conversation.id)
            issue = ""
        } catch {
            issue = error.localizedDescription
        }
    }

    private func migrate() {
        guard !session.busy, let db = session.botJournal else { return }
        do {
            let newChatID = try BotChats.migrateLegacyChat(db, botID: bot.id, bucket: bucket, chatID: conversation.id)
            alreadyMigrated = true
            session.refreshBots()
            dismiss()
            onMigrated(newChatID)
        } catch {
            issue = error.localizedDescription
        }
    }
}
