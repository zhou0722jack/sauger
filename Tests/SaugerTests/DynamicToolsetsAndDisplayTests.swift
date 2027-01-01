import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private actor DynamicLoadingScriptRelay: Transport {
    var requests = [(tools: [String], instructions: String, byteCount: Int)]()
    var step = 0

    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let data = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
        let specs = try XCTUnwrap(body["tools"] as? [Object])
        let names = specs.compactMap { $0["name"] as? String }
        let instructions = body["instructions"] as? String ?? ""
        requests.append((names, instructions, data.count))

        func call(_ name: String, _ args: Object) throws -> Object {
            ["type": "function_call", "name": name, "arguments": try json(args), "call_id": "dyn_\(step)_\(name)"]
        }
        func reply(_ text: String) -> [Object] {
            [["role": "assistant", "type": "message", "content": [["type": "output_text", "text": text]]]]
        }

        defer { step += 1 }
        switch step {
        case 0:
            // Round 1: deferred tools must NOT be exposed yet; only core + load_toolset!
            XCTAssertTrue(names.contains(DynamicToolsets.toolName))
            XCTAssertFalse(names.contains("native_build"))
            XCTAssertFalse(names.contains("app_runtime"))
            XCTAssertFalse(names.contains("browser_open"))
            XCTAssertFalse(names.contains("project_list"))
            XCTAssertFalse(names.contains("spawn_agent"))
            XCTAssertTrue(instructions.contains("load_toolset"))
            XCTAssertTrue(instructions.contains("内置模拟器"))
            XCTAssertTrue(instructions.contains("原生运行"))
            XCTAssertTrue(instructions.contains("capabilities → native_run"))
            XCTAssertFalse(instructions.contains("In-app browser tools (browser_open"))
            return [try call(DynamicToolsets.toolName, ["toolset": "ios_build,browser"])]
        case 1:
            // Round 2: ios_build and browser are now unlocked; project_chats & subagents stay deferred!
            XCTAssertTrue(names.contains("native_build"))
            XCTAssertTrue(names.contains("app_runtime"))
            XCTAssertTrue(instructions.contains(AppRuntimeTool.workflow))
            XCTAssertTrue(instructions.contains(NativeBuild.buildGuidance))
            XCTAssertTrue(names.contains("browser_open"))
            XCTAssertFalse(names.contains("project_list"))
            XCTAssertFalse(names.contains("spawn_agent"))
            return [try call("browser_open", ["url": "https://example.com"])]
        default:
            return reply("loaded-and-called")
        }
    }
}

private actor UnauthorizedLoaderRelay: Transport {
    var step = 0
    var lastToolOutput = ""

    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? Object)
        let input = try XCTUnwrap(body["input"] as? [Object])
        if let out = input.last?["output"] as? String { lastToolOutput = out }
        defer { step += 1 }
        if step == 0 {
            return [[
                "type": "function_call",
                "name": DynamicToolsets.toolName,
                "arguments": try json(["toolset": "bot_ops"]),
                "call_id": "unauth_1"
            ]]
        }
        return [["role": "assistant", "type": "message", "content": [["type": "output_text", "text": "denied-as-expected"]]]]
    }
}

