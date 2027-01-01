import Foundation

/// Only Apple Keychain (or an isolated in-memory test double) receives these bytes.
/// No network, files, analytics or defaults in the backend.
protocol RelayKeychain {
    func read(sync: Bool) throws -> Data?
    func write(_ data: Data, sync: Bool) throws
    func legacyItems() throws -> [String: String]
    func removeLegacy(_ endpoint: String) throws
}

enum RelayVaultError: LocalizedError, Equatable {
    case locked, unavailable, denied, invalid, verification, changed, missing

    var errorDescription: String? {
        switch self {
        case .locked: return "钥匙串受锁定或交互限制，请解锁设备后重试。"
        case .unavailable: return "钥匙串暂未就绪，请稍后重试。"
        case .denied: return "钥匙串访问受限，请检查签名、权限和访问组。"
        case .invalid: return "中转站记录损坏或版本不兼容，已停止自动迁移。"
        case .verification: return "钥匙串写入回读核验失败，请重新读取。"
        case .changed: return "中转站记录已变化，请重新读取后再编辑。"
        case .missing: return "当前访问组无可读记录。重签或更换访问组后可能无法读取原记录。"
        }
    }
}

/// Only this non-secret projection leaves the vault. In particular an old URL
/// account with no saved model must never become a usable default by guessing.
struct RelayVaultStatus: Equatable {
    var active: RelayProfile?
    var unassigned: [String] = []
    var sync = false
    var message = ""
    var revision = ""

    // An unverified cold start and a verified empty access group both have
    // an empty revision. Compare the live identity as well as the revision.
    func requiresApplication(previous: Self, endpoint: String, model: String, customPatch: Bool) -> Bool {
        revision != previous.revision || endpoint != (active?.endpoint ?? "") ||
            model != (active?.model ?? "") || customPatch != (active?.customPatch ?? false)
    }
}

private struct RelayArchive: Codable, Equatable {
    var version = 1
    var modified: Int64 = 0
    var revision = ""
    var profiles = [RelayProfile]()
    var activeID: String?
    var credentials = [String: String]()
    var options = [String: ModelOptions]()
    // Local consent never travels to another device.
    var sync = false
    // Clearing only this device must never publish an empty cloud snapshot.
    var localClear = false

    var active: RelayProfile? { profiles.first { $0.id == activeID } }
    var empty: Bool { profiles.isEmpty && credentials.isEmpty && options.isEmpty }

    mutating func advance(after other: Self? = nil) {
        let now = Int64(Date().timeIntervalSince1970 * 1_000_000)
        modified = max(now, modified + 1, (other?.modified ?? 0) + 1)
        revision = UUID().uuidString
    }

    func newer(than other: Self) -> Bool {
        (modified, revision) > (other.modified, other.revision)
    }

    func validate() throws {
        guard version == 1, (0..<Int64.max).contains(modified),
              modified == 0 ? revision.isEmpty && empty : UUID(uuidString: revision) != nil,
              !localClear || empty,
              activeID == nil || active != nil else { throw RelayVaultError.invalid }
        try RelayProfiles.validate(profiles)
        for (endpoint, key) in credentials {
            guard try Connection.resolve(endpoint).absoluteString == endpoint, !key.isEmpty,
                  key.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
            else { throw RelayVaultError.invalid }
        }
        for (id, options) in options {
            let parts = id.components(separatedBy: "\n")
            guard parts.count == 2,
                  try RelayProfile(endpoint: parts[0], model: parts[1], customPatch: false).id == id
            else { throw RelayVaultError.invalid }
            try options.validate()
        }
    }

    static func migrate(_ defaults: UserDefaults, legacy: [String: String]) throws -> Self {
        var archive = Self()
        archive.credentials = legacy
        archive.profiles = try RelayProfiles.list(defaults: defaults)
        let endpoint = defaults.string(forKey: "endpoint") ?? ""
        let model = defaults.string(forKey: "model") ?? ""
        if !endpoint.isEmpty && !model.isEmpty {
            let saved = archive.profiles.first { $0.endpoint == endpoint && $0.model == model }
            let custom = defaults.object(forKey: "custom") as? Bool ?? saved?.customPatch ?? false
            try RelayProfiles.remember(endpoint: endpoint, model: model, customPatch: custom,
                                       label: nil, in: &archive.profiles)
            archive.activeID = archive.profiles.first?.id
        }
        // A composer or Bot may have options for a model outside the saved list.
        for (key, raw) in defaults.dictionaryRepresentation() where key.hasPrefix(ModelOptions.storagePrefix) {
            let id = String(key.dropFirst(ModelOptions.storagePrefix.count))
            guard let data = raw as? Data else { throw RelayVaultError.invalid }
            archive.options[id] = try JSONDecoder().decode(ModelOptions.self, from: data)
        }
        if !archive.empty { archive.advance() }
        try archive.validate()
        return archive
    }

