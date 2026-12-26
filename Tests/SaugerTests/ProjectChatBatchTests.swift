import Foundation
import XCTest
@testable import SaugerCore

private actor ConcurrencyTracker {
    private var active = 0
    private var peak = 0
    private var activeProjects = Set<String>()
    private var duplicateOverlap = false
    private var startedOrder = [String]()
    private var waitTarget = 0
    private var waiters = [CheckedContinuation<Void, Never>]()

    func enter(_ project: String) {
        active += 1
        if active > peak { peak = active }
        if !activeProjects.insert(project).inserted {
            duplicateOverlap = true
        }
        startedOrder.append(project)
        if waitTarget > 0 && active >= waitTarget {
            let resume = waiters
            waiters.removeAll()
            for waiter in resume { waiter.resume() }
        }
    }

    func exit(_ project: String) {
        active -= 1
        activeProjects.remove(project)
    }

    func waitForActive(_ count: Int) async {
        if active >= count { return }
        waitTarget = count
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func snapshot() -> (peak: Int, duplicateOverlap: Bool, startedOrder: [String]) {
        (peak, duplicateOverlap, startedOrder)
    }
}

private actor ReviewTracker {
    private var active = 0
    private var peak = 0
    private var seen = [(title: String, detail: String, needsText: Bool, options: [String])]()
    private var waitTarget = 0
    private var waiters = [CheckedContinuation<Void, Never>]()

    func recordAndWait(_ item: Review, sleepNanoseconds: UInt64) async -> String? {
        active += 1
        if active > peak { peak = active }
        seen.append((item.title, item.detail, item.needsText, item.options))
        if waitTarget > 0 && seen.count >= waitTarget {
            let resume = waiters
            waiters.removeAll()
            for waiter in resume { waiter.resume() }
        }
        defer { active -= 1 }
        do {
            try await Task.sleep(nanoseconds: sleepNanoseconds)
        } catch {
            return nil
        }
        return "approved:" + item.title
    }

    func waitForCalls(_ count: Int) async {
        if seen.count >= count { return }
        waitTarget = count
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func snapshot() -> (peak: Int, seen: [(title: String, detail: String, needsText: Bool, options: [String])]) {
        (peak, seen)
    }
}

private final class LockedResults: @unchecked Sendable {
    private let lock = NSLock()
    private var items = [ProjectChatBatch.TaskResult]()

    func append(_ result: ProjectChatBatch.TaskResult) {
        lock.lock()
        items.append(result)
        lock.unlock()
    }

    func all() -> [ProjectChatBatch.TaskResult] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

final class ProjectChatBatchTests: XCTestCase {
    private func makeItem(_ project: String, title: String = "检查项目", prompt: String = "读取 README 并总结") -> Object {
        ["project": project, "title": title, "prompt": prompt]
    }

    func testSpecSchemaAndToolsValidationCompatibility() throws {
        let specs = ProjectChatBatch.specs()
        XCTAssertEqual(specs.count, 1)
        let spec = specs[0]
        XCTAssertEqual(spec["type"] as? String, "function")
        XCTAssertEqual(spec["name"] as? String, "chat_batch")
        XCTAssertEqual(spec["strict"] as? Bool, false)

        let parameters = try XCTUnwrap(spec["parameters"] as? Object)
        XCTAssertEqual(parameters["additionalProperties"] as? Bool, false)
        XCTAssertEqual(parameters["required"] as? [String], ["projects"])
        let props = try XCTUnwrap(parameters["properties"] as? [String: Object])
        let projects = try XCTUnwrap(props["projects"])
        XCTAssertEqual(projects["type"] as? String, "array")
        XCTAssertEqual(projects["minItems"] as? Int, 1)
        XCTAssertEqual(projects["maxItems"] as? Int, 12)

        let item = try XCTUnwrap(projects["items"] as? Object)
        XCTAssertEqual(item["type"] as? String, "object")
        XCTAssertEqual(item["additionalProperties"] as? Bool, false)
        XCTAssertEqual(item["required"] as? [String], ["project", "title", "prompt"])

        let validArgs: Object = ["projects": [makeItem("alpha"), makeItem("beta")]]
        try Tools.validate(validArgs, against: spec)
        let parsed = try ProjectChatBatch.parseTasks(validArgs)
        XCTAssertEqual(parsed.map(\.project), ["alpha", "beta"])

        XCTAssertThrowsError(try Tools.validate([:], against: spec))
        XCTAssertThrowsError(try Tools.validate(["projects": [makeItem("alpha")], "extra": true], against: spec))
        XCTAssertThrowsError(try Tools.validate(["projects": ["alpha"]], against: spec))
    }

    func testParseTasksValidatesCapDuplicatesAndFieldRules() throws {
        // Empty rejected.
        XCTAssertThrowsError(try ProjectChatBatch.parseTasks(["projects": [Object]()]))

        // Exactly 12 distinct projects accepted in input order.
        let twelve = (1...12).map { makeItem("proj-\($0)", title: "任务 \($0)", prompt: "执行 \($0)") }
        let parsedTwelve = try ProjectChatBatch.parseTasks(["projects": twelve])
        XCTAssertEqual(parsedTwelve.map(\.project), (1...12).map { "proj-\($0)" })

        // 13 projects rejected.
        let thirteen = (1...13).map { makeItem("proj-\($0)") }
        XCTAssertThrowsError(try ProjectChatBatch.parseTasks(["projects": thirteen]))

        // Exact, case-insensitive, and Unicode NFC/NFD duplicates rejected.
        XCTAssertThrowsError(try ProjectChatBatch.parseTasks(["projects": [makeItem("alpha"), makeItem("alpha")]]))
        XCTAssertThrowsError(try ProjectChatBatch.parseTasks(["projects": [makeItem("Alpha"), makeItem("alpha")]]))
        XCTAssertThrowsError(try ProjectChatBatch.parseTasks(["projects": [makeItem("caf\u{00E9}"), makeItem("cafe\u{0301}")]]))

        // Extra or missing keys and non-string fields rejected.
        XCTAssertThrowsError(try ProjectChatBatch.parseTasks(["projects": [makeItem("alpha")], "extra": 1]))
        XCTAssertThrowsError(try ProjectChatBatch.parseTasks(["projects": [["project": "alpha", "title": "t"]]]))
        XCTAssertThrowsError(try ProjectChatBatch.parseTasks(["projects": [["project": "alpha", "title": "t", "prompt": "p", "writable": true]]]))
        XCTAssertThrowsError(try ProjectChatBatch.parseTasks(["projects": [["project": "alpha", "title": "t", "prompt": 123]]]))

        // Invalid project IDs rejected.
        let badProjects = [
            "", " alpha", "alpha ", ".", "..", ".hidden", "dir.",
            "a/b", "a\\b", "a:b", "a\nb", "a\u{0000}b", "a\u{202E}b",
            String(repeating: "p", count: 256)
        ]
        for bad in badProjects {
            XCTAssertThrowsError(try ProjectChatBatch.parseTasks(["projects": [makeItem(bad)]]), "expected reject for project: \(bad)")
        }

        // Invalid titles rejected.
        let badTitles = [
            "", " lead", "trail ", "a\nb", "a\u{0000}b", "a\u{202E}b",
            String(repeating: "t", count: 81),
            String(repeating: "标", count: 200)
        ]
        for bad in badTitles {
            XCTAssertThrowsError(try ProjectChatBatch.parseTasks(["projects": [makeItem("alpha", title: bad)]]), "expected reject for title")
        }

        // Invalid prompts rejected.
        let badPrompts = [
            "", "   \n\t  ", "hello\u{0000}world",
            String(repeating: "x", count: 16_385)
        ]
        for bad in badPrompts {
            XCTAssertThrowsError(try ProjectChatBatch.parseTasks(["projects": [makeItem("alpha", prompt: bad)]]), "expected reject for prompt")
        }
    }

    func testScheduleEnforcesMaxConcurrencyThreeAndDeterministicOrder() async throws {
        let projects = (0..<7).map { "proj-\($0)" }
        let requests = projects.map { ProjectChatBatch.TaskRequest(project: $0, title: "标题-\($0)", prompt: "提示-\($0)") }
        let tracker = ConcurrencyTracker()
        let result = try await ProjectChatBatch.schedule(
            requests,
            maxConcurrency: 3,
            review: { _ in nil },
            execute: { project, title, prompt, _ in
                await tracker.enter(project)
                let idx = Int(project.replacingOccurrences(of: "proj-", with: "")) ?? 0
                let delay = UInt64(max(1, 7 - idx)) * 10_000_000
                try await Task.sleep(nanoseconds: delay)
                await tracker.exit(project)
                return ProjectChatBatch.TaskOutput(answer: "\(project)|\(title)|\(prompt)")
            }
        )

        let stats = await tracker.snapshot()
        XCTAssertLessThanOrEqual(stats.peak, 3)
        XCTAssertEqual(stats.peak, 3)
        XCTAssertFalse(stats.duplicateOverlap)

        XCTAssertFalse(result.cancelled)
        XCTAssertEqual(result.maxConcurrency, 3)
        XCTAssertEqual(result.total, 7)
        XCTAssertEqual(result.completedCount, 7)
        XCTAssertEqual(result.failedCount, 0)
        XCTAssertEqual(result.cancelledCount, 0)
        XCTAssertEqual(result.tasks.map(\.index), Array(0..<7))
        XCTAssertEqual(result.tasks.map(\.project), projects)
        for task in result.tasks {
            XCTAssertEqual(task.status, .completed)
            XCTAssertTrue(task.started)
            XCTAssertEqual(task.answer, "\(task.project)|标题-\(task.project)|提示-\(task.project)")
        }

        let payload = try object(result.toJSON())
        XCTAssertEqual(payload["completed"] as? Int, 7)
        XCTAssertEqual(payload["batch_cancelled"] as? Bool, false)
    }

    func testScheduleSerializesParentReviewAndAttributesProjectAndTitle() async throws {
        let requests = [
            ProjectChatBatch.TaskRequest(project: "alpha", title: "任务A", prompt: "执行A"),
            ProjectChatBatch.TaskRequest(project: "beta", title: "任务B", prompt: "执行B"),
            ProjectChatBatch.TaskRequest(project: "gamma", title: "任务C", prompt: "执行C")
        ]
        let reviewTracker = ReviewTracker()
        let result = try await ProjectChatBatch.schedule(
            requests,
            maxConcurrency: 3,
            review: { item in
                await reviewTracker.recordAndWait(item, sleepNanoseconds: 30_000_000)
            },
            execute: { project, title, _, review in
                let response = await review(Review(title: "审阅-\(project)", detail: "详情-\(title)", needsText: true, options: ["允许", "拒绝"]))
                return ProjectChatBatch.TaskOutput(answer: response ?? "denied")
            }
        )

        let stats = await reviewTracker.snapshot()
        XCTAssertEqual(stats.peak, 1)
        XCTAssertEqual(stats.seen.count, 3)
        for entry in stats.seen {
            XCTAssertTrue(entry.needsText)
            XCTAssertEqual(entry.options, ["允许", "拒绝"])
        }
        XCTAssertTrue(stats.seen.contains { $0.title == "审阅-alpha" && $0.detail.contains("项目：alpha · 任务：任务A") && $0.detail.contains("详情-任务A") })
        XCTAssertTrue(stats.seen.contains { $0.title == "审阅-beta" && $0.detail.contains("项目：beta · 任务：任务B") && $0.detail.contains("详情-任务B") })
        XCTAssertTrue(stats.seen.contains { $0.title == "审阅-gamma" && $0.detail.contains("项目：gamma · 任务：任务C") && $0.detail.contains("详情-任务C") })

        XCTAssertEqual(result.tasks.map(\.answer), ["approved:审阅-alpha", "approved:审阅-beta", "approved:审阅-gamma"])
    }

    func testScheduleReportsTruthfulFailureAndEmptyAnswerWithoutStoppingOthers() async throws {
        let requests = [
            ProjectChatBatch.TaskRequest(project: "ok-meta", title: "成功", prompt: "p0"),
            ProjectChatBatch.TaskRequest(project: "throws-err", title: "抛错", prompt: "p1"),
            ProjectChatBatch.TaskRequest(project: "empty-reply", title: "空答复", prompt: "p2"),
            ProjectChatBatch.TaskRequest(project: "long-reply", title: "长答复", prompt: "p3")
        ]
        let result = try await ProjectChatBatch.schedule(
            requests,
            maxConcurrency: 3,
            maxAnswerBytes: 24,
            review: { _ in nil },
            execute: { project, _, _, _ in
                switch project {
                case "ok-meta":
                    return ProjectChatBatch.TaskOutput(
                        answer: "完成",
                        chatID: "chat-0",
                        changedFiles: ["a.swift"],
                        snapshotID: "snap-0"
                    )
                case "throws-err":
                    throw Failure("目标项目构建失败")
                case "empty-reply":
                    return ProjectChatBatch.TaskOutput(answer: "   \n  ", chatID: "chat-2")
                default:
                    return ProjectChatBatch.TaskOutput(answer: "你好世界🌍这是一个很长的中文答复")
                }
            }
        )

        XCTAssertFalse(result.cancelled)
        XCTAssertEqual(result.completedCount, 2)
        XCTAssertEqual(result.failedCount, 2)
        XCTAssertEqual(result.cancelledCount, 0)

        let task0 = result.tasks[0]
        XCTAssertEqual(task0.status, .completed)
        XCTAssertEqual(task0.chatID, "chat-0")
        XCTAssertEqual(task0.changedFiles, ["a.swift"])
        XCTAssertEqual(task0.snapshotID, "snap-0")

        let task1 = result.tasks[1]
        XCTAssertEqual(task1.status, .failed)
        XCTAssertTrue(task1.started)
        XCTAssertNil(task1.answer)
        XCTAssertEqual(task1.error, "目标项目构建失败")

        let task2 = result.tasks[2]
        XCTAssertEqual(task2.status, .failed)
        XCTAssertTrue(task2.started)
        XCTAssertNil(task2.answer)
        XCTAssertEqual(task2.chatID, "chat-2")
        XCTAssertTrue(task2.error?.contains("有效的最终答复") == true)

        let task3 = result.tasks[3]
        XCTAssertEqual(task3.status, .completed)
        XCTAssertTrue(task3.truncated)
        let answer3 = try XCTUnwrap(task3.answer)
        XCTAssertLessThanOrEqual(answer3.utf8.count, 24)
        XCTAssertTrue(answer3.hasSuffix("\n[已截断]"))
        XCTAssertFalse(answer3.contains("\u{FFFD}"))
    }

    func testSchedulePropagatesCancellationAndMarksUnstartedTasksCancelled() async throws {
        let requests = (0..<6).map { ProjectChatBatch.TaskRequest(project: "proj-\($0)", title: "任务\($0)", prompt: "p\($0)") }
        let tracker = ConcurrencyTracker()
        let collected = LockedResults()

        let batchTask = Task {
            try await ProjectChatBatch.schedule(
                requests,
                maxConcurrency: 3,
                review: { _ in nil },
                onResult: { item in
                    collected.append(item)
                },
                execute: { project, _, _, _ in
                    await tracker.enter(project)
                    defer { Task { await tracker.exit(project) } }
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    return ProjectChatBatch.TaskOutput(answer: "不应完成")
                }
            )
        }

        await tracker.waitForActive(3)
        batchTask.cancel()
        let result = try await batchTask.value

        XCTAssertTrue(result.cancelled)
        XCTAssertEqual(result.total, 6)
        XCTAssertEqual(result.completedCount, 0)
        XCTAssertEqual(result.failedCount, 0)
        XCTAssertEqual(result.cancelledCount, 6)
        XCTAssertEqual(result.tasks.filter(\.started).count, 3)
        XCTAssertEqual(result.tasks.filter { !$0.started }.count, 3)
        XCTAssertEqual(result.tasks.map(\.index), Array(0..<6))
        for task in result.tasks where !task.started {
            XCTAssertEqual(task.error, "任务在启动前已取消")
        }
        let delivered = collected.all()
        XCTAssertEqual(delivered.count, 6)
        XCTAssertEqual(Set(delivered.map(\.index)), Set(0..<6))
        let stats = await tracker.snapshot()
        XCTAssertEqual(stats.peak, 3)
        XCTAssertFalse(stats.duplicateOverlap)
    }

    func testScheduleKeepsSiblingTasksRunningWhenOneTaskThrowsCancellationError() async throws {
        let requests = [
            ProjectChatBatch.TaskRequest(project: "alpha", title: "A", prompt: "pA"),
            ProjectChatBatch.TaskRequest(project: "beta", title: "B", prompt: "pB"),
            ProjectChatBatch.TaskRequest(project: "gamma", title: "C", prompt: "pC")
        ]
        let result = try await ProjectChatBatch.schedule(
            requests,
            maxConcurrency: 3,
            review: { _ in nil },
            execute: { project, _, _, _ in
                if project == "beta" {
                    throw CancellationError()
                }
                return ProjectChatBatch.TaskOutput(answer: "ok-\(project)")
            }
        )

        XCTAssertFalse(result.cancelled)
        XCTAssertEqual(result.completedCount, 2)
        XCTAssertEqual(result.failedCount, 0)
        XCTAssertEqual(result.cancelledCount, 1)
        XCTAssertEqual(result.tasks[0].status, .completed)
        XCTAssertEqual(result.tasks[1].status, .cancelled)
        XCTAssertTrue(result.tasks[1].started)
        XCTAssertEqual(result.tasks[2].status, .completed)
    }

    func testScheduleUnblocksQueuedReviewWaitersOnCancellation() async throws {
        let requests = [
            ProjectChatBatch.TaskRequest(project: "alpha", title: "A", prompt: "pA"),
            ProjectChatBatch.TaskRequest(project: "beta", title: "B", prompt: "pB"),
            ProjectChatBatch.TaskRequest(project: "gamma", title: "C", prompt: "pC")
        ]
        let reviewTracker = ReviewTracker()
        let execTracker = ConcurrencyTracker()

        let task = Task {
            try await ProjectChatBatch.schedule(
                requests,
                maxConcurrency: 3,
                review: { item in
                    await reviewTracker.recordAndWait(item, sleepNanoseconds: 5_000_000_000)
                },
                execute: { project, _, _, review in
                    await execTracker.enter(project)
                    let approved = await review(Review(title: "确认-\(project)", detail: "内容"))
                    if Task.isCancelled || approved == nil {
                        throw CancellationError()
                    }
                    return ProjectChatBatch.TaskOutput(answer: approved ?? "")
                }
            )
        }

        await execTracker.waitForActive(3)
        await reviewTracker.waitForCalls(1)
        try await Task.sleep(nanoseconds: 20_000_000)
        task.cancel()
        let result = try await task.value

        XCTAssertTrue(result.cancelled)
        XCTAssertEqual(result.cancelledCount, 3)
        let stats = await reviewTracker.snapshot()
        XCTAssertEqual(stats.peak, 1)
        XCTAssertEqual(stats.seen.count, 1)
    }

    func testRunRejectsInvalidArgsAndConcurrencyBeforeCallingExecute() async throws {
        actor Counter {
            var count = 0
            func inc() { count += 1 }
            func value() -> Int { count }
        }
        let counter = Counter()
        let validArgs: Object = ["projects": [makeItem("alpha")]]

        for badLimit in [0, -1, 4] {
            do {
                _ = try await ProjectChatBatch.run(
                    validArgs,
                    maxConcurrency: badLimit,
                    review: { _ in nil },
                    execute: { _, _, _, _ in
                        await counter.inc()
                        return ProjectChatBatch.TaskOutput(answer: "ok")
                    }
                )
                XCTFail("Expected concurrency error for \(badLimit)")
            } catch {}
        }

        let duplicateArgs: Object = ["projects": [makeItem("alpha"), makeItem("Alpha")]]
        do {
            _ = try await ProjectChatBatch.run(
                duplicateArgs,
                review: { _ in nil },
                execute: { _, _, _, _ in
                    await counter.inc()
                    return ProjectChatBatch.TaskOutput(answer: "ok")
                }
            )
            XCTFail("Expected duplicate rejection")
        } catch {}

        let count = await counter.value()
        XCTAssertEqual(count, 0)
    }

    func testRunPropagatesCancellationErrorAndDeliversTaskResults() async throws {
        let tracker = ConcurrencyTracker()
        let collector = LockedResults()
        let args: Object = ["projects": [makeItem("alpha"), makeItem("beta"), makeItem("gamma"), makeItem("delta")]]

        let task = Task {
            try await ProjectChatBatch.run(
                args,
                maxConcurrency: 3,
                review: { _ in nil },
                onResult: { item in
                    collector.append(item)
                },
                execute: { project, _, _, _ in
                    await tracker.enter(project)
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    return ProjectChatBatch.TaskOutput(answer: "不应完成")
                }
            )
        }

        await tracker.waitForActive(3)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected cancellation propagation.
        }

        let delivered = collector.all()
        XCTAssertEqual(delivered.count, 4)
        XCTAssertEqual(Set(delivered.map(\.index)), Set(0..<4))
        XCTAssertTrue(delivered.allSatisfy { $0.status == .cancelled })
        XCTAssertEqual(delivered.filter(\.started).count, 3)
        XCTAssertEqual(delivered.filter { !$0.started }.count, 1)
    }

    func testBoundTextPreservesUTF8Boundaries() {
        let exact = ProjectChatBatch.boundText("你好", maxBytes: 6)
        XCTAssertFalse(exact.truncated)
        XCTAssertEqual(exact.text, "你好")

        let text = "你好世界🌍测试"
        let bounded = ProjectChatBatch.boundText(text, maxBytes: 18)
        XCTAssertTrue(bounded.truncated)
        XCTAssertLessThanOrEqual(bounded.text.utf8.count, 18)
        XCTAssertTrue(bounded.text.hasSuffix("\n[已截断]"))
        XCTAssertFalse(bounded.text.contains("\u{FFFD}"))

        let tiny = ProjectChatBatch.boundText("🌍", maxBytes: 2)
        XCTAssertTrue(tiny.truncated)
        XCTAssertLessThanOrEqual(tiny.text.utf8.count, 2)
        XCTAssertFalse(tiny.text.contains("\u{FFFD}"))
    }
}
