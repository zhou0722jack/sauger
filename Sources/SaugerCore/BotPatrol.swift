import Foundation

/// Inspects metadata and existing local evidence. No shell, model, checkout,
/// test runner, index refresh or write API is available to the scanner.
struct BotPatrol: Sendable {
    struct Suggestion: Identifiable, Codable, Sendable {
        var id = UUID().uuidString
        let key: String
        let priority: Int
        let title: String
        let detail: String
        var existingItem: String?
        var ignored = false
        var later: Date?
        var adopted: String?
        func visible(at now:Date, includeDeferred:Bool = false) -> Bool {
            !ignored && adopted == nil && (includeDeferred || (later ?? .distantPast) <= now)
        }
    }
    private struct Snapshot: Codable {
        var origin: BotDelivery.Origin
        var files = [String:BotDelivery.File]()
        var suggestions = [Suggestion]()
        var summary = ""
    }
    let origin: BotDelivery.Origin
    var store: BotStore = .shared
    private var key: String { "patrol-" + origin.botID }
    private func matches(_ row:Snapshot) -> Bool {
        row.origin.project == origin.project && row.origin.endpoint == origin.endpoint && row.origin.fingerprint == origin.fingerprint
    }
    private func snapshots() throws -> [Snapshot] { try store.load(key,as:[Snapshot].self) ?? [] }

    func suggestions(now:Date = Date(), includeDeferred:Bool = false) throws -> [Suggestion] {
        try snapshots().first(where:matches)?.suggestions.filter { $0.visible(at:now,includeDeferred:includeDeferred) } ?? []
    }

    func report(now:Date = Date(), includeDeferred:Bool = false) throws -> String {
        guard let snapshot = try snapshots().first(where:matches) else { return "尚未巡视此项目" }
        let rows = snapshot.suggestions.filter { $0.visible(at:now,includeDeferred:includeDeferred) }
        var lines = [snapshot.summary]
        if rows.isEmpty { lines.append("暂无待处理建议") }
        for row in rows.prefix(50) {
            let later = row.later.flatMap { $0 > now ? " · 稍后 " + ISO8601DateFormatter().string(from:$0) : nil } ?? ""
            lines.append("P\(row.priority) \(row.title) · \(row.detail)\(later) [\(row.id)]")
        }
        return lines.joined(separator:"\n")
    }

