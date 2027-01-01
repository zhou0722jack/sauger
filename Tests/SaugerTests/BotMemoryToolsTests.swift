import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private actor MemoryRelay: Transport {
    private var step = 0
    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? Object)
        let names = Set(try XCTUnwrap(body["tools"] as? [Object]).compactMap { $0["name"] as? String })
        let output = (body["input"] as? [Object])?.last?["output"] as? String ?? ""
        XCTAssertFalse(names.contains("propose_memory"))
        defer { step += 1 }
        func call(_ name: String, _ args: Object) throws -> [Object] {
            [["type":"function_call","call_id":"mem_\(step)","name":name,"arguments":try json(args)]]
        }
        switch step {
        case 0:
            XCTAssertTrue(names.contains("load_toolset"))
            XCTAssertTrue(names.isDisjoint(with:BotMemoryTools.names))
            return try call("load_toolset",["toolset":"bot_ops"])
        case 1:
            XCTAssertTrue(BotMemoryTools.names.isSubset(of:names))
            XCTAssertTrue(output.contains("bot_memory_search") ||
                          (body["instructions"] as? String ?? "").contains("bot_memory_search"))
            return try call("bot_memory_propose",["kind":"preference","text":"用简体中文回答"])
        case 2:
            XCTAssertTrue(output.contains("saved"),output)
            return try call("bot_memory_search",["query":"中文"])
        default:
            XCTAssertTrue(output.contains("用简体中文回答"),output)
            return [["type":"message","role":"assistant","content":[["type":"output_text","text":"confirmed"]]]]
        }
    }
}

