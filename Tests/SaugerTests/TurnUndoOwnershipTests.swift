import Foundation
import XCTest
@testable import SaugerCore

final class TurnUndoOwnershipTests: XCTestCase {
    private let fm = FileManager.default
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var root: URL { base.appendingPathComponent("project") }
    private var store: URL { base.appendingPathComponent("store") }
    private var file: URL { root.appendingPathComponent("sample.txt") }

    override func setUpWithError() throws {
        try fm.createDirectory(at:root,withIntermediateDirectories:true)
        try Data("original".utf8).write(to:file)
    }

    override func tearDownWithError() throws { try fm.removeItem(at:base) }

    private func begin(_ chat: String) throws -> TurnSnapshot {
        try TurnSnapshot.begin(root:root,conversation:chat,directory:store)
    }

    @discardableResult
    private func turn(_ chat: String, _ text: String, path: String = "sample.txt") throws -> String {
        let shot = try begin(chat)
        try Data(text.utf8).write(to:root.appendingPathComponent(path))
        try shot.finish()
        return shot.id
    }

    private func latest() throws -> TurnUndo {
        try XCTUnwrap(TurnUndo.latest(root:root,conversation:"A",directory:store))
    }

    private func range(_ ids: [String]) throws -> TurnUndo {
        try TurnUndo.range(root:root,conversation:"A",ids:ids,directory:store)
    }

    private func save(_ value: String) throws {
        var editor = EditorDocuments(root:root)
        try editor.open("sample.txt")
        editor.edit("sample.txt",text:value)
        _ = try editor.write()
    }

    func testEditorSaveDuringCaptureBlocksBothPreviewsWithoutFallingBack() throws {
        try turn("A","first")
        let shot = try begin("A")
        try save("user")
        try shot.finish()
        XCTAssertThrowsError(try TurnUndo.latest(root:root,conversation:"A",directory:store))
        XCTAssertThrowsError(try range([shot.id]))
        XCTAssertEqual(try Data(contentsOf:file),Data("user".utf8))
    }

    func testRecheckActivePeerAndEditorAtConfirmation() throws {
        let ids = try [turn("A","one"),turn("A","two")]
        let previews = try [latest(),range(ids)]
        let peer = try begin("B")
        XCTAssertThrowsError(try TurnUndo.latest(root:root,conversation:"A",directory:store))
        XCTAssertThrowsError(try range(ids))
        for preview in previews { XCTAssertThrowsError(try preview.apply()) }
        try peer.finish()
        XCTAssertEqual(try latest().snapshot.id,ids.last)
        try save("editor")
        for preview in previews {
            XCTAssertEqual(try preview.conflicts(),["sample.txt"])
            XCTAssertThrowsError(try preview.apply())
        }
        XCTAssertEqual(try Data(contentsOf:file),Data("editor".utf8))
    }

    func testOwnershipLossSurvivesPruningClearAndReopen() throws {
        let ids = try [turn("A","one"),turn("A","final")]
        let previews = try [latest(),range(ids)]
        let peerIDs = try [turn("B","other"),turn("B","final")]
        for preview in previews { XCTAssertThrowsError(try preview.apply()) }
        for n in 1...3 { try turn("B",String(n),path:"unrelated") }
        for id in peerIDs {
            XCTAssertNil(try TurnSnapshot.fileChange(root:root,conversation:"B",snapshotID:id,
                                                     path:"sample.txt",directory:store))
        }
        for preview in previews { XCTAssertThrowsError(try preview.apply()) }
        try TurnSnapshot.clear(conversation:"B",directory:store)
        let reopened = base.appendingPathComponent("reopened")
        try fm.copyItem(at:store,to:reopened)
        // Only A's durable archives remain. Diffs are still readable, but
        // neither a freshly loaded preview nor an old one may write files.
        XCTAssertEqual(try TurnSnapshot.fileChange(root:root,conversation:"A",snapshotID:ids[1],
                                                   path:"sample.txt",directory:reopened)?.after,Data("final".utf8))
        XCTAssertThrowsError(try TurnUndo.latest(root:root,conversation:"A",directory:reopened))
        XCTAssertThrowsError(try TurnUndo.range(root:root,conversation:"A",ids:ids,directory:reopened))
        for preview in previews { XCTAssertThrowsError(try preview.apply()) }
        XCTAssertEqual(try Data(contentsOf:file),Data("final".utf8))
    }

    func testOverlappingCaptureRemainsUnsafeEvenIfPeerHasNoDiff() throws {
        let a = try begin("A")
        try Data("changed".utf8).write(to:file)
        let b = try begin("B")
        XCTAssertTrue(try b.finish().isEmpty)
        try a.finish()
        XCTAssertThrowsError(try TurnUndo.latest(root:root,conversation:"A",directory:store))
        XCTAssertThrowsError(try range([a.id]))
        XCTAssertEqual(try Data(contentsOf:file),Data("changed".utf8))
    }

    func testEarlierConflictBlocksFullRangeButNotUnrelatedLatest() throws {
        let first = try turn("A","final")
        let last = try turn("A","separate",path:"notes.txt")
        let preview = try range([first,last])
        try turn("B","peer")
        try turn("B","final")
        try TurnSnapshot.clear(conversation:"B",directory:store)
        XCTAssertThrowsError(try preview.apply())
        XCTAssertThrowsError(try range([first,last]))
        XCTAssertEqual(try Data(contentsOf:root.appendingPathComponent("notes.txt")),Data("separate".utf8))
        try latest().apply()
        XCTAssertFalse(fm.fileExists(atPath:root.appendingPathComponent("notes.txt").path))
        XCTAssertThrowsError(try TurnUndo.latest(root:root,conversation:"A",directory:store))
        XCTAssertEqual(try Data(contentsOf:file),Data("final".utf8))
    }

    func testOldArchiveWithoutOwnershipEvidenceIsDiffOnly() throws {
        let id = try turn("A","result")
        let preview = try latest()
        let archive = try XCTUnwrap(fm.contentsOfDirectory(at:store.appendingPathComponent("TurnSnapshots"),
                                                          includingPropertiesForKeys:nil).first)
        var record = try XCTUnwrap(PropertyListSerialization.propertyList(from:Data(contentsOf:archive),
                                                                         format:nil) as? [String:Any])
        record.removeValue(forKey:"ownershipIntact")
        try PropertyListSerialization.data(fromPropertyList:record,format:.binary,options:0).write(to:archive)
        XCTAssertNotNil(try TurnSnapshot.fileChange(root:root,conversation:"A",snapshotID:id,
                                                    path:"sample.txt",directory:store))
        XCTAssertThrowsError(try TurnUndo.latest(root:root,conversation:"A",directory:store))
        XCTAssertThrowsError(try range([id]))
        XCTAssertThrowsError(try preview.apply())
        XCTAssertEqual(try Data(contentsOf:file),Data("result".utf8))
    }

    func testUnrelatedPeerPruningDoesNotBlockLegitimateSequentialUndo() throws {
        let first = try turn("A","one")
        let last = try turn("A","two")
        let preview = try latest()
        for n in 1...5 { try turn("B",String(n),path:"unrelated") }
        XCTAssertEqual(preview.rangeIDs,[last])
        try preview.apply()
        XCTAssertEqual(try latest().snapshot.id,first)
        try latest().apply()
        XCTAssertEqual(try Data(contentsOf:file),Data("original".utf8))
        XCTAssertEqual(try Data(contentsOf:root.appendingPathComponent("unrelated")),Data("5".utf8))
    }
}
