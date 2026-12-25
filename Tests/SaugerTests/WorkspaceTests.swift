import XCTest
@testable import SaugerCore

final class WorkspaceTests: XCTestCase {
    func testConflictAndLineEndings() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = try Workspace(dir)
        try "a\r\nb\r\na\r\n".write(to: w.url("first"),atomically:true,encoding:.utf8)
        XCTAssertThrowsError(try w.prepare("*** Begin Patch\n*** Update File: first\n@@\n-a\n+c\n*** End Patch"))
        let patch = "*** Begin Patch\n*** Update File: first\n@@\n-a\n+c\n*** End of File\n*** Add File: next\n+new\n*** End Patch"
        let prepared = try w.prepare(patch)
        try "user".write(to: w.url("next"),atomically:true,encoding:.utf8)
        XCTAssertThrowsError(try w.commit(prepared))
        XCTAssertEqual(try w.read("first"),"a\r\nb\r\na\r\n")
        XCTAssertEqual(try w.read("next"),"user")
        try w.commit([prepared[0]])
        XCTAssertEqual(try w.read("first"),"a\r\nb\r\nc\r\n")
    }

    func testPatch() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = try Workspace(dir)
        try w.commit(w.prepare("*** Begin Patch\n*** Add File: 源码/a.txt\n+one\n+two\n*** End Patch"))
        let move = try w.prepare("*** Begin Patch\n*** Update File: 源码/a.txt\n*** Move to: main.txt\n@@\n one\n-two\n+three\n*** End Patch")
        try w.commit(move)
        XCTAssertEqual(try w.read("main.txt"), "one\nthree\n")
        XCTAssertThrowsError(try w.read("源码/a.txt"))
        XCTAssertTrue(try w.search("three").contains("main.txt:2"))
        let remove = try w.prepare("*** Begin Patch\n*** Delete File: main.txt\n*** End Patch")
        try w.commit(w.prepare("*** Begin Patch\n*** Update File: main.txt\n@@\n-one\n+edited\n*** End Patch"))
        XCTAssertThrowsError(try w.commit(remove))
        for bad in ["../x", "a/../../x", ".git/config", "x/.env.local", ".ssh/key", "C:\\a"] {
            XCTAssertThrowsError(try w.url(bad))
        }
    }
}
