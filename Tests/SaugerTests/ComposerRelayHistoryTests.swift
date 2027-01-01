import Foundation
import XCTest
@testable import SaugerCore

final class ComposerRelayHistoryTests: XCTestCase {
    private let suiteID = UUID().uuidString
    private var defaults: UserDefaults!
    private var a: RelayProfile!
    private var b: RelayProfile!
    private var left: ComposerRelayHistory!
    private var right: ComposerRelayHistory!

    override func setUpWithError() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteID))
        a = try RelayProfile(endpoint: "https://relay.invalid/one/v1", model: "shared", customPatch: false)
        b = try RelayProfile(endpoint: "https://relay.invalid/two/v1/chat/completions", model: "shared", customPatch: false)
        left = .init(project: "project", secondary: false, configured: a, defaults: defaults)
        right = .init(project: "project", secondary: true, configured: a, defaults: defaults)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteID)
    }

    func testSameStationKeepsScopeAndRestartDoesNotChangeGlobalSettings() throws {
        let other = try RelayProfile(endpoint: b.endpoint, model: "other", customPatch: false)
        let profiles = [a!, b!, other]
        let station = try XCTUnwrap(ComposerRelay.stations(current: a.endpoint, profiles: profiles).first { $0.id == b.endpoint })
        XCTAssertNotEqual(left.scope(for: a), left.scope(for: b))
        defaults.set(a.endpoint, forKey: "endpoint")
        defaults.set(a.model, forKey: "model")
        left.remember(b, conversation: "one")
        right.remember(other, conversation: "two")
        let restarted = ComposerRelayHistory(project: "project", secondary: false, configured: a,
                                            defaults: try XCTUnwrap(UserDefaults(suiteName: suiteID)))
        XCTAssertEqual(restarted.restoredPrimary(profiles: profiles), b)
        XCTAssertNil(right.restoredPrimary(profiles: profiles))
        XCTAssertEqual(try restarted.destination(at: station, model: other.model, profiles: profiles), b)
        XCTAssertEqual(try right.destination(at: station, model: b.model, profiles: profiles), other)
        XCTAssertEqual(defaults.string(forKey: "endpoint"), a.endpoint)
        XCTAssertEqual(defaults.string(forKey: "model"), a.model)
        XCTAssertNil(restarted.restoredPrimary(profiles: [a]))
        XCTAssertThrowsError(try restarted.destination(at: station, model: b.model, profiles: [a]))
        restarted.clearPrimary()
        XCTAssertNil(restarted.restoredPrimary(profiles: profiles))
    }

    func testSameModelOnTwoStationsUsesExactLiveCredentialAndProtocol() throws {
        var keys = [a.endpoint: "first", b.endpoint: "second"]
        let profiles = [a!, b!]
        func connect(_ profile: RelayProfile, model: String = "shared") throws -> Connection {
            try profile.chatConnection(model: model, options: .init(effort: .high), fast: false,
                                       profiles: profiles, key: { keys[$0.absoluteString] ?? "" })
        }
        let original = try connect(a)
        let selected = try connect(b)
        XCTAssertEqual(original.model, selected.model)
        XCTAssertEqual(original.key, "first")
        XCTAssertEqual(selected.key, "second")
        XCTAssertEqual(selected.endpoint.absoluteString, b.endpoint)
        XCTAssertEqual(selected.modelProtocol, .chat)
        XCTAssertEqual(original.modelProtocol, .responses)
        let newModel = try connect(b, model: "other")
        XCTAssertEqual(newModel.endpoint, selected.endpoint)
        XCTAssertEqual(newModel.model, "other")
        try selected.validateChatCredential(currentEndpoint: b.endpoint) { keys[$0.absoluteString] ?? "" }
        XCTAssertThrowsError(try selected.validateChatCredential(currentEndpoint: a.endpoint) { _ in "second" })
        keys[b.endpoint] = "rotated"
        XCTAssertThrowsError(try selected.validateChatCredential(currentEndpoint: b.endpoint) { keys[$0.absoluteString] ?? "" })
        XCTAssertEqual(try connect(b).key, "rotated")
        keys[b.endpoint] = nil
        XCTAssertThrowsError(try connect(b))
        XCTAssertEqual(try connect(a).key, original.key)
        XCTAssertThrowsError(try b.chatConnection(model: "shared", options: .init(), fast: false,
                                                  profiles: [a], key: { _ in XCTFail("Removed profile"); return "wrong" }))
    }

    func testDifferentScopesUseTheirOwnTabsAndReturnToSharedAssignments() {
        var tabs = WorkspaceChatTabs()
        tabs.update(.init(scope: "a", ids: ["r", "l"], primary: "l", secondary: "r"))
        tabs.update(.init(scope: "a", ids: ["r", "l"], primary: "l", secondary: "b1",
                          secondaryScope: "b", secondaryIDs: ["b2", "b1"]))
        XCTAssertEqual(tabs.visible(in: .secondary, scope: "b"), ["b1", "b2"])
        XCTAssertTrue(tabs.visible(in: .secondary, scope: "a").isEmpty)
        XCTAssertEqual(tabs.neighbor(of: "b1", in: .secondary, scope: "b", excluding: []), "b2")
        tabs.hide("b2", scope: "b")
        tabs.update(.init(scope: "c", ids: ["c1"], primary: "c1", secondary: "b1",
                          secondaryScope: "b", secondaryIDs: ["b1", "b2"]))
        XCTAssertEqual(tabs.focused, .primary)
        XCTAssertEqual(tabs.visible(in: .primary, scope: "c"), ["c1"])
        XCTAssertEqual(tabs.visible(in: .secondary, scope: "b"), ["b1"])
        tabs.update(.init(scope: "a", ids: ["l", "r"], primary: "l", secondary: "r"))
        XCTAssertEqual(tabs.visible(in: .primary, scope: "a"), ["l"])
        XCTAssertEqual(tabs.visible(in: .secondary, scope: "a"), ["r"])
    }

    #if canImport(SQLite3)
    func testPrimaryStationAndDraftSurviveWorktreeRoundTripAndColdOpen() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try Journal(directory: directory)
        let profiles = [a!, b!]
        let base = try db.create(scope: left.scope(for: a))
        try db.saveDraft("draft on A", id: base)
        left.remember(a, conversation: base)
        let selected = try left.open(b, journal: db, peer: nil, running: { _ in false })
        left.remember(b, conversation: selected.id)
        try db.saveDraft("draft on B", id: selected.id)
        let worktree = ComposerRelayHistory(project: "project-wt", secondary: false, configured: a, defaults: defaults)
        let wtProfile = worktree.restoredPrimary(profiles: profiles) ?? worktree.configured
        XCTAssertEqual(wtProfile, a)
        let wtState = try db.restore(scope: worktree.scope(for: wtProfile))
        try db.saveDraft("other worktree", id: wtState.id)
        let returnedProfile = left.restoredPrimary(profiles: profiles) ?? left.configured
        let returned = try db.restore(scope: left.scope(for: returnedProfile))
        XCTAssertEqual(returned.id, selected.id)
        XCTAssertEqual(returned.draft, "draft on B")
        try db.saveDraft("latest", id: returned.id)
        let restarted = ComposerRelayHistory(project: "project", secondary: false, configured: a,
                                            defaults: try XCTUnwrap(UserDefaults(suiteName: suiteID)))
        let profile = restarted.restoredPrimary(profiles: profiles) ?? restarted.configured
        let journal = try Journal(directory: directory)
        let reopened = try journal.restore(scope: restarted.scope(for: profile))
        XCTAssertEqual(reopened.id, returned.id)
        XCTAssertEqual(reopened.draft, "latest")
        XCTAssertEqual(try journal.restore(scope: worktree.scope(for: a)).draft, "other worktree")
        XCTAssertEqual(try left.open(a, journal: journal, peer: nil, running: { _ in false }).draft, "draft on A")
    }

    func testLeftDeletesCreatesAndChangesStationWhileRightKeepsItsLiveTabs() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try Journal(directory: directory)
        let scope = left.scope(for: a)
        let deleted = try db.create(scope: scope)
        let original = try db.create(scope: scope)
        let side = try db.createDetached(scope: scope)
        try db.saveDraft("keep right", id: side)
        let old = try db.list(scope: scope).map(\.id)
        var tabs = WorkspaceChatTabs()
        tabs.update(.init(scope: scope, ids: old, primary: original, secondary: side))
        try db.remove(deleted)
        let new = try db.create(scope: scope)
        let live = try db.list(scope: scope).map(\.id)
        tabs.update(.init(scope: scope, ids: live, primary: new, secondary: side))
        let target = try left.open(b, journal: db, peer: side, running: { _ in false })
        for rows in [old, live] {
            tabs.update(.init(scope: left.scope(for: b), ids: [target.id], primary: target.id,
                              secondary: side, secondaryScope: scope, secondaryIDs: rows))
            XCTAssertEqual(tabs.visible(in: .secondary, scope: scope), [side])
            XCTAssertEqual(tabs.visible(in: .primary, scope: left.scope(for: b)), [target.id])
        }
        XCTAssertThrowsError(try db.inspectDetached(scope: scope, id: deleted))
        XCTAssertEqual(try db.inspectDetached(scope: scope, id: side).draft, "keep right")
    }

    func testSwitchEachPaneRestoresOnlyItsOwnDraftFilesHistoryAndQueueAfterRestart() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try Journal(directory: directory)
        let source = left.scope(for: a)
        let target = left.scope(for: b)
        let main = try db.create(scope: source)
        let side = try db.createDetached(scope: source)
        for (route, id) in [(left!, main), (right!, side)] {
            let file = try ChatAttachment(name: "file.txt", data: Data(id.utf8), kind: .text)
            try db.begin("private " + id, id: id)
            try db.checkpoint([["role": "user", "content": id]], id: id, finished: true, draft: id)
            var box = try db.loadOutbox(scope: source, id: id)
            try box.stage(files: [file], skills: ["skill"])
            try box.enqueue(text: id, files: [file])
            try db.saveOutbox(box.nextRevision(), draft: id)
            route.remember(a, conversation: id)
        }
        let otherSide = try right.open(b, journal: db, peer: main, running: { _ in false })
        let otherMain = try left.open(b, journal: db, peer: otherSide.id, running: { _ in false })
        XCTAssertNotEqual(otherMain.id, otherSide.id)
        for state in [otherMain, otherSide] {
            XCTAssertTrue(state.history.isEmpty && state.entries.isEmpty && state.draft.isEmpty)
            let empty = try db.loadOutbox(scope: target, id: state.id)
            XCTAssertTrue(empty.files.isEmpty && empty.waiting.isEmpty && empty.draftSkills.isEmpty)
            XCTAssertThrowsError(try db.loadOutbox(scope: source, id: state.id))
        }
        let reopened = try Journal(directory: directory)
        let mainAgain = try left.open(a, journal: reopened, peer: otherSide.id, running: { _ in false })
        let sideAgain = try right.open(a, journal: reopened, peer: mainAgain.id, running: { _ in false })
        XCTAssertEqual([mainAgain.id, sideAgain.id], [main, side])
        for state in [mainAgain, sideAgain] {
            XCTAssertEqual(state.draft, state.id)
            XCTAssertEqual(state.history.first?["content"] as? String, state.id)
            let restored = try reopened.loadOutbox(scope: source, id: state.id)
            XCTAssertEqual(restored.waiting.first?.text, state.id)
            XCTAssertEqual(try restored.resolve(restored.draftFiles).first?.data, Data(state.id.utf8))
        }
        XCTAssertEqual(try reopened.restore(scope: source).id, main)
    }

    func testBothDirectionsSkipPeerRunningAndInterruptedConversations() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try Journal(directory: directory)
        for route in [left!, right!] {
            let target = route.scope(for: b)
            let peer = try db.create(scope: target)
            route.remember(b, conversation: peer)
            XCTAssertNotEqual(try route.open(b, journal: db, peer: peer, running: { _ in false }).id, peer)
            XCTAssertNotEqual(try route.open(b, journal: db, peer: nil, running: { $0 == peer }).id, peer)
            try db.begin("busy", id: peer)
            try db.saveDraft("unchanged", id: peer)
            let selected = try route.open(b, journal: db, peer: nil, running: { _ in false })
            XCTAssertNotEqual(selected.id, peer)
            XCTAssertTrue(try db.isPendingTurn(peer, prompt: "busy"))
            XCTAssertEqual(try db.inspectDetached(scope: target, id: peer).draft, "unchanged")
        }
    }
    #endif
}
