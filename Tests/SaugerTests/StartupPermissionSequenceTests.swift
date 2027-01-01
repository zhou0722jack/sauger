import Foundation
import XCTest
@testable import SaugerCore

final class StartupPermissionSequenceTests: XCTestCase {
    private typealias Item = StartupPermissionSequence.Permission

    @MainActor private final class Fixture {
        let suite = "sauger.permission-test." + UUID().uuidString
        lazy var defaults = UserDefaults(suiteName:suite)!
        var foreground = true
        var unresolved = Set(Item.allCases)
        var checked: [Item] = []
        var prompts: [Item] = []
        var onStatus: ((Item) -> Void)?
        var onPrompt: ((Item) async -> Void)?
        var outstanding = 0
        var maximum = 0

        func make(pairing: Bool = true) -> StartupPermissionSequence {
            StartupPermissionSequence(defaults:defaults,pairing:pairing,interactive:{
                self.foreground
            },needsPrompt:{ item in
                self.checked.append(item)
                self.onStatus?(item)
                return self.unresolved.contains(item)
            },prompt:{ item in
                self.outstanding += 1
                self.maximum = max(self.maximum,self.outstanding)
                self.prompts.append(item)
                await Task.yield()
                self.unresolved.remove(item)
                await self.onPrompt?(item)
                self.outstanding -= 1
            })
        }

        func clear() { defaults.removePersistentDomain(forName:suite) }
    }

    @MainActor func testCleanInstallSerializesAllWindowsAndShortPress() async {
        let f = Fixture()
        defer { f.clear() }
        let sequence = f.make()
        let calls = (0..<20).map { _ in
            Task { @MainActor in
                await sequence.prepare()
                XCTAssertEqual(f.prompts,[.microphone,.speech,.notifications,.localNetwork])
                XCTAssertEqual(f.outstanding,0)
            }
        }
        for call in calls { await call.value }
        XCTAssertEqual(f.maximum,1)
        XCTAssertEqual(f.checked.filter { $0 == .localNetwork }.count,1)
        let first = f.checked
        await f.make().prepare()
        XCTAssertEqual(f.checked,first)
        XCTAssertEqual(f.prompts.count,4)
    }

    @MainActor func testUpgradeSkipsDecidedStatusesAndOnlyAddsNewCapabilities() async {
        let f = Fixture()
        defer { f.clear() }
        // Prior grants, denials, restrictions and provisional notifications
        // are all terminal. The coordinator records no permission values.
        f.unresolved = [.speech,.localNetwork]
        await f.make(pairing:false).prepare()
        XCTAssertEqual(f.prompts,[.speech])
        XCTAssertFalse(f.checked.contains(.localNetwork))
        XCTAssertFalse(f.defaults.bool(forKey:Item.localNetwork.key))
        f.unresolved = Set(Item.allCases)
        await f.make().prepare()
        XCTAssertEqual(f.prompts,[.speech,.localNetwork])
        XCTAssertTrue(Item.allCases.allSatisfy { f.defaults.bool(forKey:$0.key) })
        XCTAssertEqual(Set(f.defaults.persistentDomain(forName:f.suite)?.keys.map { $0 } ?? []),
                       Set(Item.allCases.map(\.key)))
    }

    @MainActor func testExistingDenialsDoNotBlockIndependentRequests() async {
        let f = Fixture()
        defer { f.clear() }
        f.unresolved = [.notifications]
        await f.make(pairing:false).prepare()
        XCTAssertEqual(f.prompts,[.notifications])
        f.prompts.removeAll()
        await f.make(pairing:false).prepare()
        XCTAssertTrue(f.prompts.isEmpty)
    }

    @MainActor func testBackgroundOrLockDuringStatusCheckDefersRemainingSteps() async {
        let f = Fixture()
        defer { f.clear() }
        let sequence = f.make()
        f.foreground = false
        await sequence.prepare()
        XCTAssertTrue(f.checked.isEmpty)
        f.foreground = true
        f.onStatus = { [weak f] item in
            if item == .notifications { f?.foreground = false }
        }
        await sequence.prepare()
        XCTAssertEqual(f.prompts,[.microphone,.speech])
        XCTAssertFalse(f.defaults.bool(forKey:Item.notifications.key))
        f.foreground = true
        f.onStatus = nil
        await sequence.prepare()
        XCTAssertEqual(f.prompts,Item.allCases)
    }

    @MainActor func testInterruptionResumesUnaskedStepsAndAvoidsForegroundRetryLoop() async {
        let f = Fixture()
        defer { f.clear() }
        let sequence = f.make()
        f.onPrompt = { [weak f] item in
            if item == .speech {
                f?.unresolved.insert(item)
                f?.foreground = false
            }
        }
        await sequence.prepare()
        XCTAssertEqual(f.prompts,[.microphone,.speech])
        XCTAssertFalse(f.defaults.bool(forKey:Item.speech.key))
        f.onPrompt = nil
        f.foreground = true
        for _ in 0..<5 { await sequence.prepare() }
        XCTAssertEqual(f.prompts,Item.allCases)
        await f.make().prepare()
        XCTAssertEqual(f.prompts,Item.allCases + [.speech])
    }

    @MainActor func testCancellingInitiatingWindowDoesNotCancelSharedBatch() async {
        let f = Fixture()
        defer { f.clear() }
        let sequence = f.make()
        var source: Task<Void,Never>?
        f.onPrompt = { _ in
            source?.cancel()
            XCTAssertFalse(Task.isCancelled)
        }
        source = Task { await sequence.prepare() }
        await source?.value
        f.onPrompt = nil
        await sequence.prepare()
        XCTAssertEqual(f.prompts,Item.allCases)
        XCTAssertEqual(f.maximum,1)
    }

    @MainActor func testInterruptedRequestResolvedOutsideAppIsNotReplayed() async {
        let f = Fixture()
        defer { f.clear() }
        f.onPrompt = { [weak f] item in
            if item == .microphone { f?.unresolved.insert(item) }
        }
        await f.make().prepare()
        XCTAssertFalse(f.defaults.bool(forKey:Item.microphone.key))
        XCTAssertTrue(f.defaults.bool(forKey:Item.notifications.key))
        f.unresolved.remove(.microphone)
        f.onPrompt = nil
        await f.make().prepare()
        XCTAssertEqual(f.prompts,Item.allCases)
        XCTAssertTrue(f.defaults.bool(forKey:Item.microphone.key))
    }
}