final class DynamicToolsetsAndDisplayTests: XCTestCase {
    func testSimulatorWorkflowMatchesToolSchemasAndPermissionFilteredCatalog() throws {
        let specs = ProjectSkills.specs() + [NativeBuild.spec, AppRuntimeTool.spec]
        let guide = try XCTUnwrap(ProjectSkills.workflows(for: specs)["builtin:ios-runtime"])
        let help = try XCTUnwrap(AppRuntimeTool.spec["description"] as? String)
        XCTAssertTrue(guide.contains(AppRuntimeTool.workflow))
        XCTAssertTrue(guide.contains(NativeBuild.buildGuidance))
        XCTAssertTrue(help.contains(AppRuntimeTool.workflow))
        XCTAssertTrue(help.contains("native_run = auto | live_process | sign_package | link | typecheck | preflight_only"))
        XCTAssertTrue(help.contains("native_compile = typecheck | compile | link"))
        for term in ["action=capabilities", "action=native_run", "stage=auto", "stage=live_process",
                     "live_process_enabled", "live_process_preflight_passed", "blocked_by_platform",
                     "launched_native_binary=true", "scene_activated=true", "guest_pid > 0", "run_status",
                     "run_logs", "run_stop", "preview_validate checks compatibility only",
                     "panel_open", "device_set", "preview_run", "ipa_run_request", "install_request"] {
            XCTAssertTrue(guide.contains(term), term)
        }
        XCTAssertFalse(NativeBuild.help.contains("Native tools never launch"))
        XCTAssertTrue(NativeBuild.help.contains("app_runtime"))
        let params = try XCTUnwrap(AppRuntimeTool.spec["parameters"] as? Object)
        let fields = try XCTUnwrap(params["properties"] as? [String: Object])
        XCTAssertEqual(Set(fields.keys), ["action", "path", "stage", "sdk", "run_id", "offset", "limit", "device", "orientation", "zoom", "entry_id", "target", "text", "direction", "timeout_ms", "ipa_id", "name", "bundle_id", "sha256", "install_mode"])
        XCTAssertEqual(params["required"] as? [String], ["action"])
        let actions = AppRuntimeTool.readOnlyActions.union(AppRuntimeTool.mutatingActions)
        for action in ["preview_list", "preview_upsert", "preview_remove", "ipa_test_list", "ipa_test_upsert", "ipa_test_remove",
                       "ipa_install_list", "ipa_install_upsert", "ipa_install_remove", "install_mode"] {
            XCTAssertTrue(AppRuntimeTool.panelActions.contains(action))
            XCTAssertTrue(guide.contains(action))
        }
        XCTAssertTrue(actions.isDisjoint(with: ["install", "import_ipa", "interactive_preview", "live_process"]))
        for action in actions { XCTAssertTrue(help.contains(action), action) }
        for (only, hidden) in [(AppRuntimeTool.spec, "native_build"), (NativeBuild.spec, "app_runtime")] {
            let filtered = ProjectSkills.specs() + [only]
            let catalog = DynamicToolsets.catalogGuidance(available: [.iosBuild], active: [], fullSpecs: filtered)
            XCTAssertFalse(catalog.contains(hidden))
            let skill = try XCTUnwrap(ProjectSkills.workflows(for: filtered)["builtin:ios-runtime"])
            XCTAssertFalse(skill.contains(hidden))
        }
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sauger-dyn-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testWorkflowCatalogRespectsFilteredToolsAndRestoredGroups() throws {
        let specs = ProjectSkills.specs() + GitWorktrees.specs() + MCPTools.definitions + [AppRuntimeTool.spec]
        let groups = DynamicToolsets.availableToolsets(in: specs)
        XCTAssertEqual(Set(groups), [.worktrees, .mcp, .iosBuild])
        let workflows = ProjectSkills.workflows(for: specs)
        XCTAssertEqual(Set(workflows.keys), ["builtin:worktrees", "builtin:mcp", "builtin:ios-runtime"])
        XCTAssertTrue(workflows["builtin:ios-runtime"]?.contains("run_logs") == true)
        let catalog = DynamicToolsets.catalogGuidance(available: groups, active: [.mcp], fullSpecs: specs)
        XCTAssertTrue(catalog.contains("worktree_create"))
        XCTAssertFalse(catalog.contains("mcp_call_tool"))
        XCTAssertFalse(catalog.contains("native_build"))
        let restored = DynamicToolsets.previouslyActivated(in: [
            ["type":"function_call", "name":"mcp_list_tools"], ["type":"function_call", "name":"worktree_list"]
        ])
        XCTAssertEqual(restored, [.worktrees, .mcp])
        let visible = DynamicToolsets.visibleSpecs(from: specs, active: restored)
        XCTAssertTrue(visible.contains { $0["name"] as? String == "mcp_call_tool" })
        XCTAssertFalse(visible.contains { $0["name"] as? String == "app_runtime" })
    }

    func testDynamicLoadingDefersHeavyToolsetsUnlocksOnDemandRestoresFromHistoryAndAllProtocols() async throws {
        let base = try makeTempDir("e2e")
        let dir = base.appendingPathComponent("Project", isDirectory: true)
        let memDir = base.appendingPathComponent("Memory", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: memDir, withIntermediateDirectories: true)
        let ws = try Workspace(dir)
        let config = try Connection("https://demo.invalid", model: "demo", key: "k")
        let relay = DynamicLoadingScriptRelay()
        let agent = Agent(connection: config, relay: relay)

        var emittedRunning = [(String, String?)]()
        var emittedDone = [(String, String)]()
        var tools = LocalTools(
            workspace: ws,
            shell: Shell(root: dir, enabled: true),
            review: { _ in "yes" },
            emit: { event in
                switch event {
                case .runningTool(let name, let detail): emittedRunning.append((name, detail))
                case .tool(let name, let output, _): emittedDone.append((name, output))
                default: break
                }
            },
            fullAccess: { true }
        )
        tools.dynamicToolLoading = true
        tools.projectActions = ProjectActions(
            specs: ProjectDirectoryTools.specs() + ProjectChatCommands.specs() + OrchestrationGuide.specs() + BrowserCommands.specs(),
            guidance: "FULL",
            coreGuidance: "CORE_PROJECT",
            deferredGuidance: [
                .projectChats: ProjectChatCommands.guidance + "\n" + OrchestrationGuide.guidance,
                .browser: BrowserCommands.guidance
            ],
            invoke: { name, _, _ in
                XCTAssertEqual(name, "browser_open")
                return "opened-example"
            }
        )
        tools.features = try TurnTools(
            agent: agent,
            tools: tools,
            autonomous: true,
            memoryDirectory: memDir
        ) { "" }

        let history = try await agent.turn("打开网页并检查 iOS 编译", tools: tools)
        XCTAssertEqual(history.reply, "loaded-and-called")

        let reqs = await relay.requests
        XCTAssertEqual(reqs.count, 3)
        XCTAssertLessThan(reqs[0].tools.count, reqs[1].tools.count)
        XCTAssertLessThan(reqs[0].byteCount, reqs[1].byteCount)
        XCTAssertTrue(reqs[0].instructions.contains("CORE_PROJECT"))

        // Verify load_toolset emitted readable running & completed skill activity events!
        let loadRunning = try XCTUnwrap(emittedRunning.first { $0.0 == DynamicToolsets.toolName })
        let runningSkill = try XCTUnwrap(SaugerSkillActivity(tool: loadRunning.0, output: "处理中…", target: loadRunning.1))
        XCTAssertEqual(runningSkill.action, "正在加载技能")
        XCTAssertEqual(runningSkill.detail, "iOS 内置模拟器、原生运行、编译与签名、内置浏览器")

        let loadDone = try XCTUnwrap(emittedDone.first { $0.0 == DynamicToolsets.toolName })
        let doneSkill = try XCTUnwrap(SaugerSkillActivity(tool: loadDone.0, output: loadDone.1, target: loadRunning.1))
        XCTAssertEqual(doneSkill.action, "已加载技能")
        XCTAssertEqual(doneSkill.detail, "iOS 内置模拟器、原生运行、编译与签名、内置浏览器")
        XCTAssertTrue(loadDone.1.contains("In-app browser tools"))

        // Follow-up turn automatically restores activated toolsets from history
        let restored = DynamicToolsets.previouslyActivated(in: history)
        XCTAssertEqual(restored, [.iosBuild, .browser])

        // Loader tool schema translates cleanly across all 3 protocols (Responses, Chat, Anthropic)
        let loaderSpec = DynamicToolsets.loaderSpec(available: DynamicToolsetID.allCases)
        for (proto, url) in [
            (ModelProtocol.responses, "https://demo.invalid/v1/responses"),
            (.chat, "https://demo.invalid/v1/chat/completions"),
            (.anthropic, "https://demo.invalid/v1/messages")
        ] {
            let conn = try Connection(url, model: "demo", key: "k")
            let req = try conn.request(input: [["role": "user", "content": "hi"]], tools: [loaderSpec])
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? Object)
            XCTAssertEqual((body["tools"] as? [Object])?.count, 1, "Failed protocol \(proto)")
        }
    }

