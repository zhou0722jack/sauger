import SwiftUI

enum SettingsBadgeTone {
    case neutral
    case positive
    case warning
    case danger

    var foreground: Color {
        switch self {
        case .neutral: return muted
        case .positive: return mint
        case .warning: return Color(red: 0.72, green: 0.34, blue: 0.0)
        case .danger: return Color(red: 0.76, green: 0.14, blue: 0.14)
        }
    }

    var background: Color {
        switch self {
        case .neutral: return surface
        case .positive: return mint.opacity(0.11)
        case .warning: return Color.orange.opacity(0.13)
        case .danger: return Color.red.opacity(0.10)
        }
    }
}

struct SettingsBadge: View {
    let text: String
    var tone: SettingsBadgeTone = .neutral

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tone.foreground)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(tone.background, in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }
}

enum SettingsNoticeTone {
    case info
    case success
    case warning
    case error

    var icon: String {
        switch self {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.circle.fill"
        }
    }

    var foreground: Color {
        switch self {
        case .info: return Color(white: 0.25)
        case .success: return mint
        case .warning: return Color(red: 0.74, green: 0.35, blue: 0.0)
        case .error: return Color(red: 0.76, green: 0.14, blue: 0.14)
        }
    }

    var background: Color {
        switch self {
        case .info: return surface
        case .success: return mint.opacity(0.09)
        case .warning: return Color.orange.opacity(0.11)
        case .error: return Color.red.opacity(0.09)
        }
    }
}

struct SettingsNotice: View {
    let tone: SettingsNoticeTone
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: tone.icon)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(tone.foreground)
                .padding(.top, 1.5)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .font(.footnote)
                .foregroundStyle(tone == .info ? Color.primary : tone.foreground)
                .multilineTextAlignment(.leading)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(tone.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

struct SettingsRowIcon: View {
    let systemName: String
    var active: Bool = false

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(active ? mint : Color(white: 0.18))
            .frame(width: 28, height: 28)
            .background(
                active ? mint.opacity(0.11) : surface,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .accessibilityHidden(true)
    }
}

struct SettingsNavRowContent: View {
    let icon: String
    let title: String
    var subtitle: String? = nil
    var value: String? = nil
    var accentValue: Bool = false
    var showsChevron: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            SettingsRowIcon(systemName: icon, active: accentValue)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(muted)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            Spacer(minLength: 8)
            if let value, !value.isEmpty {
                Text(verbatim: value)
                    .font(.footnote.weight(accentValue ? .medium : .regular))
                    .foregroundStyle(accentValue ? mint : muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(-1)
            }
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(muted.opacity(0.65))
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 2)
        .frame(minHeight: 40)
        .contentShape(Rectangle())
    }
}

struct SettingsBackButtonLabel: View {
    let title: String
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "chevron.left")
                .font(.body.weight(.semibold))
            Text(title)
        }
    }
}

private struct SettingsFormSurfaceModifier: ViewModifier {
    @State private var containerWidth: CGFloat = 0

    func body(content: Content) -> some View {
        let margin = SettingsPresentation.horizontalContentMargin(forWidth: Double(containerWidth)) ?? 0
        content
            .scrollContentBackground(.hidden)
            .padding(.horizontal, CGFloat(margin))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(surface, ignoresSafeAreaEdges: .all)
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onChange(of: proxy.size.width, initial: true) { _, next in
                            if next.isFinite, next > 0, abs(containerWidth - next) > 0.5 {
                                containerWidth = next
                            }
                        }
                }
                .allowsHitTesting(false)
            }
    }
}

extension View {
    func settingsFormSurface() -> some View {
        modifier(SettingsFormSurfaceModifier())
    }

    func settingsTheme() -> some View {
        tint(Color(white: 0.09)).preferredColorScheme(.light)
    }
}
