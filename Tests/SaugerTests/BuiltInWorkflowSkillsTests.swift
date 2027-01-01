import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

/// Scripted offline relay that executes a predetermined sequence of tool calls
/// and verifies request-level instructions, tool schemas, and tool outputs.
private actor ScriptedSkillRelay: Transport {
    final class State: @unchecked Sendable {
        var strings = [String: String]()
        var ints = [String: Int]()
    }

    struct Step {
        let verify: @Sendable ([String], String, String, State) throws -> Void
        let response: @Sendable (String, State) throws -> [Object]

        init(
            verify: @escaping @Sendable ([String], String, String) throws -> Void,
            response: @escaping @Sendable (String) throws -> [Object]
        ) {
            self.verify = { names, inst, out, _ in try verify(names, inst, out) }
            self.response = { out, _ in try response(out) }
        }

        init(
            verifyState: @escaping @Sendable ([String], String, String, State) throws -> Void,
            responseState: @escaping @Sendable (String, State) throws -> [Object]
        ) {
            self.verify = verifyState
            self.response = responseState
        }
    }

    private let steps: [Step]
    private var index = 0
    let state = State()
    private(set) var outputs = [String]()
    private(set) var lastInstructions = ""

    init(_ steps: [Step]) {
        self.steps = steps
    }

    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? Object)
        let specs = body["tools"] as? [Object] ?? []
        let names = specs.compactMap { $0["name"] as? String }
        let instructions = body["instructions"] as? String ?? ""
        let input = body["input"] as? [Object] ?? []
        let lastOutput = input.last?["output"] as? String ?? ""
        if !lastOutput.isEmpty { outputs.append(lastOutput) }
        lastInstructions = instructions

        guard index < steps.count else {
            return [["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "done"]]]]
        }
        let step = steps[index]
        index += 1
        try step.verify(names, instructions, lastOutput, state)
        return try step.response(lastOutput, state)
    }
}

private func skillToolCall(_ id: String, _ name: String, _ args: Object = [:]) throws -> [Object] {
    [["type": "function_call", "call_id": id, "name": name, "arguments": try json(args)]]
}

