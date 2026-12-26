import Foundation
import XCTest
@testable import SaugerCore

final class BotDocumentsTests: XCTestCase {
    private let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let id = UUID().uuidString
    private var botRoot: URL { support.appendingPathComponent("BotDocuments").appendingPathComponent(id) }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath:support.path) {
            try FileManager.default.removeItem(at:support)
        }
    }

    private func open() throws -> BotDocuments { try BotDocuments(botID:id,directory:support) }

    func testBotIsolationAndPairPersistence() throws {
        let docs = try open()
        let other = try BotDocuments(botID:UUID().uuidString,directory:support)
        let empty = try docs.read()
        XCTAssertTrue(try docs.history().isEmpty)
        XCTAssertEqual(try docs.guidance(),"")
        let updated = try docs.save(soul:"# 助理\n",memory:"first\r\nsecond",replacing:empty)
        let reopened = try open()
        XCTAssertEqual(try reopened.read(),updated)
        XCTAssertTrue(try reopened.guidance().contains("# 助理"))
        XCTAssertTrue(try reopened.guidance().contains("first\r\nsecond"))
        XCTAssertEqual(try other.guidance(),"")
        let history = try reopened.history()
        XCTAssertEqual(history.count,1)
        XCTAssertEqual(history[0].content,empty)
        XCTAssertThrowsError(try other.restore(history[0],replacing:other.read()))
        try docs.erase()
        XCTAssertFalse(FileManager.default.fileExists(atPath:botRoot.path))
        XCTAssertThrowsError(try reopened.read())
        XCTAssertEqual(try other.guidance(),"")
    }

    func testUndoRedoAndStaleApproval() throws {
        let docs = try open()
        let initial = try docs.read()
        let first = try docs.save(soul:"A",memory:"旧",replacing:initial)
        try docs.save(soul:"A",memory:"旧",replacing:first)
        XCTAssertEqual(try docs.history().count,1)
        let next = try open().save(soul:"B",memory:"新",replacing:first)
        XCTAssertThrowsError(try docs.save(soul:"C",memory:"另一份",replacing:first))
        let previous = try XCTUnwrap(docs.history().first)
        XCTAssertEqual(previous.id,first.versionID)
        let restored = try docs.restore(previous,replacing:next)
        XCTAssertEqual(restored.soul,"A")
        XCTAssertEqual(restored.memory,"旧")
        // The text matches a previous approval but the revision has changed.
        XCTAssertThrowsError(try docs.save(soul:"stale",memory:"",replacing:first))
        let redo = try XCTUnwrap(docs.history().first)
        XCTAssertEqual(redo.content,next)
        try docs.restore(redo,replacing:restored)
        XCTAssertEqual(try docs.read().memory,"新")
    }

    func testBoundedHistoryAndInputValidation() throws {
        for invalid in ["../evil", "a/b", ".", "", id + "/", "SOUL.md"] {
            XCTAssertThrowsError(try BotDocuments(botID:invalid,directory:support))
        }
        let docs = try open()
        var latest = try docs.read()
        XCTAssertThrowsError(try docs.save(soul:"\0",memory:"",replacing:latest))
        XCTAssertThrowsError(try docs.save(soul:"",memory:String(repeating:"汉",count:3000),replacing:latest))
        XCTAssertEqual(try docs.read(),latest)
        for index in 1...(BotDocuments.historyLimit + 3) {
            latest = try docs.save(soul:"\(index)",memory:"\(index)",replacing:latest)
        }
        let list = try docs.history()
        XCTAssertEqual(list.count,BotDocuments.historyLimit)
        XCTAssertEqual(list.last?.content.memory,"3")
        XCTAssertTrue(list.allSatisfy { $0.content.soul == $0.content.memory })
    }

    func testInterruptedStagingAndBadCurrentFile() throws {
        let docs = try open()
        let before = try docs.save(soul:"first",memory:"safe",replacing:docs.read())
        let fm = FileManager.default
        let staged = botRoot.appendingPathComponent(".draft-unused")
        try fm.createDirectory(at:staged,withIntermediateDirectories:false)
        try Data("partial".utf8).write(to:staged.appendingPathComponent("SOUL.md"))
        XCTAssertEqual(try docs.read(),before)
        let current = try XCTUnwrap(fm.contentsOfDirectory(atPath:botRoot.path).sorted().last)
        let file = botRoot.appendingPathComponent(current).appendingPathComponent("MEMORY.md")
        try Data([255]).write(to:file)
        XCTAssertThrowsError(try docs.read())
        XCTAssertThrowsError(try docs.save(soul:"replaced",memory:"bad",replacing:before))
        XCTAssertEqual(try Data(contentsOf:file),Data([255]))
    }

    #if canImport(Darwin)
    func testRejectLinksAndPreserveOutsideFile() throws {
        let docs = try open()
        let initial = try docs.read()
        let fm = FileManager.default
        let version = try XCTUnwrap(fm.contentsOfDirectory(atPath:botRoot.path).first)
        let soul = botRoot.appendingPathComponent(version).appendingPathComponent("SOUL.md")
        let outside = support.appendingPathComponent("outside")
        try Data("external".utf8).write(to:outside)
        try fm.removeItem(at:soul)
        try fm.createSymbolicLink(at:soul,withDestinationURL:outside)
        XCTAssertThrowsError(try docs.read())
        XCTAssertThrowsError(try docs.save(soul:"invalid",memory:"",replacing:initial))
        try fm.removeItem(at:soul)
        try fm.linkItem(at:outside,to:soul)
        XCTAssertThrowsError(try docs.guidance())
        let extraID = UUID().uuidString
        let alias = botRoot.deletingLastPathComponent().appendingPathComponent(extraID)
        try fm.createSymbolicLink(at:alias,withDestinationURL:support)
        XCTAssertThrowsError(try BotDocuments(botID:extraID,directory:support))
        XCTAssertEqual(try Data(contentsOf:outside),Data("external".utf8))
    }
    #endif
}
