import XCTest
@testable import SaugerCore

final class TurnUndoTests: XCTestCase {
    private let fm = FileManager.default
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var root: URL { base.appendingPathComponent("项目") }

    override func setUpWithError() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: base) }

    private func file(_ path: String) -> URL { root.appendingPathComponent(path) }
    private func write(_ path: String, _ value: String) throws {
        try Data(value.utf8).write(to: file(path))
    }
    private func check(_ path: String, _ value: String) throws {
        XCTAssertEqual(try Data(contentsOf: file(path)), Data(value.utf8))
    }
    private func start() throws -> TurnSnapshot {
        try TurnSnapshot.begin(root: root, conversation: "chat", directory: base)
    }
    private func latest() throws -> TurnUndo? {
        try TurnUndo.latest(root: root, conversation: "chat", directory: base)
    }

    func testRoundTripRestoresExactBytesAndConsumesSnapshot() throws {
        try write("edited", "before\r\n")
        try fm.createDirectory(at: file("src"), withIntermediateDirectories: false)
        let bytes = Data([0, 255, 3, 13])
        try bytes.write(to: file("src/deleted"))
        #if canImport(Darwin)
        try fm.setAttributes([.posixPermissions: 0o751], ofItemAtPath: file("src/deleted").path)
        #endif
        try start().finish()
        XCTAssertNil(try latest())
        let turn = try start()
        try write("edited", "after")
        try write("new", "")
        try fm.removeItem(at: file("src"))
        try write(".env", "ignored")
        try turn.finish()
        let plan = try XCTUnwrap(latest())
        XCTAssertEqual(plan.snapshot.changes.count, 3)
        XCTAssertTrue(try plan.conflicts().isEmpty)
        try write("unrelated", "keep")
        try plan.apply()
        XCTAssertEqual(try Data(contentsOf: file("src/deleted")), bytes)
        #if canImport(Darwin)
        let mode = try fm.attributesOfItem(atPath: file("src/deleted").path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o751)
        #endif
        try check("edited", "before\r\n")
        try check("unrelated", "keep")
        try check(".env", "ignored")
        XCTAssertFalse(fm.fileExists(atPath: file("new").path))
        XCTAssertNil(try latest())
        XCTAssertThrowsError(try plan.apply())
    }

    func testRefusesChangedAndRecreatedFilesWithoutPartialUndo() throws {
        try write("deleted", "original")
        let turn = try start()
        try write("a", "ai")
        try write("b", "\u{e9}")
        try fm.removeItem(at: file("deleted"))
        try turn.finish()
        let plan = try XCTUnwrap(latest())
        try write("b", "e\u{301}")
        try write("deleted", "user")
        XCTAssertEqual(try plan.conflicts(), Set(["b", "deleted"]))
        XCTAssertThrowsError(try plan.apply())
        try check("b", "e\u{301}")
        try check("a", "ai")
        try check("deleted", "user")
        XCTAssertEqual(try latest()?.snapshot.id, turn.id)
    }

    func testStalePreviewNeverRestoresAnOlderTurn() throws {
        let first = try start()
        try write("a", "one")
        try first.finish()
        let stale = try XCTUnwrap(latest())
        let second = try start()
        try write("b", "two")
        try second.finish()
        XCTAssertThrowsError(try stale.apply())
        try check("a", "one")
        try XCTUnwrap(latest()).apply()
        XCTAssertEqual(try latest()?.snapshot.id, first.id)
    }

    func testRollbackWhenParentOfDeletedFileIsNowAFile() throws {
        try fm.createDirectory(at: file("z"), withIntermediateDirectories: false)
        try write("z/deleted", "original")
        try write("a", "before")
        let turn = try start()
        try write("a", "after")
        try fm.removeItem(at: file("z"))
        try turn.finish()
        try write("z", "outside the turn")
        let plan = try XCTUnwrap(latest())
        XCTAssertThrowsError(try plan.apply())
        try check("a", "after")
        try check("z", "outside the turn")
        XCTAssertEqual(try latest()?.snapshot.id, turn.id)
    }

    #if canImport(Darwin)
    func testNoSymlinkReplacementOrPermissionLoss() throws {
        let turn = try start()
        try write("file", "content")
        try turn.finish()
        let plan = try XCTUnwrap(latest())
        try fm.setAttributes([.posixPermissions: 0o751], ofItemAtPath: file("file").path)
        XCTAssertThrowsError(try plan.apply())
        let dest = base.appendingPathComponent("outside")
        try fm.moveItem(at: file("file"), to: dest)
        try fm.createSymbolicLink(at: file("file"), withDestinationURL: dest)
        XCTAssertThrowsError(try plan.apply())
        XCTAssertTrue(fm.fileExists(atPath: dest.path))
    }
    #endif
}
