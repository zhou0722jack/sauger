import Foundation
import XCTest
@testable import SaugerCore

final class ModelCommandTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func model(_ root: URL) throws -> LocalTools {
        LocalTools(workspace: try Workspace(root), shell: Shell(root: root), review: { _ in nil },
                   emit: { _ in }, fullAccess: { true })
    }

    private func execute(_ text: String, _ tools: LocalTools, cwd: String = ".") async throws -> String {
        var reply = try await tools.run("exec_command", ["cmd": text, "workdir": cwd, "yield_time_ms": 2000]) as? String
        var output = ""
        for _ in 0..<20 {
            let fields = try XCTUnwrap(reply).split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let header = String(try XCTUnwrap(fields.first))
            output += String(fields.last ?? "")
            if header.hasPrefix("exit_code=") {
                XCTAssertEqual(header, "exit_code=0", output)
                return output
            }
            let id = try XCTUnwrap(Int(header.dropFirst("session_id=".count)))
            reply = try await tools.run("write_stdin", ["session_id": id, "chars": "", "yield_time_ms": 250]) as? String
        }
        throw Failure("命令未结束")
    }

    func testProjectRoutingPreservesSpecializedOperations() throws {
        func route(_ text: String) throws -> ModelCommand {
            try ModelCommand(text, projectLinux: true, restrictedLinux: false, isolated: false)
        }
        for command in ["uname -m", "echo 'git status' | cat", "linuxkernel", "apk --version", "python3 -V"] {
            XCTAssertEqual(try route(command).line, "linux " + command)
        }
        XCTAssertEqual(try route("linux uname -m").line, "linux uname -m")
        XCTAssertEqual(try route("linux").backend, .project)
        for command in ["git status", "git commit -m 'keep review'", "pwd && git diff | head", "run a.swift", "swift run", "objc file.m"] {
            XCTAssertEqual(try route(command).backend, .lightweight)
            XCTAssertEqual(try route(command).line, command)
        }
        for command in ["xcodebuild", "codesign foo", "xcrun simctl list", "simctl boot", "lite linux id", "   "] {
            XCTAssertThrowsError(try route(command))
        }
    }

    func testEnvironmentAndSkillMatchExecutionBackend() async throws {
        let tools = try model(directory())
        let info = try await tools.run("environment_info", [:]) as? String
        let specs = Tools.specs(customPatch: false, linuxEnabled: tools.linuxEnabled) + ProjectSkills.specs()
        let description = specs.first { $0["name"] as? String == "exec_command" }?["description"] as? String
        let skill = ProjectSkills.workflows(for: specs, linuxEnabled: tools.linuxEnabled)["builtin:files-terminal"]
        for item in [info, description, skill] {
            let text = try XCTUnwrap(item)
            XCTAssertTrue(text.contains(Shell.linuxAvailable ? "Default: Alpine Linux" : "Linux unavailable"))
            XCTAssertTrue(text.contains("lite help"))
        }
        let lite = try await execute("lite echo fallback", tools)
        XCTAssertEqual(lite, "fallback\n")
        if !Shell.linuxAvailable {
            let output = try await execute("echo direct", tools)
            XCTAssertEqual(output, "direct\n")
            do { _ = try await tools.run("exec_command", ["cmd": "linux id"]); XCTFail() }
            catch { XCTAssertTrue(error.localizedDescription.contains("lite")) }
        }
        await tools.finishTurn()
    }

    func testWorkerChecksUseOnlyCapabilityAndProjectedCopy() async throws {
        let root = try directory()
        try "first\n".write(to: root.appendingPathComponent("sample"), atomically: true, encoding: .utf8)
        let copy = try ParallelWorkspace(root: root)
        defer { copy.cleanup() }
        try "second\nline\n".write(to: copy.root.appendingPathComponent("sample"), atomically: true, encoding: .utf8)
        var worker = LocalTools(workspace: try Workspace(copy.root), shell: Shell(root: copy.root, workerCopy: copy),
                                review: { _ in nil }, emit: { _ in }, fullAccess: { true }, isolated: true)
        let info = try await worker.run("environment_info", [:]) as? String
        XCTAssertFalse(worker.linuxEnabled)
        XCTAssertFalse(try XCTUnwrap(info).contains("/workspace"))
        XCTAssertTrue(try XCTUnwrap(info).contains(Tools.workerGuide))
        for cmd in ["linux", "linux id", "lite linux id", "lite git status", "check ../sample",
                    "wc -l sample | cat", "test -s /etc/passwd", "apk add git", "sh -c id", "uname -m > x"] {
            do { _ = try await worker.run("exec_command", ["cmd": cmd]); XCTFail(cmd) } catch {}
        }
        if Shell.linuxAvailable {
            let architecture = try await execute("uname -m", worker)
            let count = try await execute("wc -l sample", worker)
            XCTAssertEqual(architecture, "i686\n")
            XCTAssertEqual(count.split(whereSeparator: \.isWhitespace).first, "2")
            XCTAssertEqual(try Workspace(root).read("sample"), "first\n")
        }
        worker.readOnly = true
        do { _ = try await worker.run("exec_command", ["cmd": "uname -m"]); XCTFail() } catch {}
        await worker.finishTurn()
    }

    #if SAUGER_ISH
    func testUserPTYKeepsDirectoryAndVariablesAcrossLightweightSwitch() async throws {
        let root = try directory()
        let shell = Shell(root: root, userTerminal: true)
        let first = try await shell.start("linux", cwd: root, tty: true, wait: 100)
        let id = try XCTUnwrap(first.sessionID)
        func send(_ line: String, expect marker: String) async throws {
            try await shell.writeLinux(id, chars: line + "\r")
            var output = ""
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !output.contains(marker), .now < deadline {
                output += try await shell.poll(id, chars: "", wait: 100).output
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(output.contains(marker), output)
        }
        try await send("cd /tmp; kept=parked; uname -m", expect: "\ni686\r\n")
        try await shell.releaseLinux(id)
        let lite = try await shell.start("echo fallback", cwd: root)
        XCTAssertEqual(lite.output, "fallback\n")
        let other = Shell(root: try directory(), userTerminal: true)
        do { try await other.takeLinux(id); XCTFail() } catch {}
        try await shell.takeLinux(id)
        try await send("echo $kept:$PWD", expect: "\nparked:/tmp\r\n")
        await shell.stopAll()
    }

    func testDirectGuestAndFailureWithoutReplay() async throws {
        let root = try directory(), tools = try model(root)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
        let output = try await execute("uname -m; cat /etc/alpine-release; pwd; echo yes > marker", tools, cwd: "src")
        XCTAssertEqual(output, "i686\n3.22.8\n/workspace/src\n")
        XCTAssertEqual(try tools.workspace.read("src/marker"), "yes\n")
        do { _ = try await tools.run("exec_command", ["cmd": "pwd", "workdir": ".."]); XCTFail() } catch {}
        let invalid = "echo " + String(repeating: "a", count: 32768) + " > duplicated"
        do { _ = try await tools.run("exec_command", ["cmd": invalid]); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("lite help")) }
        XCTAssertThrowsError(try tools.workspace.read("duplicated"))
        await tools.finishTurn()
    }

    func testBoundBotRunsInGuestUntilWriteGrantOrBindingChanges() async throws {
        let support = try directory(), projects = try ProjectStore(documents: directory())
        let root = projects.root.appendingPathComponent("Demo", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = BotStore(directory: support), bot = BotIdentity(name: "Test", avatar: "mascot:A1")
        try store.upsert(bot)
        let binding = try BotWorkspace.bind(botID: bot.id, target: .init(folderID: "Demo", projectID: "Demo", isMainWorktree: true),
                                            projectStore: projects, store: store)
        let agent = Agent(connection: try Connection("https://example.invalid", model: "gpt", key: "mock"))
        func boundTools() throws -> LocalTools {
            let runtime = try BotRuntime(bot: bot, agent: agent, root: root, store: store, documentsDirectory: support,
                                         expectedBinding: binding, expectedRootFingerprint: binding.directoryFingerprint,
                                         enforceBinding: true)
            var tools = try model(root)
            tools.features = try TurnTools(agent: agent, tools: tools, autonomous: false, botRuntime: runtime,
                                           memoryDirectory: support, token: { "" })
            return tools
        }
        let tools = try boundTools()
        let output = try await execute("uname -m; pwd", tools)
        XCTAssertEqual(output, "i686\n/workspace\n")
        try BotGates.save(.init(mode: .readOnly), botID: bot.id, store: store)
        let reader = try boundTools()
        XCTAssertFalse(reader.linuxEnabled)
        for scope in [tools, reader] {
            do { _ = try await scope.run("exec_command", ["cmd": "uname -m"]); XCTFail() } catch {}
        }
        try BotGates.save(BotPolicy(), botID: bot.id, store: store)
        try BotWorkspace.unbind(botID: bot.id, store: store)
        do { _ = try await tools.run("exec_command", ["cmd": "uname -m"]); XCTFail() } catch {}
        await tools.finishTurn()
        await reader.finishTurn()
    }
    #endif
}
