import Foundation

enum BotAutomationTools {
    static let guidance = """
    用户要求提醒、定时执行或等待本机事件时，先 schedule_list，按当前时间和指定时区换算。已有计划用 schedule_update 或 schedule_control，不重复创建。
    schedule_create 用稳定 key，item_id 关联待办。需自动续办时先 item_wait 再关联，触发后仍受原授权、决策和复核设置约束。
    reminder 原文、patrol 本机只读建议在前台投递原会话；task 只读模型任务需开启匹配范围的自动处理或手动领取。暂停期间错过的周期合并一次。
    巡查用 patrol_scan、patrol_list；仅按用户选择 patrol_decide 采纳、忽略或稍后提醒。build_history 核对本机复测证据。
    """
    static let reads: Set<String> = ["schedule_list","patrol_list","build_history"]
    static let names = Set(specs().compactMap { $0["name"] as? String })
    static let projectOnly: Set<String> = ["patrol_scan","patrol_list","patrol_decide","build_history"]

    static func specs() -> [Object] {
        let options = ["item_id":"string","zone":"string","at":"string","after_seconds":"integer","event":"string",
                       "frequency":"string","hour":"integer","minute":"integer","weekday":"integer","expression":"string"]
        let required = ["action":"string","title":"string","prompt":"string"]
        let id = ["schedule_id":"string","revision":"integer"]
        let hint = "action reminder|task|patrol. Choose one trigger: at yyyy-MM-dd HH:mm in IANA zone, after_seconds, event (item:done|item:working|item:needs_you|item:waiting|item:planned|file:relative/path|build_failed|build_passed|test_failed|test_passed), or frequency hourly|daily|weekdays|weekly (weekday 1 Sunday)|cron|rrule with hour/minute or expression. Patrol requires a bound project and recurring frequency."
        let fields = options.merging(required) { a,_ in a }
        return [
            Tools.function("schedule_list","List this workspace's automations with revision, origin and next due time."),
            Tools.function("schedule_create","Create in this chat using stable key. " + hint,
                           fields.merging(["key":"string"]) { a,_ in a },optional:Array(options.keys)),
            Tools.function("schedule_update","Patch an existing schedule. Empty item_id unlinks. " + hint,
                           fields.merging(id) { a,_ in a },optional:Array(fields.keys)),
            Tools.function("schedule_control","operation pause|resume|cancel by latest revision.",
                           id.merging(["operation":"string"]) { a,_ in a }),
            Tools.function("patrol_scan","Inspect this authorized project locally. Only reads metadata, tasks, build failures and test evidence. Never runs commands."),
            Tools.function("patrol_list","List current prioritized suggestions including deferred ones."),
            Tools.function("patrol_decide","User choice: adopt as planned item, ignore, or later (minutes, default 1440).",
                           ["suggestion_id":"string","decision":"string","minutes":"integer"],optional:["minutes"]),
            Tools.function("build_history","Recent local build and test exits, retries, reasons and evidence in this project.")
        ]
    }

    static func describe(_ item: BotSchedule) -> Object {
        guard let route = item.automation else { return [:] }
        var row: Object = ["schedule_id":item.id,"revision":item.revision,"title":item.title,"prompt":item.prompt,
                           "zone":item.zoneID,"detail":item.detail,"action":route.action.rawValue,"chat_id":route.origin.chat,
                           "key":route.key,"enabled":item.enabled,"fired":route.fired,"item_id":route.itemID ?? ""]
        if let date = item.nextFire { row["next_utc"] = ISO8601DateFormatter().string(from:date) }
        if !route.single { row["frequency"] = item.frequency.rawValue }
        return row
    }