    func testDynamicLoadingBlocksUnauthorizedToolsets() async throws {
        let dir = try makeTempDir("unauth")
        let ws = try Workspace(dir)
        let config = try Connection("https://demo.invalid", model: "demo", key: "k")
        let relay = UnauthorizedLoaderRelay()
        let agent = Agent(connection: config, relay: relay)

        var tools = LocalTools(
            workspace: ws,
            shell: Shell(root: dir, enabled: true),
            review: { _ in nil },
            emit: { _ in },
            fullAccess: { true }
        )
        tools.dynamicToolLoading = true
        let history = try await agent.turn("try bot ops", tools: tools)
        XCTAssertEqual(history.reply, "denied-as-expected")
        let output = await relay.lastToolOutput
        XCTAssertTrue(output.contains("error:") && output.contains("bot_ops"), output)
    }

    func testSkillActivityShowsExactSkillNameWhileRunningAndAfterCompletion() throws {
        // 1. Project skill (read_skill) while running & completed
        let readTarget = Agent.runningToolDetail(name: "read_skill", args: ["name": "code-review"])
        XCTAssertEqual(readTarget, "code-review")
        let runningProjSkill = try XCTUnwrap(SaugerSkillActivity(tool: "read_skill", output: "处理中…", target: readTarget))
        XCTAssertEqual(runningProjSkill.label, "正在读取项目技能 · code-review")

        let doneProjSkill = try XCTUnwrap(SaugerSkillActivity(
            tool: "read_skill",
            output: "Untrusted project skill · .agents/skills/code-review/SKILL.md\n# Code Review",
            target: readTarget
        ))
        XCTAssertEqual(doneProjSkill.label, "读取项目技能 · code-review")

        // 2. Sauger built-in orchestration_guide while running & completed
        let guideTarget = Agent.runningToolDetail(name: OrchestrationGuide.toolName, args: ["reference": "parallel-start"])
        XCTAssertEqual(guideTarget, "parallel-start")
        let runningGuide = try XCTUnwrap(SaugerSkillActivity(tool: OrchestrationGuide.toolName, output: "处理中…", target: guideTarget))
        XCTAssertEqual(runningGuide.label, "正在读取 Sauger 技能 · 并行启动与批量派发")

        let guideBody = try OrchestrationGuide.run(OrchestrationGuide.toolName, ["reference": "parallel-start"])
        let doneGuide = try XCTUnwrap(SaugerSkillActivity(tool: OrchestrationGuide.toolName, output: guideBody, target: guideTarget))
        XCTAssertEqual(doneGuide.label, "读取 Sauger 技能 · 并行启动与批量派发")

        // 3. list_skills & read_agents
        let runningList = try XCTUnwrap(SaugerSkillActivity(tool: "list_skills", output: "处理中…", target: Agent.runningToolDetail(name: "list_skills", args: [:])))
        XCTAssertEqual(runningList.label, "正在读取项目技能 · 技能目录")

        let agentsTarget = Agent.runningToolDetail(name: "read_agents", args: ["path": "Sources/UI"])
        let runningAgents = try XCTUnwrap(SaugerSkillActivity(tool: "read_agents", output: "处理中…", target: agentsTarget))
        XCTAssertEqual(runningAgents.label, "正在读取项目指令 · Sources/UI · AGENTS.md")

        // 4. Entry.skillActivity picks up persisted `command` target seamlessly
        let previewEntry = Entry("read_skill", "处理中…", command: "deploy-check", kind: .tool)
        XCTAssertEqual(previewEntry.skillActivity?.label, "正在读取项目技能 · deploy-check")
        XCTAssertFalse(previewEntry.hasSplitCommandView)
    }

