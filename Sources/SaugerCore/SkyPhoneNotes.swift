import Foundation

/// All windows share one permission request and one revision. A late grant
/// cannot undo a more recent opt-out in a different window.
@MainActor final class SkyNoticeSettings {
    static let shared = SkyNoticeSettings()
    private let defaults: UserDefaults
    private var request: UUID?
    private(set) var revision = UUID()
    private struct Listener {
        weak var owner: AnyObject?
        let update: () -> Void
    }
    private var listeners = [Listener]()

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    var previews: Bool { defaults.bool(forKey:"skyphone.previews") }
    var banners: Bool { defaults.bool(forKey:"skyphone.banners") }

    func observe<Owner: AnyObject>(_ owner: Owner, update: @escaping (Owner) -> Void) {
        listeners.removeAll { $0.owner == nil || $0.owner === owner }
        listeners.append(Listener(owner:owner) { [weak owner] in
            if let owner { update(owner) }
        })
    }

    private func publish() {
        revision = UUID()
        listeners.removeAll { $0.owner == nil }
        for listener in listeners { listener.update() }
    }

    func setPreviews(_ enabled: Bool) {
        defaults.set(enabled,forKey:"skyphone.previews")
        publish()
    }

    func changeBanners(_ enabled: Bool) -> UUID? {
        request = enabled ? UUID() : nil
        defaults.set(false,forKey:"skyphone.banners")
        publish()
        return request
    }

    func resolve(_ id: UUID, granted: Bool) -> Bool {
        guard request == id else { return false }
        request = nil
        defaults.set(granted,forKey:"skyphone.banners")
        publish()
        return true
    }
}

/// Ephemeral, never serialized. A tool response and the model's subsequent
/// spoken reply are one turn. Neither the original text nor tool arguments
/// should appear on a locked device. Audio has no verified input transcript.
struct SkyRealtimeTurn {
    private(set) var input: String?
    private(set) var tool: String?
    private(set) var failure: SkyIssue?
    private(set) var inProgress = false

    mutating func begin(input: String? = nil) {
        self = Self()
        self.input = input
        inProgress = true
    }

    mutating func control(_ value: String) { tool = value }
    mutating func failed(_ error: SkyIssue) { failure = error }
    mutating func clear() { self = Self() }
    var allowPreview: Bool { !inProgress || (input != nil && tool == nil && failure == nil) }
    var finalMessage: String { failure?.localizedDescription ?? "已收到回复" }

    func redacted(_ text: String, key: String?, direct: String?) -> String {
        var safe = text
        let values = [key, direct, input, tool].compactMap { $0 }.filter { !$0.isEmpty }
        for value in values.sorted(by:{ $0.count > $1.count }) {
            safe = safe.replacingOccurrences(of:value, with:"［已隐藏］",options:[.caseInsensitive,.widthInsensitive])
        }
        return safe
    }
}

/// Only completed model output reaches this policy. No input, frame, key,
/// transcript fragment or diagnostic payload belongs in an external alert.
struct SkyNote: Equatable {
    enum Kind: String { case progress, reply, help, done }
    let kind: Kind
    let text: String

    init(_ raw: String) {
        let clean = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        if let tag = [Kind.help,.done,.progress].first(where:{ clean.lowercased().hasPrefix("[\($0.rawValue)]") }) {
            kind = tag
            text = String(clean.dropFirst(tag.rawValue.count + 2)).trimmingCharacters(in:.whitespacesAndNewlines)
        } else {
            kind = clean.hasSuffix("?") || clean.hasSuffix("？") ? .help : .reply
            text = clean
        }
    }
    var title: String {
        switch kind {
        case .help: return "需要你协助"
        case .reply: return "有新回复"
        case .done: return "已完成"
        case .progress: return "进行中"
        }
    }
    func banner(background: Bool, enabled: Bool, authorized: Bool) -> Bool {
        background && enabled && authorized && (kind == .reply || kind == .help)
    }
    func preview(enabled: Bool, input: String?, key: String?) -> String? {
        guard enabled, kind != .progress, !text.isEmpty else { return nil }
        let normalized = text.split(whereSeparator:\.isWhitespace).joined(separator:" ")
        for value in [input,key].compactMap({$0}) where !value.isEmpty {
            let forbidden = value.split(whereSeparator:\.isWhitespace).joined(separator:" ")
            if !forbidden.isEmpty && normalized.localizedCaseInsensitiveContains(forbidden) { return nil }
        }
        guard normalized.range(of:#"(?i)(https?://|bearer\s|sk-[a-z0-9]|api.?key|password|token|secret|验证码|密钥|密码|base64|[0-9]{5,}|[a-z0-9_+/=-]{24,})"#,options:.regularExpression) == nil else { return nil }
        var result = ""
        for character in normalized {
            if result.utf8.count + character.utf8.count > 156 { return result.isEmpty ? nil : result + "…" }
            if character.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) { result.append(character) }
        }
        return result.isEmpty ? nil : result
    }
}

struct SkyReplyRoute: Equatable {
    let lease: UUID
    let reply: UUID
    var url: URL? { URL(string:"sauger-phone://reply/\(lease.uuidString)/\(reply.uuidString)") }
    init(lease: UUID, reply: UUID) { self.lease = lease; self.reply = reply }
    init?(_ url: URL) {
        guard url.scheme == "sauger-phone", url.host == "reply", url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, url.port == nil, url.pathComponents.count == 3,
              let lease = UUID(uuidString:url.pathComponents[1]), let reply = UUID(uuidString:url.pathComponents[2])
        else { return nil }
        self.init(lease:lease,reply:reply)
    }
    func accepts(_ active: UUID, replies: [SkyReply]) -> Bool {
        lease == active && replies.contains(where:{ $0.id == reply })
    }
}

/// Server fragments are scoped to one response. Partial output is never shown
/// externally. A complete message wins over the buffered transcript.
struct SkyReplyFragments {
    private var text = ""
    private var seen = Set<String>()
    mutating func append(_ fragment: String, event: String) throws {
        guard !event.isEmpty, seen.insert(event).inserted else { return }
        guard seen.count <= 8192, text.utf8.count + fragment.utf8.count <= 65536 else { throw SkyIssue.limit }
        text += fragment
    }
    mutating func finish(_ final: String) -> String {
        defer { self = Self() }
        return String((final.isEmpty ? text : final).prefix(8192))
    }
}