private func skillReply(_ text: String) -> [Object] {
    [["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]]
}

final class BuiltInWorkflowSkillsTests: XCTestCase {
    private var base: URL!
    private var root: URL!
    private var standaloneRoot: URL!
    private var store: BotStore!
    private var bot: BotIdentity!
    private var peer: BotIdentity!
    private var chatID: Foundation.UUID!
    private var turnID: Foundation.UUID!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("sauger-builtin-skills-" + Foundation.UUID().uuidString, isDirectory: true)
        root = base.appendingPathComponent("ProjectA", isDirectory: true)
        standaloneRoot = base.appendingPathComponent("StandaloneBot", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: standaloneRoot, withIntermediateDirectories: true)
        store = BotStore(directory: base)
        bot = BotIdentity(name: "SaugerBot", purpose: "验证内置技能")
        peer = BotIdentity(name: "PeerBot", purpose: "接收转交待办")
        try store.upsert(bot)
        try store.upsert(peer)
        chatID = Foundation.UUID()
        turnID = Foundation.UUID()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    private func makeBotEnvironment(
        relay: Transport,
        workspaceMode: Workspace.Mode = .project,
        policy: BotPolicy = BotPolicy(mode: .fullAccess, canDelegate: true),
        conversation: String? = nil,
        planOnly: Bool = false,
        directTurn: Bool = true,
        followUp: BotDelivery.Claim? = nil,
        review: @escaping (Review) async -> String? = { $0.options.first ?? "yes" }
    ) throws -> (agent: Agent, runtime: BotRuntime, tools: LocalTools) {
        try BotGates.save(policy, botID: bot.id, store: store)
        let dir = workspaceMode == .project ? root! : standaloneRoot!
        let fp = try BotWorkspace.directoryFingerprint(dir)
        let config = try Connection("https://example.invalid", model: "demo", key: "mock")
        let agent = Agent(connection: config, relay: relay)
        let conv = conversation ?? chatID.uuidString
        let runtime = try BotRuntime(
            bot: bot,
            agent: agent,
            root: dir,
            store: store,
            documentsDirectory: base,
            conversation: conv,
            originKind: .botHome,
            workspaceMode: workspaceMode,
            expectedRootFingerprint: fp,
            planOnly: planOnly,
            followUp: followUp,
            userTurnID: directTurn ? turnID : nil
        )
        let ws = try Workspace(dir, mode: workspaceMode)
        var tools = LocalTools(
            workspace: ws,
            shell: Shell(root: dir, enabled: true, workspaceMode: workspaceMode),
            review: review,
            emit: { _ in },
            fullAccess: { policy.autoApprove }
        )
        tools.dynamicToolLoading = true
        tools.features = try TurnTools(
            agent: agent,
            tools: tools,
            autonomous: false,
            botRuntime: runtime,
            originConversationID: conv,
            memoryDirectory: base
        ) { "" }
        return (agent, runtime, tools)
    }

    // MARK: - 1. Schema Alignment & Safety Invariants

    func testAllEightSkillsMatchRealToolSchemasAndExcludeDesktopOrExternalEntries() throws {
        let (_, runtime, _) = try makeBotEnvironment(relay: ScriptedSkillRelay([]))
        let baseSpecs = Tools.specs(customPatch: false, shellEnabled: true)
            + ProjectSkills.specs()
            + ProjectDirectoryTools.specs()
            + ProjectChatCommands.specs()
            + AgentPool.specs
        let filteredSpecs = try runtime.filter(baseSpecs)
        let workflows = ProjectSkills.workflows(for: filteredSpecs)

        let expectedIDs: [BuiltInWorkflowSkills.SkillID] = [
            .items, .goals, .automations, .memory, .review, .recovery, .artifacts, .lookAround
        ]
        XCTAssertEqual(BuiltInWorkflowSkills.SkillID.allCases, expectedIDs)

        let forbiddenMarkers = [
            "orca orchestration", "orca terminal", "orca worktree", "orca browser",
            "orca computer", "worker_done", "orca_session_id",
            "mcp_call_tool", "mcp_list_servers", "github_push", "actions_dispatch"
        ]

        for skill in expectedIDs {
            let text = try XCTUnwrap(workflows[skill.builtinKey], "Missing workflow \(skill.builtinKey)")
            XCTAssertTrue(text.contains("# 内置技能 · \(skill.rawValue)（\(skill.chineseTitle)）"), skill.rawValue)
            XCTAssertTrue(text.contains("本轮授权范围："), skill.rawValue)
            for forbidden in forbiddenMarkers {
                XCTAssertFalse(text.lowercased().contains(forbidden), "\(skill.rawValue) should not mention \(forbidden)")
            }
        }

        // Verify exact real tool names & parameters appear in each specialized skill.
        let itemsText = try XCTUnwrap(workflows["builtin:items"])
        for token in ["item_list", "item_show", "item_create", "item_update", "item_comment",
                      "item_assign", "item_cancel", "item_start", "item_wait", "item_goal",
                      "item_check", "item_link", "item_complete", "revision", "key", "planned"] {
            XCTAssertTrue(itemsText.contains(token), "builtin:items missing \(token)")
        }

        let goalsText = try XCTUnwrap(workflows["builtin:goals"])
        for token in ["run_current", "run_create", "task_create", "dependencies", "run_execute",
                      "task_update", "gate_create", "gate_resolve", "item_goal", "item_wait", "item_complete"] {
            XCTAssertTrue(goalsText.contains(token), "builtin:goals missing \(token)")
        }

        let autoText = try XCTUnwrap(workflows["builtin:automations"])
        for token in ["schedule_list", "schedule_create", "schedule_update", "schedule_control",
                      "reminder", "task", "patrol", "after_seconds", "frequency", "item_wait", "前台", "合并为一次"] {
            XCTAssertTrue(autoText.contains(token), "builtin:automations missing \(token)")
        }

        let memText = try XCTUnwrap(workflows["builtin:memory"])
        for token in ["bot_memory_search", "bot_memory_source", "bot_memory_propose",
                      "bot_memory_correct", "bot_memory_deduplicate", "preference", "convention",
                      "conclusion", "declined", "隐私"] {
            XCTAssertTrue(memText.contains(token), "builtin:memory missing \(token)")
        }

        let reviewText = try XCTUnwrap(workflows["builtin:review"])
        for token in ["item_show", "item_check", "item_complete", "build_history", "worker_copy",
                      "差异与批注", "passed=false", "真机", "不得标为通过"] {
            XCTAssertTrue(reviewText.contains(token), "builtin:review missing \(token)")
        }

        let recoveryText = try XCTUnwrap(workflows["builtin:recovery"])
        for token in ["interrupted", "task_retry", "3 次", "2 次", "worker_abandon", "worker_release",
                      "request_show", "build_history", "副作用"] {
            XCTAssertTrue(recoveryText.contains(token), "builtin:recovery missing \(token)")
        }

        let artifactsText = try XCTUnwrap(workflows["builtin:artifacts"])
        for token in ["create_file_share_link", "expected_sha256", "artifact_sha256",
                      "item_link", "sauger-share://", "绝不自动上传", "NativeBuild-"] {
            XCTAssertTrue(artifactsText.contains(token), "builtin:artifacts missing \(token)")
        }

        let patrolText = try XCTUnwrap(workflows["builtin:look-around"])
        for token in ["patrol_scan", "patrol_list", "patrol_decide", "adopt", "ignore", "later",
                      "P0", "P1", "P2", "2000", "只读"] {
            XCTAssertTrue(patrolText.contains(token), "builtin:look-around missing \(token)")
        }

        // Synchronized BotItemTools guidance & spec verification.
        XCTAssertTrue(BotItemTools.guidance.contains("item_assign"))
        XCTAssertTrue(BotItemTools.guidance.contains("item_cancel"))
        let itemCheckSpec = try XCTUnwrap(BotItemTools.specs().first { $0["name"] as? String == "item_check" })
        XCTAssertTrue((itemCheckSpec["description"] as? String ?? "").contains("device"))
    }

    // MARK: - 2. Full Permission Matrix (Allow & Deny)

    func testPermissionMatrixAcrossAllSessionModes() throws {
        let baseSpecs = Tools.specs(customPatch: false, shellEnabled: true) + ProjectSkills.specs()

        // A. Bound Project Bot (ReadOnly): all 8 present in strictly read-only scope; zero mutating tools listed in authorized scope!
        let (_, readOnlyRuntime, _) = try makeBotEnvironment(
            relay: ScriptedSkillRelay([]),
            policy: BotPolicy(mode: .readOnly, canDelegate: false)
        )
        let roSpecs = try readOnlyRuntime.filter(baseSpecs)
        let roWorkflows = ProjectSkills.workflows(for: roSpecs)
        for id in BuiltInWorkflowSkills.SkillID.allCases {
            let text = try XCTUnwrap(roWorkflows[id.builtinKey], "RO Bot should see \(id.builtinKey)")
            let scopeLine = String(text.split(separator: "\n").dropFirst().first ?? "")
            for forbiddenWrite in ["item_create", "item_start", "item_complete", "item_assign",
                                   "run_create", "run_execute", "task_retry",
                                   "schedule_create", "schedule_update", "schedule_control",
                                   "bot_memory_propose", "bot_memory_correct", "bot_memory_deduplicate",
                                   "patrol_scan", "patrol_decide", "apply_patch", "exec_command"] {
                XCTAssertFalse(scopeLine.contains(forbiddenWrite), "\(id.rawValue) RO leaked \(forbiddenWrite): \(scopeLine)")
            }
        }
        XCTAssertTrue(roWorkflows["builtin:items"]?.contains("只读待办查询") == true)
        XCTAssertTrue(roWorkflows["builtin:automations"]?.contains("只读查看本机计划") == true)
        XCTAssertTrue(roWorkflows["builtin:memory"]?.contains("只读检索") == true)
        XCTAssertTrue(roWorkflows["builtin:look-around"]?.contains("只读查看") == true)

        // B. Standalone Bot (FullAccess): look-around DENIED, other 7 allowed.
        let (_, standaloneRuntime, _) = try makeBotEnvironment(
            relay: ScriptedSkillRelay([]),
            workspaceMode: .botIsolated,
            policy: BotPolicy(mode: .fullAccess, canDelegate: true)
        )
        let standaloneWorkflows = ProjectSkills.workflows(for: try standaloneRuntime.filter(baseSpecs))
        XCTAssertNil(standaloneWorkflows["builtin:look-around"])
        for id in [BuiltInWorkflowSkills.SkillID.items, .goals, .automations, .memory, .review, .recovery, .artifacts] {
            XCTAssertNotNil(standaloneWorkflows[id.builtinKey], "Standalone Bot should see \(id.builtinKey)")
        }

        // C. Plan-only Bot: automations, artifacts, look-around DENIED; items/goals/memory(RO) allowed without execution tools.
        let (_, planRuntime, _) = try makeBotEnvironment(
            relay: ScriptedSkillRelay([]),
            planOnly: true
        )
        let planWorkflows = ProjectSkills.workflows(for: try planRuntime.filter(baseSpecs))
        XCTAssertNil(planWorkflows["builtin:automations"])
        XCTAssertNil(planWorkflows["builtin:artifacts"])
        XCTAssertNil(planWorkflows["builtin:look-around"])
        XCTAssertTrue(planWorkflows["builtin:items"]?.contains("仅记录 / 仅计划") == true)
        XCTAssertTrue(planWorkflows["builtin:memory"]?.contains("只读检索") == true)

        // D. Non-direct Bot turn (memoryTurn == nil): memory DENIED!
        let (_, nonDirectRuntime, _) = try makeBotEnvironment(
            relay: ScriptedSkillRelay([]),
            directTurn: false
        )
        let nonDirectWorkflows = ProjectSkills.workflows(for: try nonDirectRuntime.filter(baseSpecs))
        XCTAssertNil(nonDirectWorkflows["builtin:memory"])
        XCTAssertNotNil(nonDirectWorkflows["builtin:items"])

        // E. Ordinary Project Chat (non-Bot): items, automations, look-around DENIED; memory is propose_memory only!
        let ordinarySpecs = baseSpecs + ProjectMemory.specs() + ProjectChatCommands.specs() + AgentPool.specs
        let ordinaryWorkflows = ProjectSkills.workflows(for: ordinarySpecs)
        XCTAssertNil(ordinaryWorkflows["builtin:items"])
        XCTAssertNil(ordinaryWorkflows["builtin:automations"])
        XCTAssertNil(ordinaryWorkflows["builtin:look-around"])
        XCTAssertNotNil(ordinaryWorkflows["builtin:goals"])
        XCTAssertNotNil(ordinaryWorkflows["builtin:review"])
        XCTAssertNotNil(ordinaryWorkflows["builtin:recovery"])
        XCTAssertNotNil(ordinaryWorkflows["builtin:artifacts"])
        let ordinaryMemory = try XCTUnwrap(ordinaryWorkflows["builtin:memory"])
        XCTAssertTrue(ordinaryMemory.contains("propose_memory"))
        XCTAssertFalse(ordinaryMemory.contains("bot_memory_propose"))

        // F. Read-only worker (LocalTools.workerTools): only review (RO) is allowed; all other 7 DENIED.
        let workerSpecs = baseSpecs.filter { LocalTools.workerTools.contains($0["name"] as? String ?? "") }
        let workerWorkflows = ProjectSkills.workflows(for: workerSpecs)
        for denied in [BuiltInWorkflowSkills.SkillID.items, .goals, .automations, .memory, .recovery, .artifacts, .lookAround] {
            XCTAssertNil(workerWorkflows[denied.builtinKey], "RO worker must not see \(denied.builtinKey)")
        }
        XCTAssertTrue(workerWorkflows["builtin:review"]?.contains("只读独立核查") == true)

        // G. Isolated worker: only review (isolated note) among the 8; all other 7 DENIED.
        let isoSpecs = baseSpecs.filter { LocalTools.isolatedTools.contains($0["name"] as? String ?? "") }
        let isoWorkflows = ProjectSkills.workflows(for: isoSpecs, isolated: true)
        for denied in [BuiltInWorkflowSkills.SkillID.items, .goals, .automations, .memory, .recovery, .artifacts, .lookAround] {
            XCTAssertNil(isoWorkflows[denied.builtinKey], "Isolated worker must not see \(denied.builtinKey)")
        }
        XCTAssertTrue(isoWorkflows["builtin:review"]?.contains("隔离文本副本") == true)

        // H. Without read_skill: zero built-in workflows returned.
        let withoutReadSkill = baseSpecs.filter { $0["name"] as? String != "read_skill" }
        XCTAssertTrue(ProjectSkills.workflows(for: withoutReadSkill).isEmpty)
    }

    func testSlashSelectionAndSendMatchRuntimeAcrossAllFifteenWorkflows() throws {
        let skills = ChatSlashMenuCatalog.retainedBuiltInSkills + BuiltInWorkflowSkills.slashMenuSkills
        let keys = Set(skills.map(\.builtinKey))
        XCTAssertEqual(keys.count, 15)
        try BotConnectors(web: true).save(botID: bot.id, store: store)
        for (mode, policy, direct) in [
            (Workspace.Mode.project, BotPolicy(), true),
            (.project, BotPolicy(mode: .readOnly), true),
            (.project, BotPolicy(mode: .review, canDelegate: false), false),
            (.botIsolated, BotPolicy(), true)
        ] {
            let permissions = ChatSlashSessionPermissions.bot(
                hasWorkspace: true, isStandalone: mode == .botIsolated, policy: policy,
                webConnectorEnabled: true, autonomousSubagentsEnabled: true,
                nativeGitAvailable: true, inAppBrowserAvailable: true)
            var staged = [String]()
            for draft in ["处理任务", "仅登记，暂不执行"] {
                let plan = BotItemTools.planningOnly(draft)
                let (_, runtime, _) = try makeBotEnvironment(relay: ScriptedSkillRelay([]),
                    workspaceMode: mode, policy: policy, planOnly: plan, directTurn: direct)
                var specs = Tools.specs(customPatch: false) + ProjectSkills.specs() + BrowserCommands.specs()
                if policy.canWrite && policy.canDelegate {
                    specs += ProjectChatCommands.specs() + ProjectDirectoryTools.specs()
                    if mode == .project { specs += GitWorktrees.specs() }
                    if !plan { specs += AgentPool.specs }
                }
                let actual = try runtime.filter(specs)
                let offered = keys.intersection(ProjectSkills.workflows(for: actual).keys)
                let provided = BuiltInWorkflowSkills.authorizedSlashWorkflowIDs(for: permissions,
                    hasConversation: true, hasDirectMemoryTurn: direct, isPlanOnly: plan)
                let allowed = permissions.authorizedBuiltInWorkflowIDs(extraAuthorizedWorkflowIDs: provided)
                XCTAssertEqual(allowed, offered, "\(mode) \(policy) \(draft)")
                let menu = ChatSlashMenuCatalog.sections(query: "", authorizedWorkflowIDs: provided,
                    isBotSession: true, additionalBotSkills: BuiltInWorkflowSkills.slashMenuSkills)
                XCTAssertEqual(Set(menu.skills.map(\.builtinKey)), offered)
                if !plan {
                    if mode == .project && policy == BotPolicy() { XCTAssertEqual(offered, keys) }
                    for skill in menu.skills {
                        let selection = ChatSlashSkillSelection.applyMenuSelection(skill: skill, draft: "/",
                            selectedSkillIDs: staged, authorizedWorkflowIDs: provided)
                        XCTAssertTrue(selection.accepted)
                        staged = selection.selectedSkillIDs
                    }
                }
                let prompt = try ChatSlashSkillSelection.composePrompt(text: draft, selectedSkillIDs: staged,
                    authorizedWorkflowIDs: allowed, additionalBotSkills: BuiltInWorkflowSkills.slashMenuSkills)
                for skill in skills {
                    XCTAssertEqual(prompt.contains(skill.builtinKey), offered.contains(skill.builtinKey), prompt)
                }
                XCTAssertTrue(prompt.hasSuffix(draft))
            }
        }
    }

    func testRestrictedGuideBodiesOnlyNameAuthorizedTools() throws {
        let baseSpecs = Tools.specs(customPatch: false) + ProjectSkills.specs()
        let known = baseSpecs + BotRuntime.additionalSpecs() + AgentPool.specs + ProjectMemory.specs()
        let toolNames = Set(known.compactMap { $0["name"] as? String }).union(["load_toolset"])
        func check(_ specs: [Object]) {
            let allowed = Set(specs.compactMap { $0["name"] as? String })
            let workflows = ProjectSkills.workflows(for: specs)
            for id in BuiltInWorkflowSkills.SkillID.allCases {
                guard let text = workflows[id.builtinKey] else { continue }
                let words = Set(text.split { !($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_")) }.map(String.init))
                XCTAssertEqual(words.intersection(toolNames).subtracting(allowed), [], id.rawValue)
            }
        }
        for (policy, plan) in [(BotPolicy(mode: .readOnly, canDelegate: false), false),
                               (BotPolicy(canDelegate: false), false), (BotPolicy(), true)] {
            let (_, runtime, _) = try makeBotEnvironment(relay: ScriptedSkillRelay([]), policy: policy, planOnly: plan)
            check(try runtime.filter(baseSpecs))
        }
        check(BotDelivery.Claim.allowed.map { ["name": $0] })
    }

    func testReadSkillInReadOnlyAndClaimedReviewTurns() async throws {
        let readRelay = ScriptedSkillRelay([
            .init(verify: { _, _, _ in }, response: { _ in try skillToolCall("goals", "read_skill", ["name": "builtin:goals"]) }),
            .init(verify: { _, _, guide in
                XCTAssertTrue(guide.contains("run_current"))
                XCTAssertFalse(guide.contains("run_unbind") || guide.contains("run_use"))
            }, response: { _ in try skillToolCall("artifacts", "read_skill", ["name": "builtin:artifacts"]) }),
            .init(verify: { _, _, guide in
                XCTAssertTrue(guide.contains(FileShareLink.toolName))
                XCTAssertFalse(guide.contains("app_runtime") || guide.contains("native_build"))
            }, response: { _ in skillReply("checked") })
        ])
        let read = try makeBotEnvironment(relay: readRelay, policy: BotPolicy(mode: .readOnly, canDelegate: false))
        let reply = try await read.agent.turn("核对目标与交付物", tools: read.tools)
        XCTAssertEqual(reply.reply, "checked")

        let lead = try makeBotEnvironment(relay: ScriptedSkillRelay([]))
        let origin = try XCTUnwrap(lead.runtime.deliveryOrigin)
        let card = try BotDelivery.record(origin, title: "验收", key: "review", store: store)
        _ = try await lead.runtime.extra("item_start", args: ["item_id": card.id, "revision": card.revision], parent: lead.tools)
        let claim = try XCTUnwrap(BotDelivery.claim(origin: origin, workspace: lead.tools.workspace, enabled: true, store: store))
        let reviewRelay = ScriptedSkillRelay([
            .init(verify: { _, _, _ in }, response: { _ in try skillToolCall("items", "read_skill", ["name": "builtin:items"]) }),
            .init(verify: { _, _, guide in
                XCTAssertTrue(guide.contains("原 item_id") && guide.contains("item_show(item_id)"))
                for tool in ["item_list", "item_update", "item_start", "load_toolset"] { XCTAssertFalse(guide.contains(tool), tool) }
            }, response: { _ in try skillToolCall("show", "item_show", ["item_id": claim.itemID]) }),
            .init(verify: { _, _, result in
                XCTAssertTrue(result.contains(claim.itemID), result)
            }, response: { _ in try skillToolCall("goals", "read_skill", ["name": "builtin:goals"]) }),
            .init(verify: { _, _, guide in
                XCTAssertTrue(guide.contains("item_check"))
                XCTAssertFalse(guide.contains("run_show") || guide.contains("item_start"))
            }, response: { _ in skillReply("reviewed") })
        ])
        let review = try makeBotEnvironment(relay: reviewRelay, followUp: claim)
        let result = try await review.runtime.reviewDelivery(parent: review.tools, memoryDirectory: base)
        XCTAssertEqual(result, "reviewed")
    }

    // MARK: - 3. End-to-End Real Agent Calls (032–039)

    func testEndToEnd032ItemsRecordOnlyVsAuthorizedExecutionAndHandoff() async throws {
        // Part A: Plan-only Bot turn ("先记录，暂不执行")
        let planRelay = ScriptedSkillRelay([
            .init(
                verify: { _, instructions, _ in
                    XCTAssertTrue(instructions.contains("builtin:items"))
                    XCTAssertFalse(instructions.contains("builtin:look-around"))
                    XCTAssertFalse(instructions.contains("builtin:automations"))
                },
                response: { _ in try skillToolCall("p1", "list_skills") }
            ),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("builtin:items"), out)
                    XCTAssertFalse(out.contains("builtin:look-around"), out)
                },
                response: { _ in try skillToolCall("p2", "read_skill", ["name": "builtin:items"]) }
            ),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("仅记录 / 仅计划"), out)
                },
                response: { _ in try skillToolCall("p3", "read_skill", ["name": "builtin:look-around"]) }
            ),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("error:") && out.contains("未提供此内置技能"), out)
                },
                response: { _ in try skillToolCall("p4", "load_toolset", ["toolset": "bot_ops"]) }
            ),
            .init(
                verify: { names, _, _ in
                    XCTAssertTrue(names.contains("item_create"))
                    XCTAssertFalse(names.contains("item_start"))
                    XCTAssertFalse(names.contains("item_complete"))
                },
                response: { _ in
                    try skillToolCall("p5", "item_create", ["title": "整理接口文档", "key": "doc-plan-1", "detail": "先记录"])
                }
            ),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("planned"), out)
                },
                response: { _ in
                    try skillToolCall("p6", "item_start", ["item_id": "any", "revision": 1])
                }
            ),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("error:"), out)
                },
                response: { _ in skillReply("已仅登记计划，未启动执行。") }
            )
        ])
        let planEnv = try makeBotEnvironment(relay: planRelay, planOnly: true)
        let planHistory = try await planEnv.agent.turn("先记录，暂不执行：整理接口文档", tools: planEnv.tools)
        XCTAssertEqual(planHistory.reply, "已仅登记计划，未启动执行。")
        let createdCard = try XCTUnwrap(BotItems.list(botID: bot.id, store: store).first)
        XCTAssertEqual(createdCard.status, .planned)

        // Part B: Authorized turn — lookup, update, handoff confirm & denial
        let peerID = peer.id
        var assignResponses: [String?] = [nil, "转交"]
        let execRelay = ScriptedSkillRelay([
            .init(verify: { _, _, _ in }, response: { _ in try skillToolCall("e1", "read_skill", ["name": "builtin:items"]) }),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("item_assign") && out.contains("item_complete"), out)
                },
                response: { _ in try skillToolCall("e2", "load_toolset", ["toolset": "bot_ops"]) }
            ),
            .init(
                verify: { names, _, _ in
                    XCTAssertTrue(names.contains("item_start") && names.contains("item_assign"))
                },
                response: { _ in try skillToolCall("e3", "item_list", ["query": "整理接口文档"]) }
            ),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains(createdCard.id), out)
                },
                response: { _ in try skillToolCall("e4", "item_show", ["item_id": createdCard.id]) }
            ),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("\"revision\""), out)
                },
                response: { out in
                    let rev = try XCTUnwrap(object(out)["revision"] as? Int)
                    return try skillToolCall("e5", "item_update", ["item_id": createdCard.id, "revision": rev, "title": "整理并核对接口文档"])
                }
            ),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("整理并核对接口文档"), out)
                },
                response: { out in
                    let rev = try XCTUnwrap(object(out)["revision"] as? Int)
                    // First handoff attempt is denied by user review -> card stays with original bot.
                    return try skillToolCall("e6", "item_assign", ["item_id": createdCard.id, "revision": rev, "bot_id": peerID])
                }
            ),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("error:") && out.contains("未确认转交"), out)
                },
                response: { _ in try skillToolCall("e7", "item_show", ["item_id": createdCard.id]) }
            ),
            .init(
                verify: { _, _, _ in },
                response: { out in
                    let rev = try XCTUnwrap(object(out)["revision"] as? Int)
                    // Second handoff attempt is confirmed by user -> card transfers without execution grant.
                    return try skillToolCall("e8", "item_assign", ["item_id": createdCard.id, "revision": rev, "bot_id": peerID])
                }
            ),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains(peerID), out)
                },
                response: { _ in skillReply("已核对并转交真实待办卡片。") }
            )
        ])
        let execEnv = try makeBotEnvironment(relay: execRelay) { review in
            if review.title.hasPrefix("转交待办") {
                return assignResponses.isEmpty ? nil : assignResponses.removeFirst()
            }
            return review.options.first ?? "yes"
        }
        let execHistory = try await execEnv.agent.turn("更新待办并转交给 PeerBot", tools: execEnv.tools)
        XCTAssertEqual(execHistory.reply, "已核对并转交真实待办卡片。")
        let transferred = try XCTUnwrap(BotItems.find(createdCard.id, store: store))
        XCTAssertEqual(transferred.botID, peer.id)
        XCTAssertNil(transferred.recipientGrant)
        XCTAssertNotNil(transferred.handoff)
    }

    func testEndToEnd033GoalsDecomposeDependenciesGatesHoldResumeAndDelegateDenial() async throws {
        let relay = ScriptedSkillRelay([
            .init(verify: { _, _, _ in }, response: { _ in try skillToolCall("g1", "read_skill", ["name": "builtin:goals"]) }),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("run_create") && out.contains("task_create") && out.contains("gate_create"), out)
                },
                response: { _ in try skillToolCall("g2", "load_toolset", ["toolset": "bot_ops"]) }
            ),
            .init(verify: { _, _, _ in }, response: { _ in try skillToolCall("g3", "run_current") }),
            .init(
                verify: { _, _, out in XCTAssertTrue(out.contains("\"bound\":false"), out) },
                response: { _ in try skillToolCall("g4", "run_create", ["objective": "分步交付模块"]) }
            ),
            .init(
                verifyState: { _, _, _, _ in },
                responseState: { out, st in
                    let runID = try XCTUnwrap(object(out)["run_id"] as? String)
                    st.strings["runID"] = runID
                    return try skillToolCall("g5", "task_create", [
                        "run_id": runID, "title": "步骤一", "spec": "准备数据"
                    ])
                }
            ),
            .init(
                verifyState: { _, _, _, _ in },
                responseState: { out, st in
                    let step1ID = try XCTUnwrap(object(out)["task_id"] as? String)
                    let runID = try XCTUnwrap(st.strings["runID"])
                    st.strings["step1ID"] = step1ID
                    return try skillToolCall("g6", "task_create", [
                        "run_id": runID, "title": "步骤二", "spec": "基于步骤一复核", "dependencies": step1ID
                    ])
                }
            ),
            .init(
                verifyState: { _, _, _, _ in },
                responseState: { out, st in
                    let step2ID = try XCTUnwrap(object(out)["task_id"] as? String)
                    let runID = try XCTUnwrap(st.strings["runID"])
                    st.strings["step2ID"] = step2ID
                    return try skillToolCall("g7", "task_update", [
                        "run_id": runID, "task_id": step2ID, "action": "hold", "reason": "等待前置接口确认"
                    ])
                }
            ),
            .init(
                verifyState: { _, _, out, _ in XCTAssertTrue(out.contains("\"blocked\":1"), out) },
                responseState: { _, st in
                    try skillToolCall("g8", "task_update", [
                        "run_id": try XCTUnwrap(st.strings["runID"]),
                        "task_id": try XCTUnwrap(st.strings["step2ID"]),
                        "action": "resume"
                    ])
                }
            ),
            .init(
                verifyState: { _, _, _, _ in },
                responseState: { _, st in
                    try skillToolCall("g9", "gate_create", [
                        "run_id": try XCTUnwrap(st.strings["runID"]),
                        "task_id": try XCTUnwrap(st.strings["step1ID"]),
                        "question": "采用哪种格式？",
                        "mode": "single", "options": "JSON\nMarkdown", "recommended": "JSON"
                    ])
                }
            ),
            .init(
                verifyState: { _, _, out, _ in XCTAssertTrue(out.contains("\"pending\":true"), out) },
                responseState: { out, st in
                    let gateID = try XCTUnwrap(object(out)["gate_id"] as? String)
                    st.strings["gateID"] = gateID
                    return try skillToolCall("g10", "gate_resolve", [
                        "run_id": try XCTUnwrap(st.strings["runID"]), "gate_id": gateID, "resolution": "JSON"
                    ])
                }
            ),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("\"pending\":false") && out.contains("Markdown"), out)
                },
                response: { _ in skillReply("目标已拆解、依赖与决策已闭环。") }
            )
        ])
        let env = try makeBotEnvironment(relay: relay) { review in
            // User chooses Markdown rather than model's JSON recommendation.
            return review.decision != nil ? "Markdown" : (review.options.first ?? "yes")
        }
        let history = try await env.agent.turn("拆解目标并设置依赖和决策点", tools: env.tools)
        XCTAssertEqual(history.reply, "目标已拆解、依赖与决策已闭环。")
        let runID = try XCTUnwrap(relay.state.strings["runID"])
        let step1ID = try XCTUnwrap(relay.state.strings["step1ID"])
        let savedRun = try BotRuns(store: store).load(runID)
        XCTAssertEqual(savedRun.jobs.count, 2)
        XCTAssertEqual(savedRun.jobs.last?.dependencies, [step1ID])
        XCTAssertEqual(savedRun.gates?.first?.resolution, "Markdown")

        // Denied case: Bot with canDelegate=false cannot create or execute runs.
        let noDelegateEnv = try makeBotEnvironment(
            relay: ScriptedSkillRelay([]),
            policy: BotPolicy(mode: .fullAccess, canDelegate: false)
        )
        XCTAssertFalse(noDelegateEnv.runtime.permits("run_create"))
        XCTAssertFalse(noDelegateEnv.runtime.permits("run_execute"))
        XCTAssertTrue(noDelegateEnv.runtime.permits("run_list"))
    }

    func testEndToEnd034AutomationsScheduleDedupTimezoneEventWaitAndDenials() async throws {
        let relay = ScriptedSkillRelay([
            .init(verify: { _, _, _ in }, response: { _ in try skillToolCall("a1", "read_skill", ["name": "builtin:automations"]) }),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("schedule_list") && out.contains("不承诺应用挂起期间在后台执行"), out)
                },
                response: { _ in try skillToolCall("a2", "load_toolset", ["toolset": "bot_ops"]) }
            ),
            .init(verify: { _, _, _ in }, response: { _ in try skillToolCall("a3", "schedule_list") }),
            .init(
                verify: { _, _, out in XCTAssertTrue(out.contains("now_utc"), out) },
                response: { _ in
                    try skillToolCall("a4", "schedule_create", [
                        "key": "daily-check", "action": "reminder", "title": "每日核对",
                        "prompt": "检查待办进展", "frequency": "daily", "hour": 9, "minute": 30, "zone": "Asia/Hong_Kong"
                    ])
                }
            ),
            .init(
                verifyState: { _, _, out, _ in
                    XCTAssertEqual(try object(out)["zone"] as? String, "Asia/Hong_Kong", out)
                },
                responseState: { out, st in
                    st.strings["scheduleID"] = try XCTUnwrap(object(out)["schedule_id"] as? String)
                    // Replay same stable key -> deduplicates to exact same schedule_id!
                    return try skillToolCall("a5", "schedule_create", [
                        "key": "daily-check", "action": "reminder", "title": "每日核对",
                        "prompt": "检查待办进展", "frequency": "daily", "hour": 9, "minute": 30, "zone": "Asia/Hong_Kong"
                    ])
                }
            ),
            .init(
                verifyState: { _, _, out, st in
                    XCTAssertEqual(try object(out)["schedule_id"] as? String, st.strings["scheduleID"])
                },
                responseState: { out, st in
                    let rev = try XCTUnwrap(object(out)["revision"] as? Int)
                    return try skillToolCall("a6", "schedule_control", [
                        "schedule_id": try XCTUnwrap(st.strings["scheduleID"]), "revision": rev, "operation": "pause"
                    ])
                }
            ),
            .init(
                verifyState: { _, _, out, _ in XCTAssertEqual(try object(out)["enabled"] as? Bool, false) },
                responseState: { out, st in
                    let rev = try XCTUnwrap(object(out)["revision"] as? Int)
                    return try skillToolCall("a7", "schedule_control", [
                        "schedule_id": try XCTUnwrap(st.strings["scheduleID"]), "revision": rev, "operation": "resume"
                    ])
                }
            ),
            .init(
                verify: { _, _, out in XCTAssertEqual(try object(out)["enabled"] as? Bool, true) },
                response: { _ in skillReply("已设置并验证本机计划，支持去重与暂停恢复。") }
            )
        ])
        let env = try makeBotEnvironment(relay: relay)
        let history = try await env.agent.turn("每天香港时间 9:30 提醒我核对进度", tools: env.tools)
        XCTAssertEqual(history.reply, "已设置并验证本机计划，支持去重与暂停恢复。")

        // Verify missed periods coalesce into a single wake event.
        let schedules = BotSchedules(store: store)
        let origin = try XCTUnwrap(env.runtime.deliveryOrigin)
        let sevenDaysLater = Date().addingTimeInterval(7 * 86400)
        XCTAssertEqual(try schedules.tick(botID: bot.id, now: sevenDaysLater, workspace: env.tools.workspace,
                                          project: origin.project, endpoint: origin.endpoint), 1)
        XCTAssertEqual(try BotWake(store: store).list(botID: bot.id).count, 1)

        // Denied cases: standalone Bot rejects action="patrol"; read-only Bot rejects schedule_create.
        let standaloneEnv = try makeBotEnvironment(relay: ScriptedSkillRelay([]), workspaceMode: .botIsolated)
        do {
            _ = try await standaloneEnv.tools.run("schedule_create", [
                "key": "bad-patrol", "action": "patrol", "title": "巡视", "prompt": "巡视", "frequency": "hourly"
            ])
            XCTFail("Standalone bot must reject patrol schedule")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("巡视"))
        }
        let roEnv = try makeBotEnvironment(relay: ScriptedSkillRelay([]), policy: BotPolicy(mode: .readOnly, canDelegate: false))
        do {
            _ = try await roEnv.tools.run("schedule_create", [
                "key": "ro-deny", "action": "reminder", "title": "提醒", "prompt": "测试", "after_seconds": 60
            ])
            XCTFail("Read-only bot must reject schedule_create")
        } catch {}
    }

    func testEndToEnd035MemorySearchProposeSourceCorrectAndPrivacyDenials() async throws {
        let relay = ScriptedSkillRelay([
            .init(verify: { _, _, _ in }, response: { _ in try skillToolCall("m1", "read_skill", ["name": "builtin:memory"]) }),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("bot_memory_propose") && out.contains("隐私保护"), out)
                },
                response: { _ in try skillToolCall("m2", "load_toolset", ["toolset": "bot_ops"]) }
            ),
            .init(verify: { _, _, _ in }, response: { _ in try skillToolCall("m3", "bot_memory_search") }),
            .init(
                verify: { _, _, out in XCTAssertEqual(try object(out)["total"] as? Int, 0) },
                response: { _ in
                    // Attempt private/secret memory -> rejected without prompting user!
                    try skillToolCall("m4", "bot_memory_propose", ["kind": "preference", "text": "我的手机号是 138 1234 5678"])
                }
            ),
            .init(
                verify: { _, _, out in XCTAssertTrue(out.contains("error:"), out) },
                response: { _ in
                    try skillToolCall("m5", "bot_memory_propose", ["kind": "convention", "text": "本项目统一使用四格缩进"])
                }
            ),
            .init(
                verifyState: { _, _, out, _ in
                    XCTAssertEqual(try object(out)["status"] as? String, "saved")
                },
                responseState: { out, st in
                    let memoryID = try XCTUnwrap(object(out)["memory_id"] as? String)
                    let version = try XCTUnwrap(object(out)["version"] as? String)
                    st.strings["memoryID"] = memoryID
                    st.strings["version"] = version
                    return try skillToolCall("m6", "bot_memory_source", ["memory_id": memoryID])
                }
            ),
            .init(
                verifyState: { _, _, out, _ in
                    XCTAssertEqual(try object(out)["origin"] as? String, "chat_confirmation")
                },
                responseState: { _, st in
                    try skillToolCall("m7", "bot_memory_correct", [
                        "memory_id": try XCTUnwrap(st.strings["memoryID"]),
                        "version": try XCTUnwrap(st.strings["version"]),
                        "text": "本项目统一使用四格缩进和中文注释"
                    ])
                }
            ),
            .init(
                verify: { _, _, out in XCTAssertEqual(try object(out)["status"] as? String, "saved") },
                response: { _ in skillReply("已检索、保存并修正长期记忆，已拦截隐私输入。") }
            )
        ])
        var reviewPrompts = 0
        let env = try makeBotEnvironment(relay: relay) { review in
            reviewPrompts += 1
            XCTAssertFalse(review.acceptsTurnGrant)
            return review.options.first
        }
        let history = try await env.agent.turn("记住这个项目统一使用四格缩进", tools: env.tools)
        XCTAssertEqual(history.reply, "已检索、保存并修正长期记忆，已拦截隐私输入。")
        XCTAssertEqual(reviewPrompts, 2)
        let docs = try BotDocuments(botID: bot.id, directory: base)
        XCTAssertTrue(try docs.read().memory.contains("四格缩进和中文注释"))
        XCTAssertFalse(try docs.read().memory.contains("138"))
    }

    func testEndToEnd036ReviewIndependentVerificationRejectsUnverifiedAndReworks() async throws {
        try "let answer = \"wrong\"\n".write(to: root.appendingPathComponent("Answer.swift"), atomically: true, encoding: .utf8)
        let setupEnv = try makeBotEnvironment(relay: ScriptedSkillRelay([]))
        let origin = try XCTUnwrap(setupEnv.runtime.deliveryOrigin)
        let card = try BotDelivery.record(origin, title: "实现答案计算", key: "rev-card", store: store)
        _ = try await setupEnv.tools.run("item_goal", [
            "item_id": card.id, "revision": card.revision,
            "name": "单测验证", "criterion": "answer 等于 42 并通过测试", "steps": "核对代码并运行测试", "level": "test"
        ])
        let afterGoal = try XCTUnwrap(BotItems.find(card.id, store: store))
        _ = try await setupEnv.tools.run("item_start", ["item_id": afterGoal.id, "revision": afterGoal.revision])
        let goalID = try XCTUnwrap(BotItems.find(card.id, store: store)?.delivery?.goals.first?.id)

        let relay = ScriptedSkillRelay([
            .init(verify: { _, _, _ in }, response: { _ in try skillToolCall("r1", "read_skill", ["name": "builtin:review"]) }),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("编译通过不等于测试通过") && out.contains("不得标为通过"), out)
                },
                response: { _ in try skillToolCall("r2", "load_toolset", ["toolset": "bot_ops"]) }
            ),
            .init(verify: { _, _, _ in }, response: { _ in try skillToolCall("r3", "item_show", ["item_id": card.id]) }),
            .init(
                verifyState: { _, _, _, _ in },
                responseState: { out, st in
                    st.ints["rev"] = try XCTUnwrap(object(out)["revision"] as? Int)
                    return try skillToolCall("r4", "read_file", ["path": "Answer.swift"])
                }
            ),
            .init(
                verifyState: { _, _, out, _ in XCTAssertTrue(out.contains("wrong"), out) },
                responseState: { _, st in
                    // Independent review catches defect -> mark failed!
                    try skillToolCall("r5", "item_check", [
                        "item_id": card.id, "revision": try XCTUnwrap(st.ints["rev"]), "goal_id": goalID,
                        "level": "inspection", "passed": false, "evidence": "Answer.swift 仍为 wrong", "file": "Answer.swift"
                    ])
                }
            ),
            .init(
                verifyState: { _, _, _, _ in },
                responseState: { out, st in
                    let rev = try XCTUnwrap(object(out)["revision"] as? Int)
                    st.ints["rev"] = rev
                    // Attempting to complete while failed MUST fail!
                    return try skillToolCall("r6", "item_complete", ["item_id": card.id, "revision": rev])
                }
            ),
            .init(
                verify: { _, _, out in XCTAssertTrue(out.contains("error:") && out.contains("尚不能结单"), out) },
                response: { _ in
                    // Rework via apply_patch
                    let patch = "*** Begin Patch\n*** Update File: Answer.swift\n@@\n-let answer = \"wrong\"\n+let answer = 42\n*** End Patch"
                    return try skillToolCall("r7", "apply_patch", ["patch": patch])
                }
            ),
            .init(
                verifyState: { _, _, out, _ in XCTAssertTrue(out.contains("Answer.swift"), out) },
                responseState: { _, st in
                    // Build check CANNOT substitute for test level!
                    try skillToolCall("r8", "item_check", [
                        "item_id": card.id, "revision": try XCTUnwrap(st.ints["rev"]), "goal_id": goalID,
                        "level": "build", "passed": true, "evidence": "仅编译通过", "file": "Answer.swift"
                    ])
                }
            ),
            .init(
                verifyState: { _, _, _, _ in },
                responseState: { out, st in
                    let rev = try XCTUnwrap(object(out)["revision"] as? Int)
                    st.ints["rev"] = rev
                    return try skillToolCall("r9", "item_complete", ["item_id": card.id, "revision": rev])
                }
            ),
            .init(
                verifyState: { _, _, out, _ in XCTAssertTrue(out.contains("error:") && out.contains("仅有编译证据"), out) },
                responseState: { _, st in
                    // Real test-level check passes -> item_complete succeeds!
                    try skillToolCall("r10", "item_check", [
                        "item_id": card.id, "revision": try XCTUnwrap(st.ints["rev"]), "goal_id": goalID,
                        "level": "test", "passed": true, "evidence": "单测验证 answer == 42 通过", "file": "Answer.swift"
                    ])
                }
            ),
            .init(
                verifyState: { _, _, _, _ in },
                responseState: { out, st in
                    let rev = try XCTUnwrap(object(out)["revision"] as? Int)
                    st.ints["rev"] = rev
                    return try skillToolCall("r11", "item_complete", ["item_id": card.id, "revision": rev])
                }
            ),
            .init(
                verify: { _, _, out in XCTAssertTrue(out.contains("done"), out) },
                response: { _ in skillReply("已独立核对、返修并通过真实测试验收结单。") }
            )
        ])
        let env = try makeBotEnvironment(relay: relay)
        let history = try await env.agent.turn("独立验收 Answer.swift 并结单", tools: env.tools)
        XCTAssertEqual(history.reply, "已独立核对、返修并通过真实测试验收结单。")
        XCTAssertEqual(try BotItems.find(card.id, store: store)?.status, .done)
    }

    func testEndToEnd037RecoveryIdentifiesStageVerifiesSideEffectsAndRespectsRetryLimits() async throws {
        // Prepare a run with one known failed job (<3 attempts), one interrupted job (uncertain), and one exhausted job (3 attempts).
        let setupEnv = try makeBotEnvironment(relay: ScriptedSkillRelay([]))
        let origin = try XCTUnwrap(setupEnv.runtime.deliveryOrigin)
        try "kept-side-effect\n".write(to: root.appendingPathComponent("partial.txt"), atomically: true, encoding: .utf8)
        var run = BotRun(botID: bot.id, objective: "中断恢复测试", scopeProject: origin.project)
        let failedJob = BotJob(title: "已知失败步骤", spec: "可重试")
        let interruptedJob = BotJob(title: "中断不明步骤", spec: "禁止盲目重试")
        try run.add(failedJob)
        try run.add(interruptedJob)
        let ledger = BotRuns(store: store)
        try ledger.create(run)
        try BotRunBinding.bindCreated(
            runID: run.id, botID: bot.id, conversation: origin.chat,
            project: origin.project, endpoint: origin.endpoint, store: store
        )
        try ledger.update(run.id) { state in
            let d1 = try state.dispatch(jobID: failedJob.id, workerID: "w-failed")
            try state.finish(dispatchID: d1.id, workerID: d1.workerID, success: false, result: "network timeout")
            let d2 = try state.dispatch(jobID: interruptedJob.id, workerID: "w-int")
            _ = state.recoverInterrupted()
            _ = d2
        }
        // Also persist an interrupted worker record from a previous process launch.
        let oldWorkers = BotWorkers(botID: bot.id, project: origin.project, endpoint: origin.endpoint, store: store, process: "old-proc")
        let interruptedWorker = try oldWorkers.begin(
            AgentPool.Request(id: "w-int-rec", taskName: "中断子代理", message: "写文件", model: nil, history: [], writable: true),
            model: origin.model, originConversationID: origin.chat, rootFingerprint: origin.fingerprint
        )

        let recoveryRunID = run.id
        let relay = ScriptedSkillRelay([
            .init(verify: { _, _, _ in }, response: { _ in try skillToolCall("rc1", "read_skill", ["name": "builtin:recovery"]) }),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("interrupted") && out.contains("task_retry") && out.contains("worker_abandon"), out)
                },
                response: { _ in try skillToolCall("rc2", "load_toolset", ["toolset": "bot_ops"]) }
            ),
            .init(verify: { _, _, _ in }, response: { _ in try skillToolCall("rc3", "dispatch_list", ["run_id": recoveryRunID]) }),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("failed") && out.contains("interrupted"), out)
                },
                response: { _ in try skillToolCall("rc4", "read_file", ["path": "partial.txt"]) }
            ),
            .init(
                verify: { _, _, out in XCTAssertTrue(out.contains("kept-side-effect"), out) },
                response: { _ in
                    // Known failed job (<3 attempts) CAN be requeued.
                    try skillToolCall("rc5", "task_retry", ["run_id": recoveryRunID, "task_id": failedJob.id])
                }
            ),
            .init(
                verify: { _, _, out in XCTAssertTrue(out.contains("\"ready\":1"), out) },
                response: { _ in
                    // Interrupted job (uncertain side effects) MUST be rejected by task_retry!
                    try skillToolCall("rc6", "task_retry", ["run_id": recoveryRunID, "task_id": interruptedJob.id])
                }
            ),
            .init(
                verify: { _, _, out in XCTAssertTrue(out.contains("error:") && out.contains("结果不明"), out) },
                response: { _ in
                    // worker_release MUST reject interrupted worker!
                    try skillToolCall("rc7", "worker_release", ["worker_id": interruptedWorker.id])
                }
            ),
            .init(
                verify: { _, _, out in XCTAssertTrue(out.contains("error:") && out.contains("中断"), out) },
                response: { _ in
                    // After inspecting partial.txt, worker_abandon succeeds without deleting partial.txt!
                    try skillToolCall("rc8", "worker_abandon", ["worker_id": interruptedWorker.id, "note": "已核对 partial.txt"])
                }
            ),
            .init(
                verify: { _, _, out in XCTAssertTrue(out.contains("abandoned"), out) },
                response: { _ in skillReply("已识别中断阶段、核实副作用、仅重排已知失败任务并安全清理中断记录。") }
            )
        ])
        let env = try makeBotEnvironment(relay: relay)
        let history = try await env.agent.turn("核对中断状态并恢复", tools: env.tools)
        XCTAssertEqual(history.reply, "已识别中断阶段、核实副作用、仅重排已知失败任务并安全清理中断记录。")
        // Existing file side effect must remain intact after worker_abandon.
        XCTAssertEqual(try env.tools.workspace.read("partial.txt"), "kept-side-effect\n")
        XCTAssertEqual(try ledger.load(run.id).jobs.first { $0.id == failedJob.id }?.status, .ready)
        XCTAssertEqual(try ledger.load(run.id).jobs.first { $0.id == interruptedJob.id }?.status, .failed)
    }

    func testEndToEnd038ArtifactsLocateVerifyLinkAndLocalShareNoAutoUpload() async throws {
        let artifactBytes = Data("PK\u{03}\u{04}demo-release-archive-v1".utf8)
        let artifactDir = root.appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: artifactDir, withIntermediateDirectories: true)
        try artifactBytes.write(to: artifactDir.appendingPathComponent("ReleaseBundle.zip"))
        try "SECRET=12345".write(to: root.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        let expectedDigest = NativeZip.digest(artifactBytes)

        let setupEnv = try makeBotEnvironment(relay: ScriptedSkillRelay([]))
        let origin = try XCTUnwrap(setupEnv.runtime.deliveryOrigin)
        let card = try BotDelivery.record(origin, title: "交付打包产物", key: "art-card", store: store)
        _ = try await setupEnv.tools.run("item_goal", [
            "item_id": card.id, "revision": card.revision,
            "name": "产物校验", "criterion": "SHA-256 一致且生成本地链接", "steps": "核对产物并交付", "level": "inspection"
        ])
        let afterGoal = try XCTUnwrap(BotItems.find(card.id, store: store))
        _ = try await setupEnv.tools.run("item_start", ["item_id": afterGoal.id, "revision": afterGoal.revision])
        let startedCard = try XCTUnwrap(BotItems.find(card.id, store: store))
        let goalID = try XCTUnwrap(startedCard.delivery?.goals.first?.id)

        let initialRev = startedCard.revision
        let relay = ScriptedSkillRelay([
            .init(verify: { _, _, _ in }, response: { _ in try skillToolCall("ar1", "read_skill", ["name": "builtin:artifacts"]) }),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("create_file_share_link") && out.contains("expected_sha256") && out.contains("绝不自动上传"), out)
                },
                response: { _ in try skillToolCall("ar2", "load_toolset", ["toolset": "bot_ops"]) }
            ),
            .init(verify: { _, _, _ in }, response: { _ in
                try skillToolCall("ar3", "item_link", [
                    "item_id": card.id, "revision": initialRev, "kind": "file", "value": "exports/ReleaseBundle.zip"
                ])
            }),
            .init(
                verifyState: { _, _, _, _ in },
                responseState: { out, _ in
                    let rev = try XCTUnwrap(object(out)["revision"] as? Int)
                    return try skillToolCall("ar4", "item_check", [
                        "item_id": card.id, "revision": rev, "goal_id": goalID,
                        "level": "inspection", "passed": true,
                        "evidence": "exports/ReleaseBundle.zip sha256=\(expectedDigest)", "file": "exports/ReleaseBundle.zip"
                    ])
                }
            ),
            .init(
                verify: { _, _, _ in },
                response: { _ in
                    // Denied case 1: mismatched expected_sha256 must fail closed!
                    try skillToolCall("ar5", "create_file_share_link", [
                        "path": "exports/ReleaseBundle.zip",
                        "expected_sha256": String(repeating: "0", count: 64)
                    ])
                }
            ),
            .init(
                verify: { _, _, out in XCTAssertTrue(out.contains("error:") && out.contains("SHA-256"), out) },
                response: { _ in
                    // Denied case 2: secret file (.env) must fail closed!
                    try skillToolCall("ar6", "create_file_share_link", ["path": ".env"])
                }
            ),
            .init(
                verify: { _, _, out in XCTAssertTrue(out.contains("error:") && out.contains("受保护"), out) },
                response: { _ in
                    // Allowed case: exact verified path + expected_sha256!
                    try skillToolCall("ar7", "create_file_share_link", [
                        "path": "exports/ReleaseBundle.zip",
                        "expected_sha256": expectedDigest
                    ])
                }
            ),
            .init(
                verify: { _, _, out in
                    let parsed = try object(out)
                    let url = try XCTUnwrap(parsed["url"] as? String)
                    XCTAssertTrue(url.hasPrefix("sauger-share://file?") && url.contains(expectedDigest), out)
                },
                response: { out in
                    let markdown = try XCTUnwrap(object(out)["markdown"] as? String)
                    return skillReply("本轮产物已核验并关联待办，点击下载 \(markdown)。")
                }
            )
        ])
        let env = try makeBotEnvironment(relay: relay)
        let history = try await env.agent.turn("核验 exports/ReleaseBundle.zip 并通过本地链接交付", tools: env.tools)
        let runs = ChatMarkdown.inline(history.reply)
        let linkRun = try XCTUnwrap(runs.first { $0.link != nil })
        XCTAssertEqual(linkRun.text, "ReleaseBundle.zip")
        XCTAssertEqual(runs.last?.text, "。")
        XCTAssertNil(runs.last?.link)
        guard case .shareFile(let target) = ChatMarkdown.destination(try XCTUnwrap(linkRun.link)) else {
            return XCTFail("Expected local shareFile link in reply: \(history.reply)")
        }
        let snapshot = try FileShareLink.createSnapshot(for: target, in: env.tools.workspace)
        XCTAssertEqual(snapshot.sha256, expectedDigest)
        XCTAssertEqual(try Data(contentsOf: snapshot.url), artifactBytes)
        snapshot.cleanup()

        // Mutating the file on disk must invalidate the old share link instead of silently sharing stale/new content.
        try Data("tampered".utf8).write(to: artifactDir.appendingPathComponent("ReleaseBundle.zip"))
        XCTAssertThrowsError(try FileShareLink.createSnapshot(for: target, in: env.tools.workspace))
    }

    func testEndToEnd039LookAroundReadOnlyScanDedupAndUserDecisions() async throws {
        let sourceFile = root.appendingPathComponent("AppMain.swift")
        try "print(\"hello\")\n".write(to: sourceFile, atomically: true, encoding: .utf8)
        let setupEnv = try makeBotEnvironment(relay: ScriptedSkillRelay([]))
        let origin = try XCTUnwrap(setupEnv.runtime.deliveryOrigin)
        let buildFailure = BotBuildRecord(
            origin: origin, id: "b-1", at: Date(), command: "swift test", isTest: true,
            retry: 1, exit: 1, evidence: "testFoo failed", reason: "失败"
        )
        try buildFailure.save(store)

        let relay = ScriptedSkillRelay([
            .init(verify: { _, _, _ in }, response: { _ in try skillToolCall("lk1", "read_skill", ["name": "builtin:look-around"]) }),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("patrol_scan") && out.contains("patrol_decide") && out.contains("只读"), out)
                },
                response: { _ in try skillToolCall("lk2", "load_toolset", ["toolset": "bot_ops"]) }
            ),
            .init(verify: { _, _, _ in }, response: { _ in try skillToolCall("lk3", "patrol_scan") }),
            .init(
                verify: { _, _, out in
                    XCTAssertTrue(out.contains("P0") && out.contains("修复本地测试"), out)
                },
                response: { _ in try skillToolCall("lk4", "patrol_list") }
            ),
            .init(
                verifyState: { _, _, out, _ in XCTAssertTrue(out.contains("["), out) },
                responseState: { out, _ in
                    let p0Line = try XCTUnwrap(out.split(separator: "\n").first { $0.hasPrefix("P0 ") })
                    let open = try XCTUnwrap(p0Line.lastIndex(of: "["))
                    let close = try XCTUnwrap(p0Line.lastIndex(of: "]"))
                    let p0SuggestionID = String(p0Line[p0Line.index(after: open)..<close])
                    // User adopts P0 -> enters planned BotItem without executing!
                    return try skillToolCall("lk5", "patrol_decide", [
                        "suggestion_id": p0SuggestionID, "decision": "adopt"
                    ])
                }
            ),
            .init(
                verify: { _, _, out in XCTAssertTrue(out.contains("已关联待办"), out) },
                response: { _ in skillReply("已完成只读巡查并按确认采纳为计划待办。") }
            )
        ])
        let env = try makeBotEnvironment(relay: relay)
        let history = try await env.agent.turn("只读巡查项目并采纳 P0 建议", tools: env.tools)
        XCTAssertEqual(history.reply, "已完成只读巡查并按确认采纳为计划待办。")
        // Project remains strictly untouched by read-only scan.
        XCTAssertEqual(try env.tools.workspace.read("AppMain.swift"), "print(\"hello\")\n")
        XCTAssertEqual(try env.tools.workspace.list("."), ["AppMain.swift"])
        // Adopted item enters planned state (never auto-started).
        let adoptedCard = try XCTUnwrap(BotItems.list(botID: bot.id, store: store).first)
        XCTAssertEqual(adoptedCard.status, .planned)

        // Verify later & ignore on remaining suggestion.
        let remaining = try BotPatrol(origin: origin, store: store).suggestions(includeDeferred: true)
        if let testsSuggestion = remaining.first {
            _ = try await env.tools.run("patrol_decide", [
                "suggestion_id": testsSuggestion.id, "decision": "later", "minutes": 60
            ])
            XCTAssertFalse(try BotPatrol(origin: origin, store: store).suggestions().contains { $0.id == testsSuggestion.id })
            _ = try await env.tools.run("patrol_decide", [
                "suggestion_id": testsSuggestion.id, "decision": "ignore"
            ])
            _ = try await env.tools.run("patrol_scan", [:])
            XCTAssertFalse(try BotPatrol(origin: origin, store: store).suggestions(includeDeferred: true).contains { $0.id == testsSuggestion.id })
        }

        // Denied cases: standalone Bot cannot read builtin:look-around or call patrol_scan; read-only Bot cannot call patrol_scan.
        let standaloneDenyRelay = ScriptedSkillRelay([
            .init(verify: { _, _, _ in }, response: { _ in try skillToolCall("sd1", "read_skill", ["name": "builtin:look-around"]) }),
            .init(
                verify: { _, _, out in XCTAssertTrue(out.contains("error:") && out.contains("未提供此内置技能"), out) },
                response: { _ in skillReply("denied") }
            )
        ])
        let standaloneEnv = try makeBotEnvironment(relay: standaloneDenyRelay, workspaceMode: .botIsolated)
        let standaloneReply = try await standaloneEnv.agent.turn("巡查", tools: standaloneEnv.tools).reply
        XCTAssertEqual(standaloneReply, "denied")
        do {
            _ = try await standaloneEnv.tools.run("patrol_scan", [:])
            XCTFail("Standalone Bot must deny patrol_scan")
        } catch {}

        let roEnv = try makeBotEnvironment(relay: ScriptedSkillRelay([]), policy: BotPolicy(mode: .readOnly, canDelegate: false))
        XCTAssertTrue(roEnv.runtime.permits("patrol_list"))
        XCTAssertFalse(roEnv.runtime.permits("patrol_scan"))
        XCTAssertFalse(roEnv.runtime.permits("patrol_decide"))
    }

    // MARK: - 4. 005 Slash Menu Extension & SaugerSkillActivity Presentation

    func testSlashMenu005ExtensionScopePermissionsAndActivityLabels() throws {
        // Use an isolated registry instance so global test isolation stays clean.
        let registry = ChatSlashSkillRegistry()
        registry.registerBotBuiltInSkills(BuiltInWorkflowSkills.slashMenuSkills)
        let registered = registry.botBuiltInSkills()
        XCTAssertEqual(
            registered.map(\.id),
            ["items", "goals", "automations", "memory", "review", "recovery", "artifacts", "look-around"]
        )
        XCTAssertTrue(registered.allSatisfy(\.botOnly))

        // 1. Ordinary project chat keeps exact 005 menu scope: zero Bot-only 032–039 skills & zero external connectors.
        let ordinaryPerms = ChatSlashSessionPermissions.ordinaryProject(
            hasWorkspace: true,
            autonomousSubagentsEnabled: true,
            nativeGitAvailable: true,
            inAppBrowserAvailable: true
        )
        let ordinaryExtra = BuiltInWorkflowSkills.authorizedSlashWorkflowIDs(
            for: ordinaryPerms, hasConversation: true, hasDirectMemoryTurn: true
        )
        XCTAssertTrue(ordinaryExtra.isEmpty)
        let ordinarySections = ChatSlashMenuCatalog.sections(
            query: "",
            permissions: ordinaryPerms,
            extraAuthorizedWorkflowIDs: ordinaryExtra,
            additionalBotSkills: registered
        )
        XCTAssertEqual(
            ordinarySections.skills.map(\.id),
            ["project-chats", "worktrees", "workers", "browser", "ios-runtime", "files-terminal"]
        )
        XCTAssertFalse(ordinarySections.skills.map(\.id).contains("items"))
        XCTAssertFalse(ordinarySections.skills.map(\.id).contains("look-around"))
        XCTAssertFalse(ordinarySections.skills.map(\.id).contains("mcp"))
        XCTAssertFalse(ordinarySections.skills.map(\.id).contains("github-ci"))

        // 2. Bound Bot chat exposes all 8 authorized 032–039 skills + retained Bot skills, still excluding mcp/github-ci.
        let boundBotPerms = ChatSlashSessionPermissions.bot(
            hasWorkspace: true,
            isStandalone: false,
            policy: BotPolicy(mode: .fullAccess),
            webConnectorEnabled: true,
            autonomousSubagentsEnabled: true,
            nativeGitAvailable: true,
            inAppBrowserAvailable: true
        )
        let boundExtra = BuiltInWorkflowSkills.authorizedSlashWorkflowIDs(
            for: boundBotPerms, hasConversation: true, hasDirectMemoryTurn: true
        )
        let boundSections = ChatSlashMenuCatalog.sections(
            query: "",
            permissions: boundBotPerms,
            extraAuthorizedWorkflowIDs: boundExtra,
            additionalBotSkills: registered
        )
        for id in BuiltInWorkflowSkills.SkillID.allCases.map(\.rawValue) {
            XCTAssertTrue(boundSections.skills.map(\.id).contains(id), "Bound Bot menu missing \(id)")
        }
        XCTAssertFalse(boundSections.skills.map(\.id).contains("mcp"))
        XCTAssertFalse(boundSections.skills.map(\.id).contains("github-ci"))

        // 3. Standalone Bot excludes look-around from slash menu & rejects selecting it.
        let standalonePerms = ChatSlashSessionPermissions.bot(
            hasWorkspace: true,
            isStandalone: true,
            policy: BotPolicy(mode: .fullAccess),
            webConnectorEnabled: false,
            autonomousSubagentsEnabled: false,
            nativeGitAvailable: true,
            inAppBrowserAvailable: true
        )
        let standaloneExtra = BuiltInWorkflowSkills.authorizedSlashWorkflowIDs(
            for: standalonePerms, hasConversation: true, hasDirectMemoryTurn: true
        )
        XCTAssertFalse(standaloneExtra.contains("builtin:look-around"))
        let standaloneAllowed = standalonePerms.authorizedBuiltInWorkflowIDs(extraAuthorizedWorkflowIDs: standaloneExtra)
        let lookAroundSkill = try XCTUnwrap(registered.first { $0.id == "look-around" })
        let rejected = ChatSlashSkillSelection.applyMenuSelection(
            skill: lookAroundSkill,
            draft: "/巡查",
            selectedSkillIDs: [],
            authorizedWorkflowIDs: standaloneAllowed
        )
        XCTAssertFalse(rejected.accepted)

        // 4. Plan-only Bot excludes automations, artifacts, look-around.
        let planExtra = BuiltInWorkflowSkills.authorizedSlashWorkflowIDs(
            for: boundBotPerms, hasConversation: true, hasDirectMemoryTurn: true, isPlanOnly: true
        )
        XCTAssertTrue(planExtra.contains("builtin:items"))
        XCTAssertTrue(planExtra.contains("builtin:memory"))
        XCTAssertFalse(planExtra.contains("builtin:automations"))
        XCTAssertFalse(planExtra.contains("builtin:artifacts"))
        XCTAssertFalse(planExtra.contains("builtin:look-around"))

        // 5. Selection + composePrompt inherits permissions and points to read_skill(builtin:<id>).
        let itemsSkill = try XCTUnwrap(registered.first { $0.id == "items" })
        let boundAllowed = boundBotPerms.authorizedBuiltInWorkflowIDs(extraAuthorizedWorkflowIDs: boundExtra)
        let applied = ChatSlashSkillSelection.applyMenuSelection(
            skill: itemsSkill,
            draft: "/待办",
            selectedSkillIDs: [],
            authorizedWorkflowIDs: boundAllowed
        )
        XCTAssertTrue(applied.accepted)
        let composed = try ChatSlashSkillSelection.composePrompt(
            text: "先记录一个待办",
            selectedSkillIDs: applied.selectedSkillIDs,
            authorizedWorkflowIDs: boundAllowed,
            additionalBotSkills: registered
        )
        XCTAssertTrue(composed.contains("builtin:items"))
        XCTAssertTrue(composed.contains("read_skill"))

        // 6. SaugerSkillActivity recognizes read_skill for all 8 builtin workflows & all 21 new Bot operations.
        for skill in BuiltInWorkflowSkills.SkillID.allCases {
            let running = try XCTUnwrap(SaugerSkillActivity(tool: "read_skill", output: "处理中…", target: skill.builtinKey))
            XCTAssertEqual(running.action, "正在读取内置技能")
            XCTAssertEqual(running.detail, "\(skill.rawValue) · \(skill.chineseTitle)")

            let output = "# 内置技能 · \(skill.rawValue)（\(skill.chineseTitle)）\n本轮授权范围：..."
            let done = try XCTUnwrap(SaugerSkillActivity(tool: "read_skill", output: output, target: nil))
            XCTAssertEqual(done.action, "读取内置技能")
            XCTAssertEqual(done.detail, "\(skill.rawValue) · \(skill.chineseTitle)")
        }
        for toolName in ["item_list", "item_show", "item_create", "item_update", "item_comment",
                         "item_assign", "item_cancel", "item_start", "item_wait", "item_goal",
                         "item_check", "item_link", "item_complete",
                         "schedule_list", "schedule_create", "schedule_update", "schedule_control",
                         "patrol_scan", "patrol_list", "patrol_decide", "build_history"] {
            let act = try XCTUnwrap(SaugerSkillActivity(tool: toolName, output: "{}", target: nil), "Missing label for \(toolName)")
            XCTAssertEqual(act.action, "使用 Sauger 技能")
            XCTAssertFalse(act.detail.isEmpty)
        }
    }
}
