import Foundation
import XCTest
@testable import SaugerCore

final class ProjectChatCommandsTests: XCTestCase {
    private let known = ["Alpha", "Beta", "e\u{0301}-nfd"]

    func testSpecsExposeFourStrictToolsWithOptionalRequestID() {
        let specs = ProjectChatCommands.specs()
        XCTAssertEqual(
            specs.compactMap { $0["name"] as? String },
            ["chat_create", "chat_send", "chat_takeover", "chat_start"]
        )
        XCTAssertEqual(ProjectChatCommands.names, Set(["chat_create", "chat_send", "chat_takeover", "chat_start"]))

        for spec in specs {
            XCTAssertEqual(spec["type"] as? String, "function")
            let params = spec["parameters"] as? Object
            XCTAssertEqual(params?["additionalProperties"] as? Bool, false)
            let props = params?["properties"] as? [String: Object]
            XCTAssertNotNil(props?["project"])
            XCTAssertNotNil(props?["request_id"])
            XCTAssertNil(props?["path"])
            let required = Set(params?["required"] as? [String] ?? [])
            XCTAssertFalse(required.contains("request_id"))
        }

        let requiredByName = Dictionary(uniqueKeysWithValues: specs.compactMap { spec -> (String, Set<String>)? in
            guard let name = spec["name"] as? String,
                  let params = spec["parameters"] as? Object,
                  let required = params["required"] as? [String] else { return nil }
            return (name, Set(required))
        })
        XCTAssertEqual(requiredByName["chat_create"], Set(["project", "title"]))
        XCTAssertEqual(requiredByName["chat_send"], Set(["project", "chat_id", "prompt"]))
        XCTAssertEqual(requiredByName["chat_takeover"], Set(["project", "chat_id", "prompt"]))
        XCTAssertEqual(requiredByName["chat_start"], Set(["project", "title", "prompt"]))
    }

    func testDecodeValidCommandsIntoSingleTypedValue() throws {
        let createEmpty = try ProjectChatCommands.decode(
            "chat_create",
            ["project": "Alpha", "title": "  排查构建  "],
            knownProjects: known
        )
        XCTAssertEqual(
            createEmpty,
            ProjectChatCommands.Command(
                action: .create,
                project: "Alpha",
                title: "排查构建",
                chatID: nil,
                prompt: nil,
                requestID: nil
            )
        )

        let createPrompt = try ProjectChatCommands.decode(
            "chat_create",
            ["project": "Alpha", "title": "日志分析", "prompt": "  检查报错\n保留缩进", "request_id": "req_01-a.b"],
            knownProjects: known
        )
        XCTAssertEqual(createPrompt.action, .create)
        XCTAssertEqual(createPrompt.title, "日志分析")
        XCTAssertEqual(createPrompt.prompt, "  检查报错\n保留缩进")
        XCTAssertEqual(createPrompt.requestID, "req_01-a.b")
        XCTAssertNil(createPrompt.chatID)

        let start = try ProjectChatCommands.decode(
            "chat_start",
            ["project": "e\u{0301}-nfd", "title": "启动修复", "prompt": "执行代码审查", "request_id": "550e8400-e29b-41d4-a716-446655440000"],
            knownProjects: known
        )
        XCTAssertEqual(start.action, .create)
        XCTAssertEqual(start.project, "e\u{0301}-nfd")
        XCTAssertEqual(start.title, "启动修复")
        XCTAssertEqual(start.prompt, "执行代码审查")
        XCTAssertNil(start.chatID)

        let send = try ProjectChatCommands.decode(
            "chat_send",
            ["project": "Beta", "chat_id": "550E8400-E29B-41D4-A716-446655440000", "prompt": "继续补充测试"],
            knownProjects: known
        )
        XCTAssertEqual(send.action, .send)
        XCTAssertNil(send.title)
        XCTAssertEqual(send.chatID, "550E8400-E29B-41D4-A716-446655440000")

        let takeover = try ProjectChatCommands.decode(
            "chat_takeover",
            ["project": "Beta", "chat_id": "chat-legacy_2", "prompt": "接管并整理结论", "request_id": "tk-9"],
            knownProjects: known
        )
        XCTAssertEqual(takeover.action, .takeover)
        XCTAssertNil(takeover.title)
        XCTAssertEqual(takeover.chatID, "chat-legacy_2")
        XCTAssertEqual(takeover.requestID, "tk-9")
    }

