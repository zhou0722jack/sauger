import Foundation
import XCTest
@testable import SaugerCore

private final class MemoryRelayKeychain: RelayKeychain {
    var local: Data?
    var cloud: Data?
    var legacy = [String: String]()
    var failure: RelayVaultError?
    var failWrite = false
    var failCloudWrite = false
    var failCleanup = false
    var badReadback = false
    var syncReads = 0
    var localReads = 0
    var writes = 0

    func read(sync: Bool) throws -> Data? {
        if !sync { localReads += 1 }
        if let failure { throw failure }
        if sync { syncReads += 1 }
        if badReadback && writes > 0 { return Data("invalid".utf8) }
        return sync ? cloud : local
    }

    func write(_ data: Data, sync: Bool) throws {
        if failWrite || (sync && failCloudWrite) { throw RelayVaultError.unavailable }
        writes += 1
        if sync { cloud = data } else { local = data }
    }

    func legacyItems() throws -> [String: String] { legacy }
    func removeLegacy(_ endpoint: String) throws {
        if failCleanup { throw RelayVaultError.locked }
        legacy.removeValue(forKey: endpoint)
    }
}

final class RelayVaultTests: XCTestCase {
    private let suite = "sauger.vault.tests." + UUID().uuidString
    private var db: UserDefaults!
    private let keys = MemoryRelayKeychain()
    private var store: RelayVaultStore!
    private let left = "https://example.invalid/a/v1/responses"
    private let right = "https://example.invalid/b/v1/chat/completions"
    private let tuning = ModelOptions(effort: .high, limit: 64000, autoCompact: false,
                                      threshold: 70, reportedLimit: 96000, supported: [.high, .low])

    override func setUpWithError() throws {
        db = try XCTUnwrap(UserDefaults(suiteName: suite))
        store = RelayVaultStore(keychain: keys, defaults: db)
    }

    override func tearDown() {
        db.removePersistentDomain(forName: suite)
    }

    private func reinstall() throws {
        db.removePersistentDomain(forName: suite)
        store = RelayVaultStore(keychain: keys, defaults: db)
        try store.restore()
    }

    private func prepareLegacy() throws {
        keys.legacy = [left: "fixture-left", right: "fixture-right"]
        db.set(left, forKey: "endpoint")
        db.set("shared", forKey: "model")
        db.set(true, forKey: "custom")
        try RelayProfiles.remember(endpoint: left, model: "shared", customPatch: false, label: "甲", defaults: db)
        try RelayProfiles.remember(endpoint: right, model: "shared", customPatch: false, label: "乙", defaults: db)
        try tuning.save(Connection.resolve(left), "shared", defaults: db)
        try ModelOptions(effort: .low).save(Connection.resolve(right), "shared", defaults: db)
        try ModelOptions(effort: .minimal).save(Connection.resolve(left), "bot", defaults: db)
    }

    @MainActor
    func testBusyUnlockAndForegroundCoalesceUntilBothPanesAreIdle() async throws {
        try store.restore()
        let fixture = try Connection(left, model: "shared", key: "fixture-only")
        try store.save(fixture)
        for order in [["left"], ["right"], ["left", "right"], ["right", "left"]] {
            let queue = RelayRestoreQueue()
            let cold = RelayVaultStore(keychain: keys, defaults: db)
            keys.failure = .locked
            XCTAssertThrowsError(try cold.restore())
            keys.failure = nil
            var busy = Set(order)
            let reads = keys.localReads
            for _ in 0..<4 {
                queue.request(busy: !busy.isEmpty) {
                    do { try cold.restore() } catch { XCTFail("Idle restore failed") }
                }
            }
            XCTAssertThrowsError(try cold.read(fixture.endpoint))
            XCTAssertEqual(keys.localReads, reads)
            for pane in order {
                busy.remove(pane)
                let retry = queue.resumeIfIdle { busy.isEmpty }
                if !busy.isEmpty {
                    XCTAssertNil(retry)
                    XCTAssertEqual(keys.localReads, reads)
                } else {
                    XCTAssertNotNil(retry)
                    XCTAssertNil(queue.resumeIfIdle { true })
                    await retry?.value
                }
            }
            XCTAssertEqual(keys.localReads, reads + 1)
            XCTAssertEqual(try cold.read(fixture.endpoint), fixture.key)
            XCTAssertNil(queue.resumeIfIdle { true })
        }
    }

