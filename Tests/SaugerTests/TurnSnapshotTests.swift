import XCTest
@testable import SaugerCore

final class TurnSnapshotTests: XCTestCase {
    private let fm = FileManager.default
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var root: URL { base.appendingPathComponent("Project") }
    private var store: URL { base.appendingPathComponent("Application Support") }

    override func setUpWithError() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try fm.removeItem(at: base)
    }

    private func begin(_ conversation: String = "one") throws -> TurnSnapshot {
        try TurnSnapshot.begin(root: root, conversation: conversation, directory: store)
    }

    private func latest(_ conversation: String = "one") throws -> TurnSnapshot? {
        try TurnSnapshot.latest(root: root, conversation: conversation, directory: store)
    }

    func testDurableBeforeAndAfter() throws {
        let a = root.appendingPathComponent("a.swift")
        let b = root.appendingPathComponent("b.bin")
        let c = root.appendingPathComponent("c.txt")
        try Data("1\r\n".utf8).write(to: a)
        try Data([0, 255]).write(to: b)
        let snapshot = try begin()
        XCTAssertThrowsError(try latest(), "An interrupted turn must not be auto-restored")
        try Data("2\n".utf8).write(to: a)
        try fm.removeItem(at: b)
        try Data().write(to: c)
        try snapshot.finish()
        let saved = try XCTUnwrap(latest())
        XCTAssertEqual(saved.id, snapshot.id)
        XCTAssertEqual(saved.changes.map(\.path), ["a.swift", "b.bin", "c.txt"])
        XCTAssertEqual(saved.changes[0].before, Data("1\r\n".utf8))
        XCTAssertEqual(saved.changes[0].after, Data("2\n".utf8))
        XCTAssertEqual(saved.changes[1].before, Data([0, 255]))
        XCTAssertNil(saved.changes[1].after)
        XCTAssertNil(saved.changes[2].before)
        XCTAssertEqual(saved.changes[2].after, Data())
        XCTAssertThrowsError(try snapshot.finish())
        try begin().finish()
        XCTAssertEqual(try latest()?.id, snapshot.id)
        try saved.discard()
        XCTAssertNil(try latest())
    }

    func testExclusions() throws {
        let secret = Data("SECRET_SENTINEL_63758".utf8)
        let paths = [".git/HEAD", ".env.private", ".ssh/password", "auth.json", "sub/key.PEM", "node_modules/x.js"]
        for path in paths {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try secret.write(to: url)
        }
        #if !os(Windows)
        let outside = base.appendingPathComponent("private.txt")
        try secret.write(to: outside)
        try fm.createSymbolicLink(at: root.appendingPathComponent("link.txt"), withDestinationURL: outside)
        #endif
        let snapshot = try begin()
        let archives = try fm.contentsOfDirectory(at: store.appendingPathComponent("TurnSnapshots"),
                                                  includingPropertiesForKeys: nil)
        XCTAssertEqual(archives.count, 1)
        XCTAssertNil(try Data(contentsOf: XCTUnwrap(archives.first)).range(of: secret))
        for path in paths { try fm.removeItem(at: root.appendingPathComponent(path)) }
        #if !os(Windows)
        try fm.removeItem(at: outside)
        #endif
        try snapshot.finish()
        XCTAssertNil(try latest())
    }

    func testProjectIsolationRetentionAndClear() throws {
        let other = base.appendingPathComponent("Project2")
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("notes")
        for n in 0..<4 {
            let snapshot = try begin()
            try Data([UInt8(n)]).write(to: path)
            try snapshot.finish()
        }
        XCTAssertNil(try TurnSnapshot.latest(root: other, conversation: "one", directory: store))
        XCTAssertNil(try latest("two"))
        let second = try begin("two")
        try Data([9]).write(to: path)
        try second.finish()
        let folder = store.appendingPathComponent("TurnSnapshots")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path).count, 4)
        XCTAssertEqual(try latest()?.changes.first?.after, Data([3]))
        try TurnSnapshot.clear(conversation: "one", directory: store)
        XCTAssertNil(try latest())
        XCTAssertEqual(try latest("two")?.id, second.id)
    }

    func testRejectsOversizeInsteadOfSkippingFile() throws {
        let file = root.appendingPathComponent("large")
        try Data(repeating: 1, count: 16 * 1024 * 1024 + 1).write(to: file)
        XCTAssertThrowsError(try begin()) { XCTAssertTrue($0.localizedDescription.contains("16 MiB")) }
        XCTAssertNil(try latest())
    }
}
