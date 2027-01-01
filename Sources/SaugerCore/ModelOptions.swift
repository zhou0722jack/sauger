import Foundation

enum ReasoningEffort: String, CaseIterable, Codable, Identifiable {
    case automatic, none, minimal, low, medium, high, xhigh, max
    var id: String { rawValue }
    var title: String {
        switch self {
        case .automatic: return "模型默认"
        case .none: return "关闭"
        case .minimal: return "极低"
        case .low: return "低"
        case .medium: return "中"
        case .high: return "高"
        case .xhigh: return "极高"
        case .max: return "最高"
        }
    }
}

/// The model profile is shared, but explicit composer choices belong to a single chat.
/// An explicit .automatic must take precedence even over a preset from a Bot.
enum ConversationEffort {
    private static func key(_ id:String) -> String { "chatEffort.v1." + id }

    static func save(_ effort:ReasoningEffort?,chat:String,model:String,defaults:UserDefaults = .standard) {
        let storage = key(chat)
        var choices = defaults.dictionary(forKey:storage) as? [String:String] ?? [:]
        choices[model] = effort?.rawValue
        if choices.isEmpty { defaults.removeObject(forKey:storage) }
        else { defaults.set(choices,forKey:storage) }
    }

    static func remove(chat:String,defaults:UserDefaults = .standard) {
        defaults.removeObject(forKey:key(chat))
    }

    static func explicitChoice(chat: String?, model: String, defaults: UserDefaults = .standard) -> ReasoningEffort? {
        guard let chat, let raw = defaults.dictionary(forKey: key(chat))?[model] as? String else { return nil }
        return ReasoningEffort(rawValue: raw)
    }

    static func resolve(_ options:ModelOptions,chat:String?,model:String,
                        bot:ReasoningEffort?,defaults:UserDefaults = .standard) -> ReasoningEffort {
        let levels = options.choices
        if let selected = explicitChoice(chat: chat, model: model, defaults: defaults) {
            return levels.contains(selected) ? selected : .automatic
        }
        if let bot, bot != .automatic, levels.contains(bot) { return bot }
        return levels.contains(options.effort) ? options.effort : .automatic
    }
}

struct ModelOptions: Codable, Equatable {
    static let valid = 1024...10_000_000
    var effort: ReasoningEffort = .automatic
    var limit = 128_000
    var autoCompact = true
    var threshold = 80
    var reportedLimit: Int?
    var supported: [ReasoningEffort]?

    var choices: [ReasoningEffort] {
        ReasoningEffort.allCases.filter { $0 == .automatic || supported?.contains($0) != false }
    }

    mutating func apply(_ info: ModelInfo) {
        if let size = info.context {
            if limit == (reportedLimit ?? 128_000) { limit = size }
            reportedLimit = size
            limit = min(size,limit)
        }
        supported = info.efforts
        if !choices.contains(effort) { effort = .automatic }
    }

    func validate() throws {
        guard Self.valid.contains(limit), limit <= (reportedLimit ?? Self.valid.upperBound),
              (50...95).contains(threshold), choices.contains(effort) else {
            throw Failure("请检查上下文上限、压缩阈值或模型支持的思考强度")
        }
    }

    static let storagePrefix = "model.v1."

    private static func storageKey(_ endpoint: URL, _ model: String) -> String {
        storagePrefix + endpoint.absoluteString + "\n" + model.trimmingCharacters(in:.whitespacesAndNewlines)
    }

    static func load(_ endpoint: URL, _ model: String, defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey:storageKey(endpoint,model)),
              let value = try? JSONDecoder().decode(Self.self,from:data),
              (try? value.validate()) != nil else { return Self() }
        return value
    }

    /// Chat panes and Bot jobs share the same capabilities for this exact
    /// endpoint. Only a chat can additionally override the saved effort.
    static func forRequest(_ address: URL, model: String, chat: String? = nil, bot: ReasoningEffort?,
                           defaults: UserDefaults = .standard) -> Self {
        var settings = load(address, model, defaults: defaults)
        if let info = ModelCatalog.read(address, defaults: defaults).first(where: { $0.id == model }) {
            settings.apply(info)
        }
        settings.effort = Connection.detect(address.absoluteString) == .anthropic ? .automatic :
            ConversationEffort.resolve(settings, chat: chat, model: model, bot: bot, defaults: defaults)
        return settings
    }

    func save(_ endpoint: URL, _ model: String, defaults: UserDefaults = .standard) throws {
        try validate()
        defaults.set(try JSONEncoder().encode(self),forKey:Self.storageKey(endpoint,model))
    }
}

