import Foundation

extension Notification.Name {
    static let botWakeChanged = Notification.Name("Sauger.BotWake.changed")
}

/// Single-process durable event queue. A producer can retry the same key after
/// a crash. A consumer must persist a claim before it starts any external work.
struct BotWake: Sendable {
    enum Status: String, Codable, Sendable {
        case pending, running, succeeded, failed, interrupted, cancelled

        var title: String {
            switch self {
            case .pending: return "待处理"
            case .running: return "执行中"
            case .succeeded: return "已完成"
            case .failed: return "失败"
            case .interrupted: return "待核对"
            case .cancelled: return "已取消"
            }
        }
    }

    struct Event: Codable, Identifiable, Equatable, Sendable {
        let id: String
        let botID: String
        let key: String
        let kind: String
        let prompt: String
        let created: Date
        fileprivate(set) var project: String?
        fileprivate(set) var endpoint: String?
        fileprivate(set) var dueAt: Date
        fileprivate(set) var status: Status = .pending
        fileprivate(set) var result: String?
        fileprivate(set) var started: Date?
        fileprivate(set) var finished: Date?
        fileprivate(set) var attempt = 0
        fileprivate var process: String?
        fileprivate var claimID: String?

        func matches(project: String?, endpoint: String?) -> Bool {
            (self.project == nil || self.project == project) &&
            (self.endpoint == nil || self.endpoint == endpoint)
        }
    }

    private struct Route: Codable, Equatable {
        let project: String
        let endpoint: String
    }

    private struct Receipt: Codable, Equatable {
        let id: String
        let status: Status
    }

    private struct Ledger: Codable, Equatable {
        var routes = [String:Route]()
        var events = [Event]()
        // Clearing visible history never makes a completed key runnable again.
        var retired = [String:[String:Receipt]]()
    }

    private static let launch = Foundation.UUID().uuidString
    private static let storage = "wake-v1"
    private let store: BotStore
    private let process: String

    init(store: BotStore = .shared, process: String? = nil) {
        self.store = store
        self.process = process ?? Self.launch
    }

    private func read() throws -> Ledger {
        try store.load(Self.storage,as:Ledger.self) ?? Ledger()
    }

    private func change<T>(_ botID: String?, _ work: (inout Ledger) throws -> T) throws -> T {
        var changed = false
        let value = try store.transaction {
            let before = try read()
            var state = before
            let result = try work(&state)
            if before != state {
                try store.save(state,for:Self.storage)
                changed = true
            }
            return result
        }
        if changed {
            // Never include prompts, authorization data, or outputs in notices.
            NotificationCenter.default.post(name:.botWakeChanged,object:botID)
        }
        return value
    }

    private static func valid(_ value: String, _ limit: Int) -> Bool {
        value.utf8.count <= limit && !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty &&
        value.rangeOfCharacter(from:.controlCharacters) == nil
    }

    private static func validate(project: String?, endpoint: String?) throws {
        if let project {
            guard valid(project,512), !project.contains("/"), !project.contains("\\"),
                  project != ".", project != ".." else { throw Failure("唤醒项目名称无效") }
        }
        if let endpoint {
            guard valid(endpoint,2048), let url = URLComponents(string:endpoint),
                  url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
            else { throw Failure("唤醒目标必须是无凭据的 HTTPS 接口") }
        }
    }

    @discardableResult
    func enqueue(botID: String, key: String, kind: String, prompt: String, at: Date = Date(),
                 project: String? = nil, endpoint: String? = nil) throws -> Event {
        guard Self.valid(botID,128), Self.valid(key,256), Self.valid(kind,64),
              !prompt.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, !prompt.contains("\0"),
              prompt.utf8.count <= 16 * 1024, at.timeIntervalSinceReferenceDate.isFinite
        else { throw Failure("请检查事件编号、类型和任务内容，正文上限 16 KiB") }
        try Self.validate(project:project,endpoint:endpoint)
        return try change(botID) { state in
            if let existing = state.events.first(where:{ $0.botID == botID && $0.key == key }) {
                return existing
            }
            if let receipt = state.retired[botID]?[key] {
                // Producers still get an acknowledgement without resurrecting the event.
                return Event(id:receipt.id,botID:botID,key:key,kind:kind,prompt:"",created:at,
                             project:project,endpoint:endpoint,dueAt:at,status:receipt.status)
            }
            guard state.events.count < 1024 else { throw Failure("事件已达 1024 条，请清理已结束的记录") }
            let event = Event(id:Foundation.UUID().uuidString,botID:botID,key:key,kind:kind,
                              prompt:prompt,created:Date(),project:project,endpoint:endpoint,dueAt:at)
            state.events.append(event)
            return event
        }
    }

    func list(botID: String) throws -> [Event] {
        try read().events.reversed().filter { $0.botID == botID }
    }

    func automatic(botID: String) throws -> Bool { try read().routes[botID] != nil }
    func automatic(botID: String, project: String?, endpoint: String?) throws -> Bool {
        guard let route = try read().routes[botID] else { return false }
        return route.project == project && route.endpoint == endpoint
    }