    @MainActor
    func testDeferredRestoreRechecksNewTaskAndReplacementSplitAfterClose() async throws {
        let queue = RelayRestoreQueue()
        var applications = 0
        var primaryBusy = false
        var splitBusy: Bool? = true
        let idle = { !primaryBusy && splitBusy != true }
        queue.request(busy: !idle()) { applications += 1 }
        // Closing the old pane schedules a check. A replacement can start
        // in the same main-actor turn, before that check executes.
        splitBusy = nil
        let afterClose = try XCTUnwrap(queue.resumeIfIdle(idle))
        splitBusy = true
        await afterClose.value
        XCTAssertEqual(applications, 0)
        splitBusy = false
        let afterSplit = try XCTUnwrap(queue.resumeIfIdle(idle))
        primaryBusy = true
        await afterSplit.value
        XCTAssertEqual(applications, 0)
        primaryBusy = false
        await queue.resumeIfIdle(idle)?.value
        XCTAssertEqual(applications, 1)
        XCTAssertNil(queue.resumeIfIdle(idle))
    }

    @MainActor
    func testImmediateIdleReadSupersedesScheduledReadWithoutReentry() async throws {
        let queue = RelayRestoreQueue()
        var calls = 0
        queue.request(busy: false) { calls += 1 }
        XCTAssertEqual(calls, 1)
        queue.request(busy: true) { XCTFail("Stale callback") }
        let scheduled = try XCTUnwrap(queue.resumeIfIdle { true })
        queue.request(busy: false) {
            calls += 1
            XCTAssertNil(queue.resumeIfIdle { true })
        }
        XCTAssertEqual(calls, 2)
        await scheduled.value
        XCTAssertEqual(calls, 2)
        XCTAssertNil(queue.resumeIfIdle { true })
    }

    @MainActor
    func testCancelledTaskStillRestoresOnceAndRepeatedLockWaitsForUnlock() async throws {
        try prepareLegacy()
        try store.restore()
        let queue = RelayRestoreQueue()
        let cold = RelayVaultStore(keychain: keys, defaults: db)
        keys.failure = .locked
        let reads = keys.localReads
        queue.request(busy: true) {
            do {
                try cold.restore()
                XCTFail("The device is still locked")
            } catch { XCTAssertEqual(error as? RelayVaultError, .locked) }
            XCTAssertNil(queue.resumeIfIdle { true })
        }
        let finishing = Task { @MainActor () -> Task<Void, Never>? in
            do { try Task.checkCancellation(); XCTFail("Expected cancellation") }
            catch { XCTAssertTrue(error is CancellationError) }
            return queue.resumeIfIdle { true }
        }
        finishing.cancel()
        let retry = await finishing.value
        await retry?.value
        XCTAssertEqual(keys.localReads, reads + 1)
        XCTAssertNil(queue.resumeIfIdle { true })
        XCTAssertEqual(db.string(forKey: "endpoint"), left)
        keys.failure = nil
        queue.request(busy: false) {
            do { try cold.restore() } catch { XCTFail("Unlock was not recovered") }
        }
        XCTAssertEqual(keys.localReads, reads + 2)
        XCTAssertEqual(cold.status.active?.endpoint, left)
    }

