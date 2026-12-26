import Foundation
import XCTest
@testable import SaugerCore

final class OrchestrationGuideTests: XCTestCase {
    private let expectedReferences = [
        "coordinator-loop",
        "parallel-start",
        "placement-and-remote",
        "messaging-and-gates",
        "recovery-and-cleanup",
        "worker-teardown",
        "low-level-topology"
    ]

    func testSpecsAndGuidanceExposeExpectedContract() {
        let specs = OrchestrationGuide.specs()
        XCTAssertEqual(specs.count, 1)
        let spec = specs[0]
        XCTAssertEqual(spec["type"] as? String, "function")
        XCTAssertEqual(spec["name"] as? String, "orchestration_guide")
        XCTAssertEqual(OrchestrationGuide.names, Set(["orchestration_guide"]))
        XCTAssertEqual(OrchestrationGuide.references, expectedReferences)

        let params = spec["parameters"] as? Object
        XCTAssertEqual(params?["additionalProperties"] as? Bool, false)
        XCTAssertEqual(params?["required"] as? [String], [])
        let props = params?["properties"] as? [String: Object]
        XCTAssertEqual(props?["reference"]?["type"] as? String, "string")

        for reference in expectedReferences {
            XCTAssertTrue(OrchestrationGuide.guidance.contains(reference), "guidance 缺少章节 \(reference)")
        }
        let requiredGuidanceTools = [
            "orchestration_guide",
            "project_list", "project_search", "project_show",
            "chat_create", "chat_start", "chat_send", "chat_takeover",
            "chat_list", "chat_read", "chat_batch",
            "spawn_agent", "wait_agent", "stop_agent"
        ]
        for tool in requiredGuidanceTools {
            XCTAssertTrue(OrchestrationGuide.guidance.contains(tool), "guidance 缺少工具 \(tool)")
        }
    }

    func testIndexAndAllSevenSectionsReturnLocalChineseContent() throws {
        let index = try OrchestrationGuide.run("orchestration_guide", [:])
        XCTAssertTrue(index.contains("编排指南目录"))

        var combined = [OrchestrationGuide.guidance, index]
        for reference in expectedReferences {
            let text = try OrchestrationGuide.run("orchestration_guide", ["reference": reference])
            XCTAssertTrue(text.contains(reference), "章节正文缺少标识 \(reference)")
            XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            combined.append(text)
        }

        let corpus = combined.joined(separator: "\n")
        let requiredTools = [
            "chat_create", "chat_start", "chat_send", "chat_takeover",
            "chat_list", "chat_read", "chat_batch",
            "project_list", "project_search", "project_show",
            "list_agent_models", "spawn_agent", "list_agents",
            "send_message", "followup_task", "wait_agent",
            "interrupt_agent", "stop_agent",
            "worktree_list", "worktree_create", "worktree_remove",
            "run_create", "run_list", "run_show",
            "task_create", "task_list", "task_show", "task_update",
            "run_execute", "task_retry", "dispatch_list", "dispatch_show",
            "gate_create", "gate_list", "gate_resolve",
            "bot_directory", "bot_inbox", "bot_read_mail", "bot_send", "bot_reply"
        ]
        for tool in requiredTools {
            XCTAssertTrue(corpus.contains(tool), "编排指南缺少工具 \(tool)")
        }

        let forbiddenDesktopMarkers = [
            "orca orchestration",
            "orca terminal",
            "orca worktree",
            "orca browser",
            "orca computer",
            "worker-start",
            "worker_done",
            "orca_session_id"
        ]
        for marker in forbiddenDesktopMarkers {
            XCTAssertFalse(corpus.lowercased().contains(marker), "不应包含桌面端命令 \(marker)")
        }
    }

    func testRejectsUnknownToolInvalidArgsAndUnknownReference() {
        XCTAssertThrowsError(try OrchestrationGuide.run("unknown_tool", [:]))
        XCTAssertThrowsError(try OrchestrationGuide.run("orchestration_guide", ["reference": 123]))
        XCTAssertThrowsError(try OrchestrationGuide.run("orchestration_guide", ["extra": "value"]))
        XCTAssertThrowsError(try OrchestrationGuide.run("orchestration_guide", ["reference": ""]))
        XCTAssertThrowsError(try OrchestrationGuide.run("orchestration_guide", ["reference": " coordinator-loop "]))
        XCTAssertThrowsError(try OrchestrationGuide.run("orchestration_guide", ["reference": "COORDINATOR-LOOP"]))
        XCTAssertThrowsError(try OrchestrationGuide.run("orchestration_guide", ["reference": "../coordinator-loop"]))
        XCTAssertThrowsError(try OrchestrationGuide.run("orchestration_guide", ["reference": "does-not-exist"]))
    }
}
