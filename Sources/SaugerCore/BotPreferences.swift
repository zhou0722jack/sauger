import Foundation

/// Per-bot user-facing settings stored separately from BotIdentity to keep
/// BotIdentity serialization stable and backwards-compatible.
struct BotPreferences: Codable, Equatable, Sendable {
    enum StaleDays: String, Codable, CaseIterable, Identifiable, Sendable {
        case three = "3"
        case five = "5"
        case seven = "7"
        case fourteen = "14"
        case thirty = "30"
        case never = "never"

        var id: String { rawValue }

        var days: Int? {
            switch self {
            case .three: return 3
            case .five: return 5
            case .seven: return 7
            case .fourteen: return 14
            case .thirty: return 30
            case .never: return nil
            }
        }

        var title: String {
            switch self {
            case .never: return "从不"
            default: return "\(rawValue) 天"
            }
        }

        func isStale(_ item: BotItem, now: Date = Date()) -> Bool {
            guard !item.status.closed, let baseDays = days else { return false }
            let thresholdDays = item.status == .planned ? baseDays * 3 : baseDays
            let elapsed = now.timeIntervalSince(item.modified)
            return elapsed >= TimeInterval(thresholdDays) * 86_400
        }
    }

    enum WhoCanAsk: String, Codable, CaseIterable, Identifiable, Sendable {
        case onlyYou = "only_you"
        case groupBots = "group_bots"
        case allLocalBots = "all_local_bots"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .onlyYou: return "仅你"
            case .groupBots: return "群组内 Bot"
            case .allLocalBots: return "所有本机 Bot"
            }
        }

        var detail: String {
            switch self {
            case .onlyYou: return "只有你可以直接向该 Bot 提问或派发任务。"
            case .groupBots: return "除你之外，同一群组内的其他 Bot 可通过消息与它协作。"
            case .allLocalBots: return "本机所有已启用的 Bot 都可以通过消息向它提问。"
            }
        }
    }

    struct Notifications: Codable, Equatable, Sendable {
        var needsPermission = true
        var taskComplete = true
        var couldNotFinish = true
    }

    var staleDays: StaleDays = .five
    var whoCanAsk: WhoCanAsk = .onlyYou
    var notifications = Notifications()
    var patrolScheduleID: String? = nil
    var lastPatrolAt: Date? = nil

    private static func key(_ botID: String) -> String { "prefs-" + botID }

    static func load(botID: String, store: BotStore = .shared) throws -> Self {
        guard UUID(uuidString: botID) != nil else { throw Failure("无效的 Bot 标识") }
        return try store.load(key(botID), as: Self.self) ?? Self()
    }

    func save(botID: String, store: BotStore = .shared) throws {
        guard UUID(uuidString: botID) != nil else { throw Failure("无效的 Bot 标识") }
        try store.save(self, for: Self.key(botID))
    }

    static func clear(botID: String, store: BotStore = .shared) throws {
        try store.remove(key(botID))
    }
}