    func setAutomatic(_ enabled: Bool, botID: String, project: String? = nil, endpoint: String? = nil) throws {
        try change(botID) { state in
            guard enabled else { state.routes[botID] = nil; return }
            guard let project, let endpoint, Self.valid(botID,128) else {
                throw Failure("请先选择项目并配置中转站")
            }
            try Self.validate(project:project,endpoint:endpoint)
            state.routes[botID] = Route(project:project,endpoint:endpoint)
        }
    }

    func claim(botID: String, project: String?, endpoint: String?, now: Date = Date()) throws -> Event? {
        try take(id:nil,attempt:nil,botID:botID,project:project,endpoint:endpoint,now:now)
    }

    func claim(_ event: Event, project: String?, endpoint: String?, now: Date = Date()) throws -> Event? {
        guard event.status == .pending else { return nil }
        return try take(id:event.id,attempt:event.attempt,botID:event.botID,project:project,endpoint:endpoint,now:now)
    }

    func claim(id: String, botID: String, project: String?, endpoint: String?, now: Date = Date()) throws -> Event? {
        try take(id:id,attempt:nil,botID:botID,project:project,endpoint:endpoint,now:now)
    }

    private func take(id: String?, attempt: Int?, botID: String, project: String?,
                      endpoint: String?, now: Date) throws -> Event? {
        try Task.checkCancellation()
        guard let project, let endpoint, !endpoint.isEmpty else { return nil }
        try Self.validate(project:project,endpoint:endpoint)
        return try change(botID) { state in
            guard id != nil || state.routes[botID] == Route(project:project,endpoint:endpoint),
                  try store.bots().contains(where:{ $0.id == botID && $0.enabled }),
                  !state.events.contains(where:{ $0.botID == botID && $0.status == .running }) else { return nil }
            var next: Int?
            for i in state.events.indices {
                let event = state.events[i]
                guard event.botID == botID, event.status == .pending, event.dueAt <= now,
                      id == nil || event.id == id, attempt == nil || event.attempt == attempt,
                      event.matches(project:project,endpoint:endpoint) else { continue }
                if event.kind == BotItemHandoff.kind {
                    guard let card = try BotItemHandoff.card(for:event,store:store) else {
                        state.events[i].status = .cancelled
                        state.events[i].finished = now
                        continue
                    }
                    guard try BotItemHandoff.ready(card,store:store) else { continue }
                }
                if let best = next, event.dueAt >= state.events[best].dueAt { continue }
                next = i
            }
            guard let i = next else { return nil }
            try Task.checkCancellation()
            state.events[i].status = .running
            state.events[i].started = now
            state.events[i].project = project
            state.events[i].endpoint = endpoint
            state.events[i].attempt += 1
            state.events[i].process = process
            state.events[i].claimID = Foundation.UUID().uuidString
            return state.events[i]
        }
    }

    /// A stale completion cannot settle a retried attempt. Completion is
    /// intentionally allowed on a cancelled task so a failed turn can close.
    func finish(_ event: Event, success: Bool, result: String) throws {
        try change(event.botID) { state in
            guard let i = state.events.firstIndex(where:{ $0.id == event.id && $0.botID == event.botID }),
                  state.events[i].status == .running, state.events[i].process == process,
                  let token = event.claimID, state.events[i].claimID == token else {
                throw Failure("事件已结束或执行批次已变化")
            }
            state.events[i].finished = Date()
            state.events[i].result = String(decoding:result.utf8.prefix(4096),as:UTF8.self)
            state.events[i].status = success ? .succeeded : .failed
        }
    }

    @discardableResult
    func recoverInterrupted() throws -> Int {
        try change(nil) { state in
            var count = 0
            for i in state.events.indices where state.events[i].status == .running && state.events[i].process != process {
                state.events[i].status = .interrupted
                state.events[i].finished = Date()
                state.events[i].result = "上次执行意外中断。部分操作可能已生效，请先核对文件、提交和远程任务。"
                count += 1
            }
            return count
        }
    }

    func retry(_ event: Event, now: Date = Date()) throws {
        try change(event.botID) { state in
            guard let i = state.events.firstIndex(where:{ $0.id == event.id && $0.botID == event.botID }),
                  [.failed,.interrupted].contains(event.status), state.events[i].status == event.status,
                  state.events[i].claimID == event.claimID else { throw Failure("该批次不能重试") }
            state.events[i].status = .pending
            state.events[i].dueAt = now
            state.events[i].started = nil
            state.events[i].finished = nil
            state.events[i].result = nil
            state.events[i].claimID = nil
            state.events[i].process = nil
        }
    }

    func cancel(id: String, botID: String) throws {
        try change(botID) { state in
            guard let i = state.events.firstIndex(where:{ $0.id == id && $0.botID == botID }),
                  [.pending,.interrupted,.failed].contains(state.events[i].status) else {
                throw Failure("事件已运行或已结束，无法从队列取消")
            }
            state.events[i].status = .cancelled
            state.events[i].finished = Date()
        }
    }

    func clearHistory(botID: String) throws {
        try change(botID) { state in
            state.events.removeAll { event in
                guard event.botID == botID, [.succeeded,.cancelled].contains(event.status) else { return false }
                state.retired[botID,default:[:]][event.key] = Receipt(id:event.id,status:event.status)
                return true
            }
        }
    }

    func remove(botID: String) throws {
        try change(botID) { state in
            state.events.removeAll { $0.botID == botID }
            state.routes[botID] = nil
            state.retired[botID] = nil
        }
    }
}
