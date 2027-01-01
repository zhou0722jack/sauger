import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private actor SimulatorRelay: Transport {
    private var actions: [String]
    init(_ actions: [String]) { self.actions = actions }

    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        guard !actions.isEmpty else {
            return [["type":"message", "role":"assistant", "content":[["type":"output_text", "text":"done"]]]]
        }
        return [["type":"function_call", "name":"app_runtime", "call_id": UUID().uuidString,
                 "arguments": try json(["action": actions.removeFirst()])]]
    }
}

final class SimulatorTargetsTests: XCTestCase {
    private func fixture() throws -> (Workspace, SimulatorTargets, UserDefaults) {
        let id = "sim-targets-" + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: root)
        }
        return (try Workspace(root), SimulatorTargets(root: root, fingerprint: "one", defaults: defaults), defaults)
    }

    func testExpiredSignedExportIsNotInstallableButKeepsTestCopy() throws {
        let (ws, targets, defaults) = try fixture()
        let registry = LocalRunSessionRegistry()
        let digest = String(repeating: "b", count: 64)
        let copy = IPAContainer(id: UUID(), importedAt: Date(), origin: .project, name: "Demo",
            bundleID: "org.test.demo", version: "2", build: "1", executable: "Demo", minimumOS: 0,
            hasSignatureCommand: true, fileCount: 2, byteCount: 300, sha256: digest, matchesBuildRecord: true)
        let run = registry.create(action: "export_signed_ipa", mode: .signedExport, stage: .completed,
            workspaceRoot: ws.root, projectName: "Test", targetPath: ".", bundleID: copy.bundleID)
        _ = registry.update(runID: run.id, workspaceRoot: ws.root) {
            $0.ok = true
            $0.signed = true
            $0.signingVerified = true
            $0.artifactPath = "Demo.ipa"
            $0.artifactSHA256 = digest
            $0.cdHashSHA256 = String(repeating: "c", count: 64)
        }
        try targets.upsert(.init(name: "Demo", copy: copy, bundleID: copy.bundleID, sha256: digest, exportID: run.id))
        let reopened = SimulatorTargets(root: ws.root, fingerprint: "one", defaults: defaults)
        let test = try XCTUnwrap(try reopened.tests().first)
        XCTAssertEqual(test.installRecord(in: registry.signedExports(workspaceRoot: ws.root))?.id, run.id)
        XCTAssertNil(test.installRecord(in: registry.signedExports(workspaceRoot: ws.root.deletingLastPathComponent())))
        XCTAssertNil(test.installRecord(in: LocalRunSessionRegistry().signedExports(workspaceRoot: ws.root)))
        for _ in 0..<LocalRunSessionRegistry.maxRetainedRuns {
            registry.create(action: "preview_run", mode: .interactivePreview, stage: .completed,
                workspaceRoot: ws.root, projectName: "Test", targetPath: ".", bundleID: "")
        }
        XCTAssertNil(test.installRecord(in: registry.signedExports(workspaceRoot: ws.root)))
        XCTAssertEqual(try reopened.tests().first?.resolve(in: [copy]), copy)
    }

    @MainActor func testLatePagesAreDiscoverableAndStableAfterEarlierInsertions() async throws {
        let (ws, targets, _) = try fixture()
        func write(_ index: Int) throws {
            let source = "import SwiftUI\nstruct Page\(index): View { var body: some View { Text(\"Page \(index)\") } }"
            try Data(source.utf8).write(to: ws.url(String(format: "Page%02d.swift", index)))
        }
        for i in 1...45 { try write(i) }
        func capabilities(_ path: String, offset: Int = 0) async throws -> Object {
            let result = try await AppRuntimeTool.run(["action":"capabilities", "path":path, "offset":offset],
                workspace: ws, shellEnabled: true, approve: { _, _ in XCTFail("read only") })
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(result.utf8)) as? Object)
        }
        let first = try await capabilities(".")
        XCTAssertEqual(first["entry_count"] as? Int, 45)
        XCTAssertEqual(first["has_more"] as? Bool, true)
        let offset = try XCTUnwrap(first["next_offset"] as? Int)
        XCTAssertEqual(offset, 32)
        let next = try await capabilities(".", offset: offset)
        XCTAssertEqual(next["has_more"] as? Bool, false)
        let initial = try XCTUnwrap(first["entries"] as? [Object])
        let remaining = try XCTUnwrap(next["entries"] as? [Object])
        XCTAssertEqual(Set((initial + remaining).compactMap { $0["id"] as? String }).count, 45)
        XCTAssertTrue(initial.contains { $0["root_type"] as? String == "Page17" })
        let id = try XCTUnwrap(remaining.first { $0["root_type"] as? String == "Page45" }?["id"] as? String)
        let direct = try await capabilities("Page45.swift")
        XCTAssertEqual((direct["entries"] as? [Object])?.compactMap { $0["id"] as? String }, [id])
        for entry in [try XCTUnwrap(initial.first?["id"] as? String), id] {
            _ = try await targets.perform(["action":"preview_upsert", "entry_id":entry, "name":entry],
                                          in: ws, turn: UUID(), grant: nil) { true }
        }
        // Legacy primary page IDs were positional, but the stored type still identifies the page.
        let legacy = try XCTUnwrap(try SimulatorScanner.scan(workspace: ws).first)
        XCTAssertEqual(legacy.id, ".::Page01.swift::swiftui-view")
        try targets.upsert(.init(name: "Legacy", entry: legacy))
        try write(0)
        let updated = try await SimulatorScanner.pages(in: ws)
        for page in try targets.pages() {
            let entry = try page.resolve(in: updated)
            XCTAssertEqual(entry.id, page.entryID)
            if page.name == "Legacy" { XCTAssertEqual(entry.rootTypeName, "Page1") }
            XCTAssertFalse(try SimulatorSession(workspace: ws, entry: entry).hasErrors)
        }
    }

    @MainActor func testNestedChatAndNextTurnNeverBorrowOrOverwriteCallerListing() async throws {
        let (ws, _, _) = try fixture()
        let tools = LocalTools(workspace: ws, shell: Shell(root: ws.root), review: { _ in nil },
                               emit: { _ in }, fullAccess: { true })
        let connection = try Connection("https://example.org", model: "test", key: "test")
        let parent = Agent(connection: connection, relay: SimulatorRelay(["ipa_list", "ipa_run_request"]))
        let child = Agent(connection: connection, relay: SimulatorRelay(["ipa_test_upsert", "ipa_list", "ipa_run_request"]))
        let next = Agent(connection: connection, relay: SimulatorRelay(["ipa_run_request"]))
        let panel = UUID(), copy = UUID()
        let previous = RuntimePanel.handler
        defer { RuntimePanel.handler = previous }
        var calls = [String]()
        var identities = [UUID]()
        RuntimePanel.handler = { workspace, command, caller in
            XCTAssertEqual(workspace.root, ws.root)
            let action = try XCTUnwrap(command["action"])
            calls.append(action)
            identities.append(caller.turn)
            let grant = caller.listing(in: panel)
            XCTAssertNil(caller.listing(in: UUID()))
            switch calls.count {
            case 1:
                caller.listed([copy:"parent"], in: panel)
                _ = try await child.turn("nested", tools: tools)
            case 2, 6: XCTAssertNil(grant)
            case 3: caller.listed([copy:"child"], in: panel)
            case 4: XCTAssertTrue(grant?.matches(turn: caller.turn, id: copy, digest: "child") == true)
            case 5: XCTAssertTrue(grant?.matches(turn: caller.turn, id: copy, digest: "parent") == true)
            default: XCTFail("unexpected action")
            }
            return "{}"
        }
        _ = try await parent.turn("primary", tools: tools)
        _ = try await next.turn("next", tools: tools)
        XCTAssertEqual(calls, ["ipa_list", "ipa_test_upsert", "ipa_list", "ipa_run_request", "ipa_run_request", "ipa_run_request"])
        XCTAssertEqual(Set(identities).count, 3)
    }

    func testCircleLayoutAndLogicalCoordinates() {
        for pad in [true, false] {
            for landscape in [false, true] {
                let device = SimulatorDevice(pad: pad, landscape: landscape)
                XCTAssertEqual(device.zoom, 0.85)
                for width in [240.0, 280, 320, 390, 580, 1024] {
                    for height in [270.0, 375, 576, 834, 1194] {
                        let size = CGSize(width: width, height: height)
                        let layout = SimulatorLayout(device: device, size: size, bottomInset: 34)
                        XCTAssertGreaterThanOrEqual(layout.diameter, 44)
                        XCTAssertEqual(layout.row.width, 5 * layout.diameter + 4 * layout.spacing)
                        XCTAssertEqual(layout.row.height, layout.diameter)
                        XCTAssertEqual(layout.row.midX, width / 2)
                        XCTAssertGreaterThanOrEqual(layout.row.minX, 0)
                        XCTAssertLessThanOrEqual(layout.row.maxY, height - 34)
                        XCTAssertLessThanOrEqual(layout.canvas.maxY, layout.row.minY - 7.99)
                        XCTAssertGreaterThanOrEqual(layout.canvas.minY, -0.001)
                        XCTAssertEqual(layout.canvas.midX, width / 2, accuracy: 0.001)
                        XCTAssertLessThan(layout.canvas.midY, height / 2)
                        let fit = min(width / device.canvasWidth, (height - 34) / device.canvasHeight)
                        if height >= 576 { XCTAssertEqual(layout.scale, 0.85 * fit, accuracy: 0.0001) }
                        let p = CGPoint(x: device.side + 18, y: device.height - device.bottom - 18)
                        let x = layout.canvas.minX + (p.x + device.x) * layout.scale
                        let y = layout.canvas.minY + (p.y + device.y) * layout.scale
                        XCTAssertEqual((x - layout.canvas.midX) / layout.scale + device.width / 2, p.x, accuracy: 0.001)
                        XCTAssertEqual((y - layout.canvas.midY) / layout.scale + device.height / 2, p.y, accuracy: 0.001)
                    }
                }
            }
        }
    }

    @MainActor func testNamedPageSelectionUpdateAndNoFallback() async throws {
        let (ws, targets, defaults) = try fixture()
        let url = try ws.url("App.swift")
        let source = """
        import SwiftUI
        @main struct DemoApp: App { var body: some Scene { WindowGroup { Home() } } }
        struct Home: View { var body: some View { Text("Home page") } }
        struct Detail: View { var body: some View { Text("Only detail") } }
        """
        try Data(source.utf8).write(to: url)
        let entries = try SimulatorScanner.scan(workspace: ws, includePages: true)
        XCTAssertEqual(entries.count, 3)
        XCTAssertTrue(try targets.pages().isEmpty)
        let home = try XCTUnwrap(entries.first { $0.rootTypeName == "Home" })
        let detail = try XCTUnwrap(entries.first { $0.rootTypeName == "Detail" })
        for entry in [home, detail] {
            _ = try await targets.perform(["action":"preview_upsert", "entry_id":entry.id, "name":"我的页面"],
                                          in: ws, turn: UUID(), grant: nil) { true }
        }
        let reopened = SimulatorTargets(root: ws.root, fingerprint: "one", defaults: defaults)
        XCTAssertEqual(try reopened.pages().count, 1)
        XCTAssertTrue(try SimulatorTargets(root: ws.root, fingerprint: "two", defaults: defaults).pages().isEmpty)
        XCTAssertTrue(try targets.tests().isEmpty)
        let page = try XCTUnwrap(try reopened.pages().first)
        let session = try SimulatorSession(workspace: ws, entry: page.resolve(in: entries))
        let model = SimulatorInspection(try XCTUnwrap(session.snapshot))
        XCTAssertTrue(model.labels.contains("Only detail"))
        XCTAssertFalse(model.labels.contains("Home page"))
        try Data(source.replacingOccurrences(of: "Detail", with: "Other").utf8).write(to: url)
        XCTAssertThrowsError(try page.resolve(in: SimulatorScanner.scan(workspace: ws, includePages: true)))
        XCTAssertTrue(try SimulatorSession(workspace: ws, entry: detail).hasErrors)
        let validation = try LocalAppRuntimeService().validatePreview(workspace: ws, path: ".", entryID: detail.id)
        XCTAssertEqual(validation["ok"] as? Bool, false)
        do {
            _ = try await targets.perform(["action":"preview_upsert", "entry_id":detail.id, "name":"旧页面"],
                                          in: ws, turn: UUID(), grant: nil) { true }
            XCTFail("stale entry accepted")
        } catch { XCTAssertTrue(error.localizedDescription.contains("入口")) }
        _ = try await targets.perform(["action":"preview_remove", "name":page.name],
                                      in: ws, turn: UUID(), grant: nil) { true }
        XCTAssertTrue(try reopened.pages().isEmpty)
    }

    @MainActor func testInstallPreferenceIsScopedAndRejectsSelfOrStaleRequests() async throws {
        let (ws, targets, defaults) = try fixture()
        XCTAssertEqual(targets.installMode, .oneTap)
        XCTAssertThrowsError(try SimulatorTargets.checkBundle("LOCAL.SAUGER.MOBILE"))
        XCTAssertThrowsError(try SimulatorTargets.checkBundle("test.custom", host: "test.custom"))
        _ = try await targets.perform(["action":"install_mode", "install_mode":"local"],
                                      in: ws, turn: UUID(), grant: nil) { true }
        XCTAssertEqual(SimulatorTargets(root: ws.root, fingerprint: "one", defaults: defaults).installMode, .local)
        XCTAssertEqual(SimulatorTargets(root: ws.root, fingerprint: "other", defaults: defaults).installMode, .oneTap)
        for (mode, valid) in [("https://other", true), ("remote", false)] {
            do {
                _ = try await targets.perform(["action":"install_mode", "install_mode":mode],
                                              in: ws, turn: UUID(), grant: nil) { valid }
                XCTFail("invalid setting")
            } catch { XCTAssertEqual(targets.installMode, .local) }
        }
        _ = try await targets.perform(["action":"install_mode", "install_mode":"remote"],
                                      in: ws, turn: UUID(), grant: nil) { true }
        XCTAssertEqual(targets.installMode, .oneTap)
    }
}
