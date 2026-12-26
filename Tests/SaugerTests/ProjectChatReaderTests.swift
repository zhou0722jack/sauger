import Foundation
import XCTest
@testable import SaugerCore

#if canImport(SQLite3)
final class ProjectChatReaderTests: XCTestCase {
    private var documents: URL!
    private var journalDir: URL!
    private var store: ProjectStore!
    private var journal: Journal!
    private let endpoint = "https://relay.invalid/v1/responses"
    private let model = "model-A"

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString)
        documents = base.appendingPathComponent("docs", isDirectory: true)
        journalDir = base.appendingPathComponent("journal", isDirectory: true)
        try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)
        store = try ProjectStore(documents: documents)
        journal = try Journal(directory: journalDir)
    }

    override func tearDownWithError() throws {
        let base = documents.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: base.path) {
            try FileManager.default.removeItem(at: base)
        }
    }

    private func makeProject(_ name: String) throws -> URL {
        let url = store.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func scope(project: String, endpoint: String? = nil, model: String? = nil) -> String {
        [project, endpoint ?? self.endpoint, model ?? self.model].joined(separator: "\n")
    }

    @MainActor
    func testSpecsExposeChatListAndChatRead() {
        let specs = ProjectChatReader.specs()
        XCTAssertEqual(specs.compactMap { $0["name"] as? String }, ["chat_list", "chat_read"])
        for spec in specs {
            XCTAssertEqual(spec["type"] as? String, "function")
            let parameters = spec["parameters"] as? Object
            XCTAssertEqual(parameters?["additionalProperties"] as? Bool, false)
        }
    }

    @MainActor
    func testListPagesSearchesAndIsolatesScopesWithoutActivating() async throws {
        _ = try makeProject("alpha")
        _ = try makeProject("beta")
        let alphaScope = scope(project: "alpha")
        let active = try journal.create(scope: alphaScope)
        try journal.rename(active, title: "当前活跃构建")
        try journal.saveDraft("活跃草稿", id: active)

        let second = try journal.createDetached(scope: alphaScope, title: "修复登录问题")
        try journal.pin(second)
        let third = try journal.createDetached(scope: alphaScope, title: "构建缓存优化")

        // Other project, endpoint, model, and Bot chats must never appear.
        _ = try journal.createDetached(scope: scope(project: "beta"), title: "beta构建")
        _ = try journal.createDetached(scope: scope(project: "alpha", endpoint: "https://other.invalid/v1/responses"), title: "otherEndpoint构建")
        _ = try journal.createDetached(scope: scope(project: "alpha", model: "model-B"), title: "otherModel构建")
        _ = try BotChats.create(journal, base: alphaScope, botID: "bot-1", title: "bot构建")

        // Unmigrated legacy entries must remain untouched.
        let legacyScope = scope(project: "beta", model: "legacy-model")
        try journal.write(Entry("你", "旧记录"), id: legacyScope)

        var seenDetail = ""
        let page1Raw = try await ProjectChatReader.run(
            "chat_list",
            ["project": "alpha", "offset": 0, "limit": 2],
            store: store,
            journal: journal,
            endpoint: endpoint,
            model: model
        ) { item in
            seenDetail = item.detail
            return "ok"
        }
        XCTAssertFalse(seenDetail.contains(store.root.path))
        XCTAssertFalse(page1Raw.contains(store.root.path))
        XCTAssertFalse(page1Raw.contains("活跃草稿"))
        let page1 = try object(page1Raw)
        XCTAssertEqual(page1["total"] as? Int, 3)
        XCTAssertEqual(page1["has_more"] as? Bool, true)
        XCTAssertEqual(page1["next_offset"] as? Int, 2)
        let items1 = try XCTUnwrap(page1["conversations"] as? [Object])
        XCTAssertEqual(items1.first?["id"] as? String, second)
        XCTAssertEqual(items1.first?["pinned"] as? Bool, true)

        let searchRaw = try await ProjectChatReader.run(
            "chat_list",
            ["project": "alpha", "query": "构建"],
            store: store,
            journal: journal,
            endpoint: endpoint,
            model: model
        ) { _ in "ok" }
        let search = try object(searchRaw)
        let searchIDs = Set((search["conversations"] as? [Object] ?? []).compactMap { $0["id"] as? String })
        XCTAssertEqual(searchIDs, Set([active, third]))

        // Active chat and unmigrated legacy scope remain untouched.
        XCTAssertTrue(try journal.list(scope: legacyScope).isEmpty)
        let restored = try journal.restore(scope: alphaScope)
        XCTAssertEqual(restored.id, active)
        XCTAssertEqual(restored.draft, "活跃草稿")
    }

    @MainActor
    func testReadReturnsBoundedUserAssistantMessagesOnlyWithoutMutating() async throws {
        _ = try makeProject("alpha")
        let alphaScope = scope(project: "alpha")
        let active = try journal.create(scope: alphaScope)
        try journal.saveDraft("当前草稿", id: active)

        let target = try journal.createDetached(scope: alphaScope, title: "历史排查")
        try journal.rename(target, title: "历史排查\n伪造标题行")
        try journal.saveDraft("保密草稿内容", id: target)
        let longText = String(repeating: "汉", count: 2_000)
        try journal.begin("问题1", id: target)
        try journal.write(Entry("exec_command", "secret tool output", kind: .tool), id: target)
        try journal.write(Entry("思考摘要", "internal reasoning", kind: .thinking), id: target)
        try journal.write(Entry("计划", "internal plan", kind: .activity), id: target)
        try journal.write(Entry("Sauger", "回答1"), id: target)
        try journal.write(Entry("已停止", "system stop"), id: target)
        try journal.write(Entry("你", "问题2"), id: target)
        try journal.write(Entry("Sauger", longText), id: target)
        try journal.write(Entry("本轮变更", "snap-1"), id: target)
        // Leave pending=1 intentionally to verify non-activating read does not clear it.

        var reviewDetail = ""
        let raw = try await ProjectChatReader.run(
            "chat_read",
            ["project": "alpha", "chat_id": target, "offset": 0, "max_messages": 2],
            store: store,
            journal: journal,
            endpoint: endpoint,
            model: model
        ) { item in
            reviewDetail = item.detail
            return "ok"
        }
        XCTAssertFalse(reviewDetail.contains("历史排查\n伪造标题行"))
        XCTAssertTrue(reviewDetail.contains("「历史排查 伪造标题行」"))
        XCTAssertFalse(reviewDetail.contains("保密草稿内容"))
        XCTAssertFalse(reviewDetail.contains("secret tool output"))
        XCTAssertFalse(reviewDetail.contains("internal reasoning"))
        XCTAssertFalse(reviewDetail.contains(store.root.path))
        XCTAssertTrue(reviewDetail.contains("问题2"))
        XCTAssertTrue(reviewDetail.contains("存在运行中或中断待恢复任务"))

        let result = try object(raw)
        XCTAssertEqual(result["total_messages"] as? Int, 4)
        XCTAssertEqual(result["returned_messages"] as? Int, 2)
        XCTAssertEqual(result["has_older"] as? Bool, true)
        XCTAssertEqual(result["next_offset"] as? Int, 2)
        XCTAssertEqual(result["truncated"] as? Bool, true)
        XCTAssertEqual(result["interrupted"] as? Bool, true)
        XCTAssertFalse(raw.contains("保密草稿内容"))
        XCTAssertFalse(raw.contains("secret tool output"))
        XCTAssertFalse(raw.contains("internal reasoning"))
        XCTAssertFalse(raw.contains("system stop"))

        let messages = try XCTUnwrap(result["messages"] as? [Object])
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["user", "assistant"])
        XCTAssertEqual(messages[0]["text"] as? String, "问题2")
        XCTAssertEqual(messages[1]["truncated"] as? Bool, true)
        let boundedText = try XCTUnwrap(messages[1]["text"] as? String)
        XCTAssertLessThanOrEqual(boundedText.utf8.count, ProjectChatReader.maxMessageBytes)

        // Target remains pending with draft preserved; active remains unchanged.
        let inspected = try journal.inspectDetached(scope: alphaScope, id: target)
        XCTAssertTrue(inspected.interrupted)
        XCTAssertEqual(inspected.draft, "保密草稿内容")
        XCTAssertEqual(inspected.entries.count, 9)
        let current = try journal.restore(scope: alphaScope)
        XCTAssertEqual(current.id, active)
        XCTAssertEqual(current.draft, "当前草稿")

        // Paging backward returns the older user/assistant pair cleanly.
        let olderRaw = try await ProjectChatReader.run(
            "chat_read",
            ["project": "alpha", "chat_id": target, "offset": 2, "max_messages": 2],
            store: store,
            journal: journal,
            endpoint: endpoint,
            model: model
        ) { _ in "ok" }
        let older = try object(olderRaw)
        XCTAssertEqual(older["has_older"] as? Bool, false)
        let olderMessages = try XCTUnwrap(older["messages"] as? [Object])
        XCTAssertEqual(olderMessages.map { $0["role"] as? String }, ["user", "assistant"])
        XCTAssertEqual(olderMessages.map { $0["text"] as? String }, ["问题1", "回答1"])
    }

    @MainActor
    func testTotalByteBudgetPagesWithoutGaps() async throws {
        _ = try makeProject("alpha")
        let alphaScope = scope(project: "alpha")
        let target = try journal.createDetached(scope: alphaScope, title: "长对话")
        let chunk = String(repeating: "a", count: 3_900)
        for index in 1...8 {
            let text = "m\(index)-" + chunk
            try journal.write(Entry(index.isMultiple(of: 2) ? "Sauger" : "你", text), id: target)
        }

        let firstRaw = try await ProjectChatReader.run(
            "chat_read",
            ["project": "alpha", "chat_id": target, "offset": 0, "max_messages": 20],
            store: store,
            journal: journal,
            endpoint: endpoint,
            model: model
        ) { _ in "ok" }
        let first = try object(firstRaw)
        XCTAssertEqual(first["total_messages"] as? Int, 8)
        XCTAssertEqual(first["returned_messages"] as? Int, 6)
        XCTAssertEqual(first["has_older"] as? Bool, true)
        XCTAssertEqual(first["next_offset"] as? Int, 6)
        XCTAssertEqual(first["truncated"] as? Bool, true)
        let firstTexts = (first["messages"] as? [Object] ?? []).compactMap { $0["text"] as? String }
        XCTAssertTrue(firstTexts.first?.hasPrefix("m3-") == true)
        XCTAssertTrue(firstTexts.last?.hasPrefix("m8-") == true)

        let secondRaw = try await ProjectChatReader.run(
            "chat_read",
            ["project": "alpha", "chat_id": target, "offset": 6, "max_messages": 20],
            store: store,
            journal: journal,
            endpoint: endpoint,
            model: model
        ) { _ in "ok" }
        let second = try object(secondRaw)
        XCTAssertEqual(second["returned_messages"] as? Int, 2)
        XCTAssertEqual(second["has_older"] as? Bool, false)
        XCTAssertNil(second["next_offset"])
        let secondTexts = (second["messages"] as? [Object] ?? []).compactMap { $0["text"] as? String }
        XCTAssertTrue(secondTexts.first?.hasPrefix("m1-") == true)
        XCTAssertTrue(secondTexts.last?.hasPrefix("m2-") == true)
    }

    @MainActor
    func testDenialTOCTOUScopeIsolationAndInputValidation() async throws {
        _ = try makeProject("alpha")
        let alphaScope = scope(project: "alpha")
        let chat = try journal.createDetached(scope: alphaScope, title: "敏感会话")
        try journal.begin("敏感消息", id: chat)
        let botChat = try BotChats.create(journal, base: alphaScope, botID: "bot-1", title: "Bot任务")

        // Denied review blocks returning data for both list (even empty) and read.
        do {
            _ = try await ProjectChatReader.run(
                "chat_list",
                ["project": "alpha", "query": "不存在"],
                store: store,
                journal: journal,
                endpoint: endpoint,
                model: model
            ) { _ in nil }
            XCTFail("Expected list denial")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("未批准"))
        }

        // List TOCTOU mutation during review fails closed.
        do {
            _ = try await ProjectChatReader.run(
                "chat_list",
                ["project": "alpha"],
                store: store,
                journal: journal,
                endpoint: endpoint,
                model: model
            ) { _ in
                _ = try? self.journal.createDetached(scope: alphaScope, title: "新增会话")
                return "ok"
            }
            XCTFail("Expected list TOCTOU error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("已变化"))
        }

        // Denied review blocks returning data.
        do {
            _ = try await ProjectChatReader.run(
                "chat_read",
                ["project": "alpha", "chat_id": chat],
                store: store,
                journal: journal,
                endpoint: endpoint,
                model: model
            ) { _ in nil }
            XCTFail("Expected denial")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("未批准"))
        }

        // Cross-scope Bot chat ID cannot be read.
        do {
            _ = try await ProjectChatReader.run(
                "chat_read",
                ["project": "alpha", "chat_id": botChat],
                store: store,
                journal: journal,
                endpoint: endpoint,
                model: model
            ) { _ in
                XCTFail("Bot chat must fail before review")
                return "ok"
            }
            XCTFail("Expected scope rejection")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("未找到"))
        }

        // TOCTOU mutation during review fails closed.
        do {
            _ = try await ProjectChatReader.run(
                "chat_read",
                ["project": "alpha", "chat_id": chat],
                store: store,
                journal: journal,
                endpoint: endpoint,
                model: model
            ) { _ in
                try? self.journal.write(Entry("Sauger", "中途追加"), id: chat)
                return "ok"
            }
            XCTFail("Expected TOCTOU error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("已变化"))
        }

        // Control chars, traversal, case mismatch, bad endpoint/model fail before review.
        let badCalls: [(String, Object, String, String)] = [
            ("chat_list", ["project": "ALPHA"], endpoint, model),
            ("chat_list", ["project": "../alpha"], endpoint, model),
            ("chat_list", ["project": "alpha\n"], endpoint, model),
            ("chat_list", ["project": "alpha", "query": "a\u{0}b"], endpoint, model),
            ("chat_list", ["project": "alpha", "query": "a\u{202E}b"], endpoint, model),
            ("chat_list", ["project": "alpha"], endpoint + "\nbad", model),
            ("chat_list", ["project": "alpha"], endpoint, "model\u{1b}"),
            ("chat_list", ["project": "alpha"], endpoint, "https://relay.invalid/model"),
            ("chat_read", ["project": "alpha", "chat_id": "bad/id"], endpoint, model),
            ("chat_read", ["project": "alpha", "chat_id": "bad\nid"], endpoint, model),
            ("chat_list", ["project": "alpha", "limit": 51], endpoint, model),
            ("chat_read", ["project": "alpha", "chat_id": chat, "max_messages": 0], endpoint, model)
        ]
        for (name, args, ep, mdl) in badCalls {
            do {
                _ = try await ProjectChatReader.run(
                    name,
                    args,
                    store: store,
                    journal: journal,
                    endpoint: ep,
                    model: mdl
                ) { _ in
                    XCTFail("Invalid input must fail before review: \(name)")
                    return "ok"
                }
                XCTFail("Expected failure for invalid call: \(name)")
            } catch {
                XCTAssertTrue(error is Failure)
            }
        }
    }
}
#endif