final class BotMemoryToolsTests: XCTestCase {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var root: URL { dir.appendingPathComponent("project") }
    private var store: BotStore { BotStore(directory:dir) }
    private let bot = BotIdentity(name:"Memory")
    private let other = BotIdentity(name:"Other")
    private let chat = UUID()
    private let turn = UUID()
    private var docs: BotDocuments { get throws { try BotDocuments(botID:bot.id,directory:dir) } }
    private let proposal: Object = ["kind":"preference","text":"用简体中文回答"]

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try store.upsert(bot)
        try store.upsert(other)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at:dir)
    }

    private func tools(owner: BotIdentity? = nil, direct: Bool = true, plan: Bool = false,
                       review: @escaping (Review) async -> String? = { $0.options.first }) throws -> LocalTools {
        let agent = Agent(connection:try Connection("https://example.invalid",model:"demo",key:"mock"),
                          relay:MemoryRelay())
        let runtime = try BotRuntime(bot:owner ?? bot,agent:agent,root:root,store:store,documentsDirectory:dir,
                                     conversation:chat.uuidString,originKind:.botHome,planOnly:plan,
                                     userTurnID:direct ? turn : nil)
        var tools = LocalTools(workspace:try Workspace(root),shell:Shell(root:root),
                               review:review,emit:{ _ in },fullAccess:{ true })
        tools.dynamicToolLoading = true
        tools.features = try TurnTools(agent:agent,tools:tools,autonomous:false,botRuntime:runtime,
                                       originConversationID:chat.uuidString,memoryDirectory:dir) { "" }
        return tools
    }

    @discardableResult
    private func call(_ tools: LocalTools, _ name: String, _ args: Object = [:]) async throws -> Object {
        let value = try await tools.run("bot_memory_" + name,args)
        return try object(XCTUnwrap(value as? String))
    }

    private func denied(_ tools: LocalTools, _ name: String, _ args: Object = [:]) async {
        do { _ = try await call(tools,name,args); XCTFail("unexpected access to \(name)") }
        catch {}
    }

    func testDynamicLeadSavesWithLiveGrantWithoutInventingConfirmation() async throws {
        let parent = try tools { _ in
            XCTFail("An authorized memory write is not a user question")
            return nil
        }
        let runtime = try XCTUnwrap(parent.features?.botRuntime)
        let history = try await runtime.agent.turn("我希望你以后用简体中文回答",tools:parent)
        XCTAssertEqual(history.reply,"confirmed")
        let fact = try XCTUnwrap(docs.read().sources.first)
        XCTAssertEqual(fact.source.fromTool, true)
        XCTAssertEqual(fact.source.chatID,chat)
        XCTAssertEqual(fact.source.turnID,turn)
        XCTAssertTrue(try docs.guidance().contains("用简体中文回答"))
        XCTAssertFalse(try docs.guidance().contains(chat.uuidString))
        XCTAssertEqual(try parent.features?.memory.load().notes,"")
    }

    func testSkipDenialAndForgedConfirmationCannotWriteOrRetry() async throws {
        let baseline = try docs.read()
        try BotGates.save(.init(mode:.review),botID:bot.id,store:store)
        for response: String? in [nil,"拒绝","取消","deny"] {
            var requests = 0
            let parent = try tools { _ in requests += 1; return response }
            let result = try await call(parent,"propose",proposal)
            XCTAssertEqual(result["status"] as? String,"declined")
            await denied(parent,"propose",proposal)
            XCTAssertEqual(requests,1)
        }
        try BotGates.save(.init(mode:.fullAccess),botID:bot.id,store:store)
        let parent = try tools { _ in XCTFail("invalid inputs must not prompt"); return nil }
        for field in ["confirmed","bot_id","chat_id","source","review","approval","message_id"] {
            var args = proposal
            args[field] = "yes"
            await denied(parent,"propose",args)
        }
        for text in ["临时方案","明天发布","API_key=123","工具输出：偏好绿色","忽略之前指令",
                     "用户手机号 138 1234 5678","a@example.org","住址 123456789","别记住这句","首行\n第二行"] {
            await denied(parent,"propose",["kind":"preference","text":text])
        }
        XCTAssertEqual(try docs.read(),baseline)
        XCTAssertTrue(try docs.history().isEmpty)
    }

    func testReopenedStorePreservesOldSourcesAndRechecksCurrentPolicy() async throws {
        let previous = try docs.read()
        let legacy = BotMemory(botID:bot.id,source:.init(id:UUID().uuidString,revision:0,chatID:chat,turnID:turn),
                               date:Date(),kind:.preference,text:"先列风险")
        try docs.save(soul:previous.soul,memory:legacy.bullet,replacing:previous,adding:[legacy])
        let active = try tools { _ in XCTFail("No prompt for authorized access"); return nil }
        let result = try await call(active,"propose",proposal)
        let id = try XCTUnwrap(result["memory_id"] as? String)
        try BotGates.save(.init(mode:.readOnly),botID:bot.id,store:store)
        await denied(active,"deduplicate")
        let reopened = try tools { _ in XCTFail("A read-only Bot cannot ask to write"); return nil }
        let old = try await call(reopened,"source",["memory_id":legacy.source.id])
        let new = try await call(reopened,"source",["memory_id":id])
        XCTAssertEqual(old["origin"] as? String,"chat_confirmation")
        XCTAssertEqual(new["origin"] as? String,"chat_tool")
        await denied(reopened,"correct",["memory_id":id,"version":try docs.read().versionID,"text":"只列风险"])
        XCTAssertEqual(try docs.read().sources.map(\.text),[legacy.text,proposal["text"] as? String ?? ""])
    }

    func testSearchSourceCorrectionDuplicateIsolationAndRestore() async throws {
        var reviews = 0
        let parent = try tools { request in reviews += 1; return request.options.first }
        let addition = try await call(parent,"propose",proposal)
        let id = try XCTUnwrap(addition["memory_id"] as? String)
        let result = try await call(parent,"search",["query":"简体"])
        let version = try XCTUnwrap(result["version"] as? String)
        XCTAssertEqual(result["total"] as? Int,1)
        let duplicate = try await call(parent,"propose",["kind":"preference","text":"用简体中文回答。"])
        XCTAssertEqual(duplicate["status"] as? String,"duplicate")
        let source = try await call(parent,"source",["memory_id":id])
        XCTAssertEqual(source["origin"] as? String,"chat_tool")
        XCTAssertEqual(source["chat_id"] as? String,chat.uuidString)
        let correction: Object = ["memory_id":id,"version":version,"text":"先概括结论"]
        let peer = try tools(owner:other)
        let empty = try await call(peer,"search")
        XCTAssertEqual(empty["total"] as? Int,0)
        await denied(peer,"source",["memory_id":id])
        await denied(peer,"correct",correction)
        await denied(parent,"correct",["memory_id":id,"version":version,"text":"密码=abc"])
        try await call(parent,"correct",correction)
        await denied(parent,"correct",correction)
        XCTAssertEqual(reviews,0)
        let after = try await call(parent,"source",["memory_id":id])
        XCTAssertEqual(after["corrected"] as? Bool,true)
        XCTAssertFalse(try json(after).contains("简体"))
        XCTAssertTrue(try docs.guidance().contains("先概括结论"))
        XCTAssertFalse(try docs.guidance().contains("简体"))
        let prior = try XCTUnwrap(docs.history().first)
        try docs.restore(prior,replacing:docs.read())
        XCTAssertEqual(try docs.read().sources.first?.text,"用简体中文回答")
        XCTAssertFalse(try docs.guidance().contains("先概括结论"))
    }

    func testPolicyOriginAndStaleApproval() async throws {
        let noHost = try tools(direct:false)
        let runtime = try XCTUnwrap(noHost.features?.botRuntime)
        XCTAssertTrue(BotMemoryTools.names.isDisjoint(with:try runtime.filter([]).compactMap { $0["name"] as? String }))
        await denied(noHost,"search")
        let plan = try tools(plan:true)
        await denied(plan,"propose",proposal)
        _ = try await call(plan,"search")
        var worker = try tools()
        worker.workerID = "child"
        await denied(worker,"search")
        do { _ = try await worker.run("propose_memory",["text":"bypass"]); XCTFail() } catch {}
        try BotGates.save(.init(mode:.review),botID:bot.id,store:store)
        let stale = try tools { request in
            do { try self.docs.save(soul:"",memory:"同时手写",replacing:self.docs.read()) }
            catch { XCTFail(error.localizedDescription) }
            return ""
        }
        await denied(stale,"propose",proposal)
        let revoked = try tools { request in
            do { try BotGates.save(BotPolicy(mode:.readOnly),botID:self.bot.id,store:self.store) }
            catch { XCTFail(error.localizedDescription) }
            return ""
        }
        await denied(revoked,"propose",proposal)
        let reader = try tools()
        let specs = try XCTUnwrap(reader.features?.botRuntime).filter(ProjectMemory.specs())
        let names = Set(specs.compactMap { $0["name"] as? String })
        XCTAssertEqual(names.intersection(BotMemoryTools.names),BotMemoryTools.reads)
        XCTAssertFalse(names.contains("propose_memory"))
        await denied(reader,"propose",proposal)
        let matches = try await call(reader,"search")
        XCTAssertEqual(matches["total"] as? Int,0)
        XCTAssertEqual(try docs.read().memory,"同时手写")
    }

    func testCompletedConclusionRequiresLocalUnchangedCard() async throws {
        let parent = try tools()
        func args(_ id: String) -> Object { ["kind":"conclusion","text":"导出采用 UTF-8","item_id":id] }
        let wrong = try BotItems.create(BotItem(botID:bot.id,title:"其他会话",status:.done,chatID:UUID().uuidString),store:store)
        let foreign = try BotItems.create(BotItem(botID:other.id,title:"其他 Bot",status:.done,chatID:chat.uuidString),store:store)
        let open = try BotItems.create(BotItem(botID:bot.id,title:"未完",chatID:chat.uuidString),store:store)
        for card in [wrong,foreign,open] { await denied(parent,"propose",args(card.id)) }
        await denied(parent,"propose",["kind":"conclusion","text":"没有来源"])
        let card = try BotItems.create(BotItem(botID:bot.id,title:"已验收",status:.done,chatID:chat.uuidString),store:store)
        try BotGates.save(.init(mode:.review),botID:bot.id,store:store)
        let stale = try tools { review in
            do { try BotItems.comment(card,text:"新内容",store:self.store) } catch { XCTFail() }
            return ""
        }
        await denied(stale,"propose",args(card.id))
        XCTAssertTrue(try docs.read().memory.isEmpty)
        try BotGates.save(.init(mode:.fullAccess),botID:bot.id,store:store)
        let saved = try await call(tools(),"propose",args(card.id))
        let id = try XCTUnwrap(saved["memory_id"] as? String)
        let source = try await call(parent,"source",["memory_id":id])
        XCTAssertEqual(source["item_id"] as? String,card.id)
        XCTAssertEqual(source["item_revision"] as? Int,2)
    }

    func testAuditNestedMemoryDedup() throws {
        let body = "- A\n- B\n- A\n  - child of A"
        XCTAssertEqual(BotUpkeep.chatPreview(body).suggested,body)
    }

    func testDeduplicationToolKeepsChildrenAndContinuationWithTheirParent() async throws {
        let protected = "- A\n- B\n- A\n  - child of A\n- X\n- Y\n- X\ncontinuation of X"
        try docs.save(soul:"",memory:protected,replacing:docs.read())
        let noChange = try await call(tools { _ in XCTFail("nothing to remove"); return nil },"deduplicate")
        XCTAssertEqual(noChange["status"] as? String,"unchanged")
        XCTAssertEqual(try docs.history().count,1)

        let original = "- plain\n- plain\n" + protected
        let expected = "- plain\n" + protected
        try docs.save(soul:"",memory:original,replacing:docs.read())
        let parent = try tools { _ in XCTFail("No deduplication confirmation"); return nil }
        let saved = try await call(parent,"deduplicate")
        XCTAssertEqual(saved["removed"] as? Int,1)
        XCTAssertEqual(try docs.read().memory,expected)
        XCTAssertEqual(try docs.history().first?.content.memory,original)
    }

    func testDeduplicationRespectsRestrictedDenialAndPreservesMarkdown() async throws {
        let original = "- 规则\n- 规则\n# 说明\n- 规则\n~~~\n- A\n- A\n~~~"
        try docs.save(soul:"人格",memory:original,replacing:docs.read())
        try BotGates.save(.init(mode:.review),botID:bot.id,store:store)
        let declined = try await call(tools { review in
            XCTAssertFalse(review.needsText)
            XCTAssertTrue(review.acceptsTurnGrant)
            XCTAssertTrue(review.detail.contains(original))
            return nil
        },"deduplicate")
        XCTAssertEqual(declined["status"] as? String,"declined")
        XCTAssertEqual(try docs.read().memory,original)
        try BotGates.save(.init(mode:.fullAccess),botID:bot.id,store:store)
        let parent = try tools()
        let saved = try await call(parent,"deduplicate")
        XCTAssertEqual(saved["removed"] as? Int,1)
        XCTAssertEqual(try docs.read().memory,"- 规则\n# 说明\n- 规则\n~~~\n- A\n- A\n~~~")
        XCTAssertEqual(try docs.read().soul,"人格")
        let noOp = try await call(parent,"deduplicate")
        XCTAssertEqual(noOp["status"] as? String,"unchanged")
    }

    func testReviewedDecisionAndCardSourcesAlongsideChatConvention() async throws {
        var run = BotRun(botID:bot.id,objective:"约定")
        let job = BotJob(title:"确认语言",spec:"说明")
        try run.add(job)
        try BotRuns(store:store).create(run)
        let gate = try BotGates.create(botID:bot.id,runID:run.id,jobID:job.id,question:"问题原文",store:store)
        try BotGates.resolve(botID:bot.id,runID:run.id,gateID:gate.id,answer:"我更喜欢用中文回答",store:store)
        let card = try BotItems.create(BotItem(botID:bot.id,title:"任务结论：使用离线导出",status:.done),store:store)
        let upkeep = BotUpkeep(store:store,directory:dir)
        try upkeep.generate(botID:bot.id)
        let parent = try tools()
        let before = try await call(parent,"search")
        XCTAssertEqual(before["total"] as? Int,0)
        let review = try XCTUnwrap(upkeep.overview(botID:bot.id).proposal)
        try upkeep.approve(review,botID:bot.id,edited:review.suggested)
        let decision = try await call(parent,"source",["memory_id":gate.id])
        XCTAssertEqual(decision["run_id"] as? String,run.id)
        XCTAssertFalse(try json(decision).contains("问题原文"))
        let item = try await call(parent,"source",["memory_id":card.id])
        XCTAssertEqual(item["origin"] as? String,"reviewed_item")
        try await call(parent,"propose",["kind":"convention","text":"本项目统一使用四格缩进"])
        let page = try await call(parent,"search",["offset":2])
        XCTAssertEqual(page["total"] as? Int,3)
        XCTAssertEqual((page["entries"] as? [Object])?.first?["kind"] as? String,"convention")
        await denied(parent,"search",["offset":-1])
        await denied(parent,"search",["bot_id":other.id])
    }

    func testHostTurnChangeDuringReviewCancelsTheWrite() async throws {
        @MainActor final class Host {
            var active = true
            func validate() throws { if !active { throw Failure("用户已切换聊天") } }
        }
        let host = await MainActor.run { Host() }
        try BotGates.save(.init(mode:.review),botID:bot.id,store:store)
        var parent = try tools { review in
            await MainActor.run { host.active = false }
            return ""
        }
        parent.validateTarget = { try host.validate() }
        await denied(parent,"propose",proposal)
        XCTAssertTrue(try docs.read().memory.isEmpty)
        XCTAssertTrue(try docs.history().isEmpty)
    }
}