struct ModelInfo: Identifiable, Equatable, Codable {
    let id: String
    let context: Int?
    let efforts: [ReasoningEffort]?
    // Older cached lists were sorted alphabetically and have no server position.
    var catalogIndex: Int?

    static func page(_ data: Data) throws -> (items:[Self],next:String?) {
        guard data.count <= 8_388_608 else { throw Failure("模型列表响应过大") }
        let response = try JSONSerialization.jsonObject(with:data)
        let dict = response as? Object
        guard let items = (dict?["data"] ?? dict?["models"] ?? response) as? [Any] else {
            throw Failure("无法识别模型列表，请手动填写模型 ID")
        }
        var unique = [String:Self]()
        var order = [String]()
        for item in items {
            let fields = item as? Object ?? [:]
            guard let raw = (fields["id"] ?? fields["model"] ?? item) as? String else { continue }
            let name = raw.trimmingCharacters(in:.whitespacesAndNewlines)
            guard !name.isEmpty, name.count < 512, name.rangeOfCharacter(from:.controlCharacters) == nil else { continue }
            var limit: Int?
            for key in ["context_length","context_window","max_context_length","max_context_tokens","max_model_len","max_input_tokens"] {
                if let val = fields[key], let size = Int(String(describing:val)), ModelOptions.valid.contains(size) {
                    limit = size
                    break
                }
            }
            let values = (fields["supported_reasoning_efforts"] ?? fields["reasoning_efforts"]) as? [Any]
            let efforts = values?.compactMap { option -> ReasoningEffort? in
                guard let raw = (option as? String) ?? (option as? Object)?["effort"] as? String else { return nil }
                return ReasoningEffort(rawValue:raw.lowercased())
            }
            if unique[name] == nil { order.append(name) }
            unique[name] = Self(id:name,context:limit ?? unique[name]?.context,efforts:efforts ?? unique[name]?.efforts)
        }
        guard !unique.isEmpty else { throw Failure("服务未列出可用模型。仍可手动填写模型 ID。") }
        if dict?["has_more"] as? Bool == true {
            guard let cursor = dict?["last_id"] as? String, !cursor.isEmpty, cursor.count < 512 else {
                throw Failure("模型列表缺少下一页标记")
            }
            return (order.compactMap { unique[$0] },cursor)
        }
        return (order.compactMap { unique[$0] },nil)
    }
}

/// Remember only the public model metadata for the exact normalized API URL.
enum ModelCatalog {
    static func inRelayOrder(_ items: [ModelInfo]) -> [ModelInfo] {
        items.sorted { ($0.catalogIndex ?? .max) < ($1.catalogIndex ?? .max) }
    }

    static let storagePrefix = "sauger.models.v1."
    private static func key(_ endpoint: URL) -> String { storagePrefix + endpoint.absoluteString }

    static func read(_ endpoint: URL, defaults: UserDefaults = .standard) -> [ModelInfo] {
        guard let data = defaults.data(forKey:key(endpoint)) else { return [] }
        return (try? JSONDecoder().decode([ModelInfo].self,from:data)) ?? []
    }

    static func save(_ items: [ModelInfo], for endpoint: URL, defaults: UserDefaults = .standard) throws {
        guard !items.isEmpty else { return }
        defaults.set(try JSONEncoder().encode(items),forKey:key(endpoint))
    }

    static func clear(_ endpoint: URL, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey:key(endpoint))
    }

    static func choices(_ items: [ModelInfo], current: String, saved: [String]) -> [ModelInfo] {
        var result = items
        var names = Set(items.map(\.id))
        for name in [current] + saved where !name.isEmpty && names.insert(name).inserted {
            result.append(ModelInfo(id:name,context:nil,efforts:nil))
        }
        return result
    }
}
