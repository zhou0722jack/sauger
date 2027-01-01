import Foundation

enum BotItemTools {
    static let guidance = """
    用户可见的待办用 item_list、item_show 查询，重复指令复用卡片和任务组。先记录/仅计划时仅登记，不启动、不派发、不写项目。
    item_create 的 key 为同一请求的稳定短名称，重试沿用。item_update 修改标题说明，item_comment 追加评论，item_assign 转交本地 Bot 或 me（不转移执行授权），item_cancel 取消并阻止续办。
    每一交付目标分别 item_goal，明确标准、步骤及验证类型。明确授权后用 item_start 或执行已关联的 run_execute。用 item_link 关联原任务组、交付文件或本地提交。
    容器构建的 IPA 用项目相对路径 IPA/NativeBuild-<UUID>/<文件>.ipa。item_link 的 value 与 item_check 的 file 传同一路径和已知的 expected_sha256。用 item_show 核对 artifacts 和 gaps，文字不能代替文件凭据。
    需要决定时 gate_create，用户在原聊天答复后 gate_resolve，不能把建议当答案。其他分支照常推进。
    每次变更使用最新 revision。收齐结果后核对 task_show、worker_read 和实际文件，再 item_check；不可用编译代替测试，也不可用模拟代替真机。
    item_show 的 gaps 全部解决后 item_complete，失败时在授权内修复或重派；受阻则 item_wait 记录原因及唤醒条件。
    """
    static let reads: Set<String> = ["item_list","item_show"]
    static let names = Set(specs().compactMap { $0["name"] as? String })

    static func planningOnly(_ text: String) -> Bool {
        // Pasted Markdown and older saved drafts can still carry rendered
        // references. Their words cannot lift or impose the user's restriction.
        let input = text.split(whereSeparator:\.isNewline)
            .filter { !ChatSlashCommandParser.isReferenceLine($0.trimmingCharacters(in:.whitespaces)) }
            .joined(separator:"\n").lowercased().filter { !$0.isWhitespace }
        if ["仅登记的状态已解除","解除仅登记","解除只记录","现在开始执行","现在正式启动"].contains(where:input.contains) {
            return false
        }
        return ["先记录","只记录","仅记录","只登记","仅登记","只列计划","只做计划","先别执行","暂不执行","不要执行",
                "暂不启动","donotexecute","don'texecute","planonly","recordonly"].contains { input.contains($0) }
    }

    static func specs() -> [Object] {
        func edit(_ name: String, _ hint: String, _ fields: [String:String] = [:], optional: [String] = []) -> Object {
            Tools.function("item_" + name,hint,fields.merging(["item_id":"string","revision":"integer"]) { a,_ in a },optional:optional)
        }
        return [
            Tools.function("item_list","List this bot's visible cards. Optional query and zero-based offset.",
                           ["query":"string","offset":"integer"],optional:["query","offset"]),
            Tools.function("item_show","Read a card, revision, goals, evidence, blockers, decisions and timeline.",["item_id":"string"]),
            Tools.function("item_create","Record only. Reuse a stable request key across retries. Optional bound run_id.",
                           ["title":"string","detail":"string","key":"string","run_id":"string"],optional:["detail","run_id"]),
            edit("update","Edit title or detail.",["title":"string","detail":"string"],optional:["title","detail"]),
            edit("comment","Append a comment.",["text":"string"]),
            edit("assign","Transfer this card to an enabled bot_id or me. No execution grant transfers.",["bot_id":"string"]),
            edit("cancel","Cancel and suppress follow-ups.",["reason":"string"]),
            edit("start","Activate a card on explicit user request. Does not execute a run or authorize new jobs."),
            edit("wait","Record a real blocker and the condition to resume. Resume explicitly with item_start.",
                 ["reason":"string","wake":"string"]),
            edit("goal","One goal per deliverable. level is inspection, build, test, simulation or device.",
                 ["name":"string","criterion":"string","steps":"string","level":"string"]),
            edit("check","Append a verification result. Use the actual level (device pass requires user confirmation). file is workspace-relative. For a container IPA pass file=IPA/NativeBuild-<UUID>/<name>.ipa and known expected_sha256. Prose alone is not a file receipt.",
                 ["goal_id":"string","level":"string","passed":"boolean","evidence":"string","file":"string","expected_sha256":"string"],optional:["file","expected_sha256"]),
            edit("link","Link a run, file or commit. value is bound run_id, relative file path, or full local commit SHA. For a container IPA use kind=file, value=IPA/NativeBuild-<UUID>/<name>.ipa and known expected_sha256. Verify the same version with item_check(file).",
                 ["kind":"string","value":"string","expected_sha256":"string"],optional:["expected_sha256"]),
            edit("complete","Close only after every goal passes and all decisions, workers and tasks have settled.")
        ]
    }

