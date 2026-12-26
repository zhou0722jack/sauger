import Foundation
import XCTest
@testable import SaugerCore

final class ProjectMemoryTests: XCTestCase {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var project: URL { base.appendingPathComponent("one") }
    private var privateStore: URL { base.appendingPathComponent("storage") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at:project,withIntermediateDirectories:true)
        try FileManager.default.createDirectory(at:base.appendingPathComponent("two"),withIntermediateDirectories:true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at:base) }

    private func memory(_ url: String = "https://relay.invalid/team/v1/responses", project: URL? = nil) throws -> ProjectMemory {
        try ProjectMemory(root:project ?? self.project,endpoint:XCTUnwrap(URL(string:url)),directory:privateStore)
    }

    func testRolesModelsNotesAndScopeAfterRelaunch() throws {
        let first = try memory()
        let empty = try first.load()
        XCTAssertEqual(empty.guidance,"")
        var edit = empty
        edit.notes = "  测试使用 make test\n"
        edit.roles[WorkerRole.reviewer.rawValue] = "  team/reviewer  "
        edit.allowedModels = ["build","build","  ","alt-v2"]
        try first.save(edit,replacing:empty)
        let loaded = try memory().load()
        XCTAssertEqual(loaded.notes,"测试使用 make test")
        XCTAssertTrue(loaded.guidance.contains("make test"))
        XCTAssertEqual(loaded.model(for:.reviewer,fallback:"main"),"team/reviewer")
        XCTAssertEqual(loaded.model(for:.tester,fallback:"main"),"main")
        XCTAssertEqual(loaded.allowedModels,["build","alt-v2"])
        XCTAssertEqual(try memory(project:base.appendingPathComponent("two")).load(),empty)
        for url in ["https://relay.invalid/personal/v1/responses","https://alt.invalid/team/v1/responses",
                    "https://relay.invalid/team/v1/chat/completions","https://relay.invalid:443/team/v1/responses"] {
            XCTAssertEqual(try memory(url).load(),empty)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath:project.path).isEmpty)
        var cleared = loaded
        cleared.notes = ""
        try first.save(cleared,replacing:loaded)
        XCTAssertEqual(try memory().load(),cleared)
        XCTAssertEqual(cleared.guidance,"")
    }

    func testRejectInvalidSettingsAndKeepAcceptedProfile() throws {
        for url in ["file:///tmp/demo","http://relay.invalid","https://user@relay.invalid",
                    "https://relay.invalid/?secret=1","https://relay.invalid/#other"] {
            XCTAssertThrowsError(try memory(url))
        }
        let saved = try memory()
        XCTAssertThrowsError(try ProjectMemory(root:project,endpoint:saved.endpoint,directory:project))
        let original = try saved.load()
        var invalid = original
        invalid.notes = String(repeating:"项",count:3000)
        XCTAssertThrowsError(try saved.save(invalid,replacing:original))
        invalid = original
        invalid.allowedModels = (1...13).map { "model-\($0)" }
        XCTAssertThrowsError(try saved.save(invalid,replacing:original))
        invalid.allowedModels = ["https://other.invalid"]
        XCTAssertThrowsError(try saved.save(invalid,replacing:original))
        invalid = original
        invalid.roles[WorkerRole.explorer.rawValue] = "invalid\nmodel"
        XCTAssertThrowsError(try saved.save(invalid,replacing:original))
        XCTAssertEqual(try saved.load(),original)
    }

    func testProposalRequiresExplicitApprovalAndCannotChangeModels() async throws {
        let saved = try memory()
        let proposal = ["text":"Use XCTest"]
        let name = try XCTUnwrap(ProjectMemory.specs().first?["name"] as? String)
        var asked = false
        _ = try await saved.run(name,proposal) { review in
            asked = true
            XCTAssertTrue(review.detail.contains(saved.endpoint.absoluteString))
            XCTAssertTrue(review.detail.contains("Use XCTest"))
            return nil
        }
        XCTAssertTrue(asked)
        XCTAssertEqual(try saved.load().notes,"")
        _ = try await saved.run(name,proposal) { _ in "" }
        _ = try await saved.run(name,proposal) { _ in XCTFail("duplicate"); return "" }
        XCTAssertEqual(try saved.load().notes,"Use XCTest")
        do {
            _ = try await saved.run(name,["text":"x","model":"other"]) { _ in XCTFail("invalid"); return "" }
            XCTFail("Extra keys should not pass")
        } catch {}
        XCTAssertTrue(try saved.load().allowedModels.isEmpty)
    }

    func testConcurrentEditAndCancellationArePreserved() async throws {
        let saved = try memory()
        var manual = ProjectMemory.Profile()
        manual.notes = "Manual edit"
        do {
            _ = try await saved.run("propose_memory",["text":"Older draft"]) { _ in
                do { try saved.save(manual,replacing:ProjectMemory.Profile()) }
                catch { XCTFail(error.localizedDescription) }
                return ""
            }
            XCTFail("Saved a stale draft")
        } catch {}
        let task = Task {
            try await saved.run("propose_memory",["text":"Cancelled"]) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return ""
            }
        }
        do { _ = try await task.value; XCTFail("Ignored cancellation") }
        catch is CancellationError {}
        XCTAssertEqual(try saved.load(),manual)
    }
}