    @MainActor
    func testQueuedReadUsesLatestRevocationEvenAfterFailedTurn() async throws {
        try store.restore()
        let config = try Connection(left, model: "shared", key: "fixture-left")
        try store.save(config)
        try store.setSync(true)
        let stale = keys.cloud
        let queue = RelayRestoreQueue()
        let receivingKeys = MemoryRelayKeychain()
        receivingKeys.local = keys.local
        receivingKeys.cloud = stale
        let receiverID = suite + ".receiver"
        let receivingDefaults = try XCTUnwrap(UserDefaults(suiteName: receiverID))
        defer { receivingDefaults.removePersistentDomain(forName: receiverID) }
        let receiver = RelayVaultStore(keychain: receivingKeys, defaults: receivingDefaults)
        try receiver.restore()
        let prior = try XCTUnwrap(receiver.status.active)
        queue.request(busy: true) {
            do { try receiver.restore() } catch { XCTFail("Could not restore latest snapshot") }
        }
        // Revoke the station while the request waits. Do not capture its old profile.
        try store.remove(prior)
        receivingKeys.cloud = keys.cloud
        XCTAssertEqual(receiver.status.active, prior)
        let failed = Task { @MainActor () -> Task<Void, Never>? in
            do { throw Failure("fixture") }
            catch { return queue.resumeIfIdle { true } }
        }
        let retry = await failed.value
        await retry?.value
        XCTAssertNil(receiver.status.active)
        XCTAssertEqual(try receiver.read(config.endpoint), "")
        receivingKeys.cloud = stale
        try receiver.restore()
        XCTAssertNil(receiver.status.active)
        XCTAssertTrue(try RelayProfiles.list(defaults: receivingDefaults).isEmpty)
        XCTAssertEqual(try receiver.read(config.endpoint), "")
    }