    static func run(_ name:String, _ args:Object, runtime:BotRuntime, parent:LocalTools, now:Date = Date()) async throws -> String {
        guard let spec = specs().first(where:{ $0["name"] as? String == name }), runtime.permits(name),
              let origin = runtime.deliveryOrigin, parent.workspace.root.path == runtime.root.path,
              parent.workspace.mode == runtime.workspaceMode else { throw Failure("定时工具范围无效") }
        try Tools.validate(args,against:spec)
        try runtime.validate()
        if !reads.contains(name) {
            let operation = Review(title:"本机自动化 · " + name,detail:try json(args))
            guard await parent.permitsOperation(operation,policy:runtime.policy) else {
                throw Failure("未批准本机自动化")
            }
        }
        try await parent.validateAccess()
        try runtime.validate()
        let store = runtime.store
        func str(_ key:String) -> String { args[key] as? String ?? "" }
        if name == "build_history" {
            return try json(["records":try BotBuildRecord.list(origin,store:store).prefix(20).map(\.summary)] as Object)
        }
        if name.hasPrefix("patrol_") {
            let patrol = BotPatrol(origin:origin,store:store)
            if name == "patrol_scan" { return try patrol.scan(parent.workspace,now:now,validate:runtime.validate) }
            if name == "patrol_list" { return try patrol.report(now:now,includeDeferred:true) }
            return try patrol.decide(str("suggestion_id"),decision:str("decision"),minutes:args["minutes"] as? Int ?? 1440,now:now)
        }
        let service = BotSchedules(store:store)
        return try store.transaction {
            let visible = try service.list(botID:origin.botID).filter {
                $0.project == origin.project && $0.endpoint == origin.endpoint && $0.automation != nil &&
                $0.automation?.origin.fingerprint == origin.fingerprint
            }
            if name == "schedule_list" {
                return try json(["now_utc":ISO8601DateFormatter().string(from:now),"zone":TimeZone.current.identifier,
                                 "schedules":visible.map(describe)] as Object)
            }
            var item: BotSchedule
            var route: BotAutomation
            if name == "schedule_create" {
                let key = try BotDelivery.checked(str("key"),limit:128)
                if let prior = visible.first(where:{ $0.automation?.key == key && $0.automation?.origin.chat == origin.chat }) {
                    return try json(describe(prior))
                }
                item = BotSchedule(botID:origin.botID,project:origin.project,endpoint:origin.endpoint)
                route = BotAutomation(origin:origin,key:key,action:.reminder)
            } else {
                guard let prior = visible.first(where:{ $0.id == str("schedule_id") }),
                      prior.revision == args["revision"] as? Int, let old = prior.automation else {
                    throw Failure("计划已变化，请重新 schedule_list")
                }
                item = prior
                route = old
                if name == "schedule_control" {
                    switch str("operation") {
                    case "cancel":
                        try service.remove(item)
                        return "已取消 " + item.id
                    case "pause":
                        guard !route.fired else { throw Failure("此触发已结束，可取消或重新指定条件") }
                        item.enabled = false
                    case "resume":
                        guard !route.fired else { throw Failure("此触发已结束，请重新指定时间或事件") }
                        item.enabled = true
                    default: throw Failure("请选择 pause、resume 或 cancel")
                    }
                    if item.enabled == prior.enabled { return try json(describe(prior)) }
                    return try json(describe(service.save(item,now:now)))
                }
            }
            if args["action"] != nil {
                guard let action = BotAutomation.Action(rawValue:str("action")) else { throw Failure("自动化类型无效") }
                route.action = action
            }
            if route.action == .patrol && runtime.workspaceMode != .project { throw Failure("仅可巡视授权项目") }
            item.title = args["title"] as? String ?? item.title
            item.prompt = args["prompt"] as? String ?? item.prompt
            item.zoneID = args["zone"] as? String ?? item.zoneID
            if args["item_id"] != nil { route.itemID = str("item_id").isEmpty ? nil : str("item_id") }
            let triggers = ["at","event","frequency","after_seconds"].filter { args[$0] != nil }
            guard triggers.count <= 1, name != "schedule_create" || !triggers.isEmpty else {
                throw Failure("请指定唯一触发条件")
            }
            guard !route.fired || !triggers.isEmpty else { throw Failure("已触发，请重新指定时间或事件") }
            if let trigger = triggers.first {
                route.once = nil
                route.event = nil
                route.since = now
                if route.fired { item.enabled = true }
                switch trigger {
                case "at": route.once = try BotAutomation.parseDate(str("at"),zoneID:item.zoneID)
                case "after_seconds":
                    guard let delay = args["after_seconds"] as? Int, (1...315360000).contains(delay) else { throw Failure("延时需为 1 秒至 3650 天") }
                    route.once = now.addingTimeInterval(Double(delay))
                case "event":
                    route.event = str("event")
                    if str("event").hasPrefix("file:") { _ = try parent.workspace.url(String(str("event").dropFirst(5))) }
                default:
                    guard let frequency = BotSchedule.Frequency(rawValue:str("frequency")) else { throw Failure("周期无效") }
                    item.frequency = frequency
                }
            }
            guard route.once.map({ $0 > now }) ?? true else { throw Failure("请选择未来时间") }
            item.hour = args["hour"] as? Int ?? item.hour
            item.minute = args["minute"] as? Int ?? item.minute
            item.weekday = args["weekday"] as? Int ?? item.weekday
            item.expression = args["expression"] as? String ?? item.expression
            guard try route.matches(item,workspace:parent.workspace,store:store) else { throw Failure("关联的待办或项目不可用") }
            let linked = try route.itemID.flatMap { try BotItems.find($0,store:store) }
            route.wait = linked?.delivery?.wait
            route.waitID = linked?.events.last(where:{ $0.kind == .status })?.id
            item.automation = route
            let saved = try service.save(item,now:now)
            if route.action == .patrol {
                var prefs = try BotPreferences.load(botID:origin.botID,store:store)
                prefs.patrolScheduleID = saved.id
                try prefs.save(botID:origin.botID,store:store)
            }
            return try json(describe(saved))
        }
    }
}
