import Foundation

/// Mascot avatar identifiers and palette adapted from stablyai/orca (MIT License,
/// commit 235ed560e75b2806086421047dcf685b413a5a39: src/shared/bot-avatar.ts and
/// src/shared/bots/avatars/bot-avatar-color.ts).
/// Legacy single-emoji avatars remain valid and renderable without migration.
enum BotAvatar {
    static let mascotPrefix = "mascot:"

    /// All 20 mascot WebP assets bundled under App/BotMascots/<ID>.webp.
    static let mascotIDs: [String] = [
        "A1", "B1", "D1", "E1", "F1", "G1", "H1", "H2", "I1", "J1",
        "K2", "L2", "M1", "N1", "O1", "P3", "Q1", "R3", "S2", "T1"
    ]

    /// Mascots offered for random shuffle; retired IDs remain valid for existing bots and templates.
    static let retiredMascotIDs: Set<String> = ["S2"]
    static var pickableMascotIDs: [String] {
        mascotIDs.filter { !retiredMascotIDs.contains($0) }
    }

    static let defaultColorHex = "#b3dbf4"

    static let colorSwatches: [String] = [
        "#b3dbf4",
        "#ffffff",
        "#c9b8e8",
        "#f4c4cf",
        "#f8cfa8",
        "#f6e3a1",
        "#c5dfb5",
        "#b5e3d8",
        "#8fa3b8",
        "#3a3f4b",
        "#1f2126"
    ]

    enum Parsed: Equatable, Hashable, Sendable {
        case mascot(String)
        case emoji(String)
    }

    static func isValidMascotID(_ id: String) -> Bool {
        mascotIDs.contains(id)
    }

    static func mascotValue(_ id: String) -> String {
        mascotPrefix + id
    }

    static func isValidEmoji(_ value: String) -> Bool {
        let scalars = value.unicodeScalars
        guard value.count == 1, value.utf8.count <= 128 else { return false }
        return scalars.contains(where: { $0.properties.isEmojiPresentation }) ||
            (scalars.contains(where: { $0.properties.isEmoji }) &&
             scalars.contains(where: { $0.value == 0xFE0F || $0.value == 0x20E3 }))
    }

    static func parse(_ raw: String) -> Parsed? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if value.hasPrefix(mascotPrefix) {
            let id = String(value.dropFirst(mascotPrefix.count))
            return isValidMascotID(id) ? .mascot(id) : nil
        }
        return isValidEmoji(value) ? .emoji(value) : nil
    }

    static func isValid(_ raw: String) -> Bool {
        parse(raw) != nil
    }

    static func normalizedColorHex(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.range(of: "^#[0-9a-f]{6}$", options: .regularExpression) != nil else {
            return nil
        }
        return trimmed
    }

    static func randomMascot(excluding current: String? = nil) -> String {
        let currentID: String?
        if let current, case .mascot(let id) = parse(current) {
            currentID = id
        } else {
            currentID = nil
        }
        let pool = pickableMascotIDs.filter { $0 != currentID }
        let chosen = pool.randomElement() ?? mascotIDs[0]
        return mascotValue(chosen)
    }

    /// Plain-text prefix for Menu/Picker rows where only text is displayed.
    static func plainPrefix(_ raw: String) -> String {
        switch parse(raw) {
        case .emoji(let emoji): return emoji + " "
        case .mascot, .none: return ""
        }
    }

    /// RGB components in 0...1 for rendering a mascot tile color.
    static func rgbComponents(hex: String?) -> (r: Double, g: Double, b: Double) {
        let valid = normalizedColorHex(hex) ?? defaultColorHex
        let digits = valid.dropFirst()
        guard let value = UInt32(digits, radix: 16) else {
            return (0.702, 0.859, 0.957)
        }
        return (
            Double((value >> 16) & 0xFF) / 255.0,
            Double((value >> 8) & 0xFF) / 255.0,
            Double(value & 0xFF) / 255.0
        )
    }

    static func isDarkColor(_ hex: String?) -> Bool {
        let rgb = rgbComponents(hex: hex)
        func linear(_ c: Double) -> Double {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(rgb.r) + 0.7152 * linear(rgb.g) + 0.0722 * linear(rgb.b)
        return luminance < 0.18
    }
}
