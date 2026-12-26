import Foundation
import XCTest
@testable import SaugerCore

final class ParallelWorkspaceTests: XCTestCase {
    private let project = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let fm = FileManager.default

    override func setUpWithError() throws {
        try fm.createDirectory(at:project,withIntermediateDirectories:false)
        try put("a.swift","start\n")
    }
    override func tearDownWithError() throws { try fm.removeItem(at:project) }

    private func put(_ path: String, _ text: String) throws {
        let url = project.appendingPathComponent(path)
        try fm.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        try Data(text.utf8).write(to:url)
    }

    func testPatchAndShellStayPrivateUntilMerge() async throws {
        let copy = try ParallelWorkspace(root:project)
        defer { copy.cleanup() }
        let ws = try Workspace(copy.root)
        let updates = try ws.prepare("""
        *** Begin Patch
        *** Update File: a.swift
        @@
        -start
        +done
        *** Add File: 新增/test.txt
        +42
        *** End Patch
        """)
        try ws.commit(updates)
        let shell = Shell(root:copy.root)
        let command = try await shell.start("cat 新增/test.txt && cat a.swift",cwd:copy.root,wait:5000)
        XCTAssertEqual(command.exitCode,0,command.text)
        XCTAssertEqual(command.output,"42\ndone\n")
        await shell.stopAll()
        let plan = try copy.preview()
        XCTAssertEqual(plan.paths,["a.swift","新增/test.txt"])
        XCTAssertTrue(plan.summary.contains("-start\n+done"))
        let main = try Workspace(project)
        XCTAssertEqual(try main.read("a.swift"),"start\n")
        XCTAssertThrowsError(try main.read("新增/test.txt"))
        try copy.merge(plan)
        XCTAssertEqual(try main.read("a.swift"),"done\n")
        XCTAssertEqual(try main.read("新增/test.txt"),"42\n")
        copy.cleanup()
        XCTAssertFalse(fm.fileExists(atPath:copy.root.path))
    }

    func testSameBaselineSeparateEditsAndConflict() throws {
        let left = try ParallelWorkspace(root:project)
        let right = try ParallelWorkspace(root:project)
        let conflict = try ParallelWorkspace(root:project)
        XCTAssertNotEqual(left.root,right.root)
        try Data("new".utf8).write(to:left.root.appendingPathComponent("a.swift"))
        try Data("new".utf8).write(to:right.root.appendingPathComponent("b.swift"))
        try Data("stale".utf8).write(to:conflict.root.appendingPathComponent("a.swift"))
        try Data("unused".utf8).write(to:conflict.root.appendingPathComponent("00.txt"))
        let first = try left.preview(), second = try right.preview(), stale = try conflict.preview()
        XCTAssertThrowsError(try left.merge(second))
        try left.merge(first)
        try right.merge(second)
        XCTAssertThrowsError(try conflict.merge(stale))
        let main = try Workspace(project)
        XCTAssertEqual(try main.read("a.swift"),"new")
        XCTAssertEqual(try main.read("b.swift"),"new")
        XCTAssertThrowsError(try main.read("00.txt"))
    }

    func testExcludedFilesAndStaleDeletes() throws {
        for key in [".git/config",".env.local","secrets.json","build/output","node_modules/lib.js","key.p8",".ssh/config"] {
            try put(key,"private")
        }
        try put("another.txt","-----BEGIN RSA PRIVATE KEY-----")
        try Data([0,255]).write(to:project.appendingPathComponent("binary"))
        try put("b.swift","é")
        let copy = try ParallelWorkspace(root:project)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath:copy.root.path).sorted(),["a.swift","b.swift"])
        XCTAssertTrue(try copy.preview().isEmpty)
        try fm.removeItem(at:copy.root.appendingPathComponent("b.swift"))
        let plan = try copy.preview()
        try put("b.swift","e\u{0301}")
        XCTAssertThrowsError(try copy.merge(plan))
        try put("b.swift","é")
        try copy.merge(plan)
        XCTAssertFalse(fm.fileExists(atPath:project.appendingPathComponent("b.swift").path))
        try Data([255,0]).write(to:copy.root.appendingPathComponent("a.swift"))
        XCTAssertThrowsError(try copy.preview())
    }

    func testConcurrentMergesAreSerialized() async throws {
        let count = try await withThrowingTaskGroup(of:Bool.self,returning:Int.self) { group in
            let dirs = try (0..<4).map { _ in try ParallelWorkspace(root:project) }
            for (index,dir) in dirs.enumerated() {
                group.addTask {
                    try Data(String(index).utf8).write(to:dir.root.appendingPathComponent("a.swift"))
                    let plan = try dir.preview()
                    do { try dir.merge(plan); return true }
                    catch { XCTAssertTrue(error.localizedDescription.contains("冲突")); return false }
                }
            }
            var successes = 0
            for try await success in group where success { successes += 1 }
            return successes
        }
        XCTAssertEqual(count,1)
    }

    func testPrivateEditsAfterReviewCannotReplaceApprovedContent() throws {
        let copy = try ParallelWorkspace(root:project)
        let file = copy.root.appendingPathComponent("new.txt")
        try Data("reviewed".utf8).write(to:file)
        let plan = try copy.preview()
        try Data("different".utf8).write(to:file)
        try copy.merge(plan)
        XCTAssertEqual(try Workspace(project).read("new.txt"),"reviewed")
        XCTAssertThrowsError(try copy.merge(plan))
        try Data(repeating:65,count:131072).write(to:file)
        XCTAssertThrowsError(try copy.preview())
    }

    #if canImport(Darwin)
    func testRejectLinkedInputsAndReplacements() throws {
        let link = project.appendingPathComponent("linked")
        let target = project.appendingPathComponent("a.swift")
        try fm.createSymbolicLink(at:link,withDestinationURL:target)
        let copy = try ParallelWorkspace(root:project)
        XCTAssertFalse(fm.fileExists(atPath:copy.root.appendingPathComponent("linked").path))
        try Data("edit".utf8).write(to:copy.root.appendingPathComponent("a.swift"))
        let plan = try copy.preview()
        try fm.linkItem(at:target,to:project.appendingPathComponent("hardlink"))
        XCTAssertThrowsError(try copy.merge(plan))
        XCTAssertEqual(try Workspace(project).read("a.swift"),"start\n")
    }
    #endif
}
