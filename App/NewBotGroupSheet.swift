import SwiftUI

/// White rounded modal sheet for creating a Bot group (aligned with reference screenshot 2).
/// Supports group name, optional custom avatar or member composite avatar, real multi-select
/// Bot list (2–8 members per BotGroups), validation, persistence, and immediate room launch.
@MainActor
struct NewBotGroupSheet: View {
    @ObservedObject var session: Session
    var onCreated: (BotGroup) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var selectedIDs = Set<String>()
    @State private var customAvatar: String? = nil
    @State private var pickerAvatar = BotAvatar.randomMascot()
    @State private var pickerColor: String? = BotAvatar.defaultColorHex
    @State private var showAvatarPicker = false
    @State private var issue = ""

    private let sheetSurface = Color(red: 0.955, green: 0.955, blue: 0.965)

    private var store: BotGroups? {
        guard let folder = session.folder, !session.endpoint.isEmpty else { return nil }
        return BotGroups(project: folder.lastPathComponent, endpoint: session.endpoint)
    }

    private var selectedBots: [BotIdentity] {
        session.bots.filter { selectedIDs.contains($0.id) }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canCreate: Bool {
        !session.busy && store != nil && !trimmedName.isEmpty && (2...8).contains(selectedIDs.count)
    }

    private var selectionHint: String {
        if session.bots.count < 2 {
            return "当前仅有 \(session.bots.count) 个 bot，请先创建至少 2 个 bot"
        }
        if selectedIDs.count < 2 {
            return "请至少选择 2 个 bot"
        }
        return "已选择 \(selectedIDs.count) 个 bot（可选 2 至 8 个）"
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(spacing: 16) {
                    avatarHero
                    nameCard
                    if store == nil {
                        SettingsNotice(
                            tone: .warning,
                            text: "群组按当前项目和 HTTPS 模型中转站保存。请先选择项目并在设置中保存 HTTPS 接口后再创建群组。"
                        )
                    }
                    membersCard
                    HStack {
                        Text(selectionHint)
                            .font(.footnote)
                            .foregroundStyle(selectedIDs.count < 2 ? muted : mint)
                        Spacer()
                    }
                    .padding(.horizontal, 6)
                    if !issue.isEmpty {
                        SettingsNotice(tone: .warning, text: issue)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(sheetSurface.ignoresSafeArea())
        .tint(Color(white: 0.09))
        .preferredColorScheme(.light)
        .sheet(isPresented: $showAvatarPicker) {
            BotAvatarPickerSheet(
                avatar: $pickerAvatar,
                colorHex: $pickerColor,
                allowResetToComposite: true,
                onResetComposite: { customAvatar = nil }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .onDisappear {
                if customAvatar != nil {
                    customAvatar = pickerAvatar
                }
            }
        }
        .onChange(of: pickerAvatar) { _, value in
            if showAvatarPicker && BotAvatar.isValid(value) {
                customAvatar = value
            }
        }
    }

    private var header: some View {
        ZStack {
            HStack {
                Button("取消") { dismiss() }
                    .font(.system(size: 16))
                    .foregroundStyle(Color.primary)
                    .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                    .accessibilityIdentifier("new-group-cancel")
                Spacer()
                Button("创建") { createGroup() }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(canCreate ? Color.primary : muted.opacity(0.6))
                    .disabled(!canCreate)
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .accessibilityIdentifier("new-group-create")
            }
            Text("新建群组")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.primary)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var avatarHero: some View {
        VStack(spacing: 6) {
            Button {
                if let customAvatar { pickerAvatar = customAvatar }
                showAvatarPicker = true
            } label: {
                BotGroupAvatarView(avatar: customAvatar, members: selectedBots, size: 76)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("设置群组头像")
            .accessibilityIdentifier("new-group-avatar")
            Text(customAvatar == nil ? (selectedBots.count >= 2 ? "成员组合头像 · 点按可自选" : "点按可自选群头像") : "已自选群头像 · 点按更改")
                .font(.caption2)
                .foregroundStyle(muted)
        }
        .padding(.vertical, 6)
    }

    private var nameCard: some View {
        TextField("为你的群组命名", text: $name)
            .font(.system(size: 16))
            .padding(.horizontal, 16)
            .frame(height: 50)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .accessibilityIdentifier("new-group-name")
    }

    private var membersCard: some View {
        VStack(spacing: 0) {
            if session.bots.isEmpty {
                VStack(spacing: 6) {
                    Text("还没有可用的 Bot")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.primary)
                    Text("先创建至少 2 个 Bot，再组建群聊。")
                        .font(.caption)
                        .foregroundStyle(muted)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else {
                ForEach(Array(session.bots.enumerated()), id: \.element.id) { index, bot in
                    let isSelected = selectedIDs.contains(bot.id)
                    let atLimit = selectedIDs.count >= 8 && !isSelected
                    Button {
                        toggle(bot.id)
                    } label: {
                        HStack(spacing: 12) {
                            BotAvatarView(
                                avatar: bot.avatar,
                                colorHex: bot.avatarColor,
                                size: 40,
                                circular: true
                            )
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(verbatim: bot.name)
                                        .font(.system(size: 15.5, weight: .semibold))
                                        .foregroundStyle(Color.primary)
                                        .lineLimit(1)
                                    if !bot.enabled {
                                        SettingsBadge(text: "已暂停", tone: .neutral)
                                    }
                                }
                                Text(verbatim: bot.purpose.isEmpty ? "主聊天与协作" : bot.purpose)
                                    .font(.system(size: 13))
                                    .foregroundStyle(muted)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 20))
                                .foregroundStyle(isSelected ? Color(white: 0.1) : Color.black.opacity(0.18))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                        .opacity(atLimit ? 0.45 : 1)
                    }
                    .buttonStyle(.plain)
                    .disabled(atLimit)
                    .accessibilityIdentifier("new-group-member-" + bot.id)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    if index < session.bots.count - 1 {
                        Divider().padding(.leading, 66).opacity(0.6)
                    }
                }
            }
        }
        .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func toggle(_ id: String) {
        issue = ""
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else if selectedIDs.count < 8 {
            selectedIDs.insert(id)
        }
    }

    private func createGroup() {
        guard let store else {
            issue = "请先选择项目并配置 HTTPS 模型中转站"
            return
        }
        do {
            let orderedIDs = session.bots.map(\.id).filter { selectedIDs.contains($0) }
            let room = try store.save(nil, name: name, members: orderedIDs, avatar: customAvatar)
            session.refreshBotGroups()
            dismiss()
            onCreated(room)
        } catch {
            issue = error.localizedDescription
        }
    }
}