    func testRejectsPathsCaseMismatchNormalizationAndInvalidFields() {
        let badProjects = [
            "", "alpha", " Alpha", "Alpha ", "Alpha/sub", "Alpha\\sub",
            "../Alpha", "./Alpha", "/abs/Alpha", "C:Alpha", "file:///Alpha",
            ".Alpha", "Alpha.", ".", "..", "Unknown", "\u{00E9}-nfd",
            "Alpha\n", "Alpha\0", "Alpha\u{202E}"
        ]
        for project in badProjects {
            XCTAssertThrowsError(
                try ProjectChatCommands.decode("chat_create", ["project": project, "title": "有效标题"], knownProjects: known),
                "Expected project rejection: \(project.debugDescription)"
            )
        }

        let badTitles = [
            "", "   \n\t ", "新会话", " 新会话 ", "a\nb", "a\rb", "a\tb",
            "a\0b", "a\u{202E}b", "有效标题\n",
            String(repeating: "测", count: 81),
            String(repeating: "👨\u{200D}👩\u{200D}👧\u{200D}👦", count: 21)
        ]
        for title in badTitles {
            XCTAssertThrowsError(
                try ProjectChatCommands.decode("chat_create", ["project": "Alpha", "title": title], knownProjects: known),
                "Expected title rejection: \(title.debugDescription)"
            )
        }

        let badPrompts = [
            "", "   \n\t\r  ", "hi\0there", "hi\u{0007}there", "hi\u{202E}there",
            "hi\u{2028}there", String(repeating: "a", count: ProjectChatCommands.maxPromptBytes + 1)
        ]
        for prompt in badPrompts {
            XCTAssertThrowsError(
                try ProjectChatCommands.decode("chat_create", ["project": "Alpha", "title": "有效标题", "prompt": prompt], knownProjects: known)
            )
            XCTAssertThrowsError(
                try ProjectChatCommands.decode("chat_start", ["project": "Alpha", "title": "有效标题", "prompt": prompt], knownProjects: known)
            )
        }

        let badChatIDs = ["", " id", "id ", "a b", "../id", "a/b", "a\\b", "a:b", ".", "..", "id\n", "id\u{202E}"]
        for chatID in badChatIDs {
            XCTAssertThrowsError(
                try ProjectChatCommands.decode("chat_send", ["project": "Alpha", "chat_id": chatID, "prompt": "hi"], knownProjects: known)
            )
        }

        let badRequestIDs = ["", " ", "req 1", "req/1", "req:1", ".req", "req.", ".", "..", "请求-1", String(repeating: "x", count: 129)]
        for requestID in badRequestIDs {
            XCTAssertThrowsError(
                try ProjectChatCommands.decode("chat_create", ["project": "Alpha", "title": "有效标题", "request_id": requestID], knownProjects: known)
            )
        }

        // Extra / path / wrong-tool keys and null values must be rejected.
        let badCalls: [(String, Object)] = [
            ("unknown", ["project": "Alpha", "title": "有效标题"]),
            ("chat_create", ["project": "Alpha", "title": "有效标题", "path": "/tmp/Alpha"]),
            ("chat_create", ["project": "Alpha", "title": "有效标题", "chat_id": "abc"]),
            ("chat_create", ["project": "Alpha", "title": "有效标题", "prompt": NSNull()]),
            ("chat_create", ["project": "Alpha", "title": "有效标题", "request_id": NSNull()]),
            ("chat_start", ["project": "Alpha", "title": "有效标题"]),
            ("chat_send", ["project": "Alpha", "chat_id": "abc", "prompt": "hi", "title": "不允许"]),
            ("chat_takeover", ["project": "Alpha", "chat_id": "abc"])
        ]
        for (name, args) in badCalls {
            XCTAssertThrowsError(try ProjectChatCommands.decode(name, args, knownProjects: known))
        }
    }

    func testAcceptsBoundaryTitleWithZWJEmojiAndGuidanceDistinguishesWorkers() throws {
        let twentyFamilies = String(repeating: "👨\u{200D}👩\u{200D}👧\u{200D}👦", count: 20)
        let cmd = try ProjectChatCommands.decode(
            "chat_create",
            ["project": "Alpha", "title": "  \(twentyFamilies)  "],
            knownProjects: known
        )
        XCTAssertEqual(cmd.title, twentyFamilies)

        let guide = ProjectChatCommands.guidance
        XCTAssertTrue(guide.contains("chat_create"))
        XCTAssertTrue(guide.contains("chat_start"))
        XCTAssertTrue(guide.contains("chat_send"))
        XCTAssertTrue(guide.contains("chat_takeover"))
        XCTAssertTrue(guide.contains("spawn_agent"))
        XCTAssertTrue(guide.contains("request_id"))
        XCTAssertTrue(guide.contains("Never pass a filesystem path"))
    }