    func testUpgradeReinstallRestoresExactIdentityOptionsAndBotModel() throws {
        try prepareLegacy()
        try store.restore()
        XCTAssertTrue(keys.legacy.isEmpty)
        try reinstall()
        let profiles = try RelayProfiles.list(defaults: db)
        XCTAssertEqual(profiles.map(\.label), ["甲", "乙"])
        XCTAssertEqual(store.status.active, profiles.first)
        XCTAssertEqual(db.string(forKey: "endpoint"), left)
        XCTAssertEqual(db.string(forKey: "model"), "shared")
        XCTAssertTrue(db.bool(forKey: "custom"))
        let a = try profiles[0].connection(key: store.read, defaults: db)
        let b = try profiles[1].connection(key: store.read, defaults: db)
        XCTAssertEqual(a.options, tuning)
        XCTAssertEqual(b.options.effort, .low)
        XCTAssertEqual(a.key, "fixture-left")
        XCTAssertEqual(b.key, "fixture-right")
        XCTAssertEqual(a.modelProtocol, .responses)
        XCTAssertEqual(b.modelProtocol, .chat)
        XCTAssertEqual(ModelOptions.load(a.endpoint, "bot", defaults: db).effort, .minimal)
        XCTAssertEqual(ModelOptions.load(b.endpoint, "bot", defaults: db).effort, .automatic)
        XCTAssertEqual(keys.syncReads, 0)
        XCTAssertNil(keys.cloud)
        for (_, value) in db.dictionaryRepresentation() {
            XCTAssertFalse(String(describing: value).contains("fixture-"))
            if let bytes = value as? Data { XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("fixture-")) }
        }
        XCTAssertFalse(String(describing: store.status).contains("fixture-"))
    }

    func testLegacyOrphanAccountsNeverInventMetadata() throws {
        keys.legacy = [left: "fixture-a", right: "fixture-b"]
        try store.restore()
        try reinstall()
        XCTAssertNil(store.status.active)
        XCTAssertTrue(try RelayProfiles.list(defaults: db).isEmpty)
        XCTAssertEqual(store.status.unassigned, [left, right])
        XCTAssertEqual(try store.read(Connection.resolve(left)), "fixture-a")
        XCTAssertEqual(try store.read(Connection.resolve("https://example.invalid/a/v1/messages")), "")
        try store.save(Connection(left, model: "selected", key: "fixture-a"))
        try reinstall()
        XCTAssertEqual(store.status.unassigned, [right])
        XCTAssertEqual(store.status.active?.model, "selected")
    }

    func testSingleConnectionAndMalformedPreferencesKeepOriginalUntilVerified() throws {
        keys.legacy = [left: "fixture-left"]
        db.set(left, forKey: "endpoint")
        db.set("one", forKey: "model")
        db.set(true, forKey: "custom")
        db.set("bad", forKey: RelayProfiles.storageKey)
        XCTAssertThrowsError(try store.restore()) { XCTAssertEqual($0 as? RelayVaultError, .invalid) }
        XCTAssertEqual(keys.writes, 0)
        XCTAssertEqual(keys.legacy.count, 1)
        db.removeObject(forKey: RelayProfiles.storageKey)
        try store.restore()
        try reinstall()
        XCTAssertEqual(store.status.active, try RelayProfile(endpoint: left, model: "one", customPatch: true))
        XCTAssertEqual(try store.read(Connection.resolve(left)), "fixture-left")
    }

    func testClearRemovesRelayCachesButKeepsOtherPreferencesAndHistory() throws {
        try prepareLegacy()
        try store.restore()
        try ModelCatalog.save([ModelInfo(id: "listed", context: nil, efforts: nil)],
                              for: Connection.resolve(left), defaults: db)
        db.set("profile", forKey: "composer.relay.v1.left.project")
        db.set("independent", forKey: "chatModel.conversation")
        db.set("unrelated", forKey: "authorName")
        try store.clearLocal()
        XCTAssertNil(db.object(forKey: "endpoint"))
        XCTAssertNil(db.object(forKey: "model"))
        XCTAssertNil(db.object(forKey: "custom"))
        XCTAssertNil(db.object(forKey: "composer.relay.v1.left.project"))
        XCTAssertTrue(try ModelCatalog.read(Connection.resolve(left), defaults: db).isEmpty)
        XCTAssertEqual(db.string(forKey: "chatModel.conversation"), "independent")
        XCTAssertEqual(db.string(forKey: "authorName"), "unrelated")
        try reinstall()
        XCTAssertTrue(store.status.unassigned.isEmpty)
        XCTAssertNil(store.status.active)
    }

    func testMigrationWriteReadbackAndCleanupFailuresAreRetryable() throws {
        try prepareLegacy()
        let original = db.data(forKey: RelayProfiles.storageKey)
        keys.failWrite = true
        XCTAssertThrowsError(try store.restore())
        XCTAssertNil(keys.local)
        keys.failWrite = false
        keys.badReadback = true
        XCTAssertThrowsError(try store.restore()) { XCTAssertEqual($0 as? RelayVaultError, .verification) }
        XCTAssertEqual(keys.legacy.count, 2)
        XCTAssertEqual(db.data(forKey: RelayProfiles.storageKey), original)
        keys.badReadback = false
        keys.failCleanup = true
        XCTAssertThrowsError(try store.restore())
        XCTAssertEqual(keys.legacy.count, 2)
        keys.failCleanup = false
        try store.restore()
        XCTAssertTrue(keys.legacy.isEmpty)
        XCTAssertEqual(try store.read(Connection.resolve(right)), "fixture-right")
        XCTAssertEqual(keys.writes, 1)
    }

    func testLockedUnavailableDeniedAndResignedNeverEraseOrRecreate() throws {
        try prepareLegacy()
        try store.restore()
        let original = keys.local
        for issue in [RelayVaultError.locked, .unavailable, .denied] {
            keys.failure = issue
            XCTAssertThrowsError(try store.restore()) { XCTAssertEqual($0 as? RelayVaultError, issue) }
            XCTAssertThrowsError(try store.read(Connection.resolve(left))) { XCTAssertEqual($0 as? RelayVaultError, issue) }
            XCTAssertThrowsError(try store.clearLocal())
            XCTAssertEqual(keys.local, original)
            XCTAssertEqual(db.string(forKey: "endpoint"), left)
        }
        keys.failure = nil
        keys.local = nil
        try store.restore()
        XCTAssertEqual(store.status.message, RelayVaultError.missing.localizedDescription)
        XCTAssertNil(db.string(forKey: "endpoint"))
        XCTAssertNil(keys.local)
        keys.local = original
        try store.restore()
        XCTAssertEqual(db.string(forKey: "endpoint"), left)
        XCTAssertEqual(try store.read(Connection.resolve(left)), "fixture-left")
        let newGroup = MemoryRelayKeychain()
        db.removePersistentDomain(forName: suite)
        let fresh = RelayVaultStore(keychain: newGroup, defaults: db)
        try fresh.restore()
        XCTAssertEqual(fresh.status.message, RelayVaultError.missing.localizedDescription)
        XCTAssertNil(fresh.status.active)
        XCTAssertEqual(try fresh.read(Connection.resolve(left)), "")
        XCTAssertNil(newGroup.local)
    }

    func testCorruptArchiveAndStaleDefaultsNeverReplaceValidData() throws {
        try prepareLegacy()
        try store.restore()
        let snapshot = keys.local
        keys.local = Data("damaged".utf8)
        XCTAssertThrowsError(try store.restore()) { XCTAssertEqual($0 as? RelayVaultError, .invalid) }
        XCTAssertThrowsError(try store.removeKey(Connection.resolve(left)))
        XCTAssertEqual(keys.writes, 1)
        keys.local = snapshot
        db.set(right, forKey: "endpoint")
        try store.restore()
        XCTAssertEqual(db.string(forKey: "endpoint"), left)
    }

    func testColdLockThenEmptyAccessGroupAppliesEvenWithEqualRevisions() throws {
        try prepareLegacy()
        try store.restore()
        let group = MemoryRelayKeychain()
        let cold = RelayVaultStore(keychain: group, defaults: db)
        group.failure = .locked
        XCTAssertThrowsError(try cold.restore())
        let initial = cold.status
        XCTAssertEqual(db.string(forKey: "endpoint"), left)
        XCTAssertEqual(db.string(forKey: "model"), "shared")
        XCTAssertTrue(db.bool(forKey: "custom"))
        XCTAssertThrowsError(try cold.clearLocal())
        group.failure = nil
        try cold.restore()
        XCTAssertEqual(initial.revision, cold.status.revision)
        XCTAssertTrue(cold.status.requiresApplication(previous: initial, endpoint: left,
                                                      model: "shared", customPatch: true))
        XCTAssertFalse(cold.status.requiresApplication(previous: initial, endpoint: "", model: "", customPatch: false))
        for key in ["endpoint", "model", "custom"] { XCTAssertNil(db.object(forKey: key)) }
        try cold.restore()
        XCTAssertNil(cold.status.active)
        XCTAssertEqual(group.writes, 0)
        try store.restore()
        XCTAssertEqual(store.status.active?.endpoint, left)
        XCTAssertEqual(try store.read(Connection.resolve(left)), "fixture-left")
    }

    func testTwoDevicesRevokeAndReplaceCredentialsBeforeChatAndBotRestore() throws {
        let originID = suite + ".origin"
        let originDB = try XCTUnwrap(UserDefaults(suiteName: originID))
        defer { originDB.removePersistentDomain(forName: originID) }
        let originKeys = MemoryRelayKeychain()
        let origin = RelayVaultStore(keychain: originKeys, defaults: originDB)
        let address = try Connection.resolve(left)
        let neighbor = try Connection.resolve("https://example.invalid/b/v1/responses")
        let cached = [ModelInfo(id: "shared", context: 4096, efforts: [.low])]
        let restored = ModelOptions(effort: .high, limit: 96_000)
        try origin.restore()
        try origin.save(Connection(neighbor.absoluteString, model: "shared", key: "fixture-other"))
        try origin.save(Connection(left, model: "shared", key: "fixture-first"))
        try origin.setSync(true)
        keys.cloud = originKeys.cloud
        try store.restore()
        try store.setSync(true)
        let profile = try XCTUnwrap(store.status.active)
        func binding(_ secondary: Bool) throws -> SkyBinding {
            let chat = secondary ? "right" : "left"
            let options = ModelOptions.forRequest(address, model: "shared", chat: chat, bot: nil, defaults: db)
            let connection = try profile.chatConnection(model: "shared", options: options, fast: false,
                                                       profiles: RelayProfiles.list(defaults: db), key: store.read)
            return SkyBinding(connection: connection, chat: chat, bot: nil, project: "p",
                              profileModel: profile.model, secondary: secondary)
        }
        for url in [address, neighbor] { try ModelCatalog.save(cached, for: url, defaults: db) }
        let before = try binding(false)
        let inherited = ConversationEffort.explicitChoice(chat: "left", model: "shared", defaults: db)
        XCTAssertNil(inherited)
        ConversationEffort.save(inherited, chat: "right", model: "shared", defaults: db)
        XCTAssertEqual(before.connection.options.limit, 4096)
        XCTAssertEqual(try binding(true).connection.options.limit, 4096)
        XCTAssertEqual(ModelOptions.forRequest(address, model: "shared", bot: .automatic, defaults: db).limit, 4096)
        let stale = keys.cloud
        try origin.removeKey(address)
        keys.cloud = originKeys.cloud
        try store.restore()
        XCTAssertTrue(ModelCatalog.read(address, defaults: db).isEmpty)
        XCTAssertEqual(ModelCatalog.read(neighbor, defaults: db), cached)
        XCTAssertThrowsError(try binding(false))
        XCTAssertThrowsError(try binding(true))
        keys.cloud = stale
        store = RelayVaultStore(keychain: keys, defaults: db)
        try store.restore()
        XCTAssertThrowsError(try binding(false))
        try origin.save(Connection(left, model: "shared", key: "fixture-new", options: restored))
        keys.cloud = originKeys.cloud
        try store.restore()
        XCTAssertEqual(try binding(false).connection.options, restored)
        XCTAssertEqual(try binding(true).connection.options, restored)
        XCTAssertEqual(ModelOptions.forRequest(address, model: "shared", bot: .automatic, defaults: db), restored)
        XCTAssertThrowsError(try before.check(binding(false)))

        // Also rotate directly, with no intervening missing-key snapshot.
        try ModelCatalog.save(cached, for: address, defaults: db)
        let prior = try binding(true)
        try origin.save(Connection(left, model: "shared", key: "fixture-rotated", options: restored))
        keys.cloud = originKeys.cloud
        try store.restore()
        XCTAssertTrue(ModelCatalog.read(address, defaults: db).isEmpty)
        XCTAssertEqual(try binding(true).connection.options, restored)
        XCTAssertThrowsError(try prior.check(binding(true)))
        XCTAssertEqual(ModelCatalog.read(neighbor, defaults: db), cached)
        ConversationEffort.save(.automatic, chat: "left", model: "shared", defaults: db)
        let explicit = ConversationEffort.explicitChoice(chat: "left", model: "shared", defaults: db)
        XCTAssertEqual(explicit, .automatic)
        ConversationEffort.save(explicit, chat: "right", model: "shared", defaults: db)
        XCTAssertEqual(try binding(true).connection.options.effort, .automatic)
        XCTAssertEqual(ModelOptions.forRequest(address, model: "shared", bot: nil, defaults: db).effort, .high)
    }

    func testLocalRevocationInvalidatesOnlyExactEndpointAndLeavesOtherBindingAndDraft() throws {
        try prepareLegacy()
        try store.restore()
        let a = try Connection.resolve(left)
        let b = try Connection.resolve(right)
        let cached = [ModelInfo(id: "shared", context: 4096, efforts: [.low])]
        for url in [a, b] { try ModelCatalog.save(cached, for: url, defaults: db) }
        let profiles = try RelayProfiles.list(defaults: db)
        let other = try XCTUnwrap(profiles.first { $0.endpoint == right })
        func binding() throws -> SkyBinding {
            let options = ModelOptions.forRequest(b, model: "shared", chat: "R", bot: nil, defaults: db)
            let config = try other.chatConnection(model: "shared", options: options, fast: false,
                                                  profiles: RelayProfiles.list(defaults: db), key: store.read)
            return SkyBinding(connection: config, chat: "R", bot: nil, project: "p", secondary: true)
        }
        let original = try binding()
        let route = ComposerRelayHistory(project: "p", secondary: true,
                                         configured: try XCTUnwrap(store.status.active), defaults: db)
        #if canImport(SQLite3)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try Journal(directory: directory)
        let id = try journal.createDetached(scope: route.scope(for: other))
        try journal.saveDraft("untouched", id: id)
        route.remember(other, conversation: id)
        #endif
        keys.failWrite = true
        XCTAssertThrowsError(try store.removeKey(a))
        XCTAssertEqual(ModelCatalog.read(a, defaults: db), cached)
        keys.failWrite = false
        try store.removeKey(a)
        XCTAssertTrue(ModelCatalog.read(a, defaults: db).isEmpty)
        for chat in ["L", "R"] {
            XCTAssertEqual(ModelOptions.forRequest(a, model: "shared", chat: chat, bot: nil, defaults: db), tuning)
        }
        XCTAssertEqual(ModelCatalog.read(b, defaults: db), cached)
        try original.check(binding())
        #if canImport(SQLite3)
        let reopened = try route.open(other, journal: journal, peer: nil, running: { _ in false })
        XCTAssertEqual(reopened.id, id)
        XCTAssertEqual(reopened.draft, "untouched")
        #endif
    }

    func testRotationCommittedBeforeFailedReadbackCannotReuseFormerCapabilities() throws {
        try prepareLegacy()
        try store.restore()
        let a = try Connection.resolve(left)
        try ModelCatalog.save([ModelInfo(id: "shared", context: 4096, efforts: [.low])], for: a, defaults: db)
        keys.writes = 0
        keys.badReadback = true
        let fresh = ModelOptions(effort: .high, limit: 96_000)
        XCTAssertThrowsError(try store.save(Connection(left, model: "shared", key: "fixture-new", options: fresh)))
        keys.badReadback = false
        store = RelayVaultStore(keychain: keys, defaults: db)
        try store.restore()
        XCTAssertEqual(ModelOptions.forRequest(a, model: "shared", bot: nil, defaults: db), fresh)
    }

    func testUpdateDeleteSharedAndLastModelDoesNotResurrect() throws {
        try store.restore()
        let a = try Connection(left, model: "a", key: "fixture-first", options: tuning)
        try store.save(a, label: "before")
        try store.save(a, label: "after")
        try store.save(Connection(left, model: "b", key: "fixture-replaced"))
        let rows = try RelayProfiles.list(defaults: db)
        XCTAssertEqual(rows.last?.label, "after")
        keys.failWrite = true
        XCTAssertThrowsError(try store.remove(rows[0]))
        XCTAssertEqual(try RelayProfiles.list(defaults: db), rows)
        keys.failWrite = false
        try store.remove(rows[0])
        try reinstall()
        XCTAssertNil(store.status.active)
        XCTAssertEqual(try store.read(a.endpoint), "fixture-replaced")
        XCTAssertEqual(ModelOptions.load(a.endpoint, "a", defaults: db), tuning)
        try store.remove(rows[1])
        try RelayProfiles.remember(endpoint: left, model: "a", customPatch: true, defaults: db)
        try store.restore()
        XCTAssertTrue(try RelayProfiles.list(defaults: db).isEmpty)
        try reinstall()
        XCTAssertEqual(try store.read(a.endpoint), "")
        XCTAssertEqual(ModelOptions.load(a.endpoint, "a", defaults: db), ModelOptions())
    }

    func testSplitRoutesSkyAndCredentialRevocationStayScoped() throws {
        try prepareLegacy()
        try store.restore()
        try reinstall()
        let rows = try RelayProfiles.list(defaults: db)
        let primary = ComposerRelayHistory(project: "p", secondary: false, configured: rows[0], defaults: db)
        let secondary = ComposerRelayHistory(project: "p", secondary: true, configured: rows[0], defaults: db)
        primary.remember(rows[0], conversation: "L")
        secondary.remember(rows[1], conversation: "R")
        XCTAssertNotEqual(primary.scope(for: rows[0]), secondary.scope(for: rows[1]))
        let a = try rows[0].chatConnection(model: "shared", options: tuning, fast: false, profiles: rows, key: store.read)
        let b = try rows[1].chatConnection(model: "shared", options: .init(), fast: false, profiles: rows, key: store.read)
        let owner = SkyBinding(connection: a, chat: "L", bot: nil, project: "p")
        XCTAssertThrowsError(try owner.check(SkyBinding(connection: b, chat: "R", bot: nil, project: "p", secondary: true)))
        try store.saveOptions(tuning, for: b.endpoint, model: "other")
        try store.removeKey(b.endpoint)
        try reinstall()
        XCTAssertEqual(store.status.active, rows[0])
        XCTAssertEqual(ModelOptions.load(b.endpoint, "other", defaults: db), tuning)
        XCTAssertThrowsError(try b.validateChatCredential(currentEndpoint: right, key: store.read))
        try a.validateChatCredential(currentEndpoint: left, key: store.read)
        XCTAssertThrowsError(try rows[1].connection(key: store.read, defaults: db))
    }

    func testSyncOptInDelayedOlderDataAndTombstones() throws {
        try store.restore()
        let a = try Connection(left, model: "a", key: "fixture-left")
        try store.save(a)
        XCTAssertNil(keys.cloud)
        try store.setSync(true)
        let old = try XCTUnwrap(keys.cloud)
        try store.save(Connection(right, model: "b", key: "fixture-right"))
        let newer = try XCTUnwrap(keys.cloud)
        keys.cloud = old
        try reinstall()
        XCTAssertTrue(store.status.sync)
        XCTAssertEqual(store.status.active?.endpoint, right)
        XCTAssertEqual(keys.cloud, newer)
        try store.removeKey(a.endpoint)
        keys.cloud = old
        try store.restore()
        XCTAssertEqual(try store.read(a.endpoint), "")
        let cloud = keys.cloud
        try store.clearLocal()
        try reinstall()
        XCTAssertFalse(store.status.sync)
        XCTAssertEqual(keys.cloud, cloud)
        XCTAssertNil(store.status.active)
        XCTAssertTrue(try RelayProfiles.list(defaults: db).isEmpty)
        XCTAssertEqual(try store.read(Connection.resolve(right)), "")
        try store.setSync(true)
        XCTAssertNil(store.status.active)
        XCTAssertEqual(keys.cloud, cloud)
    }

    func testNewerRemoteBlocksStaleEditAndClearSyncKeepsLocal() throws {
        try store.restore()
        try store.setSync(true)
        try store.save(Connection(left, model: "a", key: "fixture-left"))
        let old = keys.local
        try store.save(Connection(right, model: "b", key: "fixture-right"))
        let newer = keys.local
        keys.local = old
        keys.failure = .locked
        XCTAssertThrowsError(try store.restore())
        keys.failure = nil
        let shadow = MemoryRelayKeychain()
        shadow.local = old
        shadow.cloud = nil
        let peer = RelayVaultStore(keychain: shadow, defaults: db)
        try peer.restore()
        shadow.cloud = keys.cloud
        XCTAssertThrowsError(try peer.removeKey(Connection.resolve(left))) { XCTAssertEqual($0 as? RelayVaultError, .changed) }
        try peer.restore()
        XCTAssertEqual(peer.status.active?.endpoint, right)
        keys.local = newer
        try store.restore()
        try store.clearSync()
        XCTAssertFalse(store.status.sync)
        XCTAssertEqual(try store.read(Connection.resolve(right)), "fixture-right")
        shadow.cloud = keys.cloud
        try peer.restore()
        XCTAssertNil(peer.status.active)
        XCTAssertEqual(try peer.read(Connection.resolve(right)), "")
    }

    func testNewDeviceNeedsConsentAndFailedUploadRetriesFromVerifiedLocal() throws {
        try store.restore()
        try store.save(Connection(left, model: "a", key: "fixture-left"))
        keys.failCloudWrite = true
        try store.setSync(true)
        XCTAssertTrue(store.status.message.contains("待重试"))
        XCTAssertNil(keys.cloud)
        keys.failCloudWrite = false
        try store.restore()
        XCTAssertNotNil(keys.cloud)
        keys.local = nil
        try reinstall()
        XCTAssertFalse(store.status.sync)
        XCTAssertNil(store.status.active)
        try store.setSync(true)
        XCTAssertEqual(store.status.active?.endpoint, left)
        XCTAssertEqual(try store.read(Connection.resolve(left)), "fixture-left")
    }
}