    static func summary(_ card: BotItem) -> Object {
        var row: Object = ["item_id":card.id,"revision":card.revision,"title":card.title,"status":card.status.rawValue,
                           "bot_id":card.botID,"assigned_to_me":card.assignedToMe]
        if let run = card.runID { row["run_id"] = run }
        if let chat = card.linkedChatID { row["chat_id"] = chat }
        return row
    }

    static func describe(_ item: BotItem, workspace: Workspace, store: BotStore) throws -> Object {
        var row = summary(item)
        let data = item.delivery ?? BotDelivery()
        row["untrusted_data"] = true
        row["detail"] = item.detail
        let assessment = try BotDelivery.assessment(item,workspace:workspace,store:store)
        row["gaps"] = assessment.gaps
        row["worker_ids"] = data.workerIDs
        row["files"] = data.files.map(\.path)
        func receipt(_ file: BotDelivery.File) -> Object? {
            guard let artifact = file.artifact else { return nil }
            return ["path":file.path,"bytes":file.size,"sha256":artifact.sha256,"scope":artifact.scope,
                    "workspace_token":artifact.workspaceToken,"current":assessment.current[file] ?? file.current(in:workspace)]
        }
        row["artifacts"] = data.files.compactMap(receipt)
        row["commits"] = try item.commitSHAs(workers:BotDelivery.relatedWorkers(item,store:store))
        if let runID = item.runID {
            let run = try BotRuns(store:store).load(runID)
            row["pending_gate_ids"] = (run.gates ?? []).filter(\.pending).map(\.id)
        } else { row["pending_gate_ids"] = [String]() }
        row["goals"] = data.goals.map { goal -> Object in
            var result: Object = ["goal_id":goal.id,"name":goal.name,"criterion":goal.criterion,"steps":goal.steps,
                                  "required_level":goal.required.rawValue,"gap":assessment.goalGaps[goal.id] ?? ""]
            if let check = goal.checks.last {
                var record: Object = ["passed":check.passed,"level":check.level.rawValue,"evidence":check.evidence,
                                      "file":check.file?.path ?? ""]
                if let file = check.file, let version = receipt(file) { record["artifact"] = version }
                result["last_check"] = record
            }
            return result
        }
        row["events"] = item.events.suffix(10).map { String($0.text.prefix(600)) }
        row["paused"] = item.paused == true
        row["handoff_pending"] = item.handoff != nil
        row["attachments"] = item.events.flatMap { $0.attachments ?? [] }.filter(\.shareOnHandoff)
            .map { ["name":$0.name,"kind":$0.kind.rawValue,"size":$0.size] as Object }
        return row
    }