    func testReviewIncludesTargetModelEndpointTitlePromptContextAndDisclosure() throws {
        let createEmpty = try ProjectChatCommands.decode(
            "chat_create",
            ["project": "Alpha", "title": "空会话"],
            knownProjects: known
        )
        let emptyReview = try ProjectChatCommands.review(
            for: createEmpty,
            model: "gpt-5",
            endpoint: "https://relay.example.com/v1"
        )
        XCTAssertEqual(emptyReview.title, "确认创建普通项目会话？")
        XCTAssertTrue(emptyReview.detail.contains("Alpha"))
        XCTAssertTrue(emptyReview.detail.contains("空会话"))
        XCTAssertTrue(emptyReview.detail.contains("gpt-5"))
        XCTAssertTrue(emptyReview.detail.contains("https://relay.example.com/v1/responses"))
        XCTAssertTrue(emptyReview.detail.contains("上下文处理："))
        XCTAssertTrue(emptyReview.detail.contains("风险与说明："))
        XCTAssertTrue(emptyReview.detail.contains("无初始提示词"))
        XCTAssertTrue(emptyReview.detail.contains("spawn_agent"))

        let takeover = try ProjectChatCommands.decode(
            "chat_takeover",
            ["project": "Beta", "chat_id": "chat-42", "prompt": "核对失败日志并给出补丁", "request_id": "req-42"],
            knownProjects: known
        )
        let takeoverReview = try ProjectChatCommands.review(
            for: takeover,
            model: "claude-sonnet-4",
            endpoint: "https://relay.example.com/v1/messages",
            existingTitle: "CI 修复",
            contextHandling: .custom("接管后保留原有 6 条对话，停止旧任务后再执行新提示词。"),
            additionalDisclosure: "目标会话存在未完成的恢复记录。"
        )
        XCTAssertEqual(takeoverReview.title, "确认接管普通项目会话？")
        XCTAssertTrue(takeoverReview.detail.contains("Beta"))
        XCTAssertTrue(takeoverReview.detail.contains("chat-42"))
        XCTAssertTrue(takeoverReview.detail.contains("CI 修复"))
        XCTAssertTrue(takeoverReview.detail.contains("req-42"))
        XCTAssertTrue(takeoverReview.detail.contains("claude-sonnet-4"))
        XCTAssertTrue(takeoverReview.detail.contains("https://relay.example.com/v1/messages"))
        XCTAssertTrue(takeoverReview.detail.contains("接管后保留原有 6 条对话"))
        XCTAssertTrue(takeoverReview.detail.contains("目标会话存在未完成的恢复记录。"))
        XCTAssertTrue(takeoverReview.detail.contains("核对失败日志并给出补丁"))

        // Disclosure must appear before prompt text so long prompts cannot hide it.
        let disclosureIndex = try XCTUnwrap(takeoverReview.detail.range(of: "风险与说明：")?.lowerBound)
        let promptIndex = try XCTUnwrap(takeoverReview.detail.range(of: "提示词（请核对全文后批准）：")?.lowerBound)
        XCTAssertLessThan(disclosureIndex, promptIndex)

        // Invalid endpoint, model, mismatched contextHandling, or forged Command must throw.
        XCTAssertThrowsError(try ProjectChatCommands.review(for: takeover, model: "m", endpoint: "http://insecure.example.com/v1"))
        XCTAssertThrowsError(try ProjectChatCommands.review(for: takeover, model: "m", endpoint: "https://relay.example.com/v1?key=secret"))
        XCTAssertThrowsError(try ProjectChatCommands.review(for: takeover, model: "bad model", endpoint: "https://relay.example.com/v1"))
        XCTAssertThrowsError(try ProjectChatCommands.review(for: takeover, model: "m", endpoint: "https://relay.example.com/v1", contextHandling: .freshEmpty))
        let forged = ProjectChatCommands.Command(action: .create, project: "../escape", title: "x", chatID: nil, prompt: nil, requestID: nil)
        XCTAssertThrowsError(try ProjectChatCommands.review(for: forged, model: "m", endpoint: "https://relay.example.com/v1"))
    }
}
