import XCTest
@testable import SaugerCore

final class EditorDocumentsTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at:root.appendingPathComponent("lib"),withIntermediateDirectories:true)
        try "original".write(to:root.appendingPathComponent("main.js"),atomically:true,encoding:.utf8)
        try "module".write(to:root.appendingPathComponent("lib/main.js"),atomically:true,encoding:.utf8)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at:root)
    }

    func testSwitchSaveAndDiscard() throws {
        var documents = EditorDocuments(root:root)
        try documents.open("main.js")
        documents.edit("main.js",text:"draft")
        try documents.open("lib/main.js")
        documents.edit("lib/main.js",text:"module draft")
        try documents.open("main.js")
        XCTAssertEqual(documents.tabs.count,2)
        XCTAssertEqual(documents.current?.text,"draft")
        XCTAssertThrowsError(try documents.close("main.js"))
        XCTAssertThrowsError(try documents.reload("main.js"))
        let saved = try documents.write("main.js")
        documents.acknowledge(saved)
        XCTAssertEqual(documents.dirty.map(\.path),["lib/main.js"])
        XCTAssertEqual(try Workspace(root).read("main.js"),"draft")
        XCTAssertEqual(try Workspace(root).read("lib/main.js"),"module")
        try documents.close("main.js")
        XCTAssertEqual(documents.selected,"lib/main.js")
        try documents.reload("lib/main.js",discard:true)
        XCTAssertEqual(documents.current?.text,"module")
        try documents.close("lib/main.js")
        XCTAssertNil(documents.selected)
    }

    func testBatchConflictAndLateEdits() throws {
        var documents = EditorDocuments(root:root)
        try documents.open("main.js")
        try documents.open("lib/main.js")
        documents.edit("main.js",text:"draft")
        documents.edit("lib/main.js",text:"second")
        try "outside".write(to:root.appendingPathComponent("lib/main.js"),atomically:true,encoding:.utf8)
        XCTAssertThrowsError(try documents.write())
        XCTAssertEqual(try Workspace(root).read("main.js"),"original")
        XCTAssertEqual(documents.dirty.count,2)
        try documents.reload("lib/main.js",discard:true)
        documents.edit("lib/main.js",text:"reviewed")
        let saved = try documents.write()
        documents.edit("lib/main.js",text:"last edit")
        documents.acknowledge(saved)
        XCTAssertEqual(documents.dirty.map(\.path),["lib/main.js"])
        XCTAssertEqual(documents.current?.text,"last edit")
        XCTAssertEqual(try Workspace(root).read("lib/main.js"),"reviewed")
        XCTAssertEqual(try Workspace(root).read("main.js"),"draft")
    }

    func testRejectInvalidFilesAndKeepOriginalAfterFailure() throws {
        var documents = EditorDocuments(root:root)
        for path in [".env","../main.js","lib/../main.js",".git/config",".sauger-packages.json"] {
            XCTAssertThrowsError(try documents.open(path))
        }
        try documents.open("main.js")
        documents.edit("main.js",text:"binary\0")
        XCTAssertThrowsError(try documents.write())
        documents.edit("main.js",text:String(repeating:"a",count:1_048_577))
        XCTAssertThrowsError(try documents.write())
        XCTAssertEqual(try Workspace(root).read("main.js"),"original")
        try FileManager.default.removeItem(at:root.appendingPathComponent("main.js"))
        documents.edit("main.js",text:"bytes")
        XCTAssertThrowsError(try documents.write())
        XCTAssertThrowsError(try documents.reload("main.js",discard:true))
        XCTAssertEqual(documents.current?.text,"bytes")
    }
}