    @discardableResult
    func scan(_ workspace:Workspace, now:Date = Date(), validate:() throws -> Void = {}) throws -> String {
        guard workspace.mode == .project,
              try origin.fingerprint == nil || BotWorkspace.directoryFingerprint(workspace.root) == origin.fingerprint
        else { throw Failure("仅可巡视原授权项目") }
        try validate()
        var files = [String:BotDelivery.File]()
        var folders = ["."]
        var entries = 0
        var tests = 0
        scan: while let folder = folders.popLast() {
            try Task.checkCancellation()
            for path in try workspace.list(folder) {
                entries += 1
                if entries > 2000 { break scan }
                if path.hasSuffix("/") {
                    if !["dist/","build/",".swiftpm/","DerivedData/"].contains(path) { folders.append(String(path.dropLast())) }
                    continue
                }
                guard let file = try? BotDelivery.File(path,in:workspace) else { continue }
                files[path] = file
                let name = path.lowercased()
                if name.contains("tests/") || name.contains("test_") || name.contains("tests.swift") ||
                   name.contains(".test.") || name.contains("_test.") { tests += 1 }
            }
        }
        var gitDirty = false
        #if SAUGER_NATIVE_GIT
        if let status = try? RepositoryReport.action(workspace.root,"status") {
            gitDirty = !status.contains("工作区干净")
        }
        #endif
        try Task.checkCancellation()
        try validate()
        return try store.transaction {
            guard try store.bots().contains(where:{ $0.id == origin.botID && $0.enabled }) else { throw Failure("Bot 已暂停") }
            var all = try snapshots()
            let previous = all.first(where:matches)
            var snapshot = Snapshot(origin:origin,files:files)
            var findings = [String:Suggestion]()
            func suggest(_ key:String, _ priority:Int, _ title:String, _ detail:String, item:String? = nil) {
                if let existing = findings[key], existing.priority <= priority { return }
                var row = Suggestion(key:key,priority:priority,title:String(title.prefix(150)),detail:String(detail.prefix(320)),existingItem:item)
                if let old = previous?.suggestions.first(where:{ $0.key == key }) {
                    row.id = old.id
                    row.ignored = old.ignored
                    row.later = old.later
                    row.adopted = old.adopted
                }
                findings[key] = row
            }
            let cards = try BotItems.list(botID:origin.botID,store:store).filter {
                !$0.status.closed && ($0.delivery?.origin?.project == origin.project || $0.originalProject == origin.project ||
                    $0.runID != nil || $0.linkedChatID == origin.chat)
                && BotItemHandoff.permits($0,project:origin.project,endpoint:origin.endpoint,fingerprint:origin.fingerprint,store:store)
            }
            let prefs = try BotPreferences.load(botID:origin.botID,store:store)
            for card in cards {
                let high = card.status == .needsYou || card.delivery?.gates.isEmpty == false
                let stale = prefs.staleDays.isStale(card,now:now)
                let failed = card.delivery?.goals.contains(where:{ $0.checks.last?.passed == false }) == true
                let note = card.delivery?.wait?.reason ?? (failed ? "上次验收未通过" : stale ? "久未更新" : card.status.title)
                if card.delivery?.key?.hasPrefix("patrol-") != true {
                    suggest("item:" + card.id,failed ? 0 : high || stale ? 1 : 2,"跟进 " + card.title,note,item:card.id)
                }
                if let runID = card.runID, let run = try? BotRuns(store:store).load(runID),
                   let job = run.jobs.first(where:{ $0.status == .failed }) {
                    suggest("item:" + card.id,0,"排查失败步骤 " + job.title,card.title,item:card.id)
                }
            }
            let workers = try BotWorkers(botID:origin.botID,project:origin.project,endpoint:origin.endpoint,store:store).list()
            for worker in workers where [.failed,.interrupted].contains(worker.status) && worker.rootFingerprint == origin.fingerprint {
                let item = cards.first { $0.delivery?.workerIDs.contains(worker.id) == true }
                suggest(item.map { "item:" + $0.id } ?? "worker:" + worker.id,0,"核对执行失败 " + worker.taskName,worker.status.title,item:item?.id)
            }
            let records = try BotBuildRecord.list(origin,store:store).filter { $0.workerID == nil }
            var checked = Set<String>()
            for build in records where checked.insert(build.command).inserted && build.exit != 0 {
                suggest("build:" + build.command,0,build.isTest ? "修复本地测试" : "修复本机构建",
                        build.command + " · exit_code=\(build.exit) · " + build.evidence)
            }
            let old = previous?.files ?? files
            let changed = Set(old.keys).union(files.keys).filter { files[$0] != old[$0] }.sorted()
            let latest = files.values.map(\.modified).max() ?? .distantPast
            let lastTest = records.first(where:\.isTest)
            if gitDirty || !changed.isEmpty {
                let detail = (gitDirty ? "Git 有未提交变更。 " : "") + changed.prefix(5).joined(separator:"、")
                suggest("changes",1,"检查项目变更",detail)
            }
            if tests == 0 && lastTest == nil {
                suggest("tests",2,"补充本地测试","本次扫描未发现测试文件或执行记录")
            } else if lastTest == nil || (lastTest?.exit == 0 && latest > (lastTest?.at ?? .distantPast)) {
                suggest("tests",1,"复跑本地测试","缺少覆盖当前文件版本的通过记录")
            }
            let result = lastTest.map { "最近测试 exit_code=\($0.exit)" } ?? "无测试记录"
            snapshot.summary = "只读巡视 · \(origin.project) · \(cards.count) 个未完成待办 · \(files.count) 个文件 · \(tests) 个测试文件 · \(result)" +
                (entries > 2000 ? "（仅检查前 2000 项）" : "")
            snapshot.suggestions = findings.values.sorted { ($0.priority,$0.key) < ($1.priority,$1.key) }
            all.removeAll(where:matches)
            all.insert(snapshot,at:0)
            try store.save(Array(all.prefix(16)),for:key)
            var updated = prefs
            updated.lastPatrolAt = now
            try updated.save(botID:origin.botID,store:store)
            return try report(now:now)
        }
    }

    @discardableResult
    func decide(_ id:String, decision:String, minutes:Int = 1440, now:Date = Date()) throws -> String {
        try store.transaction {
            var all = try snapshots()
            guard let i = all.firstIndex(where:matches), let j = all[i].suggestions.firstIndex(where:{ $0.id == id }),
                  all[i].suggestions[j].visible(at:now,includeDeferred:true) else { throw Failure("建议已变化，请重新查询") }
            var row = all[i].suggestions[j]
            switch decision {
            case "adopt":
                if let id = row.existingItem {
                    guard let item = try BotItems.find(id,store:store), item.botID == origin.botID, !item.status.closed,
                          BotItemHandoff.permits(item,project:origin.project,endpoint:origin.endpoint,fingerprint:origin.fingerprint,store:store)
                    else { throw Failure("原待办已变化，请重新巡视") }
                    row.adopted = id
                } else {
                    let item = try BotDelivery.record(origin,title:row.title,detail:row.detail,key:"patrol-" + id,
                                                      reuseTitle:false,store:store)
                    row.adopted = item.id
                }
            case "ignore": row.ignored = true
            case "later":
                guard (1...525600).contains(minutes) else { throw Failure("稍后时间应为 1 分钟至 365 天") }
                row.later = now.addingTimeInterval(Double(minutes) * 60)
            default: throw Failure("请选择 adopt、ignore 或 later") }
            all[i].suggestions[j] = row
            try store.save(all,for:key)
            return row.adopted.map { "已关联待办 " + $0 } ?? "已更新巡视建议"
        }
    }
}
