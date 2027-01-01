import Foundation

/// A schedule is always tied to the project and relay it was created for.
/// Only the wake queue may deliver a prompt to a model.
struct BotSchedule: Identifiable, Equatable, Codable, Sendable {
    enum Frequency: String, CaseIterable, Codable, Sendable {
        case hourly, daily, weekdays, weekly, cron, rrule
        var label: String {
            switch self {
            case .hourly: return "每小时"
            case .daily: return "每天"
            case .weekdays: return "工作日"
            case .weekly: return "每周"
            case .cron: return "Cron"
            case .rrule: return "RRULE"
            }
        }
    }

    let id: String
    let botID: String
    let project: String
    let endpoint: String
    var title = ""
    var prompt = ""
    var frequency: Frequency = .daily
    var hour = 9
    var minute = 0
    /// Calendar weekday: Sunday = 1.
    var weekday = 2
    var zoneID = TimeZone.current.identifier
    var expression = ""
    var enabled = true
    /// Absent on schedules created before conversation delivery.
    var automation: BotAutomation?
    fileprivate(set) var nextFire: Date?
    /// First unconsumed occurrence of a paused recurring rule. Keep nextFire
    /// nil while disabled and let the normal tick coalesce missed periods.
    fileprivate var pausedFire: Date?
    fileprivate(set) var revision = 0

    fileprivate func sameRecurrence(as previous: Self) -> Bool {
        automation?.single != true && previous.automation?.single != true &&
        frequency == previous.frequency && zoneID == previous.zoneID &&
        hour == previous.hour && minute == previous.minute && weekday == previous.weekday &&
        expression == previous.expression
    }

    init(botID: String, project: String, endpoint: String) {
        id = UUID().uuidString
        self.botID = botID
        self.project = project
        self.endpoint = endpoint
    }

    var detail: String {
        if let automation {
            if let event = automation.event { return "等待 · " + event }
            if let date = automation.once, let zone = TimeZone(identifier:zoneID) {
                let formatter = DateFormatter()
                formatter.timeZone = zone
                formatter.dateFormat = "yyyy-MM-dd HH:mm"
                return "一次 · " + formatter.string(from:date)
            }
        }
        switch frequency {
        case .cron, .rrule: return expression
        case .hourly: return String(format:"每小时 %02d 分",minute)
        case .weekly:
            let days = ["日","一","二","三","四","五","六"]
            let day = (1...7).contains(weekday) ? days[weekday-1] : "?"
            return "每周" + day + String(format:" %02d:%02d",hour,minute)
        default: return frequency.label + String(format:" %02d:%02d",hour,minute)
        }
    }

    var keyPrefix: String { "schedule:" + id + ":" }

    fileprivate func validated() throws -> Self {
        var item = self
        item.title = title.trimmingCharacters(in:.whitespacesAndNewlines)
        item.prompt = prompt.trimmingCharacters(in:.whitespacesAndNewlines)
        item.expression = expression.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !item.title.isEmpty, item.title.count <= 80,
              item.title.rangeOfCharacter(from:.controlCharacters) == nil,
              !item.prompt.isEmpty, item.prompt.utf8.count <= 16_384, !item.prompt.contains("\0")
        else { throw Failure("请输入标题和指令。标题最多 80 字，指令最多 16 KiB。") }
        guard UUID(uuidString:id) != nil, UUID(uuidString:botID) != nil,
              !project.isEmpty, !project.hasPrefix("."), !project.contains("/"), !project.contains("\\"),
              project.rangeOfCharacter(from:.controlCharacters) == nil,
              let url = URLComponents(string:endpoint), url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
        else { throw Failure("请选择项目并配置 HTTPS 模型接口") }
        return item
    }

    /// Next wall-clock minute in a fixed time zone. Skip nonexistent local
    /// times and select the first occurrence when clocks move backwards.
    func next(after: Date) throws -> Date {
        guard let zone = TimeZone(identifier:zoneID) else { throw Failure("请选择有效时区") }
        let rule = try ScheduleRule(self)
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = zone
        var day = calendar.startOfDay(for:after)
        // Eight years also covers 29 February across a skipped century leap day.
        for offset in 0...2930 {
            let c = calendar.dateComponents([.year,.month,.day,.weekday],from:day)
            if let m = c.month, let d = c.day, let w = c.weekday,
               rule.matches(month:m,day:d,weekday:w) {
                let start = offset == 0 ? calendar.component(.hour,from:after) : 0
                for h in rule.hours where h >= start {
                    for min in rule.minutes {
                        let components = DateComponents(year:c.year,month:m,day:d,hour:h,minute:min,second:0)
                        guard let date = calendar.date(from:components), date > after,
                              calendar.date(date,matchesComponents:components) else { continue }
                        return date
                    }
                }
            }
            guard let tomorrow = calendar.date(byAdding:.day,value:1,to:day) else { break }
            day = calendar.startOfDay(for:tomorrow)
        }
        throw Failure("在未来八年内找不到符合规则的日期")
    }
}

