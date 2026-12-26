import SwiftUI
import UIKit

/// Real device name and runtime description; never fabricates remote computers.
enum BotDeviceInfo {
    static var currentName: String {
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
    }

    static var systemDescription: String {
        let os = UIDevice.current.userInterfaceIdiom == .pad ? "iPadOS" : "iOS"
        return "\(os) \(UIDevice.current.systemVersion)"
    }
}

/// Loads bundled Orca mascot WebP images from either xtool (`BotMascots/<ID>.webp`)
/// or Xcode synchronized bundle root (`<ID>.webp`).
final class BotMascotImageStore {
    static let shared = BotMascotImageStore()
    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 40
    }

    func image(for mascotID: String) -> UIImage? {
        guard BotAvatar.isValidMascotID(mascotID) else { return nil }
        let key = mascotID as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        let url = Bundle.main.url(forResource: mascotID, withExtension: "webp", subdirectory: "BotMascots")
            ?? Bundle.main.url(forResource: mascotID, withExtension: "webp")
        guard let url,
              let data = try? Data(contentsOf: url),
              let image = UIImage(data: data) else {
            return nil
        }
        cache.setObject(image, forKey: key)
        return image
    }
}

struct BotAvatarView: View {
    let avatar: String
    var colorHex: String? = nil
    var size: CGFloat = 40
    var circular: Bool = false

    private var tileColor: Color {
        let rgb = BotAvatar.rgbComponents(hex: colorHex)
        return Color(red: rgb.r, green: rgb.g, blue: rgb.b)
    }

