import Foundation

/// Only non-secret metadata belongs here. Keychain accounts use the exact
/// normalized Responses endpoint; context budgets use that endpoint plus model.
struct RelayProfile: Identifiable, Codable, Equatable {
    let endpoint: String
    let model: String
    let customPatch: Bool
    let label: String

    var id: String { endpoint + "\n" + model }

    init(endpoint: String, model: String, customPatch: Bool, label: String = "") throws {
        self.endpoint = try Connection.resolve(endpoint).absoluteString
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        self.customPatch = customPatch
        guard !self.model.isEmpty, self.model.rangeOfCharacter(from: .controlCharacters) == nil,
              self.label.rangeOfCharacter(from: .controlCharacters) == nil, self.label.count <= 80 else {
            throw Failure("请检查模型 ID 与显示名称，名称最多 80 个字符")
        }
    }

    func connection(key: (URL) throws -> String, defaults: UserDefaults = .standard) throws -> Connection {
        let address = try Connection.resolve(endpoint)
        let secret = try key(address)
        guard !secret.isEmpty else { throw Failure("此地址还没有密钥，请点右侧菜单，编辑连接并填写 API Key") }
        return try Connection(endpoint, model: model, key: secret, customPatch: customPatch,
                              options: .load(address, model, defaults: defaults))
    }
}

enum RelayProfiles {
    static let storageKey = "relay.profiles.v1"

    static func list(defaults: UserDefaults = .standard) throws -> [RelayProfile] {
        guard let raw = defaults.object(forKey: storageKey) else { return [] }
        guard let data = raw as? Data else { throw Failure("中转站列表格式无效") }
        let values = try JSONDecoder().decode([RelayProfile].self, from: data)
        try validate(values)
        return values
    }

    static func validate(_ values: [RelayProfile]) throws {
        var seen = Set<String>()
        for item in values {
            let checked = try RelayProfile(endpoint: item.endpoint, model: item.model,
                                           customPatch: item.customPatch, label: item.label)
            guard item == checked, seen.insert(checked.id).inserted else {
                throw Failure("中转站列表存在无效或重复的配置")
            }
        }
    }

    /// Used both when migrating the previous single connection and when
    /// changing models from Settings. Model options continue to live separately.
    static func remember(endpoint: String, model: String, customPatch: Bool,
                         label: String? = nil, defaults: UserDefaults = .standard) throws {
        guard !endpoint.isEmpty, !model.isEmpty else { return }
        var profiles = try list(defaults: defaults)
        try remember(endpoint: endpoint, model: model, customPatch: customPatch, label: label, in: &profiles)
        defaults.set(try JSONEncoder().encode(profiles), forKey: storageKey)
    }

    static func remember(endpoint: String, model: String, customPatch: Bool,
                         label: String?, in profiles: inout [RelayProfile]) throws {
        let item = try RelayProfile(endpoint: endpoint, model: model, customPatch: customPatch, label: label ?? "")
        if let index = profiles.firstIndex(where: { $0.id == item.id }) {
            let previous = profiles.remove(at: index)
            profiles.insert(try RelayProfile(endpoint: item.endpoint, model: item.model,
                                             customPatch: customPatch, label: label ?? previous.label), at: 0)
        } else {
            profiles.insert(item, at: 0)
        }
    }

    static func remove(_ item: RelayProfile, defaults: UserDefaults = .standard,
                       removeSecret: (URL) throws -> Void) throws {
        var profiles = try list(defaults: defaults)
        guard let i = profiles.firstIndex(of: item) else { throw Failure("列表已更新，请重新选择") }
        profiles.remove(at: i)
        let data = try JSONEncoder().encode(profiles)
        if !profiles.contains(where: { $0.endpoint == item.endpoint }) {
            try removeSecret(Connection.resolve(item.endpoint))
        }
        defaults.set(data, forKey: storageKey)
    }
}
