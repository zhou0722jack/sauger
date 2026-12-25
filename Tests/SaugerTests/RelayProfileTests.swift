import Foundation
import XCTest
@testable import SaugerCore

final class RelayProfileTests: XCTestCase {
    private func withStore(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "SaugerTests.relay." + UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        try body(store)
    }

    func testMigrationAndModelChangesKeepProfilesDistinct() throws {
        try withStore { db in
            try RelayProfiles.remember(endpoint: "", model: "", customPatch: false, defaults: db)
            XCTAssertEqual(try RelayProfiles.list(defaults: db), [])
            try RelayProfiles.remember(endpoint: "https://relay.invalid/", model: "one", customPatch: false,
                                       label: " 工作 ", defaults: db)
            try RelayProfiles.remember(endpoint: "https://relay.invalid/v1/models", model: "two",
                                       customPatch: false, defaults: db)
            try RelayProfiles.remember(endpoint: "https://relay.invalid/v1/responses", model: " one ",
                                       customPatch: true, defaults: db)
            let profiles = try RelayProfiles.list(defaults: db)
            XCTAssertEqual(profiles.map(\.model), ["one", "two"])
            XCTAssertEqual(profiles.first?.label, "工作")
            XCTAssertEqual(profiles.map(\.customPatch), [true, false])
            XCTAssertNotEqual(profiles[0].id, profiles[1].id)
        }
    }

    func testSameHostDifferentPrefixesNeverReuseSecretsOrOptions() throws {
        try withStore { db in
            let first = try RelayProfile(endpoint: "https://relay.invalid/team/v1", model: "one", customPatch: false)
            let second = try RelayProfile(endpoint: "https://relay.invalid/personal/v1", model: "one", customPatch: true)
            try ModelOptions(effort: .high).save(Connection.resolve(first.endpoint), first.model, defaults: db)
            try RelayProfiles.remember(endpoint: first.endpoint, model: first.model, customPatch: false, defaults: db)
            let read: (URL) -> String = { $0.absoluteString == first.endpoint ? "fixture-secret" : "" }
            let active = try first.connection(key: read, defaults: db)
            XCTAssertEqual(active.options.effort, .high)
            XCTAssertEqual(active.key, "fixture-secret")
            XCTAssertThrowsError(try second.connection(key: read, defaults: db))
            XCTAssertEqual(try second.connection(key: { _ in "different" }, defaults: db).options.effort, .automatic)
            let bytes = try XCTUnwrap(db.data(forKey: "relay.profiles.v1"))
            XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("fixture-secret"))
        }
    }

    func testRemoveOnlyDeletesTheLastSharedKeyAndHandlesKeychainFailure() throws {
        try withStore { db in
            for model in ["a","b"] {
                try RelayProfiles.remember(endpoint: "https://relay.invalid", model: model,
                                           customPatch: false, defaults: db)
            }
            let list = try RelayProfiles.list(defaults: db)
            try RelayProfiles.remove(list[0], defaults: db) { _ in XCTFail("Shared key was removed") }
            XCTAssertThrowsError(try RelayProfiles.remove(list[1], defaults: db) { _ in throw Failure("denied") })
            XCTAssertEqual(try RelayProfiles.list(defaults: db), [list[1]])
            var removed: [URL] = []
            try RelayProfiles.remove(list[1], defaults: db) { removed.append($0) }
            XCTAssertEqual(removed.map(\.absoluteString), [list[1].endpoint])
            XCTAssertTrue(try RelayProfiles.list(defaults: db).isEmpty)
        }
    }

    func testRejectsCredentialsInURLAndInvalidScopes() throws {
        XCTAssertThrowsError(try RelayProfile(endpoint: "https://name:pw@relay.invalid", model: "one", customPatch: false))
        XCTAssertThrowsError(try RelayProfile(endpoint: "http://relay.invalid", model: "one", customPatch: false))
        XCTAssertThrowsError(try RelayProfile(endpoint: "https://relay.invalid", model: "one\ntwo", customPatch: false))
    }
}
