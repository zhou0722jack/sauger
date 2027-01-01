import Foundation

/// A station is a normalized API endpoint. Multiple saved models can share it.
struct ComposerRelay: Identifiable {
    let id: String
    let profiles: [RelayProfile]
    let colorIndex: Int

    static func stations(current: String, profiles: [RelayProfile]) -> [Self] {
        let grouped = Dictionary(grouping: profiles, by: \.endpoint)
        let endpoints = Set(grouped.keys).union([current]).filter { !$0.isEmpty }.sorted()
        return endpoints.enumerated().map { index, endpoint in
            Self(id: endpoint, profiles: grouped[endpoint] ?? [], colorIndex: index)
        }
    }

    func firstModel(in catalog: [ModelInfo]) -> String {
        // A legacy sorted cache cannot identify the original first result.
        // Until refresh, use a stable manual fallback independent of recency.
        if let first = catalog.first, first.catalogIndex == 0 { return first.id }
        return profiles.map(\.model).min() ?? catalog.first?.id ?? ""
    }

    func choices(catalog: [ModelInfo], current: String, defaultModel: String = "", query: String) -> [ModelInfo] {
        let models = ModelCatalog.choices(catalog, current: current, saved: profiles.map(\.model) + [defaultModel])
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? models : models.filter { $0.id.localizedCaseInsensitiveContains(term) }
    }

    // Reuse the station's saved profile for its journal scope, even for a model
    // only listed by /models. The model itself is then a chat override.
    func profile(for model: String) throws -> RelayProfile {
        guard let profile = profiles.first(where: { $0.model == model }) ?? profiles.first,
              profile.endpoint == id else { throw Failure("中转站配置已变化，请重新选择") }
        return profile
    }
}

/// Widths are measured per chat pane, including on a phone in dual-chat mode.
struct ComposerLayout {
    let inset: CGFloat
    let separateModels: Bool
    let separateActions: Bool

    init(width: CGFloat, busy: Bool) {
        inset = width < 200 ? 4 : width < 375 ? 8 : 15
        let available = width - 2 * inset - 8
        // Attachment, microphone and send need 44pt targets. Leave space for
        // a queue label and, while running, stop and steer.
        let controls: CGFloat = 44 + 44 + 50 + (busy ? 88 : 0)
        separateModels = available < controls + 146
        separateActions = busy && available < controls
    }
}