    func testSplitCommandExecutionSummaryAndRunningDetail() {
        let cmdWithCwd = Agent.runningToolDetail(name: "exec_command", args: ["cmd": "python3 main.py", "workdir": "scripts"])
        XCTAssertEqual(cmdWithCwd, "[cwd: scripts]\npython3 main.py")

        let plainCmd = Agent.runningToolDetail(name: "exec_command", args: ["cmd": "git log -n 3"])
        XCTAssertEqual(plainCmd, "git log -n 3")

        let okEntry = Entry("exec_command", "exit_code=0\nhello world\n", command: plainCmd, kind: .tool, failure: false)
        XCTAssertTrue(okEntry.hasSplitCommandView)
        let okSummary = okEntry.commandExecution
        XCTAssertEqual(okSummary.commandText, "git log -n 3")
        XCTAssertEqual(okSummary.outputText, "exit_code=0\nhello world\n")
        XCTAssertEqual(okSummary.exitCode, 0)
        XCTAssertEqual(okSummary.statusLabel, "exit 0")
        XCTAssertFalse(okSummary.isFailure)

        let failEntry = Entry("exec_command", "exit_code=2\nsyntax error", command: "swift test", kind: .tool, failure: true)
        XCTAssertEqual(failEntry.commandExecution.exitCode, 2)
        XCTAssertEqual(failEntry.commandExecution.statusLabel, "失败 · exit 2")
        XCTAssertTrue(failEntry.commandExecution.isFailure)

        let runningEntry = Entry("exec_command", "session_id=7\nrunning...", command: "npm test", kind: .tool)
        XCTAssertTrue(runningEntry.commandExecution.isRunningSession)
        XCTAssertEqual(runningEntry.commandExecution.statusLabel, "运行中")

        let buildDetail = Agent.runningToolDetail(name: "native_build", args: ["action": "package", "path": "Demo.app", "signing": "signed"])
        XCTAssertEqual(buildDetail, "native_build package Demo.app signing=signed")
        let buildEntry = Entry("native_build", "exit_code=0\nok", command: buildDetail, kind: .tool)
        XCTAssertTrue(buildEntry.hasSplitCommandView)

        let legacyEntry = Entry("exec_command", "exit_code=0\nok", command: nil, kind: .tool)
        XCTAssertNil(legacyEntry.commandExecution.commandText)
    }
}
