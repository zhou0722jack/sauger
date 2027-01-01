import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private actor ShareLinkScriptRelay: Transport {
    var step = 0
    var toolOutputs = [String]()
    var lastInstructions = ""
    let targetPath: String
    let expectedDigest: String

    init(targetPath: String, expectedDigest: String) {
        self.targetPath = targetPath
        self.expectedDigest = expectedDigest
    }

    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let data = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
        lastInstructions = body["instructions"] as? String ?? ""
        let input = try XCTUnwrap(body["input"] as? [Object])
        if let out = input.last?["output"] as? String {
            toolOutputs.append(out)
        }
        defer { step += 1 }
        switch step {
        case 0:
            let specs = try XCTUnwrap(body["tools"] as? [Object])
            XCTAssertTrue(specs.contains { $0["name"] as? String == FileShareLink.toolName })
            return [[
                "type": "function_call",
                "name": "read_skill",
                "arguments": try json(["name": "builtin:file-share"]),
                "call_id": "share_skill_1"
            ]]
        case 1:
            return [[
                "type": "function_call",
                "name": FileShareLink.toolName,
                "arguments": try json([
                    "path": targetPath,
                    "title": "CounterApp.ipa",
                    "expected_sha256": expectedDigest
                ]),
                "call_id": "share_call_2"
            ]]
        default:
            let last = try object(try XCTUnwrap(toolOutputs.last))
            let markdown = try XCTUnwrap(last["markdown"] as? String)
            return [[
                "role": "assistant",
                "type": "message",
                "content": [["type": "output_text", "text": "IPA 已打包完成，点击 \(markdown)。"]]
            ]]
        }
    }
}

final class FileShareLinkTests: XCTestCase {
    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sauger-share-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func writeData(_ data: Data, to relativePath: String, root: URL) throws -> URL {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return url
    }

