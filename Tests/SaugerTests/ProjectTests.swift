import XCTest
@testable import SaugerCore

final class ProjectTests: XCTestCase {
    func testDocumentProjects() async throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try ProjectStore(documents:documents)
        defer { try? FileManager.default.removeItem(at:documents) }
        let first = try await store.create("我的 Project",bash:Shell.defaultPath)
        XCTAssertTrue(first.report.contains("git init"),first.report)
        let fallback = try await store.create("offline",bash:"/missing/sauger/bash")
        XCTAssertTrue(fallback.report.contains("本机文件操作"),fallback.report)
        for project in [first,fallback] {
            let git = Shell()
            let output = try await git.start("git symbolic-ref --short HEAD && git status --short && git add README.md && git -c user.name=test -c user.email=test@example.invalid commit -qm test && git fsck --no-progress",
                                             cwd:project.url,wait:10000)
            XCTAssertEqual(output.exitCode,0,output.text)
            XCTAssertTrue(output.output.contains("main"))
            XCTAssertTrue(output.output.contains("?? README.md"))
            await git.stopAll()
        }
        for bad in ["", " .. ", ".git", "a/b", "abc\\def", "OFFLINE", "offline", "a:b", "a\nb"] {
            do { _ = try await store.create(bad,bash:Shell.defaultPath); XCTFail("Invalid name accepted") }
            catch { XCTAssertTrue(error is Failure) }
        }
        XCTAssertEqual(try store.projects().filter(\.isRepository).count,2)
        let reopened = try ProjectStore(documents:documents)
        XCTAssertEqual(try reopened.open("offline").path,fallback.url.path)
        try FileManager.default.createDirectory(at:store.root.appendingPathComponent("Imported"),withIntermediateDirectories:false)
        XCTAssertEqual(try reopened.projects().filter { !$0.isRepository }.count,1)
        XCTAssertThrowsError(try reopened.open("../outside"))
        try FileManager.default.removeItem(at:fallback.url)
        XCTAssertThrowsError(try reopened.open("offline"))
    }
}
