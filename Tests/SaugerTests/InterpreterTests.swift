import XCTest
@testable import SaugerCore

final class InterpreterTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at:root) }

    func testPipelineAndRedirection() async throws {
        let shell = Shell()
        let command = #"mkdir -p '源码 A' && cd "源码 A" && printf 'z\na\na\n' > data && echo b >> data && cat < data | sort | uniq | head -n 2 && pwd"#
        let r = try await shell.start(command,cwd:root)
        XCTAssertEqual(r.exitCode,0,r.text)
        XCTAssertEqual(r.output,"a\nb\n/源码 A\n")
        let f = try await shell.start("grep -rn a . | wc -l",cwd:root)
        XCTAssertEqual(f.output,"2\n",f.text)
        let g = try await shell.start("false && echo no || echo yes; true || echo no; exit 17",cwd:root)
        XCTAssertEqual(g.output,"yes\n")
        XCTAssertEqual(g.exitCode,17)
        let r2 = try await shell.start("cd '源码 A'; cp data x && mv x y && rm y && wc -l data",cwd:root)
        XCTAssertEqual(r2.output,"4\n")
    }

    func testInteractiveIsolation() async throws {
        let shell = Shell()
        let a = try await shell.start(#"echo -n ask; read -r value; echo "$value"; exit 17"#,cwd:root,tty:true)
        XCTAssertEqual(a.output,"ask")
        let b = try await shell.start("read value && echo $value",cwd:root)
        let one = try XCTUnwrap(a.sessionID), two = try XCTUnwrap(b.sessionID)
        let partial = try await shell.poll(one,chars:"hi;",wait:50)
        XCTAssertEqual(partial.sessionID,one)
        let answer = try await shell.poll(one,chars:" touch injected\n",wait:1000)
        XCTAssertEqual(answer.output,"hi; touch injected\n")
        XCTAssertEqual(answer.exitCode,17)
        XCTAssertFalse(FileManager.default.fileExists(atPath:root.appendingPathComponent("injected").path))
        let other = try await shell.poll(two,chars:"中文\r\n",wait:1000)
        XCTAssertEqual(other.output,"中文\n")
        let long = try await shell.start("sleep 1; echo late",cwd:root,wait:5)
        let stopped = try await shell.poll(XCTUnwrap(long.sessionID),chars:"\u{3}",wait:100)
        XCTAssertEqual(stopped.exitCode,130)
        await shell.stopAll()
    }

    func testUnsupportedAndUnsafe() async throws {
        let shell = Shell()
        for cmd in ["cat ../x","cat .git/config","echo hello > .env","rm -rf .","echo $(foo)","x |","echo 'x","echo hi > ../outside","bash --unsupported","python --version","echo hello &"] {
            let r = try await shell.start(cmd,cwd:root)
            XCTAssertNotEqual(r.exitCode,0,cmd)
            XCTAssertFalse(r.output.isEmpty,cmd)
        }
        let unknown = try await shell.start("nonexistent",cwd:root)
        XCTAssertEqual(unknown.exitCode,127)
        let r = try await shell.start("touch file; echo done > file; cat file",cwd:root)
        XCTAssertEqual(r.output,"done\n")
        let wait = try await shell.start("read value",cwd:root)
        await shell.stopAll()
        do { _ = try await shell.poll(XCTUnwrap(wait.sessionID),chars:"",wait:1); XCTFail("Stopped session must stay closed") }
        catch { XCTAssertTrue(error.localizedDescription.contains("会话")) }
    }
}
