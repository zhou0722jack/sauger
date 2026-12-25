import XCTest
@testable import SaugerCore

final class ShellTests: XCTestCase {
    func testStop() async throws {
        let shell = Shell()
        let result = try await shell.start("read -r x",cwd:FileManager.default.temporaryDirectory,wait:100)
        let id = try XCTUnwrap(result.sessionID)
        await shell.stopAll()
        do {
            _ = try await shell.poll(id,chars:"",wait:50)
            XCTFail("Session still available after cancellation")
        } catch { XCTAssertTrue(error.localizedDescription.contains("会话")) }
    }

    func testShell() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("sauger test \(UUID())")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let shell = Shell()
        let command = "git init -q && echo first > test.txt && git add test.txt && git -c user.name=Tester -c user.email=test@example.invalid commit -qm first && echo next >> test.txt && git diff --stat | cat"
        let git = try await shell.start(command, cwd: temp, wait: 12000)
        XCTAssertEqual(git.exitCode, 0, git.text)
        XCTAssertTrue(git.output.contains("test.txt"), git.text)
        let prompt = try await shell.start("read -r a; echo answer=$a; exit 17", cwd: temp, wait: 100)
        let result = try await shell.poll(XCTUnwrap(prompt.sessionID), chars: "yes\n", wait: 3000)
        XCTAssertEqual(result.exitCode, 17, result.text)
        XCTAssertTrue(result.output.contains("answer=yes"))
        await shell.stopAll()
    }
}