    func testSupportedFileTypesExactFilenamesReclickableSnapshotsAndInlineStyleRules() throws {
        let base = try makeTempDir("types")
        let projectDir = base.appendingPathComponent("Counter", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let ws = try Workspace(projectDir)

        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
        let zipBytes = Data([0x50, 0x4B, 0x05, 0x06] + Array(repeating: UInt8(0), count: 18))
        let samples: [(path: String, bytes: Data, title: String?)] = [
            ("Sources/App.swift", Data("import SwiftUI\nstruct App {}\n".utf8), nil),
            ("Sources/__init__.py", Data("print('ok')\n".utf8), nil),
            ("docs/README.md", Data("# 说明\n正文".utf8), "第二轮 004｜模型生成文件分享链接"),
            ("assets/preview.png", pngHeader, nil),
            ("exports/项目源码.zip", zipBytes, nil),
            ("exports/demo (1).zip", zipBytes + Data([1, 2, 3]), nil),
            ("reports/report_[1].pdf", Data("%PDF-1.7\n".utf8), nil),
            ("dist/CounterApp.ipa", zipBytes + Data("IPA-V1".utf8), nil),
            ("empty.txt", Data(), nil)
        ]

        for sample in samples {
            let diskURL = try writeData(sample.bytes, to: sample.path, root: projectDir)
            let created = try FileShareLink.create(path: sample.path, title: sample.title, in: ws)

            // No public URLs, no extra "点击分享" text, exact filename preserved.
            XCTAssertTrue(created.urlString.hasPrefix("sauger-share://file?"))
            XCTAssertFalse(created.markdown.contains("点击分享"))
            XCTAssertEqual(created.fileName, diskURL.lastPathComponent)
            XCTAssertEqual(created.byteCount, Int64(sample.bytes.count))
            XCTAssertEqual(created.sha256, NativeZip.digest(sample.bytes))

            // Embed inline in prose with trailing punctuation OUTSIDE the link.
            let sentence = "已生成 \(created.markdown)。"
            let runs = ChatMarkdown.inline(sentence)
            XCTAssertEqual(runs.first?.text, "已生成 ")
            XCTAssertNil(runs.first?.link)
            XCTAssertEqual(runs.last?.text, "。")
            XCTAssertNil(runs.last?.link)

            let linkRuns = runs.filter { $0.link != nil }
            XCTAssertFalse(linkRuns.isEmpty, sample.path)
            XCTAssertEqual(linkRuns.map(\.text).joined(), sample.title ?? diskURL.lastPathComponent)
            let rawLink = try XCTUnwrap(linkRuns.first?.link)
            XCTAssertTrue(linkRuns.allSatisfy { $0.link == rawLink })

            guard case .shareFile(let parsed) = ChatMarkdown.destination(rawLink) else {
                return XCTFail("Expected .shareFile destination for \(sample.path), got \(rawLink)")
            }
            XCTAssertEqual(parsed, created.target)

            // Re-clickable snapshots: create twice (simulating cancel then tap again),
            // each receiving a real local file with exact filename, extension, and bytes.
            let first = try FileShareLink.createSnapshot(for: parsed, in: ws)
            let second = try FileShareLink.createSnapshot(for: parsed, in: ws)
            XCTAssertTrue(first.url.isFileURL)
            XCTAssertNotEqual(first.url, diskURL)
            XCTAssertNotEqual(first.url, second.url)
            XCTAssertEqual(first.url.lastPathComponent, diskURL.lastPathComponent)
            XCTAssertEqual(second.url.lastPathComponent, diskURL.lastPathComponent)
            XCTAssertEqual(try Data(contentsOf: first.url), sample.bytes)
            XCTAssertEqual(try Data(contentsOf: second.url), sample.bytes)

            first.cleanup()
            XCTAssertFalse(FileManager.default.fileExists(atPath: first.url.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: diskURL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: second.url.path))
            second.cleanup()
        }

        // Trailing punctuation guard even if a caller accidentally includes it.
        XCTAssertEqual(FileShareLink.splitTrailingPunctuation("CounterApp.ipa").label, "CounterApp.ipa")
        XCTAssertEqual(FileShareLink.splitTrailingPunctuation("CounterApp.ipa").trailing, "")
        XCTAssertEqual(FileShareLink.splitTrailingPunctuation("CounterApp.ipa。").label, "CounterApp.ipa")
        XCTAssertEqual(FileShareLink.splitTrailingPunctuation("CounterApp.ipa。").trailing, "。")
        XCTAssertEqual(FileShareLink.splitTrailingPunctuation("report.pdf.").label, "report.pdf")
        XCTAssertEqual(FileShareLink.splitTrailingPunctuation("report.pdf.").trailing, ".")
        XCTAssertEqual(try FileShareLink.sanitizeTitle("项目总结。", fallbackFileName: "a.md"), "项目总结")

        // Ordinary web and project links retain original behavior unchanged.
        XCTAssertEqual(ChatMarkdown.destination("https://example.org/guide"), .web(URL(string: "https://example.org/guide")!))
        XCTAssertEqual(ChatMarkdown.destination("./Sources/App.swift#L1"), .project("Sources/App.swift"))
    }

    func testContainerGitArtifactsAndLegacyArtifacts() async throws {
        let base = try makeTempDir("container")
        let docs = base.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let store = try ProjectStore(documents: docs)
        let project = try await store.createProject("CounterApp", initialCommitAuthor: nil)
        let ws = try Workspace(project.url)

        let ipaFolder = "NativeBuild-\(UUID().uuidString)"
        let buildFolder = "NativeBuild-\(UUID().uuidString)"
        let ipaBytes = Data("SIGNED-IPA-PAYLOAD".utf8)
        let binBytes = Data("ARM64-MACHO-BINARY".utf8)

        _ = try writeData(ipaBytes, to: "IPA/\(ipaFolder)/CounterApp.ipa", root: project.containerURL)
        _ = try writeData(binBytes, to: "Builds/\(buildFolder)/App", root: project.containerURL)

        let ipaRel = "IPA/\(ipaFolder)/CounterApp.ipa"
        let binRel = "Builds/\(buildFolder)/App"
        let ipaLink = try FileShareLink.create(
            path: ipaRel,
            in: ws,
            expectedSHA256: NativeZip.digest(ipaBytes)
        )
        XCTAssertTrue(ipaLink.isBuildArtifact)
        XCTAssertEqual(ipaLink.fileName, "CounterApp.ipa")
        let ipaSnap = try FileShareLink.createSnapshot(for: ipaLink.target, in: ws)
        XCTAssertEqual(ipaSnap.url.lastPathComponent, "CounterApp.ipa")
        XCTAssertEqual(try Data(contentsOf: ipaSnap.url), ipaBytes)
        ipaSnap.cleanup()

        let binLink = try FileShareLink.create(path: binRel, in: ws)
        XCTAssertTrue(binLink.isBuildArtifact)
        let binSnap = try FileShareLink.createSnapshot(for: binLink.target, in: ws)
        XCTAssertEqual(binSnap.url.lastPathComponent, "App")
        XCTAssertEqual(try Data(contentsOf: binSnap.url), binBytes)
        binSnap.cleanup()

        // Container internal git metadata and non-NativeBuild IPA store records remain blocked.
        _ = try writeData(Data("{}".utf8), to: "IPA/\(UUID().uuidString)/record.json", root: project.containerURL)
        XCTAssertThrowsError(try FileShareLink.create(path: "git/HEAD", in: ws))
        XCTAssertThrowsError(try FileShareLink.create(path: "../git/HEAD", in: ws))
        XCTAssertThrowsError(try FileShareLink.create(path: "IPA/\(UUID().uuidString)/record.json", in: ws))
    }

    func testWorktreeSwitchSameNameReplacementMovedDeletedMissingScopeAnd038VersionPinning() throws {
        let base = try makeTempDir("guards")
        let mainRoot = base.appendingPathComponent("Alpha", isDirectory: true)
        let wtRoot = base.appendingPathComponent("Alpha-wt", isDirectory: true)
        try FileManager.default.createDirectory(at: mainRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wtRoot, withIntermediateDirectories: true)

        let mainWS = try Workspace(mainRoot)
        let wtWS = try Workspace(wtRoot)
        let v1Bytes = Data("IPA-BUILD-VERSION-1".utf8)
        let v2Bytes = Data("IPA-BUILD-VERSION-2".utf8)
        let v1Digest = NativeZip.digest(v1Bytes)

        let ipaURL = try writeData(v1Bytes, to: "dist/CounterApp.ipa", root: mainRoot)
        // Put identical relative path and identical bytes in the sibling worktree too.
        _ = try writeData(v1Bytes, to: "dist/CounterApp.ipa", root: wtRoot)

        // 1. 038 expected_sha256 verification succeeds for exact v1 and rejects mismatched digest.
        let v1Link = try FileShareLink.create(
            path: "dist/CounterApp.ipa",
            in: mainWS,
            expectedSHA256: v1Digest
        )
        XCTAssertThrowsError(try FileShareLink.create(
            path: "dist/CounterApp.ipa",
            in: mainWS,
            expectedSHA256: NativeZip.digest(v2Bytes)
        )) { error in
            XCTAssertTrue(error.localizedDescription.contains("SHA-256"), error.localizedDescription)
        }

        // 2. Switching to another worktree of the same project (Alpha -> Alpha-wt) MUST NOT share the other file.
        XCTAssertThrowsError(try FileShareLink.createSnapshot(for: v1Link.target, in: wtWS)) { error in
            XCTAssertTrue(error.localizedDescription.contains("原工作空间"), error.localizedDescription)
        }

        // 3. Overwriting same-name artifact with v2 MUST be detected and prompt regeneration.
        try v2Bytes.write(to: ipaURL, options: .atomic)
        XCTAssertThrowsError(try FileShareLink.createSnapshot(for: v1Link.target, in: mainWS)) { error in
            XCTAssertTrue(error.localizedDescription.contains("重新生成"), error.localizedDescription)
        }
        // Regenerating link after v2 overwrite succeeds and pins v2.
        let v2Link = try FileShareLink.create(
            path: "dist/CounterApp.ipa",
            in: mainWS,
            expectedSHA256: NativeZip.digest(v2Bytes)
        )
        let v2Snap = try FileShareLink.createSnapshot(for: v2Link.target, in: mainWS)
        XCTAssertEqual(try Data(contentsOf: v2Snap.url), v2Bytes)
        v2Snap.cleanup()

        // 4. Moving or deleting the file produces a clear error instead of stale/empty share.
        let movedURL = mainRoot.appendingPathComponent("dist/CounterApp-archived.ipa")
        try FileManager.default.moveItem(at: ipaURL, to: movedURL)
        XCTAssertThrowsError(try FileShareLink.createSnapshot(for: v2Link.target, in: mainWS)) { error in
            XCTAssertTrue(error.localizedDescription.contains("移动或删除"), error.localizedDescription)
        }
        try FileManager.default.removeItem(at: movedURL)
        XCTAssertThrowsError(try FileShareLink.create(path: "dist/CounterApp-archived.ipa", in: mainWS)) { error in
            XCTAssertTrue(error.localizedDescription.contains("移动或删除"), error.localizedDescription)
        }

        // 5. Same-name workspace directory replacement (delete & recreate Alpha with identical file) is caught by ws token.
        let noteBytes = Data("same-bytes".utf8)
        _ = try writeData(noteBytes, to: "README.md", root: mainRoot)
        let originalNoteLink = try FileShareLink.create(path: "README.md", in: mainWS)
        let relocated = base.appendingPathComponent("Alpha-old", isDirectory: true)
        try FileManager.default.moveItem(at: mainRoot, to: relocated)
        try FileManager.default.createDirectory(at: mainRoot, withIntermediateDirectories: true)
        _ = try writeData(noteBytes, to: "README.md", root: mainRoot)
        let replacedWS = try Workspace(mainRoot)
        XCTAssertThrowsError(try FileShareLink.createSnapshot(for: originalNoteLink.target, in: replacedWS)) { error in
            XCTAssertTrue(error.localizedDescription.contains("目录已变化") || error.localizedDescription.contains("重新生成"), error.localizedDescription)
        }

        // 6. Missing scope, missing ws, or missing sha256 MUST be rejected and NEVER match any workspace.
        let validWS = try FileShareLink.workspaceToken(for: replacedWS)
        let validDigest = NativeZip.digest(noteBytes)
        let incompleteURLs = [
            "sauger-share://file?path=README.md",
            "sauger-share://file?path=README.md&ws=\(validWS)&sha256=\(validDigest)",
            "sauger-share://file?path=README.md&scope=Alpha&sha256=\(validDigest)",
            "sauger-share://file?path=README.md&scope=Alpha&ws=\(validWS)",
            "sauger-share://file?path=README.md&scope=&ws=\(validWS)&sha256=\(validDigest)",
            "sauger-share://file?path=README.md&scope=Alpha&ws=bad&sha256=\(validDigest)",
            "sauger-share://file?path=README.md&scope=Alpha&ws=\(validWS)&sha256=not-hex",
            "sauger-share://file?path=../secret&scope=Alpha&ws=\(validWS)&sha256=\(validDigest)",
            "sauger-share://file?path=.env&scope=Alpha&ws=\(validWS)&sha256=\(validDigest)"
        ]
        for bad in incompleteURLs {
            XCTAssertNil(FileShareLink.parseURL(bad), bad)
            XCTAssertEqual(ChatMarkdown.destination(bad), .blocked, bad)
        }
        let forgedEmptyScope = FileShareLink.Target(path: "README.md", scope: "", workspaceToken: validWS, sha256: validDigest)
        XCTAssertThrowsError(try FileShareLink.createSnapshot(for: forgedEmptyScope, in: replacedWS))
    }

    func testChatAndWorktreeSwitchDuringSharePreparationAbortsPresentation() throws {
        let origin = FileShareLink.SessionStamp(
            conversationID: "chat-1",
            botID: nil,
            workerRouteID: nil,
            scopeID: "Alpha",
            canonicalRootPath: "/projects/Alpha/main",
            workspaceToken: "0123456789abcdef01234567"
        )
        XCTAssertNoThrow(try FileShareLink.validateSessionUnchanged(origin: origin, current: origin))

        // Switched chat within same project
        let otherChat = FileShareLink.SessionStamp(
            conversationID: "chat-2",
            botID: nil,
            workerRouteID: nil,
            scopeID: "Alpha",
            canonicalRootPath: "/projects/Alpha/main",
            workspaceToken: "0123456789abcdef01234567"
        )
        XCTAssertThrowsError(try FileShareLink.validateSessionUnchanged(origin: origin, current: otherChat)) { error in
            XCTAssertTrue(error.localizedDescription.contains("会话已切换"), error.localizedDescription)
        }

        // Switched to a Bot chat
        let botChat = FileShareLink.SessionStamp(
            conversationID: "chat-1",
            botID: "bot-uuid",
            workerRouteID: nil,
            scopeID: "Alpha",
            canonicalRootPath: "/projects/Alpha/main",
            workspaceToken: "0123456789abcdef01234567"
        )
        XCTAssertThrowsError(try FileShareLink.validateSessionUnchanged(origin: origin, current: botChat))

        // Switched worktree within same project
        let otherWorktree = FileShareLink.SessionStamp(
            conversationID: "chat-1",
            botID: nil,
            workerRouteID: nil,
            scopeID: "Alpha-wt",
            canonicalRootPath: "/projects/Alpha-wt",
            workspaceToken: "fedcba9876543210fedcba98"
        )
        XCTAssertThrowsError(try FileShareLink.validateSessionUnchanged(origin: origin, current: otherWorktree)) { error in
            XCTAssertTrue(error.localizedDescription.contains("工作树已切换"), error.localizedDescription)
        }

        // Workspace unavailable
        XCTAssertThrowsError(try FileShareLink.validateSessionUnchanged(origin: origin, current: nil))
    }

    func testSecretsDirectoriesSymlinksHardlinksAndBotIsolationBlocked() throws {
        let base = try makeTempDir("security")
        let projectDir = base.appendingPathComponent("Proj", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let ws = try Workspace(projectDir)

        for secret in [".env", ".env.local", ".git/config", "cert.p12", "key.pem", "dev.mobileprovision", "auth.json", ".ssh/id_rsa"] {
            _ = try writeData(Data("secret".utf8), to: secret, root: projectDir)
            XCTAssertThrowsError(try FileShareLink.create(path: secret, in: ws), secret)
        }

        let subDir = projectDir.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        XCTAssertThrowsError(try FileShareLink.create(path: "Sources", in: ws)) { error in
            XCTAssertTrue(error.localizedDescription.contains("目录"), error.localizedDescription)
        }

        #if !os(Windows)
        let outside = base.appendingPathComponent("outside.txt")
        try Data("outside".utf8).write(to: outside)
        let symFile = projectDir.appendingPathComponent("leak.txt")
        try FileManager.default.createSymbolicLink(at: symFile, withDestinationURL: outside)
        XCTAssertThrowsError(try FileShareLink.create(path: "leak.txt", in: ws))

        let realFile = try writeData(Data("hello".utf8), to: "real.txt", root: projectDir)
        let hardFile = projectDir.appendingPathComponent("hard.txt")
        try FileManager.default.linkItem(at: realFile, to: hardFile)
        XCTAssertThrowsError(try FileShareLink.create(path: "real.txt", in: ws))
        try FileManager.default.removeItem(at: hardFile)
        #endif

        // Bot isolated workspace allows Bot's own report/archive and blocks private config/docs/db.
        let botID = UUID().uuidString
        let botDir = base.appendingPathComponent(botID, isDirectory: true)
        try FileManager.default.createDirectory(at: botDir, withIntermediateDirectories: true)
        let botWS = try Workspace(botDir, mode: .botIsolated)
        _ = try writeData(Data("# Report".utf8), to: "reports/summary.md", root: botDir)
        _ = try writeData(Data("{}".utf8), to: "bot.json", root: botDir)
        _ = try writeData(Data("private".utf8), to: "SOUL.md", root: botDir)
        _ = try writeData(Data("db".utf8), to: "cache.sqlite", root: botDir)

        let allowed = try FileShareLink.create(path: "reports/summary.md", in: botWS)
        XCTAssertEqual(allowed.target.scope, BotWorkspace.standaloneScopeID(botID: botID))
        XCTAssertTrue(BotWorkspace.isStandaloneScopeID(allowed.target.scope))
        let snap = try FileShareLink.createSnapshot(for: allowed.target, in: botWS)
        XCTAssertEqual(snap.fileName, "summary.md")
        snap.cleanup()

        for blocked in ["bot.json", "SOUL.md", "cache.sqlite"] {
            XCTAssertThrowsError(try FileShareLink.create(path: blocked, in: botWS), blocked)
        }
    }

    func testAgentToolSkillActivityBotPermissionsAndProtocols() async throws {
        let base = try makeTempDir("agent")
        let projectDir = base.appendingPathComponent("Counter", isDirectory: true)
        let memDir = base.appendingPathComponent("Memory", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: memDir, withIntermediateDirectories: true)

        let ipaBytes = Data("DEMO-IPA-BYTES".utf8)
        let ipaDigest = NativeZip.digest(ipaBytes)
        _ = try writeData(ipaBytes, to: "dist/CounterApp.ipa", root: projectDir)
        let ws = try Workspace(projectDir)

        // Core specs include create_file_share_link regardless of shellEnabled,
        // while readOnly / isolated workers do not receive it.
        XCTAssertTrue(Tools.specs(customPatch: false, shellEnabled: true).contains { $0["name"] as? String == FileShareLink.toolName })
        XCTAssertTrue(Tools.specs(customPatch: false, shellEnabled: false).contains { $0["name"] as? String == FileShareLink.toolName })
        XCTAssertFalse(LocalTools.workerTools.contains(FileShareLink.toolName))
        XCTAssertFalse(LocalTools.isolatedTools.contains(FileShareLink.toolName))

        // Built-in skill builtin:file-share is exposed iff tool is in specs.
        let withShare = ProjectSkills.specs() + [FileShareLink.spec]
        XCTAssertNotNil(ProjectSkills.workflows(for: withShare)["builtin:file-share"])
        XCTAssertNil(ProjectSkills.workflows(for: ProjectSkills.specs())["builtin:file-share"])

        // Running tool detail and activity presentation.
        XCTAssertEqual(Agent.runningToolDetail(name: FileShareLink.toolName, args: ["path": "dist/CounterApp.ipa"]), "dist/CounterApp.ipa")
        XCTAssertEqual(Agent.runningToolDetail(name: FileShareLink.toolName, args: ["path": "dist/CounterApp.ipa", "title": "演示安装包"]), "演示安装包")
        let activity = try XCTUnwrap(SaugerSkillActivity(tool: FileShareLink.toolName, output: "{}", target: "CounterApp.ipa"))
        XCTAssertEqual(activity.label, "使用 Sauger 技能 · 生成文件分享链接")

        // End-to-end Agent turn: reads builtin:file-share skill, invokes create_file_share_link,
        // and returns a clickable inline link in chat.
        let config = try Connection("https://demo.invalid", model: "demo", key: "k")
        let relay = ShareLinkScriptRelay(targetPath: "dist/CounterApp.ipa", expectedDigest: ipaDigest)
        let agent = Agent(connection: config, relay: relay)
        var tools = LocalTools(
            workspace: ws,
            shell: Shell(root: projectDir, enabled: false),
            review: { _ in "yes" },
            emit: { _ in },
            fullAccess: { true }
        )
        tools.dynamicToolLoading = true
        tools.features = try TurnTools(agent: agent, tools: tools, autonomous: false, memoryDirectory: memDir) { "" }

        let history = try await agent.turn("打包后给我分享链接", tools: tools)
        let reply = history.reply
        let instructions = await relay.lastInstructions
        XCTAssertTrue(instructions.contains("builtin:file-share"))
        XCTAssertTrue(instructions.contains(FileShareLink.toolName))

        let runs = ChatMarkdown.inline(reply)
        let linkRun = try XCTUnwrap(runs.first { $0.link != nil })
        XCTAssertEqual(linkRun.text, "CounterApp.ipa")
        XCTAssertEqual(runs.last?.text, "。")
        XCTAssertNil(runs.last?.link)
        guard case .shareFile(let target) = ChatMarkdown.destination(try XCTUnwrap(linkRun.link)) else {
            return XCTFail("Expected shareFile target in reply: \(reply)")
        }
        let snapshot = try FileShareLink.createSnapshot(for: target, in: ws)
        XCTAssertEqual(snapshot.fileName, "CounterApp.ipa")
        XCTAssertEqual(try Data(contentsOf: snapshot.url), ipaBytes)
        snapshot.cleanup()

        // Isolated & readOnly workers cannot execute create_file_share_link.
        var roTools = LocalTools(workspace: ws, shell: Shell(root: projectDir, enabled: false), review: { _ in nil }, emit: { _ in }, readOnly: true)
        do {
            _ = try await roTools.run(FileShareLink.toolName, ["path": "dist/CounterApp.ipa"])
            XCTFail("Read-only worker should not run create_file_share_link")
        } catch {}
        roTools.readOnly = false
        roTools.isolated = true
        do {
            _ = try await roTools.run(FileShareLink.toolName, ["path": "dist/CounterApp.ipa"])
            XCTFail("Isolated worker should not run create_file_share_link")
        } catch {}

        // BotRuntime permissions: allowed for normal, read-only, and standalone Bots; blocked in planOnly.
        let support = base.appendingPathComponent("BotSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let botStore = BotStore(directory: support)
        let bot = BotIdentity(name: "ReleaseBot", avatar: "mascot:A1")
        try botStore.upsert(bot)
        let writableRuntime = try BotRuntime(bot: bot, agent: agent, root: projectDir, store: botStore, documentsDirectory: support)
        XCTAssertTrue(writableRuntime.permits(FileShareLink.toolName))
        let planOnlyRuntime = try BotRuntime(bot: bot, agent: agent, root: projectDir, store: botStore, documentsDirectory: support, planOnly: true)
        XCTAssertFalse(planOnlyRuntime.permits(FileShareLink.toolName))
        try BotGates.save(BotPolicy(mode: .readOnly, canDelegate: false), botID: bot.id, store: botStore)
        let readOnlyRuntime = try BotRuntime(bot: bot, agent: agent, root: projectDir, store: botStore, documentsDirectory: support)
        XCTAssertTrue(readOnlyRuntime.permits(FileShareLink.toolName))

        // Schema encodes cleanly across Responses, Chat Completions, and Anthropic protocols.
        for url in [
            "https://demo.invalid/v1/responses",
            "https://demo.invalid/v1/chat/completions",
            "https://demo.invalid/v1/messages"
        ] {
            let conn = try Connection(url, model: "demo", key: "k")
            let req = try conn.request(input: [["role": "user", "content": "share"]], tools: [FileShareLink.spec])
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? Object)
            XCTAssertEqual((body["tools"] as? [Object])?.count, 1)
        }
    }

    func testPopoverAnchorRectForIPhoneAndIPadSplitScreen() {
        let iPadContainer = FileShareLink.PopoverRect(x: 0, y: 0, width: 1024, height: 768)

        // Left chat pane in iPad split screen
        let leftPaneMsg = FileShareLink.PopoverRect(x: 16, y: 200, width: 460, height: 60)
        let leftAnchor = FileShareLink.popoverAnchorRect(anchor: leftPaneMsg, container: iPadContainer)
        XCTAssertGreaterThanOrEqual(leftAnchor.x, 12)
        XCTAssertLessThanOrEqual(leftAnchor.x + leftAnchor.width, 500)
        XCTAssertLessThanOrEqual(leftAnchor.width, 240)
        XCTAssertLessThanOrEqual(leftAnchor.height, 44)

        // Right SplitChatPane in iPad split screen
        let rightPaneMsg = FileShareLink.PopoverRect(x: 530, y: 300, width: 460, height: 48)
        let rightAnchor = FileShareLink.popoverAnchorRect(anchor: rightPaneMsg, container: iPadContainer)
        XCTAssertGreaterThanOrEqual(rightAnchor.x, 530)
        XCTAssertLessThanOrEqual(rightAnchor.x + rightAnchor.width, 1012)

        // Very tall scrolled message clamps neatly inside visible container
        let tallMsg = FileShareLink.PopoverRect(x: 20, y: -400, width: 350, height: 2000)
        let tallAnchor = FileShareLink.popoverAnchorRect(anchor: tallMsg, container: FileShareLink.PopoverRect(x: 0, y: 0, width: 390, height: 844))
        XCTAssertGreaterThanOrEqual(tallAnchor.y, 12)
        XCTAssertLessThanOrEqual(tallAnchor.y + tallAnchor.height, 832)

        // Off-screen anchor falls back cleanly to container center
        let offscreen = FileShareLink.PopoverRect(x: 20, y: -300, width: 300, height: 50)
        let fallback = FileShareLink.popoverAnchorRect(anchor: offscreen, container: iPadContainer)
        XCTAssertEqual(fallback, FileShareLink.PopoverRect(x: 512, y: 384, width: 1, height: 1))
    }
}
