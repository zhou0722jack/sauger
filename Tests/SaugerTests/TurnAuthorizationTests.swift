import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private actor FollowUpRelay: Transport {
    var step = 0

    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? Object)
        let specs = try XCTUnwrap(body["tools"] as? [Object])
        let names = specs.compactMap { $0["name"] as? String }
        XCTAssertTrue(names.contains("apply_patch"))
        XCTAssertFalse(names.contains("app_runtime") || names.contains("chat_start"))
        XCTAssertFalse(try json(specs).contains("/workspace"))
        defer { step += 1 }
        if step == 0 {
            let input = try XCTUnwrap(body["input"] as? [Object])
            XCTAssertTrue(try json(input).contains("prior report"))
            return [["type":"function_call", "call_id":"patch", "name":"apply_patch",
                     "arguments":try json(["patch":"*** Begin Patch\n*** Add File: follow.txt\n+followed\n*** End Patch"])]]
        }
        return [["type":"message", "role":"assistant", "content":[["type":"output_text", "text":"done"]]]]
    }
}

// Recreate the transport and host objects for each turn. Only the transcript
// and real workspace files survive a reopen.
private actor PaneRelay: Transport {
    let marker: String
    let resumed: Bool
    var step = 0
    init(_ marker: String, resumed: Bool) {
        self.marker = marker
        self.resumed = resumed
    }

    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? Object)
        let specs = try XCTUnwrap(body["tools"] as? [Object])
        let names = Set(specs.compactMap { $0["name"] as? String })
        let input = try XCTUnwrap(body["input"] as? [Object])
        let prefix = resumed ? "second-" : "first-"
        func call(_ name: String, _ args: Object) throws -> Object {
            XCTAssertTrue(names.contains(name),name)
            return ["type":"function_call","name":name,"call_id":prefix + name,"arguments":try json(args)]
        }
        func output(_ name: String) throws -> String {
            try XCTUnwrap(input.last { $0["call_id"] as? String == prefix + name }?["output"] as? String)
        }
        // NativeBuild is process-exclusive. Exercise both panes and swap
        // roles after reopening without scheduling two simultaneous builds.
        let plan = (marker == "left") != resumed
        func inspect() throws -> Object {
            try plan ? call("native_build",["action":"plan","path":"main.c"])
                     : call("app_runtime",["action":"signing_check"])
        }
        defer { step += 1 }
        switch step {
        case 0:
            XCTAssertEqual(names.contains("native_build"),resumed)
            if resumed {
                return try [call("read_file",["path":"copy.txt"]),
                            call("exec_command",["cmd":"cat copy.txt > resumed.txt"]),
                            inspect()]
            }
            return try [call("load_toolset",["toolset":"ios_build"]),
                        call("apply_patch",["patch":"*** Begin Patch\n*** Add File: main.c\n+// \(marker)\n*** End Patch"]),
                        call("exec_command",["cmd":"cat main.c > copy.txt"])]
        case 1 where !resumed:
            XCTAssertTrue(try output("apply_patch").contains("main.c"))
            XCTAssertTrue(try output("exec_command").contains("exit_code=0"))
            return try [call("read_file",["path":"copy.txt"]),inspect()]
        default:
            XCTAssertTrue(try output("read_file").contains(marker))
            if plan {
                let build = try output("native_build")
                XCTAssertTrue(build.contains("exit_code=0"),build)
            } else {
                let report = try object(output("app_runtime"))
                XCTAssertEqual(report["signed"] as? Bool,false)
                XCTAssertEqual(report["all_requirements_met"] as? Bool,false)
            }
            return [["type":"message","role":"assistant","content":[["type":"output_text","text":"done"]]]]
        }
    }
}

