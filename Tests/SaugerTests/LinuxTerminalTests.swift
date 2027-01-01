import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

final class LinuxTerminalTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("Linux-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    func testDispatchAndIncrementalDecoding() {
        XCTAssertEqual(LinuxTerminal.script(" linux "), "")
        XCTAssertEqual(LinuxTerminal.script("linux echo 'a|b' | cat"), "echo 'a|b' | cat")
        XCTAssertNil(LinuxTerminal.script("linuxkernel"))
        XCTAssertNil(LinuxTerminal.script("echo linux"))
        var tail = Data(), output = ""
        for byte in "测🙂试\r\nOK".utf8 {
            output += ProgramIO.decodeTerminal([byte][...], remainder: &tail, final: false)
        }
        XCTAssertEqual(output, "测🙂试\nOK")
        XCTAssertTrue(tail.isEmpty)
    }

    func testExplicitPolicyAndLightweightFallback() async throws {
        for shell in [Shell(root: root), Shell(root: root, workspaceMode: .botIsolated)] {
            do {
                _ = try await shell.start("linux id", cwd: root, allowLinux: shell.workspaceMode == .botIsolated)
                XCTFail("Linux should be denied")
            } catch { XCTAssertTrue(error.localizedDescription.contains("未授权")) }
            let lite = try await shell.start("echo lite", cwd: root)
            XCTAssertEqual(lite.output, "lite\n")
        }
    }

    #if SAUGER_ARM64
    func testModelToolsUseSameBackendAndConfineContainerToMain() async throws {
        for dir in ["git/objects", "main"] {
            try fm.createDirectory(at: root.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try "ref: refs/heads/main\n".write(to: root.appendingPathComponent("git/HEAD"), atomically: true, encoding: .utf8)
        let main = root.appendingPathComponent("main", isDirectory: true)
        try "gitdir: ../git\n".write(to: main.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        XCTAssertEqual(ProjectLayout.descriptor(for: root).layout, .containerGit)
        let shell = Shell(root: root)
        let tools = LocalTools(workspace: try Workspace(root), shell: shell, review: { _ in nil },
                              emit: { _ in }, fullAccess: { true })
        let command = "linux test ! -e git && test ! -e .git && read value && echo $value > approved && cat approved"
        let start = try await tools.run("exec_command", ["cmd": command, "tty": true, "yield_time_ms": 2000]) as? String
        let first = try XCTUnwrap(start)
        let id = try XCTUnwrap(Int(first.prefix(while: { $0 != "\n" }).dropFirst("session_id=".count)), first)
        var result = ""
        for i in 0..<20 {
            let chunk = try await tools.run("write_stdin", ["session_id": id, "chars": i == 0 ? "tool-ok\n" : "",
                                                            "yield_time_ms": 250]) as? String
            result += chunk ?? ""
            if chunk?.hasPrefix("exit_code=") == true { break }
        }
        XCTAssertTrue(result.contains("exit_code=0"), result)
        XCTAssertTrue(result.contains("tool-ok"), result)
        XCTAssertEqual(try Workspace(main).read("approved"), "tool-ok\n")
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("approved").path))
        await tools.finishTurn()
    }

    func testRestrictedToolsRequireWorkerCapabilityAndWriteGrant() async throws {
        let copy = try ParallelWorkspace(root: root)
        defer { copy.cleanup() }
        let shell = Shell(root: copy.root, workerCopy: copy)
        var tools = LocalTools(workspace: try Workspace(copy.root), shell: shell, review: { _ in nil },
                               emit: { _ in }, fullAccess: { true }, isolated: true)
        XCTAssertFalse(tools.linuxEnabled)
        XCTAssertTrue(tools.restrictedLinux)
        let result = try await tools.run("exec_command", ["cmd": "linux uname -m"]) as? String
        XCTAssertEqual(result, "exit_code=0\naarch64\n")
        do { _ = try await tools.run("exec_command", ["cmd": "linux apt-get install git"]); XCTFail() } catch {}
        tools.readOnly = true
        XCTAssertFalse(tools.restrictedLinux)
        do { _ = try await tools.run("exec_command", ["cmd": "linux uname -m"]); XCTFail() } catch {}
        await tools.finishTurn()
    }

    private func drain(_ first: ShellResult, _ shell: Shell, input: String = "") async throws -> String {
        var result = first, text = first.output, input = input
        let limit = ContinuousClock.now.advanced(by: .seconds(8))
        while let id = result.sessionID, ContinuousClock.now < limit {
            result = try await shell.poll(id, chars: input, wait: 100)
            input = ""
            text += result.output
            if result.waiting { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertEqual(result.exitCode, 0, text)
        return text
    }

    func testRealGuestProjectIsolationAndPersistence() async throws {
        let other = root.appendingPathComponent("other", isDirectory: true)
        let work = root.appendingPathComponent("work", isDirectory: true)
        for dir in [other, work] { try fm.createDirectory(at: dir, withIntermediateDirectories: false) }
        for name in ["visible", ".env", "key.pem", ".git", ".netrc"] {
            try name.write(to: work.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try fm.createSymbolicLink(at: work.appendingPathComponent("outside"), withDestinationURL: other)
        try fm.linkItem(at: work.appendingPathComponent(".env"), to: work.appendingPathComponent("alias"))
        let a = Shell(root: work), b = Shell(root: other), user = Shell(root: work, userTerminal: true)
        let first = try await a.start("""
            linux set -e; uname -m; tty; cat /etc/debian_version; pwd; cat visible
            for f in .env key.pem .git .netrc outside alias; do if test -e "$f"; then exit 2; fi; done
            echo edited > result; echo persists > /root/dependency; mkdir nested; echo nested > nested/file
            """, cwd: work, wait: 1000)
        let output = try await drain(first, a)
        let arch = "aarch64"
        let release = "13.8"
        XCTAssertTrue(output.contains("\(arch)\n/dev/pts/"), output)
        XCTAssertTrue(output.contains("\(release)\n/workspace\nvisible"), output)
        XCTAssertEqual(try String(contentsOf: work.appendingPathComponent("result"), encoding: .utf8), "edited\n")
        try "native".write(to: work.appendingPathComponent("nested/file"), atomically: true, encoding: .utf8)
        let back = try await user.start("linux cat /root/dependency; cat file", cwd: work.appendingPathComponent("nested"))
        let backText = try await drain(back, user)
        XCTAssertEqual(backText, "persists\r\nnative")
        let separate = try await b.start("linux test ! -f /root/dependency && test ! -f result", cwd: other)
        _ = try await drain(separate, b)
    }

    func testExclusiveTakeoverSeparatePTYAndRelease() async throws {
        let model = Shell(root: root), user = Shell(root: root, userTerminal: true)
        let intruder = Shell(root: root)
        let first = try await model.start("linux read x; echo first-$x; read y; echo last-$y", cwd: root, wait: 1000)
        let id = try XCTUnwrap(first.sessionID)
        XCTAssertTrue(first.waiting)
        let second = try await user.start("linux read x; echo other-$x", cwd: root, wait: 1000)
        let secondID = try XCTUnwrap(second.sessionID)
        try await user.releaseLinux(secondID)
        let sessions = await user.linuxSessions()
        XCTAssertEqual(Set(sessions.map(\.id)), [id, secondID])
        do { try await intruder.takeLinux(id); XCTFail() } catch {}
        try await user.takeLinux(id)
        do { _ = try await model.poll(id, chars: "denied\n", wait: 0); XCTFail() } catch {}
        let reply = try await user.poll(id, chars: "answer\n", wait: 1000)
        var output = reply.output
        for _ in 0..<30 where !output.contains("first-answer") {
            output += try await user.poll(id, chars: "", wait: 100).output
        }
        XCTAssertTrue(output.contains("first-answer"), output)
        try await user.releaseLinux(id)
        let resumed = try await model.poll(id, chars: "model\n", wait: 1000)
        let final = try await drain(resumed, model)
        XCTAssertEqual(final, "last-model\n")
        try await user.takeLinux(secondID)
        let other = try await drain(second, user, input: "two\n")
        XCTAssertEqual(other, "two\r\nother-two\r\n")
    }

    func testWindowAndDirectInput() async throws {
        let user = Shell(root: root, userTerminal: true)
        let model = Shell(root: root)
        let first = try await user.start("linux read x; echo $TERM; stty size; echo $x", cwd: root)
        let id = try XCTUnwrap(first.sessionID)
        do { try await model.resizeLinux(id, columns: 10, rows: 10); XCTFail() } catch {}
        try await user.resizeLinux(id, columns: 103, rows: 31)
        try await user.writeLinux(id, chars: "xy")
        try await user.writeLinux(id, chars: "\r")
        let output = try await drain(first, user)
        XCTAssertTrue(output.contains("xterm-256color\r\n31 103\r\nxy\r\n"), output)
    }

    func testEOFInterruptAndDirectoryRevocation() async throws {
        let folder = root.appendingPathComponent("work", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let shell = Shell(root: folder)
        let cat = try await shell.start("linux cat", cwd: folder)
        let text = try await drain(cat, shell, input: "readable\n\u{4}")
        XCTAssertEqual(text, "readable\n")
        let long = try await shell.start("linux sleep 30", cwd: folder, wait: 100)
        let id = try XCTUnwrap(long.sessionID)
        let interrupt = try await shell.poll(id, chars: "\u{3}", wait: 2000)
        XCTAssertEqual(interrupt.exitCode, 130, interrupt.text)
        let waiting = try await shell.start("linux cat", cwd: folder)
        let active = try XCTUnwrap(waiting.sessionID)
        try fm.moveItem(at: folder, to: root.appendingPathComponent("old"))
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        do { _ = try await shell.poll(active, chars: "no\n", wait: 0); XCTFail() } catch {}
        do { _ = try await shell.start("linux echo bad > bad", cwd: folder); XCTFail() } catch {}
        XCTAssertFalse(fm.fileExists(atPath: folder.appendingPathComponent("bad").path))
        await shell.stopAll()
    }

    func testRestrictedBotAndWorkerHaveOnlyFixedNonInteractiveCommands() async throws {
        let botRoot = try BotFiles(botID: UUID().uuidString, directory: root).root
        let bot = Shell(root: botRoot, workspaceMode: .botIsolated)
        let project = root.appendingPathComponent("main", isDirectory: true)
        try fm.createDirectory(at: project, withIntermediateDirectories: false)
        let copy = try ParallelWorkspace(root: project)
        defer { copy.cleanup() }
        let worker = Shell(root: copy.root, workerCopy: copy)
        let forged = Shell(root: project, workerCopy: copy)
        XCTAssertFalse(forged.restrictedLinuxAvailable)
        let plain = Shell(root: copy.root)
        XCTAssertFalse(plain.restrictedLinuxAvailable)
        let main = Shell(root: project)
        let first = try await main.start("linux read x; echo $x", cwd: project)
        let id = try XCTUnwrap(first.sessionID)
        let initial = try fm.contentsOfDirectory(atPath: fm.temporaryDirectory.path)
            .filter { $0.hasPrefix("SaugerLinuxTask-") }.sorted()
        for (shell, path) in [(bot, botRoot), (worker, copy.root)] {
            XCTAssertTrue(shell.restrictedLinuxAvailable)
            let source = path.appendingPathComponent("sample")
            try "echo ok\n".write(to: source, atomically: true, encoding: .utf8)
            try fm.createSymbolicLink(at: path.appendingPathComponent("link"), withDestinationURL: source)
            let check = try await shell.start("linux check sample", cwd: path, allowLinux: false, restrictedLinux: true)
            XCTAssertEqual(check.exitCode, 0, check.text)
            XCTAssertNil(check.sessionID)
            let version = try await shell.start("linux uname -m", cwd: path, allowLinux: false, restrictedLinux: true)
            XCTAssertEqual(version.output, "aarch64\n")
            let sum = try await shell.start("linux sha256sum sample", cwd: path, allowLinux: false, restrictedLinux: true)
            XCTAssertEqual(sum.output, "4726de74e6ad02ddb5decee701960c06c6fd91a871f95238350941eed7dbb22a  /workspace/input\n")
            let exists = try await shell.start("linux test -s sample", cwd: path, allowLinux: false, restrictedLinux: true)
            XCTAssertEqual(exists.exitCode, 0)
            try "if then\n".write(to: source, atomically: true, encoding: .utf8)
            let invalid = try await shell.start("linux check sample", cwd: path, allowLinux: false, restrictedLinux: true)
            XCTAssertEqual(invalid.exitCode, 2, invalid.output)
            XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "if then\n")
            try fm.linkItem(at: source, to: path.appendingPathComponent("hard"))
            for cmd in ["linux", "linux id", "linux cat sample", "linux check ../sample", "linux test -s link",
                        "linux wc -l hard", "linux check .env", "linux check sample; id", "linux check sample | cat",
                        "linux test -s $(id)", "linux sha256sum /root/file", "linux check --help"] {
                do { _ = try await shell.start(cmd, cwd: path, restrictedLinux: true); XCTFail(cmd) } catch {}
            }
            do { _ = try await shell.start("linux id", cwd: path); XCTFail() } catch {}
            do { try await shell.takeLinux(id); XCTFail() } catch {}
            do { _ = try await shell.poll(id, chars: "bad\n", wait: 0); XCTFail() } catch {}
            await shell.stopAll()
        }
        try "private\n".write(to: botRoot.appendingPathComponent("MEMORY.md"), atomically: true, encoding: .utf8)
        do { _ = try await bot.start("linux wc -l MEMORY.md", cwd: botRoot, restrictedLinux: true); XCTFail() } catch {}
        let remaining = try fm.contentsOfDirectory(atPath: fm.temporaryDirectory.path)
            .filter { $0.hasPrefix("SaugerLinuxTask-") }.sorted()
        XCTAssertEqual(initial, remaining)
        let output = try await drain(first, main, input: "still-owned\n")
        XCTAssertEqual(output, "still-owned\n")
    }

    func testLoopbackServerAndStop() async throws {
        let shell = Shell(root: root)
        try "guest-http".write(to: root.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        // A standalone AArch64 test binary keeps this test offline on Debian slim.
        let resources = try XCTUnwrap(ProcessInfo.processInfo.environment["SAUGER_ARM64_TEST_ROOT"])
        try fm.copyItem(at: URL(fileURLWithPath: resources).appendingPathComponent("arm64-probe"),
                        to: root.appendingPathComponent("probe"))
        let server = try await shell.start("linux exec ./probe http", cwd: root, wait: 200)
        let id = try XCTUnwrap(server.sessionID, server.text)
        var urls = await Shell.linuxServiceURLs(root: root)
        for _ in 0..<20 where urls.isEmpty {
            try await Task.sleep(for: .milliseconds(100))
            urls = await Shell.linuxServiceURLs(root: root)
        }
        let url = try XCTUnwrap(urls.first)
        XCTAssertEqual(url.host, "127.0.0.1")
        let other = root.appendingPathComponent("other")
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        let hidden = await Shell.linuxServiceURLs(root: other)
        XCTAssertTrue(hidden.isEmpty)
        let (data, _) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 5))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "guest-http")
        await shell.stopAll()
        let stopped = await Shell.linuxServiceURLs(root: root)
        XCTAssertTrue(stopped.isEmpty)
        do { _ = try await shell.poll(id, chars: "", wait: 0); XCTFail() } catch {}
    }
    #endif
}