    /// Compatibility mirror for existing public metadata readers. Never encode
    /// the archive itself here. A prior deletion wins over any stale mirror.
    func project(into defaults: UserDefaults) throws {
        let encoder = JSONEncoder()
        let rows = try encoder.encode(profiles)
        let settings = try options.mapValues { try encoder.encode($0) }
        for key in defaults.dictionaryRepresentation().keys {
            if key.hasPrefix(ModelOptions.storagePrefix),
               settings[String(key.dropFirst(ModelOptions.storagePrefix.count))] == nil {
                defaults.removeObject(forKey: key)
            }
            if key.hasPrefix(ModelCatalog.storagePrefix),
               credentials[String(key.dropFirst(ModelCatalog.storagePrefix.count))] == nil {
                defaults.removeObject(forKey: key)
            }
            if empty && key.hasPrefix("composer.relay.v1.") { defaults.removeObject(forKey: key) }
        }
        for (id, data) in settings { defaults.set(data, forKey: ModelOptions.storagePrefix + id) }
        if profiles.isEmpty { defaults.removeObject(forKey: RelayProfiles.storageKey) }
        else { defaults.set(rows, forKey: RelayProfiles.storageKey) }
        defaults.set(active?.endpoint, forKey: "endpoint")
        defaults.set(active?.model, forKey: "model")
        defaults.set(active?.customPatch, forKey: "custom")
    }
}

/// Serialized by the application's main-actor Vault. Each local mutation is a
/// single Keychain update. Always re-read on use, including after device lock.
/// An empty, dated archive is a deletion marker, distinct from a missing item.
final class RelayVaultStore {
    private let keychain: RelayKeychain
    private let defaults: UserDefaults
    private let migratedKey = "relay.vault.migrated.v1"
    private(set) var status = RelayVaultStatus()
    private var unavailable: RelayVaultError? = .unavailable

    init(keychain: RelayKeychain, defaults: UserDefaults) {
        self.keychain = keychain
        self.defaults = defaults
    }

    private func load(sync: Bool) throws -> RelayArchive? {
        guard let data = try keychain.read(sync: sync) else { return nil }
        do {
            let record = try PropertyListDecoder().decode(RelayArchive.self, from: data)
            try record.validate()
            guard !sync || (!record.sync && !record.localClear) else { throw RelayVaultError.invalid }
            return record
        } catch { throw RelayVaultError.invalid }
    }

    private func write(_ archive: RelayArchive, sync: Bool, replacing previous: RelayArchive? = nil) throws {
        var record = archive
        if sync { record.sync = false }
        try record.validate()
        let data = try PropertyListEncoder().encode(record)
        try keychain.write(data, sync: sync)
        // A replacement can commit even if the subsequent read is interrupted
        // by locking. Drop only capabilities learned under the old credential,
        // before any pane can rebuild options. Never persist key fingerprints.
        if !sync, let previous {
            let endpoints = Set(previous.credentials.keys).union(record.credentials.keys)
            for endpoint in endpoints where previous.credentials[endpoint] != record.credentials[endpoint] {
                defaults.removeObject(forKey: ModelCatalog.storagePrefix + endpoint)
            }
        }
        guard try keychain.read(sync: sync) == data else { throw RelayVaultError.verification }
    }

    private func current() throws -> RelayArchive {
        if let unavailable { throw unavailable }
        let local = try load(sync: false) ?? RelayArchive()
        guard local.revision == status.revision, local.sync == status.sync else { throw RelayVaultError.changed }
        return local
    }

    func read(_ url: URL) throws -> String {
        try current().credentials[url.absoluteString] ?? ""
    }

    private func publish(_ local: RelayArchive, warning: String = "") throws {
        if !local.revision.isEmpty || local.sync {
            try local.project(into: defaults)
            defaults.set(true, forKey: migratedKey)
        }
        let known = Set(local.profiles.map(\.endpoint))
        let remaining = local.credentials.keys.filter { !known.contains($0) }.sorted()
        let message: String
        if !warning.isEmpty { message = warning }
        else if local.empty && local.modified > 0 { message = "中转站配置已清除。" }
        else if local.empty { message = RelayVaultError.missing.localizedDescription }
        else if !remaining.isEmpty { message = "已找回旧版端点和密钥，请补选模型。" }
        else if known.contains(where: { local.credentials[$0] == nil }) { message = "部分接口缺少密钥，请在对应连接中补填。" }
        else if local.active == nil { message = "未保存默认连接，请在中转站管理中选择。" }
        else { message = "已核验本机钥匙串中的中转站配置。" }
        status = .init(active: local.active, unassigned: remaining, sync: local.sync,
                       message: message, revision: local.revision)
        unavailable = nil
    }

    func restore() throws {
        do { try restoreVerified() }
        catch {
            unavailable = error as? RelayVaultError ?? .unavailable
            throw error
        }
    }

