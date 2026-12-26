import Foundation

/// A bot has a stable identity even when its name, avatar or model changes.
/// An empty model follows the current connection. Credentials stay in Vault.
struct BotIdentity: Codable, Identifiable, Equatable, Sendable {
    static let purposeLimit = 8 * 1024
    let id: String
    var name: String
    var avatar: String
    var avatarColor: String?
    var purpose: String
    var model: String
    var effort: ReasoningEffort
    var enabled: Bool

    init(name: String, avatar: String = "🤖", purpose: String = "", model: String = "",
         effort: ReasoningEffort = .automatic, enabled: Bool = true, avatarColor: String? = nil) {
        id = Foundation.UUID().uuidString
        self.name = name
        self.avatar = avatar
        self.avatarColor = avatarColor
        self.purpose = purpose
        self.model = model
        self.effort = effort
        self.enabled = enabled
    }

    func validated() throws -> Self {
        guard Foundation.UUID(uuidString:id) != nil else { throw Failure("Bot 标识无效") }
        var result = self
        result.name = name.trimmingCharacters(in:.whitespacesAndNewlines)
        result.avatar = avatar.trimmingCharacters(in:.whitespacesAndNewlines)
        result.purpose = purpose.trimmingCharacters(in:.whitespacesAndNewlines)
        result.model = model.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !result.name.isEmpty, result.name.count <= 48, result.name.utf8.count <= 192,
              result.name.rangeOfCharacter(from:.controlCharacters.union(.newlines)) == nil,
              !result.name.contains("@") else {
            throw Failure("请填写 1 至 48 个字符的名称，避免使用 @、换行或控制字符")
        }
        guard BotAvatar.isValid(result.avatar) else {
            throw Failure("请选择有效的头像图标或表情符号")
        }
        if let rawColor = result.avatarColor?.trimmingCharacters(in: .whitespacesAndNewlines), !rawColor.isEmpty {
            guard let validColor = BotAvatar.normalizedColorHex(rawColor) else {
                throw Failure("头像背景色格式无效")
            }
            result.avatarColor = validColor
        } else {
            result.avatarColor = nil
        }
        guard result.purpose.utf8.count <= Self.purposeLimit,
              result.purpose.rangeOfCharacter(from:.controlCharacters.subtracting(.init(charactersIn:"\r\n\t"))) == nil else {
            throw Failure("职责说明最多 8192 字节，请移除特殊控制字符")
        }
        guard result.model.utf8.count <= 512, !result.model.contains("://"),
              result.model.rangeOfCharacter(from:.controlCharacters.union(.whitespacesAndNewlines)) == nil else {
            throw Failure("请输入有效的模型 ID，留空可跟随当前模型")
        }
        return result
    }

    /// Names in group mentions must be unambiguous even with case and width variations.
    func validated(among bots: [Self]) throws -> Self {
        let value = try validated()
        guard !bots.contains(where:{
            $0.id != value.id && $0.name.compare(value.name,options:[.caseInsensitive,.widthInsensitive]) == .orderedSame
        }) else { throw Failure("已有同名 Bot，请换个名称") }
        return value
    }
}