/// Numeric five-field cron and an explicit, bounded RRULE subset. Unsupported
/// parts must fail visibly rather than silently broadening a user's schedule.
private struct ScheduleRule {
    let hours: [Int]
    let minutes: [Int]
    private var months = Set(1...12)
    private var days = Set(1...31)
    private var weekdays = Set(1...7)
    private var eitherDay = false
    private static let invalid = Failure("时间表达式无效或包含尚未支持的规则")

    init(_ item: BotSchedule) throws {
        guard (0...23).contains(item.hour), (0...59).contains(item.minute),
              (1...7).contains(item.weekday), item.expression.utf8.count <= 256
        else { throw Self.invalid }
        switch item.frequency {
        case .hourly,.daily,.weekly,.weekdays:
            hours = item.frequency == .hourly ? Array(0...23) : [item.hour]
            minutes = [item.minute]
            if item.frequency == .weekly { weekdays = [item.weekday] }
            if item.frequency == .weekdays { weekdays = Set(2...6) }
        case .cron:
            let fields = item.expression.split(whereSeparator:\.isWhitespace).map(String.init)
            guard fields.count == 5 else { throw Self.invalid }
            minutes = try Self.field(fields[0],0...59)
            hours = try Self.field(fields[1],0...23)
            days = Set(try Self.field(fields[2],1...31))
            months = Set(try Self.field(fields[3],1...12))
            weekdays = Set(try Self.field(fields[4],0...7).map { $0 % 7 + 1 })
            eitherDay = !fields[2].hasPrefix("*") && !fields[4].hasPrefix("*")
        case .rrule:
            var line = item.expression.uppercased()
            if line.hasPrefix("RRULE:") { line.removeFirst(6) }
            var values = [String:String]()
            for part in line.components(separatedBy:";") {
                let pair = part.components(separatedBy:"=")
                guard pair.count == 2, ["FREQ","BYHOUR","BYMINUTE","BYDAY"].contains(pair[0]),
                      !pair[1].isEmpty, values[pair[0]] == nil else { throw Self.invalid }
                values[pair[0]] = pair[1]
            }
            guard let freq = values["FREQ"], ["HOURLY","DAILY","WEEKLY"].contains(freq),
                  freq != "WEEKLY" || values["BYDAY"] != nil else { throw Self.invalid }
            hours = try values["BYHOUR"].map { try Self.field($0,0...23,cron:false) }
                ?? (freq == "HOURLY" ? Array(0...23) : [item.hour])
            minutes = try values["BYMINUTE"].map { try Self.field($0,0...59,cron:false) } ?? [item.minute]
            if let byDay = values["BYDAY"] {
                let names = ["SU","MO","TU","WE","TH","FR","SA"]
                weekdays = Set(try byDay.components(separatedBy:",").map { key in
                    guard let index = names.firstIndex(of:key) else { throw Self.invalid }
                    return index + 1
                })
            }
        }
    }

    func matches(month:Int,day:Int,weekday:Int) -> Bool {
        guard months.contains(month) else { return false }
        if eitherDay { return days.contains(day) || weekdays.contains(weekday) }
        return days.contains(day) && weekdays.contains(weekday)
    }

    private static func field(_ string:String,_ valid:ClosedRange<Int>,cron:Bool = true) throws -> [Int] {
        func number(_ text:String) throws -> Int {
            guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }),
                  let n = Int(text) else { throw invalid }
            return n
        }
        var result = Set<Int>()
        for token in string.components(separatedBy:",") {
            let segments = token.components(separatedBy:"/")
            guard segments.count <= 2 else { throw invalid }
            let step = segments.count == 2 ? try number(segments[1]) : 1
            guard step >= 1, step <= valid.count else { throw invalid }
            var bounds = valid
            if segments[0] != "*" {
                let part = segments[0].components(separatedBy:"-")
                guard part.count <= 2 else { throw invalid }
                let lo = try number(part[0])
                let hi = part.count == 2 ? try number(part[1]) : lo
                guard valid.contains(lo), valid.contains(hi), lo <= hi,
                      part.count == 2 || segments.count == 1 else { throw invalid }
                bounds = lo...hi
            }
            guard cron || token.utf8.allSatisfy({ (48...57).contains($0) }) else { throw invalid }
            result.formUnion(stride(from:bounds.lowerBound,through:bounds.upperBound,by:step))
        }
        return result.sorted()
    }
}