    private func restoreVerified() throws {
        var local: RelayArchive
        if let record = try load(sync: false) {
            local = record
        } else {
            // A changed signing group may simply report "not found". Never
            // rebuild a migrated archive from a potentially stale mirror.
            if defaults.bool(forKey: migratedKey) {
                // Only a successful "not found" reaches this branch. Keep the
                // migration marker and history, but retire the old selection.
                for key in ["endpoint", "model", "custom"] { defaults.removeObject(forKey: key) }
                for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(ModelCatalog.storagePrefix) {
                    defaults.removeObject(forKey: key)
                }
                return try publish(RelayArchive())
            }
            let legacy = try keychain.legacyItems()
            do { local = try RelayArchive.migrate(defaults, legacy: legacy) }
            catch { throw RelayVaultError.invalid }
            if !local.empty { try write(local, sync: false) }
        }
        // Retry interrupted cleanup only after a validated local read. An
        // unrelated, changed or unreadable old item is never silently deleted.
        if !defaults.bool(forKey: migratedKey), !local.empty {
            for (endpoint, key) in try keychain.legacyItems() {
                guard local.credentials[endpoint] == key else { throw RelayVaultError.changed }
                try keychain.removeLegacy(endpoint)
            }
        }
        if local.sync { try reconcile(local) }
        else { try publish(local) }
    }

    /// Both sides are complete snapshots. Never combine one snapshot's key
    /// with the other one's address, options or active selection.
    private func reconcile(_ local: RelayArchive, afterEdit: Bool = false) throws {
        let remote: RelayArchive?
        do { remote = try load(sync: true) }
        catch { return try publish(local, warning: "仅使用本机。同步读取失败，" + error.localizedDescription) }
        if var incoming = remote, incoming.newer(than: local) {
            // A concurrent arrival between preflight and local commit must not
            // change the live Session underneath an in-progress UI operation.
            if afterEdit { return try publish(local, warning: RelayVaultError.changed.localizedDescription) }
            incoming.sync = true
            try write(incoming, sync: false, replacing: local)
            try publish(incoming)
        } else {
            if !local.localClear, !local.revision.isEmpty, remote?.revision != local.revision {
                do { try write(local, sync: true) }
                catch { return try publish(local, warning: "本机已保存，同步待重试。" + error.localizedDescription) }
            }
            try publish(local)
        }
    }

    private func edit(_ change: (inout RelayArchive) throws -> Void) throws {
        var local = try current()
        if local.sync, let remote = try load(sync: true), remote.newer(than: local) {
            throw RelayVaultError.changed
        }
        let previous = local
        try change(&local)
        guard previous != local else { return }
        local.localClear = false
        local.advance()
        try write(local, sync: false, replacing: previous)
        if local.sync { try reconcile(local, afterEdit: true) }
        else { try publish(local) }
    }

    func save(_ connection: Connection, label: String? = nil) throws {
        try edit { record in
            let endpoint = connection.endpoint.absoluteString
            try RelayProfiles.remember(endpoint: endpoint, model: connection.model,
                                       customPatch: connection.customPatch, label: label, in: &record.profiles)
            let id = record.profiles[0].id
            record.activeID = id
            record.credentials[endpoint] = connection.key
            record.options[id] = connection.options
        }
    }

    func saveOptions(_ options: ModelOptions, for address: URL, model: String) throws {
        try edit { record in
            let profile = try RelayProfile(endpoint: address.absoluteString, model: model, customPatch: false)
            guard record.credentials[profile.endpoint] != nil else { throw RelayVaultError.missing }
            record.options[profile.id] = options
        }
    }

    func removeKey(_ address: URL) throws {
        try edit { $0.credentials.removeValue(forKey: address.absoluteString) }
    }

    func remove(_ profile: RelayProfile) throws {
        try edit { record in
            guard let index = record.profiles.firstIndex(of: profile) else { throw RelayVaultError.changed }
            record.profiles.remove(at: index)
            record.options.removeValue(forKey: profile.id)
            if record.activeID == profile.id { record.activeID = nil }
            if !record.profiles.contains(where: { $0.endpoint == profile.endpoint }) {
                record.credentials.removeValue(forKey: profile.endpoint)
                record.options = record.options.filter { !$0.key.hasPrefix(profile.endpoint + "\n") }
            }
        }
    }

    func setSync(_ enabled: Bool) throws {
        var local = try current()
        guard local.sync != enabled else { return }
        local.sync = enabled
        try write(local, sync: false)
        if enabled { try reconcile(local) }
        else { try publish(local) }
    }

    func clearLocal() throws {
        let prior = try current()
        var cleared = RelayArchive()
        cleared.localClear = true
        cleared.advance(after: prior)
        try write(cleared, sync: false, replacing: prior)
        try publish(cleared)
    }

    func clearSync() throws {
        let remote = try load(sync: true)
        var local = try current()
        if local.sync {
            local.sync = false
            try write(local, sync: false)
            try publish(local)
        }
        var cleared = RelayArchive()
        cleared.modified = local.modified
        cleared.advance(after: remote)
        try write(cleared, sync: true)
    }
}