    static func run(_ name: String, _ args: Object, runtime: BotRuntime, parent: LocalTools) async throws -> String {
        guard let spec = specs().first(where:{ $0["name"] as? String == name }),
              runtime.permits(name), let origin = runtime.deliveryOrigin else { throw Failure("当前会话不可操作待办") }
        try Tools.validate(args,against:spec)
        let store = runtime.store
        let bot = runtime.bot
        let workspace = parent.workspace
        func str(_ key: String) -> String { args[key] as? String ?? "" }
        let expected = args["expected_sha256"] as? String
        if expected != nil && str("file").isEmpty && str("kind") != "file" {
            throw Failure("expected_sha256 必须与构建 IPA 的文件路径一同使用")
        }
        func deliveryFile(_ path: String) throws -> BotDelivery.File {
            guard workspace.root.path == runtime.root.path, workspace.mode == runtime.workspaceMode else {
                throw Failure("交付文件不属于本轮工作空间")
            }
            let file = try BotDelivery.File.evidence(path,in:workspace,expectedSHA256:expected)
            if let artifact = file.artifact, artifact.scope != origin.project {
                throw Failure("构建产物不属于本轮项目")
            }
            return file
        }
        func checkRun(_ id: String) throws {
            _ = try BotRunBinding.requireMutation(runID:id,botID:bot.id,conversation:origin.chat,
                                                  project:origin.project,endpoint:origin.endpoint,store:store)
        }
        func accessible(_ item: BotItem) -> Bool {
            guard item.botID == bot.id else { return false }
            return BotItemHandoff.permits(item,project:origin.project,endpoint:origin.endpoint,
                                          fingerprint:origin.fingerprint,store:store)
        }
        func current() throws -> BotItem {
            guard let card = try BotItems.find(str("item_id"),store:store), accessible(card) else {
                throw Failure("找不到当前 Bot 和工作空间的任务")
            }
            return card
        }
        try runtime.validate()
        if name == "item_list" {
            let cards = try BotItems.list(botID:bot.id,store:store).filter { accessible($0) && $0.matches(str("query")) }
            let offset = args["offset"] as? Int ?? 0
            guard (0...cards.count).contains(offset) else { throw Failure("列表偏移无效") }
            return try json(["items":cards.dropFirst(offset).prefix(20).map(summary),"total":cards.count] as Object)
        }
        if name == "item_show" {
            return try store.transaction { try json(describe(current(),workspace:workspace,store:store)) }
        }
        let before = name == "item_create" ? nil : try current()
        let title = before?.title ?? str("title")
        var evidence = str("evidence")
        if name == "item_check", str("level") == "device", args["passed"] as? Bool == true {
            let question = Review(title:"确认真机验证结果",detail:"\(title)\n\(evidence)\n请填写真机、步骤和实际结果。",needsText:true)
            guard runtime.followUp == nil, let answer = await parent.operationReview(question) else {
                throw Failure("未确认真机结果，保留验收缺口")
            }
            evidence = answer
        } else if name == "item_assign" && str("bot_id") != "me" {
            guard let recipient = try store.bots().first(where:{ $0.id == str("bot_id") && $0.enabled }) else {
                throw Failure("接收 Bot 不可用")
            }
            let request = Review(title:"转交待办 · " + title,
                detail:"转交给 \(recipient.name)（\(recipient.id)）？接收方开启事件自动处理时将只读跟进，待办、评论和允许转交的附件会发送给接收模型。不会转移执行授权。",
                needsText:true,options:["转交"])
            guard let response = await parent.operationReview(request), ["转交","yes"].contains(response) else {
                throw Failure("未确认转交")
            }
        } else if let claim = runtime.followUp {
            // A foreground review has a revocable grant for this one card.
            // It does not need or inherit an interactive lead's full access.
            guard !parent.readOnly, !parent.isolated else { throw Failure("此会话不可更改待办") }
            try claim.authorize(name,args:args,store:store)
        } else {
            let operation = Review(title:"修改待办 · " + title,detail:name + "\n" + (try json(args)))
            guard await parent.permitsOperation(operation,policy:runtime.policy) else {
                throw Failure("未获批准，未修改待办")
            }
        }
        try await parent.validateAccess()
        return try store.transaction {
            try runtime.validate()
            if name == "item_create" {
                let runID = args["run_id"] as? String
                if let runID { try checkRun(runID) }
                let card = try BotDelivery.record(origin,title:title,detail:str("detail"),key:str("key"),runID:runID,store:store)
                return try json(summary(card))
            }
            let card = try current()
            guard card.revision == args["revision"] as? Int, card == before else { throw Failure("任务已更新，请先 item_show") }
            guard !card.status.closed || name == "item_comment" else { throw Failure("该待办已关闭") }
            if card.assignedToMe && name != "item_comment" { throw Failure("任务已交给用户") }
            if card.recipientGrant != nil && !["item_comment","item_cancel","item_assign"].contains(name) {
                throw Failure("已有接收方执行授权，请先等待完成或撤销授权")
            }
            let updated: BotItem
            switch name {
            case "item_comment": updated = try BotItems.comment(card,text:str("text"),store:store)
            case "item_assign":
                let target = str("bot_id")
                updated = try BotItems.assign(card,to:target == "me" ? nil : target,store:store)
                if updated.botID != bot.id {
                    _ = try BotMailbox.send(from:bot.id,to:updated.botID,kind:.status,subject:"收到转交任务",
                                            body:updated.title + "\n" + updated.id,key:"item-\(card.id)-\(updated.revision)",store:store)
                }
            case "item_cancel":
                updated = try BotItems.setStatus(card.id,status:.canceled,note:BotDelivery.checked(str("reason")),
                                                 revision:card.revision,store:store)
            case "item_complete": updated = try BotDelivery.complete(card,workspace:workspace,store:store)
            default:
                updated = try BotItems.mutate(card.id,revision:card.revision,store:store) { item in
                    var data = item.delivery ?? BotDelivery(origin:origin)
                    switch name {
                    case "item_update":
                        try item.update(title:args["title"] as? String ?? item.title,detail:args["detail"] as? String ?? item.detail)
                    case "item_start":
                        guard item.handoff == nil, item.creatorID == bot.id else {
                            throw Failure("转交待办须在接收方原卡单独授权，不能通过 item_start 接管")
                        }
                        guard item.linkedChatID == nil || item.linkedChatID == origin.chat else { throw Failure("请从关联会话启动") }
                        if let id = item.runID { try checkRun(id) }
                        guard item.paused != true else { throw Failure("请先在待办中解除暂停") }
                        data.generation = UUID()
                        data.claim = nil
                        data.origin = origin
                        data.wait = nil
                        data.reviews = 0
                        data.authorized = item.runID == nil
                        data.pendingReview = data.authorized
                        try item.setStatus(data.gates.isEmpty ? .working : .needsYou,note:"开始处理，任务组仍须单独授权")
                    case "item_wait":
                        data.generation = nil
                        let wait = try BotDelivery.Wait(reason:BotDelivery.checked(str("reason")),wake:BotDelivery.checked(str("wake")))
                        data.wait = wait
                        try item.setStatus(data.gates.isEmpty ? .waiting : .needsYou,note:wait.reason + "\n唤醒条件 · " + wait.wake)
                    case "item_goal":
                        guard let level = BotDelivery.Level(rawValue:str("level")), data.goals.count < 64 else { throw Failure("验证类型无效或目标过多") }
                        let goal = try BotDelivery.Goal(name:BotDelivery.checked(str("name"),limit:256),
                            criterion:BotDelivery.checked(str("criterion")),steps:BotDelivery.checked(str("steps")),required:level)
                        guard !data.goals.contains(where:{ $0.name == goal.name }) else { throw Failure("目标已存在，请查看原目标") }
                        data.goals.append(goal)
                        try item.record(.edit,"添加验收目标 · " + goal.name)
                    case "item_check":
                        guard let i = data.goals.firstIndex(where:{ $0.id == str("goal_id") }),
                              let level = BotDelivery.Level(rawValue:str("level")), let passed = args["passed"] as? Bool,
                              data.goals[i].checks.count < 100 else { throw Failure("目标或验证类型无效，或检验次数超限") }
                        let file = try (args["file"] as? String).map(deliveryFile)
                        if passed, file?.artifact == nil, data.goals[i].needsArtifact(for:evidence) {
                            throw Failure("请用 file 传入构建 IPA 相对路径，文字不能代替文件验收")
                        }
                        if passed, let target = file?.artifact,
                           let link = data.files.first(where:{ $0.path == target.path }), link.artifact != target {
                            throw Failure("文件与已关联版本不符，请先重新核验并关联正确版本")
                        }
                        let check = try BotDelivery.Check(date:Date(),level:level,passed:passed,
                                                          evidence:BotDelivery.checked(evidence,limit:4096),file:file)
                        data.goals[i].checks.append(check)
                        try item.record(.comment,"\(data.goals[i].name) · \(level.title) · \(passed ? "通过" : "未通过")\n" + check.evidence)
                    case "item_link":
                        let value = try BotDelivery.checked(str("value"))
                        switch str("kind") {
                        case "run":
                            try checkRun(value)
                            guard item.runID == nil, try !BotItems.all(store).contains(where:{ $0.runID == value }) else {
                                throw Failure("任务组已有卡片或当前卡片已关联其他组")
                            }
                            data.suspend()
                            item.runID = value
                        case "file":
                            let file = try deliveryFile(value)
                            data.files.removeAll { $0.path == value }
                            data.files.append(file)
                        case "commit":
                            guard workspace.mode == .project, BotDeliveryCommit.validSHA(value),
                                  try NativeSubagentGitCommitter().verifyCommitReachable(root:workspace.root,sha:value) else {
                                throw Failure("此提交不在本地工作树历史中")
                            }
                            if item.linksCommit(project:origin.project,sha:value,store:store) { return }
                            data.commits.append(value.lowercased())
                        default: throw Failure("只可关联 run、file 或 commit")
                        }
                        try item.record(.edit,"关联 \(str("kind")) · " + value)
                    default: throw Failure("未知待办操作")
                    }
                    item.delivery = data
                }
            }
            if name == "item_start" && updated.runID == nil { runtime.focus.itemID = updated.id }
            if runtime.followUp != nil && (name == "item_complete" || name == "item_wait") {
                runtime.focus.terminalRevision = updated.revision
            }
            return try json(summary(updated))
        }
    }
}