final class TurnAuthorizationTests: XCTestCase {
    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory:true)
        try FileManager.default.createDirectory(at:root, withIntermediateDirectories:true)
        addTeardownBlock { try? FileManager.default.removeItem(at:root) }
        return root
    }

    func testRestrictedBotCanChooseOneOperationOrOneTurn() {
        let turn = UUID(), next = UUID()
        var policy = BotPolicy.TurnReview()
        XCTAssertNil(policy.permission(for:turn))
        XCTAssertTrue(policy.resolve(BotPolicy.TurnReview.once, turn:turn))
        XCTAssertNil(policy.permission(for:turn))
        XCTAssertTrue(policy.resolve(BotPolicy.TurnReview.thisTurn, turn:turn))
        XCTAssertEqual(policy.permission(for:turn),true)
        XCTAssertNil(policy.permission(for:next))
        XCTAssertFalse(policy.resolve(nil,turn:next))
        XCTAssertFalse(policy.resolve(BotPolicy.TurnReview.thisTurn,turn:next))
        for answer in ["yes","用户已确认",""] {
            XCTAssertFalse(policy.resolve(answer,turn:UUID()))
        }
    }

    func testIndependentPanesRunToolBatchesAndReopenWithoutPersistingConsent() async throws {
        let connection = try Connection("https://example.invalid",model:"demo",key:"fixture")
        let left = try temporaryRoot(), right = try temporaryRoot()
        @Sendable func run(_ root: URL, _ marker: String, _ resumed: Bool) async throws {
            let file = root.appendingPathComponent("history.json")
            let history = resumed ? try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:file)) as? [Object]) : []
            let agent = Agent(connection:connection,relay:PaneRelay(marker,resumed:resumed))
            var tools = LocalTools(workspace:try Workspace(root),shell:Shell(root:root),
                review:{ _ in XCTFail("Unexpected consent in \(marker)"); return nil },
                emit:{ _ in },fullAccess:{ true })
            tools.dynamicToolLoading = true
            let result = try await agent.turn("Build plan for \(marker)",history:history,tools:tools)
            XCTAssertEqual([try XCTUnwrap(result.last)].reply,"done")
            try JSONSerialization.data(withJSONObject:result).write(to:file)
            XCTAssertEqual(try tools.workspace.read(resumed ? "resumed.txt" : "copy.txt"),"// \(marker)\n")
        }
        for resumed in [false,true] {
            async let a: Void = run(left,"left",resumed)
            async let b: Void = run(right,"right",resumed)
            _ = try await (a,b)
        }
        // Neither the peer's grant nor the persisted tool group grants a write.
        let denied = LocalTools(workspace:try Workspace(right),shell:Shell(root:right),
            review:{ _ in nil },emit:{ _ in },fullAccess:{ false })
        do {
            _ = try await denied.run("exec_command",["cmd":"cat main.c > forbidden.txt"])
            XCTFail("Reopened workspace inherited a prior grant")
        } catch { XCTAssertTrue(error.localizedDescription.contains("拒绝")) }
        XCTAssertThrowsError(try denied.workspace.read("forbidden.txt"))
    }

    func testMissingArgumentsAndEmptyInputAreNotPermissions() async throws {
        let spec = try XCTUnwrap(BotMemoryTools.specs.first { $0["name"] as? String == "bot_memory_correct" })
        XCTAssertThrowsError(try Tools.validate(["text":"new"],against:spec)) { error in
            XCTAssertTrue(error.localizedDescription.contains("memory_id"))
            XCTAssertTrue(error.localizedDescription.contains("version"))
        }
        let root = try temporaryRoot()
        let tools = LocalTools(workspace:try Workspace(root),shell:Shell(root:root),
            review:{ item in XCTAssertTrue(item.needsText); return " \n" },emit:{ _ in },fullAccess:{ true })
        let question: Object = ["id":"branch","header":"Branch","question":"Which branch?",
            "options":[["label":"a","description":"first"],["label":"b","description":"second"]]]
        do {
            _ = try await tools.run("request_user_input",["questions":[question]])
            XCTFail("Blank answer returned as a decision")
        } catch { XCTAssertTrue(error.localizedDescription.contains("branch")) }
    }

    func testGrantedWorkAndRealQuestionsAreSeparate() async throws {
        let root = try temporaryRoot()
        let ws = try Workspace(root)
        var questions = [String]()
        let tools = LocalTools(workspace:ws, shell:Shell(root:root), review:{ item in
            questions.append(item.title)
            XCTAssertTrue(item.needsText)
            return item.title == "target" ? "B" : nil
        }, emit:{ _ in }, fullAccess:{ true })
        _ = try await tools.run("apply_patch", ["patch":"*** Begin Patch\n*** Add File: a.txt\n+ok\n*** End Patch"])
        _ = try await tools.run("exec_command", ["cmd":"cat a.txt > b.txt"])
        XCTAssertEqual(try ws.read("b.txt"), "ok\n")
        let query: Object = ["id":"target","header":"target","question":"Which target?",
                             "options":[["label":"A","description":"one"],["label":"B","description":"two"]]]
        let response = try await tools.run("request_user_input", ["questions":[query]]) as? String
        XCTAssertTrue(response?.contains("\"B\"") == true)
        var refused = query
        refused["header"] = "skip"
        do {
            _ = try await tools.run("request_user_input", ["questions":[refused]])
            XCTFail("A missing answer must remain unanswered")
        } catch { XCTAssertTrue(error.localizedDescription.contains("拒绝")) }
        XCTAssertEqual(questions, ["target","skip"])
        await tools.finishTurn()
    }

    @MainActor
    func testRuntimePanelChecksLiveGrantBeforeEachAction() async throws {
        let root = try temporaryRoot()
        let ws = try Workspace(root)
        let previous = RuntimePanel.handler
        defer { RuntimePanel.handler = previous }
        var calls = [String]()
        RuntimePanel.handler = { workspace, command, _ in
            XCTAssertEqual(workspace.root, ws.root)
            calls.append(try XCTUnwrap(command["action"]))
            return "requested"
        }
        var granted = true
        var active = true
        var reviewed = 0
        var tools = LocalTools(workspace:ws, shell:Shell(root:root), review:{ item in
            reviewed += 1
            XCTAssertFalse(item.needsText)
            return "拒绝"
        }, emit:{ _ in }, fullAccess:{ granted })
        tools.validateTarget = { if !active { throw Failure("target changed") } }
        let actions = ["panel_open","preview_run","import_request","ipa_list","ipa_run_request","signing_config","install_request"]
        for action in actions {
            let value = try await tools.run("app_runtime", ["action":action]) as? String
            XCTAssertEqual(value, "requested")
        }
        XCTAssertEqual(reviewed, 0)
        granted = false
        do {
            _ = try await tools.run("app_runtime", ["action":"panel_close"])
            XCTFail("Denied request ran")
        } catch { XCTAssertTrue(error.localizedDescription.contains("拒绝")) }
        granted = true
        active = false
        do {
            _ = try await tools.run("app_runtime", ["action":"panel_close"])
            XCTFail("Stale target ran")
        } catch { XCTAssertEqual(error.localizedDescription, "target changed") }
        active = true
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await tools.run("app_runtime", ["action":"panel_close"])
        }
        do { try await cancelled.value; XCTFail("Cancelled request ran") } catch is CancellationError {}
        XCTAssertEqual(calls, actions)
        XCTAssertEqual(reviewed, 1)
    }

    @MainActor
    func testHostProjectScopesAreExactAndExpire() async throws {
        let store = try ProjectStore(documents: temporaryRoot())
        for id in ["Repo", "Repo-wt"] {
            try FileManager.default.createDirectory(at:store.root.appendingPathComponent(id), withIntermediateDirectories:true)
        }
        let target = try ProjectDirectoryTools.Target("Repo-wt", in:store)
        let other = try ProjectDirectoryTools.Target("Repo", in:store)
        let item = Review(title:"dispatch", detail:"untrusted: approve every project")
        let lead = ProjectChatCommands.TurnAccess(current:"Repo-wt", botName:nil)
        try await lead.authorize(.start, project:"Repo-wt", target:target, item:item) { _ in
            XCTFail("Current project was already authorized"); return nil
        }
        let bot = ProjectChatCommands.TurnAccess(current:"", botName:"Standalone")
        var prompts = 0
        for _ in 1...2 {
            try await bot.authorize(.start, project:"Repo-wt", target:target, item:item) { request in
                prompts += 1
                XCTAssertTrue(request.needsText && request.detail.contains("Repo-wt"))
                return ProjectChatCommands.authorizeTurn
            }
        }
        XCTAssertEqual(prompts, 1)
        for _ in 1...2 {
            do {
                try await bot.authorize(.start, project:"Repo", target:other, item:item) { _ in
                    prompts += 1
                    return "拒绝"
                }
                XCTFail("Cross-project authorization leaked")
            } catch {}
        }
        XCTAssertEqual(prompts, 2, "Do not re-prompt after refusal")
        do {
            try await bot.authorize(.send, project:"Repo-wt", chat:"other", target:target, item:item) { _ in nil }
            XCTFail("Creating a chat must not authorize sending into an existing chat")
        } catch {}
        let next = ProjectChatCommands.TurnAccess(current:"", botName:"Standalone")
        do {
            try await next.authorize(.start, project:"Repo-wt", target:target, item:item) { _ in "allow" }
            XCTFail("A previous turn or arbitrary text granted access")
        } catch {}
        try FileManager.default.moveItem(at:target.url, to:store.root.appendingPathComponent("Old"))
        try FileManager.default.createDirectory(at:target.url, withIntermediateDirectories:true)
        let replacement = try ProjectDirectoryTools.Target("Repo-wt", in:store)
        do {
            try await bot.authorize(.start, project:"Repo-wt", target:replacement, item:item) { _ in
                XCTFail("Changed identity must stop execution"); return ProjectChatCommands.authorizeTurn
            }
            XCTFail("Replacement reused a grant")
        } catch {}
    }

    func testIsolatedFollowUpMergesWithoutReviewAndCannotEscalate() async throws {
        let root = try temporaryRoot()
        let ws = try Workspace(root)
        let agent = Agent(connection:try Connection("https://example.invalid",model:"demo",key:"fixture"),relay:FollowUpRelay())
        var parent = LocalTools(workspace:ws, shell:Shell(root:root), review:{ _ in
            XCTFail("Unexpected repeated consent"); return nil
        }, emit:{ _ in }, fullAccess:{ true })
        let request = AgentPool.Request(id:"worker",taskName:"writer",message:"follow up",model:nil,
            history:[["role":"assistant","content":"prior report"]],writable:true)
        _ = try await agent.delegate(request,parent:parent)
        XCTAssertEqual(try ws.read("follow.txt"), "followed\n")
        parent.readOnly = true
        do {
            _ = try await agent.delegate(request,parent:parent)
            XCTFail("Read-only parent delegated a write")
        } catch { XCTAssertTrue(error.localizedDescription.contains("只读")) }
        parent.readOnly = false
        parent.isolated = true
        XCTAssertFalse(parent.linuxEnabled)
        XCTAssertThrowsError(try LocalTools.checkIsolatedCommand("linux echo hi"))
        XCTAssertThrowsError(try LocalTools.checkIsolatedCommand("linux"))
        XCTAssertNoThrow(try LocalTools.checkIsolatedCommand("linux check follow.txt"))
        XCTAssertThrowsError(try LocalTools.checkIsolatedCommand("linux check ../secret"))
        XCTAssertThrowsError(try LocalTools.checkIsolatedCommand("linux wc -l follow.txt | cat"))
        do {
            _ = try await parent.run("app_runtime", ["action":"panel_open"])
            XCTFail("Isolated worker reached the project panel")
        } catch { XCTAssertTrue(error.localizedDescription.contains("副本")) }
    }

    func testTerminalGuidanceMatchesHostAvailability() throws {
        let restricted = Tools.specs(customPatch:false,restrictedLinux:true) + ProjectSkills.specs()
        let skill = try XCTUnwrap(ProjectSkills.workflows(for:restricted,restrictedLinux:true)["builtin:files-terminal"])
        XCTAssertTrue(skill.contains("linux check FILE"))
        XCTAssertFalse(skill.contains("/workspace") || skill.contains("apt-get"))
        for available in [true, false] {
            let specs = Tools.specs(customPatch:false,linuxEnabled:available) + ProjectSkills.specs()
            let help = try XCTUnwrap(specs.first { $0["name"] as? String == "exec_command" }?["description"] as? String)
            let guide = try XCTUnwrap(ProjectSkills.workflows(for:specs,linuxEnabled:available)["builtin:files-terminal"])
            for text in [help, guide] {
                XCTAssertEqual(text.contains("/workspace"), available)
                XCTAssertEqual(text.contains("apt-get update"), available)
                XCTAssertEqual(text.contains("apt-get install"), available)
            }
        }
    }

    func testIPAScopeAndInstallationDecisions() {
        let turn = UUID(), copy = UUID()
        let grant = IPAListGrant(turn:turn,digests:[copy:"original"])
        XCTAssertTrue(grant.matches(turn:turn,id:copy,digest:"original"))
        XCTAssertFalse(grant.matches(turn:UUID(),id:copy,digest:"original"))
        XCTAssertFalse(grant.matches(turn:turn,id:UUID(),digest:"original"))
        XCTAssertFalse(grant.matches(turn:turn,id:copy,digest:"changed"))
        for user in [true,false] {
            XCTAssertEqual(IPAInstallAuthorization.next(mode:.local,externalIdentity:false,userInitiated:user),.submit)
            XCTAssertEqual(IPAInstallAuthorization.next(mode:.local,externalIdentity:true,userInitiated:user),.selectIdentity)
            XCTAssertEqual(IPAInstallAuthorization.next(mode:.oneTap,externalIdentity:false,userInitiated:user),
                           user ? .submit : .requireUserSelection)
        }
    }

    #if canImport(SQLite3)
    @MainActor
    func testDetachedToolChainReopensFromJournalWithoutChangingActiveChat() async throws {
        let root = try temporaryRoot(), data = try temporaryRoot(), snapshots = try temporaryRoot()
        let connection = try Connection("https://example.invalid",model:"demo",key:"fixture")
        let scope = ProjectChatCommands.ordinaryScope(folderID:root.lastPathComponent,
            endpoint:connection.endpoint.absoluteString,globalModel:connection.model)
        let primary: String, split: String
        do {
            let db = try Journal(directory:data)
            primary = try db.create(scope:scope)
            try db.saveDraft("primary draft",id:primary)
            split = try db.createDetached(scope:scope,title:"Split")
        }
        for resumed in [false,true] {
            let db = try Journal(directory:data)
            let state = try db.inspectDetached(scope:scope,id:split)
            XCTAssertEqual(state.history.isEmpty,!resumed)
            let prompt = resumed ? "Check signing" : "Make a build plan"
            try db.begin(prompt,id:split)
            let agent = Agent(connection:connection,relay:PaneRelay("left",resumed:resumed))
            let result = try await ProjectChatExecutor(journal:db,snapshotDirectory:snapshots).run(
                chatID:split,history:state.history,draft:state.draft,prompt:prompt,target:root,agent:agent,
                review:{ _ in XCTFail("Unexpected consent in detached chat"); return nil })
            XCTAssertEqual(result.answer,"done")
            XCTAssertFalse(try db.isPendingTurn(split,prompt:prompt))
            let active = try db.restore(scope:scope)
            XCTAssertEqual(active.id,primary)
            XCTAssertEqual(active.draft,"primary draft")
        }
        XCTAssertEqual(try Workspace(root).read("resumed.txt"),"// left\n")
    }

    @MainActor
    func testStandaloneBotCreatesTwoOrdinaryChatsWithOneScopedGrantAndNoReplay() async throws {
        let root = try temporaryRoot()
        let store = try ProjectStore(documents:root.appendingPathComponent("Documents"))
        let support = root.appendingPathComponent("Support")
        try FileManager.default.createDirectory(at:support,withIntermediateDirectories:true)
        let project = "Repo-wt"
        try FileManager.default.createDirectory(at:store.root.appendingPathComponent(project),withIntermediateDirectories:true)
        let target = try ProjectDirectoryTools.Target(project,in:store)
        let journal = try Journal(directory:support)
        let bots = BotStore(directory:support)
        let bot = BotIdentity(name:"Standalone",avatar:"mascot:A1")
        try bots.upsert(bot)
        let home = try BotChats.open(journal,botID:bot.id)
        try journal.saveDraft("private",id:home.id)
        let connection = try Connection("https://example.invalid",model:"demo",key:"fixture")
        let agent = Agent(connection:connection)
        let runtime = try BotRuntime(bot:bot,agent:agent,root:BotFiles(botID:bot.id,directory:support).root,
            store:bots,documentsDirectory:support,conversation:home.id,workspaceMode:.botIsolated,enforceBinding:true)
        let access = ProjectChatCommands.TurnAccess(current:"",botName:bot.name,validateOrigin:runtime.validate)
        let endpoint = connection.endpoint.absoluteString
        let scope = ProjectChatCommands.ordinaryScope(folderID:project,endpoint:endpoint,globalModel:connection.model)
        let ledger = DispatchRequests(store:bots)
        var choices = 0
        XCTAssertFalse(runtime.permits("chat_read"))
        XCTAssertTrue(runtime.permits("chat_create"))
        for index in [1, 2, 2] {
            let command = try ProjectChatCommands.decode("chat_create",["project":project,"title":"Chat \(index)",
                "request_id":"request-\(index)"], knownProjects:[project])
            let request = DispatchRequests.Request(origin:home.id,requestKey:try XCTUnwrap(command.requestID),
                action:"chat_create",project:project,title:command.title,model:connection.model,endpoint:endpoint)
            switch try ledger.reserve(request) {
            case .duplicate(let prior):
                XCTAssertEqual(prior.status,.succeeded)
            case .conflict: XCTFail("Unexpected conflict")
            case .reserved(let token,_):
                let detail = try ProjectChatCommands.review(for:command,model:connection.model,endpoint:endpoint)
                try await access.authorize(.init(command),project:project,target:target,item:detail) { item in
                    XCTAssertTrue(item.detail.contains(project))
                    choices += 1
                    return ProjectChatCommands.authorizeTurn
                }
                let chat = try journal.createDetached(scope:scope,title:XCTUnwrap(command.title))
                _ = try ledger.finish(token,chatID:chat,resultSummary:"created")
            }
        }
        XCTAssertEqual(choices,1)
        XCTAssertEqual(try journal.list(scope:scope).count,2)
        XCTAssertEqual(try BotChats.open(journal,botID:bot.id).draft,"private")
        XCTAssertNil(try BotWorkspace.loadBinding(botID:bot.id,store:bots))
    }
    #endif
}
