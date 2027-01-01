import Foundation

/// Pane selections never replace the global connection. Remember only profile
/// and conversation IDs, under the configured project's normal journal scope.
struct ComposerRelayHistory {
    let project: String
    let secondary: Bool
    let configured: RelayProfile
    var defaults: UserDefaults = .standard

    private var prefix: String {
        "composer.relay.v1." + (secondary ? "right." : "left.") + project + "\n" + configured.id + "\n"
    }

    func scope(for profile: RelayProfile) -> String {
        ProjectChatCommands.ordinaryScope(folderID: project, endpoint: profile.endpoint, globalModel: profile.model)
    }

    func remember(_ profile: RelayProfile, conversation: String) {
        defaults.set(conversation, forKey: prefix + "chat." + profile.id)
        defaults.set(profile.id, forKey: prefix + "profile." + profile.endpoint)
        if !secondary { defaults.set(profile.id, forKey: prefix + "primary") }
    }

    func clearPrimary() {
        defaults.removeObject(forKey: prefix + "primary")
    }

    func restoredPrimary(profiles: [RelayProfile]) -> RelayProfile? {
        guard !secondary, let id = defaults.string(forKey: prefix + "primary"), id != configured.id else { return nil }
        return profiles.first { $0.id == id }
    }

    func destination(at station: ComposerRelay, model: String, profiles: [RelayProfile]) throws -> RelayProfile {
        if station.id == configured.endpoint { return configured }
        let previous = defaults.string(forKey: prefix + "profile." + station.id)
        let profile = try station.profiles.first { $0.id == previous } ?? station.profile(for: model)
        guard profile.endpoint == station.id, profiles.contains(profile) else {
            throw Failure("中转站配置已变化，请重新选择")
        }
        return profile
    }

    #if canImport(SQLite3)
    /// A right pane never marks a chat active. Only reopen this pane's own
    /// previously visited chat, and never take over a live or interrupted turn.
    func open(_ profile: RelayProfile, journal: Journal, peer: String?,
              running: (String) -> Bool) throws -> ConversationState {
        let target = scope(for: profile)
        if let id = defaults.string(forKey: prefix + "chat." + profile.id),
           id != peer, !running(id), try journal.list(scope: target).contains(where: { $0.id == id }) {
            let state = try journal.inspectDetached(scope: target, id: id)
            let box = try journal.loadOutbox(scope: target, id: id)
            if !state.interrupted, state.recovery == nil, box.active == nil, box.sideQuestion != true {
                return secondary ? state : try journal.restore(scope: target, id: id)
            }
        }
        if secondary {
            let id = try journal.createDetached(scope: target)
            return try journal.inspectDetached(scope: target, id: id)
        }
        return try journal.restore(scope: target, id: journal.create(scope: target))
    }
    #endif
}

extension RelayProfile {
    func requireSavedProfile(in profiles: [RelayProfile]) throws {
        guard profiles.contains(where: { $0.id == id && $0.customPatch == customPatch }) else {
            throw Failure("当前中转站已删除或配置已变化，请重新选择")
        }
    }

    /// Read the current secret by exact normalized endpoint on every new turn.
    /// A deleted or replaced profile must not fall back to the global key.
    func chatConnection(model: String, options: ModelOptions, fast: Bool,
                        profiles: [RelayProfile], key: (URL) throws -> String) throws -> Connection {
        try requireSavedProfile(in: profiles)
        let address = try Connection.resolve(endpoint)
        return try Connection(endpoint, model: model, key: key(address), customPatch: customPatch,
                              options: options, fast: fast)
    }
}

extension Connection {
    func validateChatCredential(currentEndpoint: String, key read: (URL) throws -> String) throws {
        guard endpoint.absoluteString == currentEndpoint, try read(endpoint) == key else {
            throw Failure("中转站或凭据已更换，请重新发送")
        }
    }
}