struct BotSchedules: Sendable {
    private let store: BotStore
    init(store:BotStore = .shared) { self.store = store }

    func list(botID:String) throws -> [BotSchedule] {
        try store.load("schedules-" + botID,as:[BotSchedule].self) ?? []
    }

    @discardableResult
    func save(_ value:BotSchedule,now:Date = Date()) throws -> BotSchedule {
        var item = try value.validated()
        let next: Date?
        if var route = item.automation {
            try route.validate(item)
            route.generation = UUID().uuidString
            route.fired = false
            item.automation = route
            next = try route.event != nil ? nil : route.once ?? item.next(after:now)
        } else { next = try item.next(after:now) }
        return try store.transaction {
            guard try store.bots().contains(where:{ $0.id == item.botID }) else { throw Failure("Bot 已移除") }
            var rows = try list(botID:item.botID)
            item.nextFire = item.enabled ? next : nil
            item.pausedFire = nil
            if let i = rows.firstIndex(where:{ $0.id == item.id }) {
                let previous = rows[i]
                guard previous.revision == item.revision, previous.project == item.project,
                      previous.endpoint == item.endpoint else { throw Failure("任务已变化，请刷新后重试") }
                if item.automation?.single != true {
                    if item.enabled, !previous.enabled, item.sameRecurrence(as:previous) {
                        item.nextFire = previous.pausedFire ?? next
                    } else if !item.enabled, previous.enabled || previous.pausedFire != nil {
                        item.pausedFire = item.sameRecurrence(as:previous) ? previous.nextFire ?? previous.pausedFire : next
                    }
                }
                if previous.automation != nil { try retire(previous) }
                item.revision += 1
                rows[i] = item
            } else {
                guard item.revision == 0, rows.count < 64 else { throw Failure("任务已删除或已达到 64 个定时任务上限") }
                item.revision = 1
                rows.append(item)
            }
            try store.save(rows,for:"schedules-" + item.botID)
            return item
        }
    }

    func remove(_ value:BotSchedule) throws {
        try store.transaction {
            var rows = try list(botID:value.botID)
            guard let i = rows.firstIndex(of:value) else { throw Failure("任务已变化，请刷新后重试") }
            if value.automation != nil { try retire(value) }
            rows.remove(at:i)
            try store.save(rows,for:"schedules-" + value.botID)
        }
    }

    private func retire(_ item: BotSchedule) throws {
        let wake = BotWake(store:store)
        for event in try wake.list(botID:item.botID) where event.key.hasPrefix(item.keyPrefix) &&
            [.pending,.failed,.interrupted].contains(event.status) {
            try wake.cancel(id:event.id,botID:item.botID)
        }
    }

    /// Queue one occurrence per overdue rule. Persist the cursor AFTER enqueue:
    /// a retry after a crash uses the same deterministic event key.
    @discardableResult
    func tick(botID:String, now:Date = Date(), workspace:Workspace? = nil,
              project:String? = nil, endpoint:String? = nil) throws -> Int {
        try store.transaction {
            var rows = try list(botID:botID)
            guard !rows.isEmpty, try store.bots().contains(where:{ $0.id == botID && $0.enabled }) else { return 0 }
            let wake = BotWake(store:store)
            var count = 0
            for i in rows.indices {
                let item = rows[i]
                guard item.enabled, item.botID == botID else { continue }
                let fire: Date
                let key: String
                let kind: String
                if let route = item.automation {
                    guard project == item.project, endpoint == item.endpoint, let workspace,
                          try route.matches(item,workspace:workspace,store:store) else { continue }
                    if route.event != nil {
                        guard try route.ready(workspace:workspace,store:store) else { continue }
                        fire = now
                    } else {
                        guard let due = item.nextFire, due <= now else { continue }
                        fire = due
                    }
                    kind = route.kind
                    key = item.keyPrefix + route.generation + ":" + (route.event == nil ? String(Int64(fire.timeIntervalSince1970)) : "event")
                } else {
                    guard let due = item.nextFire, due <= now else { continue }
                    fire = due
                    key = item.keyPrefix + String(Int64(fire.timeIntervalSince1970))
                    kind = "schedule"
                }
                let single = item.automation?.single == true
                let next = try single ? nil : item.next(after:now)
                try wake.enqueue(botID:botID,key:key,kind:kind,prompt:item.prompt,at:fire,
                                 project:item.project,endpoint:item.endpoint)
                if single {
                    rows[i].enabled = false
                    rows[i].automation?.fired = true
                }
                rows[i].nextFire = next
                rows[i].revision += 1
                count += 1
            }
            if count > 0 { try store.save(rows,for:"schedules-" + botID) }
            return count
        }
    }
}
