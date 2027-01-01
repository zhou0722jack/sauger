import Foundation

/// A generation is stable across cursor writes and changes only on user edits.
/// A stale wake can therefore never deliver a new prompt to an old conversation.
struct BotAutomation: Codable, Equatable, Sendable {
    enum Action: String, Codable, Sendable { case reminder, task, patrol }
    static let localKind = "schedule_local"
    static let taskKind = "schedule_task"
    let origin: BotDelivery.Origin
    let key: String
    var action: Action
    var itemID: String?
    var wait: BotDelivery.Wait?
    var waitID: String?
    var once: Date?
    var event: String?
    var since = Date()
    var generation = UUID().uuidString
    var fired = false
    var single: Bool { once != nil || event != nil }
    var kind: String { action == .task ? Self.taskKind : Self.localKind }

    func validate(_ schedule: BotSchedule) throws {
        guard schedule.botID == origin.botID, schedule.project == origin.project, schedule.endpoint == origin.endpoint,
              !origin.chat.isEmpty, !key.isEmpty, key.utf8.count <= 128, TimeZone(identifier:schedule.zoneID) != nil,
              once == nil || event == nil, action != .patrol || !single else { throw Failure("请核对定时任务范围、时区与触发条件") }
        if let event {
            guard ["build_failed","build_passed","test_failed","test_passed"].contains(event) ||
                    (event.hasPrefix("file:") && event.count > 5 && event.utf8.count <= 512) ||
                    (itemID != nil && Self.status(event) != nil) else { throw Failure("本地事件无效，等待待办状态需关联 item_id") }
        }
    }

    static func status(_ event: String?) -> BotItem.Status? {
        guard let event, event.hasPrefix("item:") else { return nil }
        return BotItem.Status(rawValue:String(event.dropFirst(5)))
    }

    func matches(_ schedule: BotSchedule, workspace: Workspace, store: BotStore) throws -> Bool {
        try validate(schedule)
        if let fingerprint = origin.fingerprint, try BotWorkspace.directoryFingerprint(workspace.root) != fingerprint { return false }
        if action == .patrol && workspace.mode != .project { return false }
        guard let itemID else { return true }
        guard let card = try BotItems.find(itemID,store:store), card.botID == origin.botID,
              !card.assignedToMe, card.handoff == nil, card.paused != true,
              card.status != .canceled, !card.status.closed || Self.status(event) == .done,
              BotItemHandoff.permits(card,project:origin.project,endpoint:origin.endpoint,
                                    fingerprint:origin.fingerprint,store:store) else { return false }
        return true
    }

    func ready(workspace: Workspace, store: BotStore) throws -> Bool {
        guard let event else { return false }
        if let status = Self.status(event), let itemID {
            guard let item = try BotItems.find(itemID,store:store) else { return false }
            return item.status == status || item.events.contains {
                $0.date >= since && $0.kind == .status && $0.statusAfter == status
            }
        }
        if event.hasPrefix("file:") {
            guard let url = try? workspace.url(String(event.dropFirst(5))) else { return false }
            return (try? url.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile) == true
        }
        return try BotBuildRecord.list(origin,store:store).contains { record in
            record.at >= since && record.workerID == nil && (itemID == nil || record.itemID == itemID) &&
            record.isTest == event.hasPrefix("test_") &&
            (record.exit == 0) == event.hasSuffix("_passed")
        }
    }

    static func resolve(_ event: BotWake.Event, workspace: Workspace, store: BotStore = .shared) throws -> BotSchedule {
        guard let row = try BotSchedules(store:store).list(botID:event.botID).first(where:{ event.key.hasPrefix($0.keyPrefix) }),
              let route = row.automation, row.enabled || route.fired, event.kind == route.kind,
              event.key.hasPrefix(row.keyPrefix + route.generation + ":"), event.project == row.project,
              event.endpoint == row.endpoint, try route.matches(row,workspace:workspace,store:store)
        else { throw Failure("原计划、待办或项目已变化，未投递。") }
        return row
    }

    /// A reminder may release the exact wait it was linked to, never a later
    /// decision or another task's grant. Review still goes through BotDelivery.
    func notifyItem(event: BotWake.Event, text: String, store: BotStore = .shared) throws {
        guard let itemID else { return }
        try BotItems.mutate(itemID,revision:nil,store:store) { item in
            guard item.botID == origin.botID, !item.status.closed, item.paused != true, !item.assignedToMe,
                  item.handoff == nil, !item.events.contains(where:{ $0.wakeID == event.id }) else { return }
            let note = "定时唤醒 · " + String(text.prefix(800))
            if let wait, let waitID, item.delivery?.wait == wait, item.delivery?.origin == origin,
               item.events.last(where:{ $0.kind == .status })?.id == waitID {
                item.delivery?.wait = nil
                let authorized = item.delivery?.authorized == true
                item.delivery?.pendingReview = authorized
                try item.setStatus(authorized && item.delivery?.gates.isEmpty == true ? .working : .needsYou,note:note)
            } else { try item.record(.comment,note) }
            item.markWake(event.id)
        }
    }

    static func parseDate(_ raw:String, zoneID:String) throws -> Date {
        guard let zone = TimeZone(identifier:zoneID) else { throw Failure("无效时区") }
        let parser = DateFormatter()
        parser.locale = Locale(identifier:"en_US_POSIX")
        parser.calendar = Calendar(identifier:.gregorian)
        parser.timeZone = zone
        parser.dateFormat = "yyyy-MM-dd HH:mm"
        parser.isLenient = false
        guard let date = parser.date(from:raw), parser.string(from:date) == raw else {
            throw Failure("请使用指定时区的 yyyy-MM-dd HH:mm，跳时段内不存在的时间不可用")
        }
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = zone
        let components = calendar.dateComponents([.year,.month,.day,.hour,.minute],from:date)
        return calendar.date(from:components) ?? date
    }
}
