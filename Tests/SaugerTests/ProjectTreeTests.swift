import XCTest
@testable import SaugerCore

final class ProjectTreeTests: XCTestCase {
    private let fm = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try fm.removeItem(at: root)
    }

    func testNavigationSearchAndCreation() throws {
        let tree = try ProjectTreeModel(root: root)
        let path = try tree.create("README.md", in: ".", folder: false)
        let src = try tree.create("源码", in: ".", folder: true)
        let lib = try tree.create("Lib", in: src, folder: true)
        let file = try tree.create("App.swift", in: lib, folder: false)
        XCTAssertEqual(file, "源码/Lib/App.swift")
        XCTAssertEqual(try tree.listing(in:src,search:"").map(\.path), [lib])
        XCTAssertEqual(try tree.listing(in:src,search:"readme").map(\.path), [path])
        XCTAssertEqual(try Workspace(root).read(file), "")
        XCTAssertEqual(try tree.visible(expanded: [], search: "").map(\.path), [src, path])
        XCTAssertEqual(try tree.visible(expanded: [src], search: "").map(\.path), [src, lib, path])
        XCTAssertEqual(ProjectTreeModel.ancestors(of: file), [src, lib])
        let rows = try tree.visible(expanded: [src, lib], search: "")
        XCTAssertEqual(rows.map(\.depth), [0, 1, 2, 0])
        XCTAssertEqual(rows.map(\.folder), [true, true, false, false])
        XCTAssertEqual(try tree.visible(expanded: [], search: " lib/app. ").map(\.path), [file])
    }

    func testGuardsAndRefresh() throws {
        let tree = try ProjectTreeModel(root: root)
        let test = root.appendingPathComponent("test")
        try Data("keep".utf8).write(to: test)
        for name in [".git", ".ssh", ".env.local", "token.pem", Packages.lockName] {
            try Data().write(to: root.appendingPathComponent(name))
        }
        XCTAssertEqual(try tree.visible(expanded: [], search: "").map(\.path), ["test"])
        for bad in ["test", ".", "..", "x/y", "x\\y", "x\n2", ".aws", ".env", "id_rsa", Packages.lockName] {
            XCTAssertThrowsError(try tree.create(bad, in: ".", folder: false))
        }
        XCTAssertThrowsError(try tree.create("folder", in: "..", folder: true))
        XCTAssertEqual(try Data(contentsOf: test), Data("keep".utf8))
        try fm.removeItem(at: test)
        XCTAssertTrue(try tree.visible(expanded: [], search: "").isEmpty)
    }

    #if !os(Windows)
    func testDirectoryLinkNotFollowed() throws {
        let tree = try ProjectTreeModel(root: root)
        try fm.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root)
        XCTAssertTrue(try tree.visible(expanded: [], search: "link").isEmpty)
        XCTAssertThrowsError(try tree.create("new", in: "link", folder: false))
    }
    #endif
}
