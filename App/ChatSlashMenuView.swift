import SwiftUI

/// Rounded scrollable `/` command & built-in skill menu anchored above the chat composer.
struct ChatSlashMenuView: View {
    @EnvironmentObject private var app: Session
    let query: String
    let compact: Bool
    let onSelectCommand: (ChatSlashCommandID) -> Void
    let onSelectSkill: (ChatSlashBuiltInSkill) -> Void

    private var sections: ChatSlashMenuSections {
        app.slashMenuSections(for: query)
    }

    private var maxHeight: CGFloat {
        compact ? 250 : 320
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if sections.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13))
                        .foregroundStyle(muted)
                    Text("没有匹配的命令或技能")
                        .font(.system(size: 13.5))
                        .foregroundStyle(muted)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .frame(height: 48)
                .accessibilityIdentifier("slash-menu-empty")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if !sections.commands.isEmpty {
                            sectionHeader("命令")
                            ForEach(sections.commands) { command in
                                commandRow(command)
                            }
                        }
                        if !sections.commands.isEmpty && !sections.skills.isEmpty {
                            Divider()
                                .padding(.horizontal, 14)
                                .padding(.vertical, 4)
                        }
                        if !sections.skills.isEmpty {
                            sectionHeader("技能")
                            ForEach(sections.skills) { skill in
                                skillRow(skill)
                            }
                        }
                    }
                    .padding(.vertical, 8)
                }
                .scrollIndicators(.visible)
                .frame(maxHeight: maxHeight)
            }
        }
        .background(Color.white, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.black.opacity(0.085), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.075), radius: 12, x: 0, y: 4)
        .padding(.horizontal, compact ? 8 : 15)
        .padding(.bottom, 6)
        .buttonStyle(.plain)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-slash-menu")
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(muted)
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 4)
    }

    private func commandRow(_ command: ChatSlashCommandID) -> some View {
        Button {
            onSelectCommand(command)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: command.symbol)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color(white: 0.25))
                    .frame(width: 24, height: 24, alignment: .center)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: command.commandName)
                        .font(.system(size: 14.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color(white: 0.12))
                        .lineLimit(1)
                    Text(command.chineseDescription)
                        .font(.system(size: 12.5))
                        .foregroundStyle(muted)
                        .lineLimit(2)
                }

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(SlashMenuRowHighlightStyle())
        .accessibilityLabel("\(command.commandName)，\(command.chineseDescription)")
        .accessibilityIdentifier("slash-command-\(command.rawValue)")
    }

    private func skillRow(_ skill: ChatSlashBuiltInSkill) -> some View {
        Button {
            onSelectSkill(skill)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: skill.symbol)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(mint)
                    .frame(width: 24, height: 24, alignment: .center)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: skill.title)
                        .font(.system(size: 14.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color(white: 0.12))
                        .lineLimit(1)
                    Text(skill.chineseDescription)
                        .font(.system(size: 12.5))
                        .foregroundStyle(muted)
                        .lineLimit(2)
                }

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(SlashMenuRowHighlightStyle())
        .accessibilityLabel("\(skill.title)，\(skill.chineseDescription)")
        .accessibilityIdentifier("slash-skill-\(skill.id)")
    }
}

/// Compact dismissible feedback banner for blocked, unwired, or removed slash commands.
struct ChatSlashNoticeBanner: View {
    let notice: ChatSlashNotice
    let compact: Bool
    let dismiss: () -> Void

    private var tint: Color {
        notice.tone == .warning ? Color.orange : Color(white: 0.35)
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: notice.tone == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(tint)
            Text(verbatim: notice.text)
                .font(.system(size: 12.5))
                .foregroundStyle(Color(white: 0.18))
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(muted)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(notice.tone == .warning ? Color.orange.opacity(0.10) : surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(notice.tone == .warning ? Color.orange.opacity(0.28) : Color.black.opacity(0.06), lineWidth: 1)
        )
        .padding(.horizontal, compact ? 8 : 15)
        .padding(.bottom, 6)
        .accessibilityIdentifier("chat-slash-notice")
    }
}

private struct SlashMenuRowHighlightStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(configuration.isPressed ? Color.black.opacity(0.055) : Color.clear)
                    .padding(.horizontal, 6)
            )
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
    }
}