    private var cornerRadius: CGFloat {
        circular ? size / 2 : size * 0.25
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        Group {
            switch BotAvatar.parse(avatar) {
            case .mascot(let id):
                ZStack {
                    tileColor
                    if let uiImage = BotMascotImageStore.shared.image(for: id) {
                        Image(uiImage: uiImage)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(systemName: "sparkles")
                            .font(.system(size: size * 0.42, weight: .semibold))
                            .foregroundStyle(BotAvatar.isDarkColor(colorHex) ? Color.white : Color(white: 0.2))
                    }
                }
                .overlay(
                    shape.stroke(
                        BotAvatar.isDarkColor(colorHex)
                            ? Color.white.opacity(0.22)
                            : Color.black.opacity(0.06),
                        lineWidth: 0.6
                    )
                )
            case .emoji(let emoji):
                ZStack {
                    Color.black.opacity(0.05)
                    Text(verbatim: emoji)
                        .font(.system(size: size * 0.56))
                }
            case .none:
                ZStack {
                    Color.black.opacity(0.06)
                    Image(systemName: "person.crop.circle")
                        .font(.system(size: size * 0.48))
                        .foregroundStyle(muted)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .accessibilityHidden(true)
    }
}

/// Renders either a custom group avatar, a composite of 2–4 member bots, or a dashed placeholder.
struct BotGroupAvatarView: View {
    let avatar: String?
    let members: [BotIdentity]
    var size: CGFloat = 40

    var body: some View {
        if let avatar, BotAvatar.isValid(avatar) {
            BotAvatarView(avatar: avatar, size: size, circular: true)
        } else if members.count >= 2 {
            compositeAvatar
                .frame(width: size, height: size)
                .clipShape(Circle())
                .overlay(Circle().stroke(Color.black.opacity(0.08), lineWidth: 0.7))
                .accessibilityHidden(true)
        } else {
            ZStack {
                Circle()
                    .fill(Color.white)
                Circle()
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
                    .foregroundStyle(Color.black.opacity(0.26))
                Image(systemName: "person.2")
                    .font(.system(size: size * 0.36, weight: .regular))
                    .foregroundStyle(Color(white: 0.35))
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var compositeAvatar: some View {
        let shown = Array(members.prefix(4))
        let half = size / 2
        if shown.count == 2 {
            HStack(spacing: 1) {
                BotAvatarView(avatar: shown[0].avatar, colorHex: shown[0].avatarColor, size: half, circular: false)
                    .frame(width: half - 0.5, height: size)
                    .clipped()
                BotAvatarView(avatar: shown[1].avatar, colorHex: shown[1].avatarColor, size: half, circular: false)
                    .frame(width: half - 0.5, height: size)
                    .clipped()
            }
            .background(Color.white)
        } else {
            VStack(spacing: 1) {
                HStack(spacing: 1) {
                    BotAvatarView(avatar: shown[0].avatar, colorHex: shown[0].avatarColor, size: half, circular: false)
                        .frame(width: half - 0.5, height: half - 0.5)
                        .clipped()
                    BotAvatarView(avatar: shown[1].avatar, colorHex: shown[1].avatarColor, size: half, circular: false)
                        .frame(width: half - 0.5, height: half - 0.5)
                        .clipped()
                }
                HStack(spacing: 1) {
                    BotAvatarView(avatar: shown[2].avatar, colorHex: shown[2].avatarColor, size: half, circular: false)
                        .frame(width: shown.count == 3 ? size : half - 0.5, height: half - 0.5)
                        .clipped()
                    if shown.count >= 4 {
                        BotAvatarView(avatar: shown[3].avatar, colorHex: shown[3].avatarColor, size: half, circular: false)
                            .frame(width: half - 0.5, height: half - 0.5)
                            .clipped()
                    }
                }
            }
            .background(Color.white)
        }
    }
}

/// Custom avatar selector supporting Orca mascots, tile colors, and legacy/custom emoji.
@MainActor
struct BotAvatarPickerSheet: View {
    @Binding var avatar: String
    @Binding var colorHex: String?
    var allowResetToComposite: Bool = false
    var onResetComposite: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var tab = 0
    @State private var customEmoji = ""

    private let quickEmojis = [
        "🤖", "🧑‍💻", "🦦", "🐳", "🐈", "🦉",
        "🧪", "📚", "🔍", "🚀", "🛠️", "🌱",
        "🧭", "📣", "🔐", "📋", "🏷️", "💬"
    ]
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 4)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    BotAvatarView(avatar: avatar, colorHex: colorHex, size: 84, circular: false)
                        .padding(.top, 8)

                    Picker("头像类型", selection: $tab) {
                        Text("吉祥物").tag(0)
                        Text("表情符号").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)

                    if tab == 0 {
                        mascotGrid
                    } else {
                        emojiGrid
                    }

                    if allowResetToComposite, let onResetComposite {
                        Button {
                            onResetComposite()
                            dismiss()
                        } label: {
                            Text("使用成员组合头像")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 16)
                    }
                }
                .padding(.bottom, 24)
            }
            .background(Color(red: 0.955, green: 0.955, blue: 0.965).ignoresSafeArea())
            .navigationTitle("选择头像")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("随机", systemImage: "shuffle") {
                        avatar = BotAvatar.randomMascot(excluding: avatar)
                        tab = 0
                    }
                    .accessibilityIdentifier("avatar-picker-random")
                }
            }
            .onAppear {
                if case .emoji(let value) = BotAvatar.parse(avatar) {
                    tab = 1
                    customEmoji = value
                } else {
                    tab = 0
                }
            }
        }
        .tint(Color(white: 0.09))
        .preferredColorScheme(.light)
    }

    private var mascotGrid: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                Text("背景色")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(muted)
                    .padding(.horizontal, 4)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(BotAvatar.colorSwatches, id: \.self) { hex in
                            let selected = (colorHex ?? BotAvatar.defaultColorHex).lowercased() == hex
                            let rgb = BotAvatar.rgbComponents(hex: hex)
                            Button {
                                colorHex = hex
                            } label: {
                                Circle()
                                    .fill(Color(red: rgb.r, green: rgb.g, blue: rgb.b))
                                    .frame(width: 30, height: 30)
                                    .overlay(Circle().stroke(Color.black.opacity(0.12), lineWidth: 1))
                                    .overlay(
                                        Circle()
                                            .stroke(Color.primary, lineWidth: selected ? 2.2 : 0)
                                            .padding(-3)
                                    )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("颜色 \(hex)")
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 4)
                }
            }
            .padding(14)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(.horizontal, 16)

            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(BotAvatar.mascotIDs, id: \.self) { id in
                    let value = BotAvatar.mascotValue(id)
                    let selected = avatar == value
                    Button {
                        avatar = value
                    } label: {
                        BotAvatarView(avatar: value, colorHex: colorHex, size: 64, circular: false)
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(Color.primary, lineWidth: selected ? 2.5 : 0)
                                    .padding(-2)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("mascot-option-" + id)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(14)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(.horizontal, 16)
        }
    }

    private var emojiGrid: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text("自定义表情符号")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(muted)
                HStack(spacing: 10) {
                    TextField("输入单个表情，如 🤖", text: $customEmoji)
                        .font(.title2)
                        .padding(.horizontal, 12)
                        .frame(height: 44)
                        .background(Color(red: 0.955, green: 0.955, blue: 0.965), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .onChange(of: customEmoji) { _, newValue in
                            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            if BotAvatar.isValidEmoji(trimmed) {
                                avatar = trimmed
                            }
                        }
                        .accessibilityIdentifier("avatar-picker-emoji-input")
                }
            }
            .padding(14)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(.horizontal, 16)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 6), spacing: 12) {
                ForEach(quickEmojis, id: \.self) { emoji in
                    let selected = avatar == emoji
                    Button {
                        avatar = emoji
                        customEmoji = emoji
                    } label: {
                        Text(emoji)
                            .font(.system(size: 28))
                            .frame(width: 46, height: 46)
                            .background(
                                selected ? Color.black.opacity(0.10) : Color.black.opacity(0.03),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(selected ? Color.primary : Color.clear, lineWidth: 1.8)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("emoji-option-" + emoji)
                }
            }
            .padding(14)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(.horizontal, 16)
        }
    }
}
