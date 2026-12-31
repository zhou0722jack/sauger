import Foundation
import XCTest
@testable import SaugerCore

/// Comprehensive isolated-fixture regression suite covering:
/// 1. Visible container layout (`Documents/项目/<name>/{git, main, Builds, IPA}`) with `main/.git -> ../git`.
/// 2. Strict non-misclassification of legacy `.git/` repos, plain folders, and legacy linked worktrees
///    even when they already contain subdirectories named `git`, `main`, `Builds`, or `IPA`.
/// 3. Real Git CLI read/write, clone assembly, and dynamic branch display (zero hardcoded `"master"`).
/// 4. Cross-project isolation when multiple projects share the `main/` worktree directory name.
/// 5. Security boundaries (Git metadata & artifact buckets never treated as source or accessible to model file tools).
/// 6. Safe optional legacy migration: preflight blocking, backup, verification, linked worktree rewrite,
///    binding preservation (Bot, Signing, ProjectMemory, legacy IPA/NativeBuild), and automatic rollback at every stage.
/// 7. Sandbox container UUID relocation (moving the entire `Documents/` tree) with symlink/containment guards intact.
/// 8. Container `Builds/` & `IPA/` artifact publishing, import/export, and legacy `NativeBuild-*` / App Support access.
final class ProjectContainerLayoutTests: XCTestCase {
    private var root: URL!
    private var docs: URL!
    private var support: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        let shortID = String(UUID().uuidString.prefix(8)).lowercased()
        root = fm.temporaryDirectory.appendingPathComponent("sl-\(shortID)", isDirectory: true)
        docs = root.appendingPathComponent("d", isDirectory: true)
        support = root.appendingPathComponent("s", isDirectory: true)
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root, fm.fileExists(atPath: root.path) {
            try? fm.removeItem(at: root)
        }
    }

    // MARK: - Helpers

    private func runGit(_ args: [String], in dir: URL) throws -> String {
        let proc = Process()
        #if os(Windows)
        let candidates = [
            "C:\\Program Files\\Git\\cmd\\git.exe",
            "C:\\Program Files\\Git\\bin\\git.exe"
        ]
        if let gitExe = candidates.first(where: { fm.fileExists(atPath: $0) }) {
            proc.executableURL = URL(fileURLWithPath: gitExe)
            proc.arguments = args
        } else {
            proc.executableURL = URL(fileURLWithPath: "C:\\Windows\\System32\\cmd.exe")
            proc.arguments = ["/c", "git"] + args
        }
        #else
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["git"] + args
        #endif
        proc.currentDirectoryURL = dir
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        env["GIT_AUTHOR_NAME"] = "Sauger Test"
        env["GIT_AUTHOR_EMAIL"] = "test@sauger.invalid"
        env["GIT_COMMITTER_NAME"] = "Sauger Test"
        env["GIT_COMMITTER_EMAIL"] = "test@sauger.invalid"
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let outStr = String(decoding: outData, as: UTF8.self)
        let errStr = String(decoding: errData, as: UTF8.self)
        guard proc.terminationStatus == 0 else {
            throw Failure("git \(args.joined(separator: " ")) failed (\(proc.terminationStatus)): \(errStr)\(outStr)")
        }
        return outStr.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func minimalMachO() -> Data {
        var bytes = Data(count: 512)
        func put(_ at: Int, _ word: UInt32) {
            withUnsafeBytes(of: word.littleEndian) { bytes.replaceSubrange(at..<(at + 4), with: $0) }
        }
        put(0, 0xfeedfacf); put(4, 0x0100000c); put(12, 2)
        put(16, 3); put(20, 200)
        put(32, 0x19); put(36, 152); put(96, 1)
        bytes.replaceSubrange(104..<110, with: "__text".utf8)
        put(144, 4); put(152, 256)
        put(184, 0x32); put(188, 24); put(192, 2); put(196, 17 << 16)
        put(208, 0x80000028); put(212, 24); put(216, 256)
        return bytes
    }

    private func makeFixtureIPA(in dir: URL, filename: String = "Demo.ipa", bundleID: String = "local.sauger.demo") throws -> URL {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(filename)
        let plist = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": bundleID,
            "CFBundlePackageType": "APPL",
            "CFBundleExecutable": "Demo",
            "CFBundleVersion": "1",
            "CFBundleShortVersionString": "1.0"
        ], format: .binary, options: 0)
        var zip = try NativeZip(url)
        try zip.add("Payload/Demo.app/Demo", minimalMachO(), executable: true)
        try zip.add("Payload/Demo.app/Info.plist", plist)
        _ = try zip.finish()
        return url
    }

    // MARK: - 1. New Container Layout & Strict Non-Misclassification

    func testNewContainerLayoutAndStrictNonMisclassification() async throws {
        let store = try ProjectStore(documents: docs)
        let created = try await store.createProject("Alpha", initialCommitAuthor: nil)

        XCTAssertEqual(created.id, "Alpha")
        XCTAssertEqual(created.containerURL.lastPathComponent, "Alpha")
        XCTAssertEqual(created.url.lastPathComponent, "main")
        XCTAssertEqual(created.url.deletingLastPathComponent().path, created.containerURL.path)

        // Visible real subdirectories in Files app container
        for sub in ["git", "main", "Builds", "IPA"] {
            XCTAssertTrue(ProjectLayout.isDirectory(created.containerURL.appendingPathComponent(sub)), "Missing \(sub)")
        }
        XCTAssertFalse(ProjectLayout.entryExists(created.containerURL.appendingPathComponent(".git")))
        XCTAssertEqual(
            try String(contentsOf: created.url.appendingPathComponent(".git"), encoding: .utf8),
            "gitdir: ../git\n"
        )
        XCTAssertEqual(
            try String(contentsOf: created.containerURL.appendingPathComponent("git/HEAD"), encoding: .utf8),
            "ref: refs/heads/main\n"
        )
        XCTAssertEqual(try Workspace(created.url).read("README.md"), "# Alpha\n")

        // Fixture A: Legacy `.git/` repo that ALREADY contains user subdirectories named git/, main/, Builds/, IPA/
        let legacyWithSameNames = store.root.appendingPathComponent("LegacyOverlap", isDirectory: true)
        try fm.createDirectory(at: legacyWithSameNames.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        try "ref: refs/heads/develop\n".write(to: legacyWithSameNames.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8)
        for sub in ["git", "main", "Builds", "IPA"] {
            try fm.createDirectory(at: legacyWithSameNames.appendingPathComponent(sub), withIntermediateDirectories: true)
            try "user file\n".write(to: legacyWithSameNames.appendingPathComponent("\(sub)/file.txt"), atomically: true, encoding: .utf8)
        }
        // Even with a decoy `git/HEAD` and `main/.git`, `<container>/.git` exists -> MUST stay `.legacyGit`!
        try "ref: refs/heads/main\n".write(to: legacyWithSameNames.appendingPathComponent("git/HEAD"), atomically: true, encoding: .utf8)
        try "gitdir: ../git\n".write(to: legacyWithSameNames.appendingPathComponent("main/.git"), atomically: true, encoding: .utf8)

        // Fixture B: Plain folder containing git/, main/, Builds/, IPA/ without valid split gitdir pointer
        let plainWithSameNames = store.root.appendingPathComponent("PlainOverlap", isDirectory: true)
        for sub in ["git", "main", "Builds", "IPA"] {
            try fm.createDirectory(at: plainWithSameNames.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        try "ref: refs/heads/main\n".write(to: plainWithSameNames.appendingPathComponent("git/HEAD"), atomically: true, encoding: .utf8)
        try "[core]\n\tbare = false\n".write(to: plainWithSameNames.appendingPathComponent("git/config"), atomically: true, encoding: .utf8)
        try "hello\n".write(to: plainWithSameNames.appendingPathComponent("main/index.swift"), atomically: true, encoding: .utf8)

        // Fixture C: Plain folder with malicious `main/.git` pointer escaping container
        let badPointer = store.root.appendingPathComponent("BadPointer", isDirectory: true)
        try fm.createDirectory(at: badPointer.appendingPathComponent("git/objects"), withIntermediateDirectories: true)
        try fm.createDirectory(at: badPointer.appendingPathComponent("main"), withIntermediateDirectories: true)
        try "ref: refs/heads/main\n".write(to: badPointer.appendingPathComponent("git/HEAD"), atomically: true, encoding: .utf8)
        try "gitdir: ../../Alpha/git\n".write(to: badPointer.appendingPathComponent("main/.git"), atomically: true, encoding: .utf8)

        // Fixture D: Legacy `.git/` project literally named "main" directly under `项目/`
        let legacyMainNamed = store.root.appendingPathComponent("main", isDirectory: true)
        try fm.createDirectory(at: legacyMainNamed.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        try "ref: refs/heads/trunk\n".write(to: legacyMainNamed.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8)

        // Fixture E: Legacy linked worktree
        let linkedWT = store.root.appendingPathComponent("LegacyWT", isDirectory: true)
        try fm.createDirectory(at: linkedWT, withIntermediateDirectories: true)
        try "gitdir: ../LegacyOverlap/.git/worktrees/wt1\n".write(to: linkedWT.appendingPathComponent(".git"), atomically: true, encoding: .utf8)

        let listed = Dictionary(uniqueKeysWithValues: try store.projects().map { ($0.id, $0) })

        let pAlpha = try XCTUnwrap(listed["Alpha"])
        XCTAssertEqual(pAlpha.layout, .containerGit)
        XCTAssertTrue(pAlpha.isRepository)
        XCTAssertEqual(pAlpha.url.lastPathComponent, "main")

        let pLegacy = try XCTUnwrap(listed["LegacyOverlap"])
        XCTAssertEqual(pLegacy.layout, .legacyGit)
        XCTAssertTrue(pLegacy.isRepository)
        XCTAssertEqual(pLegacy.url.standardizedFileURL.path, legacyWithSameNames.standardizedFileURL.path)

        let pPlain = try XCTUnwrap(listed["PlainOverlap"])
        XCTAssertEqual(pPlain.layout, .plainFolder)
        XCTAssertFalse(pPlain.isRepository)
        XCTAssertEqual(pPlain.url.standardizedFileURL.path, plainWithSameNames.standardizedFileURL.path)

        let pBad = try XCTUnwrap(listed["BadPointer"])
        XCTAssertEqual(pBad.layout, .plainFolder)
        XCTAssertFalse(pBad.isRepository)

        let pMainNamed = try XCTUnwrap(listed["main"])
        XCTAssertEqual(pMainNamed.layout, .legacyGit)
        XCTAssertEqual(ProjectLayout.projectID(for: pMainNamed.url), "main")

        let pLinked = try XCTUnwrap(listed["LegacyWT"])
        XCTAssertEqual(pLinked.layout, .legacyLinkedWorktree)
        XCTAssertTrue(pLinked.isRepository)
    }

    // MARK: - 2. Real Git Read/Write, Clone Container Assembly & Real Branch Display

    func testRealGitReadWriteCloneAndDynamicBranchDisplay() async throws {
        let store = try ProjectStore(documents: docs)
        let created = try await store.createProject("RealRepo", initialCommitAuthor: nil)

        // Real git CLI operations directly inside `<container>/main`
        _ = try runGit(["add", "README.md"], in: created.url)
        _ = try runGit(["commit", "-m", "initial commit"], in: created.url)
        _ = try runGit(["checkout", "-b", "develop"], in: created.url)
        try "print(\"hello\")\n".write(to: created.url.appendingPathComponent("App.swift"), atomically: true, encoding: .utf8)
        _ = try runGit(["add", "App.swift"], in: created.url)
        _ = try runGit(["commit", "-m", "add app"], in: created.url)

        XCTAssertEqual(try runGit(["branch", "--show-current"], in: created.url), "develop")
        let logOutput = try runGit(["log", "--oneline"], in: created.url)
        XCTAssertTrue(logOutput.contains("initial commit"))
        XCTAssertTrue(logOutput.contains("add app"))

        // Sidebar displays actual Git branch ("develop"), NEVER hardcoded "master", while folder stays `main`
        let projects = try store.projects()
        let probe = ProjectWorktreeGrouper.Probe(
            listWorktrees: { _, _ in [] },
            validateMetadata: { try GitWorktrees.verifyMetadata($0) { _, _ in [] } },
            readBranch: { url in
                guard let gitDir = ProjectLayout.descriptor(for: url).gitDirURL else { return (nil, false) }
                return ProjectLayout.readMainHead(gitDir: gitDir)
            }
        )
        let groups = ProjectWorktreeGrouper.group(projects: projects, projectsRoot: store.root, probe: probe)
        let group = try XCTUnwrap(groups.first { $0.id == "RealRepo" })
        XCTAssertEqual(group.mainWorktree.url.lastPathComponent, "main")
        XCTAssertEqual(group.mainWorktree.actualBranch, "develop")
        XCTAssertEqual(group.mainWorktree.displayName, "develop")
        XCTAssertNotEqual(group.mainWorktree.displayName, "master")

        // Clone into container layout via real git clone + ProjectStore.assembleContainer
        let bareRemote = root.appendingPathComponent("origin.git", isDirectory: true)
        try fm.createDirectory(at: bareRemote, withIntermediateDirectories: true)
        _ = try runGit(["init", "--bare"], in: bareRemote)
        _ = try runGit(["remote", "add", "origin", bareRemote.path], in: created.url)
        _ = try runGit(["push", "origin", "develop"], in: created.url)
        _ = try runGit(["symbolic-ref", "HEAD", "refs/heads/develop"], in: bareRemote)

        let scratch = root.appendingPathComponent("clone-scratch", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        let checkout = scratch.appendingPathComponent("checkout", isDirectory: true)
        _ = try runGit(["clone", bareRemote.path, checkout.path], in: scratch)

        let assembled = store.root.appendingPathComponent("ClonedApp", isDirectory: true)
        try ProjectStore.assembleContainer(fromCheckedOutRepo: checkout, into: assembled)

        let clonedProject = try store.project(named: "ClonedApp")
        XCTAssertEqual(clonedProject.layout, .containerGit)
        XCTAssertEqual(clonedProject.url.lastPathComponent, "main")
        XCTAssertEqual(try runGit(["branch", "--show-current"], in: clonedProject.url), "develop")
        XCTAssertEqual(try runGit(["status", "--porcelain"], in: clonedProject.url), "")
        XCTAssertTrue((try runGit(["log", "--oneline"], in: clonedProject.url)).contains("add app"))
        XCTAssertEqual(try runGit(["remote", "get-url", "origin"], in: clonedProject.url), bareRemote.path)
        XCTAssertTrue(ProjectLayout.isDirectory(clonedProject.containerURL.appendingPathComponent("Builds")))
        XCTAssertTrue(ProjectLayout.isDirectory(clonedProject.containerURL.appendingPathComponent("IPA")))
    }

    // MARK: - 3. Cross-Project Isolation (Multiple Projects Sharing `main/`)

    func testCrossProjectIsolationWhenMultipleProjectsUseMainWorktreeDir() async throws {
        let store = try ProjectStore(documents: docs)
        let alpha = try await store.createProject("Alpha", initialCommitAuthor: nil)
        let beta = try await store.createProject("Beta", initialCommitAuthor: nil)

        // Both worktree URLs end in `/main`
        XCTAssertEqual(alpha.url.lastPathComponent, "main")
        XCTAssertEqual(beta.url.lastPathComponent, "main")

        // Distinct branches in git/HEAD
        try "ref: refs/heads/feat/alpha\n".write(
            to: alpha.containerURL.appendingPathComponent("git/HEAD"), atomically: true, encoding: .utf8
        )
        try "ref: refs/heads/release/beta\n".write(
            to: beta.containerURL.appendingPathComponent("git/HEAD"), atomically: true, encoding: .utf8
        )

        // Project IDs, ComponentCore keys, WorkerApprovals IDs must never collapse to "main"
        XCTAssertEqual(ProjectLayout.projectID(for: alpha.url), "Alpha")
        XCTAssertEqual(ProjectLayout.projectID(for: beta.url), "Beta")
        XCTAssertEqual(WorkerApprovals.projectID(for: alpha.url), "Alpha")
        XCTAssertEqual(WorkerApprovals.projectID(for: beta.url), "Beta")

        let wsAlpha = try Workspace(alpha.url)
        let wsBeta = try Workspace(beta.url)
        XCTAssertEqual(ComponentCore.projectKey(for: wsAlpha), "Alpha")
        XCTAssertEqual(ComponentCore.projectKey(for: wsBeta), "Beta")

        // ProjectDirectoryTools returns distinct IDs & branches without leaking paths
        let listRaw = try await ProjectDirectoryTools.run(
            "project_list", [:], store: store, current: "Alpha", review: { _ in "ok" }
        )
        let listObj = try object(listRaw)
        let listedItems = try XCTUnwrap(listObj["projects"] as? [Object])
        XCTAssertEqual(listedItems.compactMap { $0["id"] as? String }, ["Alpha", "Beta"])
        XCTAssertEqual(listedItems.first { $0["id"] as? String == "Alpha" }?["branch"] as? String, "feat/alpha")
        XCTAssertEqual(listedItems.first { $0["id"] as? String == "Beta" }?["branch"] as? String, "release/beta")
        XCTAssertFalse(listRaw.contains(store.root.path))

        // Signing configuration isolation
        let signingStore = ProjectSigningStore(directory: support.appendingPathComponent("signing"))
        var cfgAlpha = signingStore.load(workspaceRoot: alpha.url)
        cfgAlpha.autoSignEnabled = true
        cfgAlpha.bundleIdentifierOverride = "com.example.alpha"
        try signingStore.save(cfgAlpha)

        let reloadedAlpha = signingStore.load(workspaceRoot: alpha.url)
        let reloadedBeta = signingStore.load(workspaceRoot: beta.url)
        XCTAssertTrue(reloadedAlpha.autoSignEnabled)
        XCTAssertEqual(reloadedAlpha.bundleIdentifierOverride, "com.example.alpha")
        XCTAssertFalse(reloadedBeta.autoSignEnabled)
        XCTAssertNil(reloadedBeta.bundleIdentifierOverride)

        // ProjectMemory isolation
        let endpoint = URL(string: "https://relay.example.invalid/v1")!
        let memDir = support.appendingPathComponent("memory")
        let memAlpha = try ProjectMemory(root: alpha.url, endpoint: endpoint, directory: memDir)
        let memBeta = try ProjectMemory(root: beta.url, endpoint: endpoint, directory: memDir)
        var profA = try memAlpha.load()
        profA.notes = "Alpha secret architecture note"
        try memAlpha.save(profA, replacing: ProjectMemory.Profile())
        XCTAssertEqual(try memAlpha.load().notes, "Alpha secret architecture note")
        XCTAssertEqual(try memBeta.load().notes, "")

        // BotWorkspace binding isolation
        let botStore = BotStore(directory: support.appendingPathComponent("bots"))
        let botA = BotIdentity(name: "BotAlpha", avatar: "mascot:A1")
        let botB = BotIdentity(name: "BotBeta", avatar: "mascot:B1")
        try botStore.upsert(botA)
        try botStore.upsert(botB)
        _ = try BotWorkspace.bind(
            botID: botA.id,
            target: BotWorkspaceTarget(folderID: "Alpha", projectID: "Alpha", isMainWorktree: true, isRepository: true),
            projectStore: store, store: botStore
        )
        _ = try BotWorkspace.bind(
            botID: botB.id,
            target: BotWorkspaceTarget(folderID: "Beta", projectID: "Beta", isMainWorktree: true, isRepository: true),
            projectStore: store, store: botStore
        )
        let resA = BotWorkspace.resolve(botID: botA.id, store: botStore, projectStore: store, filesDirectory: support)
        let resB = BotWorkspace.resolve(botID: botB.id, store: botStore, projectStore: store, filesDirectory: support)
        XCTAssertEqual(resA.scopeProjectID, "Alpha")
        XCTAssertEqual(resB.scopeProjectID, "Beta")
        XCTAssertNotEqual(resA.boundProjectRoot, resB.boundProjectRoot)

        // TurnSnapshot isolation
        let snapDir = support.appendingPathComponent("snapshots")
        let snapA = try TurnSnapshot.begin(root: alpha.url, conversation: "chat-shared-id", directory: snapDir)
        try "alpha-edited\n".write(to: alpha.url.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let editsA = try snapA.finish()
        XCTAssertEqual(editsA.map(\.path), ["README.md"])
        XCTAssertNotNil(try TurnSnapshot.latest(root: alpha.url, conversation: "chat-shared-id", directory: snapDir))
        XCTAssertNil(try TurnSnapshot.latest(root: beta.url, conversation: "chat-shared-id", directory: snapDir))

        // IPA & LocalRunSessionRegistry isolation
        let registry = LocalRunSessionRegistry()
        let ipaStore = IPAContainerStore(base: support.appendingPathComponent("ipas"), registry: registry)
        let pickedIPA = try makeFixtureIPA(in: root.appendingPathComponent("picked"), filename: "Alpha.ipa", bundleID: "com.example.alpha")
        let importedAlpha = try await ipaStore.importPickedFile(pickedIPA, in: wsAlpha)
        let alphaIPAs = try await ipaStore.list(in: wsAlpha)
        let betaIPAs = try await ipaStore.list(in: wsBeta)
        XCTAssertEqual(alphaIPAs.map(\.id), [importedAlpha.id])
        XCTAssertTrue(betaIPAs.isEmpty)
        let runA = registry.create(
            action: "native_compile", mode: .nativeCompile, stage: .completed,
            workspaceRoot: alpha.url, projectName: ProjectLayout.projectID(for: alpha.url),
            targetPath: ".", bundleID: "com.example.alpha"
        )
        XCTAssertEqual(runA.projectName, "Alpha")
        XCTAssertThrowsError(try registry.record(runID: runA.id, workspaceRoot: beta.url))

        #if canImport(SQLite3)
        // Journal & ProjectChatReader isolation across Alpha vs Beta
        let journalDir = support.appendingPathComponent("j", isDirectory: true)
        try fm.createDirectory(at: journalDir, withIntermediateDirectories: true)
        let docsURL = docs!
        let endpointString = endpoint.absoluteString
        let (rawChatsA, rawChatsB) = try await { @MainActor () async throws -> (String, String) in
            let localStore = try ProjectStore(documents: docsURL)
            let journal = try Journal(directory: journalDir)
            let scopeA = ["Alpha", endpointString, "gpt-test"].joined(separator: "\n")
            let scopeB = ["Beta", endpointString, "gpt-test"].joined(separator: "\n")
            let chatA = try journal.createDetached(scope: scopeA, title: "Alpha Chat")
            let chatB = try journal.createDetached(scope: scopeB, title: "Beta Chat")
            XCTAssertNotEqual(chatA, chatB)

            let a = try await ProjectChatReader.run(
                "chat_list", ["project": "Alpha"], store: localStore, journal: journal,
                endpoint: endpointString, model: "gpt-test", review: { _ in "ok" }
            )
            let b = try await ProjectChatReader.run(
                "chat_list", ["project": "Beta"], store: localStore, journal: journal,
                endpoint: endpointString, model: "gpt-test", review: { _ in "ok" }
            )
            return (a, b)
        }()
        XCTAssertTrue(rawChatsA.contains("Alpha Chat"))
        XCTAssertFalse(rawChatsA.contains("Beta Chat"))
        XCTAssertTrue(rawChatsB.contains("Beta Chat"))
        XCTAssertFalse(rawChatsB.contains("Alpha Chat"))
        #endif
    }

    // MARK: - 4. Security Boundaries (Git Metadata & Artifacts Not Exposed as Source)

    func testSecurityBoundariesHideGitAndArtifactsFromModelAndSourceTools() async throws {
        let store = try ProjectStore(documents: docs)
        let created = try await store.createProject("SecureApp", initialCommitAuthor: nil)
        let ws = try Workspace(created.url)

        // Seed files in git/, Builds/, IPA/ and a Swift source in main/
        let buildUUID = UUID().uuidString
        let buildDir = created.containerURL.appendingPathComponent("Builds/NativeBuild-\(buildUUID)", isDirectory: true)
        try fm.createDirectory(at: buildDir, withIntermediateDirectories: true)
        try "binary-marker-BUILD".write(to: buildDir.appendingPathComponent("App"), atomically: true, encoding: .utf8)

        let ipaUUID = UUID().uuidString
        let ipaDir = created.containerURL.appendingPathComponent("IPA/NativeBuild-\(ipaUUID)", isDirectory: true)
        let ipaFile = try makeFixtureIPA(in: ipaDir, filename: "Demo.ipa")
        XCTAssertTrue(fm.fileExists(atPath: ipaFile.path))

        try "import SwiftUI\n@main struct SecureMain: App { var body: some Scene { WindowGroup { Text(\"ok\") } } }\n"
            .write(to: created.url.appendingPathComponent("App.swift"), atomically: true, encoding: .utf8)

        #if !os(Windows)
        // Symlink inside main/ attempting to escape into ../git/config and ../IPA
        try fm.createSymbolicLink(
            at: created.url.appendingPathComponent("leak-git"),
            withDestinationURL: created.containerURL.appendingPathComponent("git/config")
        )
        try fm.createSymbolicLink(
            at: created.url.appendingPathComponent("leak-ipa"),
            withDestinationURL: created.containerURL.appendingPathComponent("IPA")
        )
        XCTAssertThrowsError(try ws.url("leak-git"))
        XCTAssertThrowsError(try ws.url("leak-ipa/NativeBuild-\(ipaUUID)/Demo.ipa"))
        #endif

        // Ordinary model file tools (`Workspace`) cannot read or traverse `.git`, `../git`, `../Builds`, `../IPA`
        for forbidden in [".git", ".git/config", "../git/config", "../git/HEAD", "../Builds/NativeBuild-\(buildUUID)/App", "../IPA/NativeBuild-\(ipaUUID)/Demo.ipa"] {
            XCTAssertThrowsError(try ws.url(forbidden), "Workspace must reject \(forbidden)")
        }

        let topList = try ws.list(".")
        XCTAssertEqual(topList, ["App.swift", "README.md"])
        let searchResult = try ws.search("repositoryformatversion")
        XCTAssertEqual(searchResult, "")
        let searchBuild = try ws.search("binary-marker-BUILD")
        XCTAssertEqual(searchBuild, "")

        // ProjectTreeModel only exposes worktree source files
        let treeItems = try ProjectTreeModel(root: created.url).visible(expanded: [], search: "")
        XCTAssertEqual(treeItems.map(\.path), ["App.swift", "README.md"])

        // SimulatorScanner only discovers source under main/
        let entries = try SimulatorScanner.scan(workspace: ws)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.entryFile, "App.swift")

        // ProjectArtifacts allows validated Builds/ and IPA/ NativeBuild paths, rejects git/ & traversal
        let resolvedBuild = try ProjectArtifacts.resolveArtifact("Builds/NativeBuild-\(buildUUID)/App", for: ws)
        XCTAssertEqual(resolvedBuild.url.standardizedFileURL.path, buildDir.appendingPathComponent("App").standardizedFileURL.path)
        let resolvedIPA = try ProjectArtifacts.resolveArtifact("IPA/NativeBuild-\(ipaUUID)/Demo.ipa", for: ws)
        XCTAssertEqual(resolvedIPA.url.standardizedFileURL.path, ipaFile.standardizedFileURL.path)

        for badArtifact in ["git/HEAD", "../git/HEAD", "Builds/../git/config", "IPA/arbitrary/Demo.ipa", "Builds/not-a-build/App"] {
            XCTAssertThrowsError(try ProjectArtifacts.resolveArtifact(badArtifact, for: ws), "ProjectArtifacts must reject \(badArtifact)")
        }
    }

    // MARK: - 5. Safe Legacy Migration (Worktrees, Dirty Files, Bindings) & Rollback

    func testSafeLegacyMigrationWithLinkedWorktreesDirtyFilesBindingsAndRollback() async throws {
        let store = try ProjectStore(documents: docs)
        let legacyURL = store.root.appendingPathComponent("LegacyApp", isDirectory: true)
        try fm.createDirectory(at: legacyURL, withIntermediateDirectories: true)

        // Initialize real legacy Git repo on branch `develop` with history, remote, tag, second branch,
        // overlapping subdirs (`main/src.swift`, `git/notes.txt`), legacy `NativeBuild-*`, staged/unstaged/untracked changes.
        _ = try runGit(["init", "-b", "develop"], in: legacyURL)
        _ = try runGit(["remote", "add", "origin", "https://github.com/example/legacy.git"], in: legacyURL)
        try "v1\n".write(to: legacyURL.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: legacyURL.appendingPathComponent("main"), withIntermediateDirectories: true)
        try "let innerMain = 1\n".write(to: legacyURL.appendingPathComponent("main/src.swift"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: legacyURL.appendingPathComponent("git"), withIntermediateDirectories: true)
        try "not git metadata\n".write(to: legacyURL.appendingPathComponent("git/notes.txt"), atomically: true, encoding: .utf8)
        _ = try runGit(["add", "."], in: legacyURL)
        _ = try runGit(["commit", "-m", "legacy commit 1"], in: legacyURL)
        _ = try runGit(["tag", "v1.0.0"], in: legacyURL)
        _ = try runGit(["branch", "feature/keep"], in: legacyURL)

        // Create a real sibling linked worktree under `Documents/项目/LegacyApp-wt`
        let linkedWTURL = store.root.appendingPathComponent("LegacyApp-wt", isDirectory: true)
        _ = try runGit(["worktree", "add", "-b", "wt-branch", linkedWTURL.path], in: legacyURL)
        try "wt dirty\n".write(to: linkedWTURL.appendingPathComponent("wt-note.txt"), atomically: true, encoding: .utf8)

        // Dirty states in main repo: staged new file, unstaged modification, untracked file, legacy NativeBuild IPA
        try "staged content\n".write(to: legacyURL.appendingPathComponent("staged.txt"), atomically: true, encoding: .utf8)
        _ = try runGit(["add", "staged.txt"], in: legacyURL)
        try "v1\nunstaged edit\n".write(to: legacyURL.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try "untracked content\n".write(to: legacyURL.appendingPathComponent("untracked.txt"), atomically: true, encoding: .utf8)
        let legacyBuildID = "NativeBuild-\(UUID().uuidString)"
        _ = try makeFixtureIPA(in: legacyURL.appendingPathComponent(legacyBuildID), filename: "LegacyBuild.ipa", bundleID: "com.example.legacy")

        // Bindings before migration: Bots (on main & linked worktree), Signing, ProjectMemory, legacy App Support IPA
        let botStore = BotStore(directory: support.appendingPathComponent("bots"))
        let mainBot = BotIdentity(name: "MainBot", avatar: "mascot:A1")
        let wtBot = BotIdentity(name: "WTBot", avatar: "mascot:B1")
        try botStore.upsert(mainBot)
        try botStore.upsert(wtBot)
        _ = try BotWorkspace.bind(
            botID: mainBot.id,
            target: BotWorkspaceTarget(folderID: "LegacyApp", projectID: "LegacyApp", isMainWorktree: true, isRepository: true),
            projectStore: store, store: botStore
        )
        _ = try BotWorkspace.bind(
            botID: wtBot.id,
            target: BotWorkspaceTarget(folderID: "LegacyApp-wt", projectID: "LegacyApp", isMainWorktree: false, worktreeAdminName: "LegacyApp-wt", isRepository: true),
            projectStore: store, store: botStore
        )

        let signingStore = ProjectSigningStore(directory: support.appendingPathComponent("signing"))
        var legacySigning = ProjectSigningConfig(
            projectKey: legacyURL.standardizedFileURL.resolvingSymlinksInPath().path,
            autoSignEnabled: true,
            bundleIdentifierOverride: "com.example.legacy"
        )
        legacySigning.requestedEntitlements = ["get-task-allow"]
        try signingStore.save(legacySigning)

        let endpoint = URL(string: "https://relay.example.invalid/v1")!
        let memDir = support.appendingPathComponent("memory")
        let preMem = try ProjectMemory(root: legacyURL, endpoint: endpoint, directory: memDir)
        var memProfile = try preMem.load()
        memProfile.notes = "Remember legacy architecture"
        try preMem.save(memProfile, replacing: ProjectMemory.Profile())

        let ipaStore = IPAContainerStore(base: support.appendingPathComponent("ipa"))
        let legacyWS = try Workspace(legacyURL)
        let preImported = try await ipaStore.importProjectArtifact(
            relativePath: "\(legacyBuildID)/LegacyBuild.ipa", expectedDigest: nil, in: legacyWS
        )

        // Part A: Preflight blocks unsafe states without modifying disk
        let lockFile = legacyURL.appendingPathComponent(".git/index.lock")
        try Data("lock".utf8).write(to: lockFile)
        let lockedPreflight = ProjectMigration.preflight(projectID: "LegacyApp", in: store, botStore: botStore)
        XCTAssertFalse(lockedPreflight.canMigrate)
        XCTAssertTrue(lockedPreflight.summary.contains("index.lock"))
        try fm.removeItem(at: lockFile)

        // Linked worktree itself cannot be directly migrated (guides user to migrate main repo)
        let wtPreflight = ProjectMigration.preflight(projectID: "LegacyApp-wt", in: store, botStore: botStore)
        XCTAssertFalse(wtPreflight.canMigrate)
        XCTAssertEqual(wtPreflight.currentLayout, .legacyLinkedWorktree)

        // Healthy preflight succeeds and detects linked worktree, legacy builds, and overlapping dirs
        let okPreflight = ProjectMigration.preflight(projectID: "LegacyApp", in: store, botStore: botStore)
        XCTAssertTrue(okPreflight.canMigrate, okPreflight.summary)
        XCTAssertEqual(okPreflight.currentBranch, "develop")
        XCTAssertEqual(okPreflight.linkedWorktrees.map(\.folderName), ["LegacyApp-wt"])
        XCTAssertTrue(okPreflight.hasLegacyNativeBuilds)
        XCTAssertTrue(okPreflight.warnings.contains { $0.contains("同名") })

        let preStatus = try runGit(["status", "--porcelain"], in: legacyURL)
        let preWTGitFile = try Data(contentsOf: linkedWTURL.appendingPathComponent(".git"))
        func scope(_ root: URL) -> String {
            ProjectChatCommands.ordinaryScope(folderID: ProjectLayout.projectID(for: root),
                                              endpoint: endpoint.absoluteString, globalModel: "fixture")
        }
        let preScope = scope(legacyURL)
        #if canImport(SQLite3)
        let journal = try Journal(directory: support)
        let chat = try journal.create(scope: preScope)
        try journal.begin("legacy chat", id: chat)
        let recovery = try journal.interrupt(id: chat, draft: "keep draft", reason: .cancelled)
        #endif

        // Part B: Deterministic Rollback at every failure injection stage
        for stage in [
            ProjectMigration.FailureStage.afterStageAssembly,
            .duringWorktreeRewrite,
            .afterSwapBeforeVerification,
            .duringMetadataUpdate
        ] {
            let hooks = ProjectMigration.Hooks(injectFailure: { current in
                if current == stage { throw Failure("injected failure at \(stage.rawValue)") }
            })
            XCTAssertThrowsError(
                try ProjectMigration.migrate(
                    projectID: "LegacyApp", in: store, botStore: botStore, signingStore: signingStore, hooks: hooks
                ),
                "Expected rollback at stage \(stage.rawValue)"
            ) { err in
                XCTAssertTrue(err.localizedDescription.contains("已自动回滚"), err.localizedDescription)
            }

            // Legacy layout, Git state, files, linked worktree, and Bot bindings are 100% restored!
            XCTAssertEqual(ProjectLayout.inspectContainer(legacyURL).layout, .legacyGit, "Stage \(stage.rawValue)")
            XCTAssertEqual(try runGit(["status", "--porcelain"], in: legacyURL), preStatus, "Stage \(stage.rawValue)")
            XCTAssertEqual(try runGit(["branch", "--show-current"], in: legacyURL), "develop", "Stage \(stage.rawValue)")
            XCTAssertEqual(try Data(contentsOf: linkedWTURL.appendingPathComponent(".git")), preWTGitFile, "Stage \(stage.rawValue)")
            XCTAssertEqual(try runGit(["branch", "--show-current"], in: linkedWTURL), "wt-branch", "Stage \(stage.rawValue)")
            XCTAssertTrue(BotWorkspace.resolve(botID: mainBot.id, store: botStore, projectStore: store, filesDirectory: support).isBoundHealthy, "MainBot after rollback \(stage.rawValue)")
            XCTAssertTrue(BotWorkspace.resolve(botID: wtBot.id, store: botStore, projectStore: store, filesDirectory: support).isBoundHealthy, "WTBot after rollback \(stage.rawValue)")
        }

        // Part C: Full Successful Safe Migration
        let migrated = try ProjectMigration.migrate(
            projectID: "LegacyApp",
            in: store,
            botStore: botStore,
            signingStore: signingStore,
            hooks: ProjectMigration.Hooks(verifyGitRepository: { mainURL, _ in
                _ = try self.runGit(["status", "--porcelain"], in: mainURL)
            })
        )
        XCTAssertEqual(migrated.projectID, "LegacyApp")
        XCTAssertEqual(migrated.updatedWorktrees, ["LegacyApp-wt"])
        XCTAssertEqual(migrated.updatedBotBindings, 2)
        XCTAssertTrue(migrated.signingPreserved)
        XCTAssertEqual(scope(migrated.worktreeURL), preScope)
        #if canImport(SQLite3)
        let restored = try journal.restore(scope: scope(migrated.worktreeURL))
        XCTAssertEqual(restored.id, chat)
        XCTAssertEqual(restored.draft, "keep draft")
        XCTAssertEqual(restored.recovery, recovery)
        #endif
        XCTAssertTrue(ProjectLayout.isDirectory(migrated.backupURL.appendingPathComponent("legacy-project/.git")))
        XCTAssertTrue(ProjectLayout.entryExists(migrated.backupURL.appendingPathComponent("committed.json")))
        XCTAssertEqual(try ProjectStore(documents: docs).project(named: "LegacyApp").layout, .containerGit)

        // Verify new container structure and complete Git + file preservation
        XCTAssertEqual(ProjectLayout.inspectContainer(legacyURL).layout, .containerGit)
        XCTAssertEqual(try String(contentsOf: migrated.worktreeURL.appendingPathComponent(".git"), encoding: .utf8), "gitdir: ../git\n")
        XCTAssertEqual(try runGit(["branch", "--show-current"], in: migrated.worktreeURL), "develop")
        XCTAssertEqual(try runGit(["remote", "get-url", "origin"], in: migrated.worktreeURL), "https://github.com/example/legacy.git")
        XCTAssertEqual(try runGit(["status", "--porcelain"], in: migrated.worktreeURL), preStatus)
        XCTAssertTrue((try runGit(["tag", "-l"], in: migrated.worktreeURL)).contains("v1.0.0"))
        XCTAssertTrue((try runGit(["branch", "--list", "feature/keep"], in: migrated.worktreeURL)).contains("feature/keep"))
        XCTAssertEqual(try String(contentsOf: migrated.worktreeURL.appendingPathComponent("main/src.swift"), encoding: .utf8), "let innerMain = 1\n")
        XCTAssertEqual(try String(contentsOf: migrated.worktreeURL.appendingPathComponent("git/notes.txt"), encoding: .utf8), "not git metadata\n")

        // Verify linked worktree uses relative pointers and works with Git + verifyMetadata
        let wtGitContent = try String(contentsOf: linkedWTURL.appendingPathComponent(".git"), encoding: .utf8)
        XCTAssertTrue(wtGitContent.hasPrefix("gitdir: ../LegacyApp/git/worktrees/"), wtGitContent)
        XCTAssertEqual(try runGit(["branch", "--show-current"], in: linkedWTURL), "wt-branch")
        XCTAssertEqual(try String(contentsOf: linkedWTURL.appendingPathComponent("wt-note.txt"), encoding: .utf8), "wt dirty\n")

        // Verify Bot bindings, Signing config, ProjectMemory, legacy NativeBuild, and legacy imported IPA all stay intact!
        let postMainBot = BotWorkspace.resolve(botID: mainBot.id, store: botStore, projectStore: store, filesDirectory: support)
        let postWTBot = BotWorkspace.resolve(botID: wtBot.id, store: botStore, projectStore: store, filesDirectory: support)
        XCTAssertTrue(postMainBot.isBoundHealthy, postMainBot.issueMessage ?? "")
        XCTAssertTrue(postWTBot.isBoundHealthy, postWTBot.issueMessage ?? "")
        XCTAssertEqual(postMainBot.boundProjectRoot?.lastPathComponent, "main")

        let postSigning = signingStore.load(workspaceRoot: migrated.worktreeURL)
        XCTAssertTrue(postSigning.autoSignEnabled)
        XCTAssertEqual(postSigning.bundleIdentifierOverride, "com.example.legacy")
        XCTAssertEqual(postSigning.requestedEntitlements, ["get-task-allow"])

        let postMem = try ProjectMemory(root: migrated.worktreeURL, endpoint: endpoint, directory: memDir)
        XCTAssertEqual(try postMem.load().notes, "Remember legacy architecture")

        let migratedWS = try Workspace(migrated.worktreeURL)
        let postProducts = try await ipaStore.products(in: migratedWS)
        XCTAssertTrue(postProducts.contains { $0.id == "\(legacyBuildID)/LegacyBuild.ipa" })
        let postCopies = try await ipaStore.list(in: migratedWS)
        XCTAssertTrue(postCopies.contains { $0.id == preImported.id })
        try await ipaStore.verify(preImported, in: migratedWS)
    }

    // MARK: - 6. Sandbox Relocation (Changing Container UUID Prefix)

    func testSandboxRelocationKeepsGitWorktreesSigningAndIPAsWorking() async throws {
        let oldContainer = root.appendingPathComponent("Sandbox-OLD-UUID/Documents", isDirectory: true)
        let newContainer = root.appendingPathComponent("Sandbox-NEW-UUID/Documents", isDirectory: true)
        try fm.createDirectory(at: oldContainer, withIntermediateDirectories: true)

        let oldStore = try ProjectStore(documents: oldContainer)
        let created = try await oldStore.createProject("RelocApp", initialCommitAuthor: nil)
        _ = try runGit(["add", "README.md"], in: created.url)
        _ = try runGit(["commit", "-m", "before move"], in: created.url)

        // Create a linked worktree and rewrite its pointers to Sauger's relative format
        let oldWT = oldStore.root.appendingPathComponent("RelocApp-wt", isDirectory: true)
        _ = try runGit(["worktree", "add", "-b", "reloc-branch", oldWT.path], in: created.url)
        let adminDir = created.containerURL.appendingPathComponent("git/worktrees/RelocApp-wt", isDirectory: true)
        try Data("gitdir: ../RelocApp/git/worktrees/RelocApp-wt\n".utf8).write(to: oldWT.appendingPathComponent(".git"), options: .atomic)
        try Data("../..\n".utf8).write(to: adminDir.appendingPathComponent("commondir"), options: .atomic)
        try Data("../../../../RelocApp-wt/.git\n".utf8).write(to: adminDir.appendingPathComponent("gitdir"), options: .atomic)

        // Save signing config (under stable key) and import visible IPA into `RelocApp/IPA/`
        let signingStore = ProjectSigningStore(directory: support.appendingPathComponent("signing-reloc"))
        var signCfg = signingStore.load(workspaceRoot: created.url)
        signCfg.autoSignEnabled = true
        signCfg.bundleIdentifierOverride = "com.example.reloc"
        try signingStore.save(signCfg)

        let ipaStore = IPAContainerStore(base: support.appendingPathComponent("ipa-reloc"))
        let sampleIPA = try makeFixtureIPA(in: root.appendingPathComponent("sample-reloc"), filename: "Reloc.ipa", bundleID: "com.example.reloc")
        let imported = try await ipaStore.importPickedFile(sampleIPA, in: try Workspace(created.url))
        XCTAssertTrue(fm.fileExists(atPath: created.containerURL.appendingPathComponent("IPA/\(imported.id.uuidString)/original.ipa").path))

        // Simulate iOS sandbox UUID prefix change by moving the entire Documents directory!
        try fm.createDirectory(at: newContainer.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: oldContainer, to: newContainer)

        let newStore = try ProjectStore(documents: newContainer)
        let relocProject = try newStore.project(named: "RelocApp")
        let relocWT = try newStore.project(named: "RelocApp-wt")
        XCTAssertEqual(relocProject.layout, .containerGit)
        XCTAssertEqual(relocWT.layout, .legacyLinkedWorktree)

        // Real Git read AND write continue working in BOTH main and linked worktree after move!
        try "after move main\n".write(to: relocProject.url.appendingPathComponent("moved.txt"), atomically: true, encoding: .utf8)
        _ = try runGit(["add", "moved.txt"], in: relocProject.url)
        _ = try runGit(["commit", "-m", "after move main"], in: relocProject.url)
        XCTAssertTrue((try runGit(["log", "--oneline"], in: relocProject.url)).contains("after move main"))

        try "after move wt\n".write(to: relocWT.url.appendingPathComponent("wt-moved.txt"), atomically: true, encoding: .utf8)
        _ = try runGit(["add", "wt-moved.txt"], in: relocWT.url)
        _ = try runGit(["commit", "-m", "after move wt"], in: relocWT.url)
        XCTAssertEqual(try runGit(["branch", "--show-current"], in: relocWT.url), "reloc-branch")

        // GitWorktrees.verifyMetadata succeeds with relative pointers after move
        let mainMeta = try GitWorktrees.verifyMetadata(relocProject.url) { _, _ in [] }
        XCTAssertEqual(mainMeta.standardizedFileURL.resolvingSymlinksInPath().path, relocProject.gitDirURL?.standardizedFileURL.resolvingSymlinksInPath().path)
        let wtMeta = try GitWorktrees.verifyMetadata(relocWT.url) { repo, _ in
            guard repo.standardizedFileURL.resolvingSymlinksInPath().path == relocProject.url.standardizedFileURL.resolvingSymlinksInPath().path else {
                return []
            }
            return [GitWorktrees.Entry(
                name: "RelocApp-wt", folderName: "RelocApp-wt", branch: "reloc-branch",
                detached: false, headSHA: nil, locked: false, valid: true,
                appCreated: true, isSiblingProject: true, clean: true, url: relocWT.url
            )]
        }
        XCTAssertEqual(wtMeta.lastPathComponent, "RelocApp-wt")

        // Signing config survives container UUID rotation
        let loadedSign = signingStore.load(workspaceRoot: relocProject.url)
        XCTAssertTrue(loadedSign.autoSignEnabled)
        XCTAssertEqual(loadedSign.bundleIdentifierOverride, "com.example.reloc")

        // Visible IPA copy survives container UUID rotation & re-exports with verified SHA-256
        let relocWS = try Workspace(relocProject.url)
        let listedIPAs = try await ipaStore.list(in: relocWS)
        XCTAssertEqual(listedIPAs.map(\.id), [imported.id])
        let exported = try await ipaStore.export(imported, in: relocWS)
        XCTAssertEqual(NativeZip.digest(try Data(contentsOf: exported.url)), imported.sha256)
    }

    // MARK: - 7. Container Builds/ & IPA/ Publishing, Import/Export & Legacy Build Compatibility

    func testContainerBuildsAndIPAImportExportAndLegacyNativeBuildCompatibility() async throws {
        let store = try ProjectStore(documents: docs)
        let created = try await store.createProject("BuildApp", initialCommitAuthor: nil)
        let ws = try Workspace(created.url)

        // Publish targets route non-IPA to Builds/ and IPA to IPA/
        let compileFolder = "NativeBuild-\(UUID().uuidString)"
        let compileTarget = try ProjectArtifacts.publishTarget(for: ws, buildFolderName: compileFolder, isIPA: false)
        XCTAssertEqual(compileTarget.relativePrefix, "Builds/\(compileFolder)")
        XCTAssertEqual(compileTarget.baseDir.lastPathComponent, "Builds")

        let packageFolder = "NativeBuild-\(UUID().uuidString)"
        let packageTarget = try ProjectArtifacts.publishTarget(for: ws, buildFolderName: packageFolder, isIPA: true)
        XCTAssertEqual(packageTarget.relativePrefix, "IPA/\(packageFolder)")
        XCTAssertEqual(packageTarget.baseDir.lastPathComponent, "IPA")

        // Create both a new IPA inside `<container>/IPA/NativeBuild-*` and a legacy IPA inside `<container>/main/NativeBuild-*`
        let newIPADir = packageTarget.baseDir.appendingPathComponent(packageFolder, isDirectory: true)
        let newIPAURL = try makeFixtureIPA(in: newIPADir, filename: "NewApp.ipa", bundleID: "com.example.new")
        let newBytes = try Data(contentsOf: newIPAURL)
        let newDigest = NativeZip.digest(newBytes)

        let legacyFolder = "NativeBuild-\(UUID().uuidString)"
        let legacyIPADir = created.url.appendingPathComponent(legacyFolder, isDirectory: true)
        let legacyIPAURL = try makeFixtureIPA(in: legacyIPADir, filename: "LegacyApp.ipa", bundleID: "com.example.old")
        let legacyDigest = NativeZip.digest(try Data(contentsOf: legacyIPAURL))

        let registry = LocalRunSessionRegistry()
        let run = registry.create(
            action: "export_unsigned_ipa", mode: .unsignedExport, stage: .completed,
            workspaceRoot: ws.root, projectName: "BuildApp", targetPath: ".", bundleID: "com.example.new"
        )
        let record = try XCTUnwrap(registry.update(runID: run.id, workspaceRoot: ws.root) {
            $0.ok = true
            $0.artifactPath = "IPA/\(packageFolder)/NewApp.ipa"
            $0.artifactSHA256 = newDigest
        })

        let ipaStore = IPAContainerStore(base: support.appendingPathComponent("ipa-build-test"), registry: registry)

        // Discovers both new IPA/ and legacy main/NativeBuild-* products
        let products = try await ipaStore.products(in: ws)
        XCTAssertEqual(Set(products.map(\.id)), Set(["IPA/\(packageFolder)/NewApp.ipa", "\(legacyFolder)/LegacyApp.ipa"]))

        // Export snapshot verifies SHA-256 against `<container>/IPA/NativeBuild-*`
        let snapshot = try await ipaStore.snapshot(record, in: ws)
        XCTAssertEqual(NativeZip.digest(try Data(contentsOf: snapshot.url)), newDigest)

        // Import both into container's visible `IPA/<UUID>/original.ipa`
        let importedNew = try await ipaStore.importProjectArtifact(
            relativePath: "IPA/\(packageFolder)/NewApp.ipa", expectedDigest: newDigest, in: ws
        )
        let importedLegacy = try await ipaStore.importProjectArtifact(
            relativePath: "\(legacyFolder)/LegacyApp.ipa", expectedDigest: legacyDigest, in: ws
        )
        XCTAssertTrue(importedNew.matchesBuildRecord)
        XCTAssertTrue(fm.fileExists(atPath: created.containerURL.appendingPathComponent("IPA/\(importedNew.id.uuidString)/original.ipa").path))
        XCTAssertTrue(fm.fileExists(atPath: created.containerURL.appendingPathComponent("IPA/\(importedLegacy.id.uuidString)/original.ipa").path))

        // Verify, re-export, and delete
        try await ipaStore.verify(importedNew, in: ws)
        let reexported = try await ipaStore.export(importedNew, in: ws)
        XCTAssertEqual(try Data(contentsOf: reexported.url), newBytes)
        try await ipaStore.delete(importedNew.id, in: ws)
        let remainingIPAs = try await ipaStore.list(in: ws)
        XCTAssertEqual(remainingIPAs.map(\.id), [importedLegacy.id])
    }

    // MARK: - Recovery after interruption, including failures while rolling back

    private func legacyFixture() throws -> (ProjectStore, URL, URL) {
        let store = try ProjectStore(documents: docs, botStore: nil, signingStore: nil)
        let legacy = store.root.appendingPathComponent("Original", isDirectory: true)
        let linked = store.root.appendingPathComponent("Sibling", isDirectory: true)
        try fm.createDirectory(at: legacy, withIntermediateDirectories: false)
        _ = try runGit(["init", "-b", "topic/keep"], in: legacy)
        try Data("committed".utf8).write(to: legacy.appendingPathComponent("note"))
        _ = try runGit(["add", "note"], in: legacy)
        _ = try runGit(["commit", "-m", "first"], in: legacy)
        _ = try runGit(["worktree", "add", "-b", "sibling", linked.path], in: legacy)
        _ = try runGit(["config", "core.worktree", ".."], in: legacy)
        try Data("staged".utf8).write(to: legacy.appendingPathComponent("note"))
        _ = try runGit(["add", "note"], in: legacy)
        try Data("dirty".utf8).write(to: legacy.appendingPathComponent("note"))
        try Data("hidden".utf8).write(to: legacy.appendingPathComponent(".untracked"))
        try Data("sibling".utf8).write(to: linked.appendingPathComponent("dirty"))
        return (store, legacy, linked)
    }

    func testMigrationBeforeFirstMoveAndInsufficientSpaceNeverReplaceOriginals() throws {
        let (store, original, linked) = try legacyFixture()
        let directory = try BotWorkspace.directoryFingerprint(original)
        let git = try BotWorkspace.gitFingerprint(original)
        let pointer = try BotWorkspace.gitFingerprint(linked)
        let config = try Data(contentsOf: original.appendingPathComponent(".git/config"))
        for hooks in [
            ProjectMigration.Hooks(availableBytes: { 8 }),
            ProjectMigration.Hooks(injectFailure: { stage in
                if stage == .beforeFirstMove { throw Failure("before rename") }
            }),
            ProjectMigration.Hooks(injectFailure: { stage in
                if stage == .afterBackupCopy {
                    let base = try ProjectMigration.Backup.base(store.root)
                    let copies = try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
                    for dir in copies where !ProjectLayout.entryExists(dir.appendingPathComponent("not-started.json")) {
                        try Data("bad".utf8).write(to: dir.appendingPathComponent("legacy-project/.untracked"))
                    }
                }
            })
        ] {
            XCTAssertThrowsError(try ProjectMigration.migrate(projectID: "Original", in: store,
                botStore: nil, signingStore: nil, hooks: hooks)) {
                XCTAssertFalse($0.localizedDescription.contains("已自动回滚"))
            }
            XCTAssertEqual(try BotWorkspace.directoryFingerprint(original), directory)
            XCTAssertEqual(try BotWorkspace.gitFingerprint(original), git)
            XCTAssertEqual(try BotWorkspace.gitFingerprint(linked), pointer)
            XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent(".git/config")), config)
            XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent(".untracked")), Data("hidden".utf8))
            XCTAssertTrue(try ProjectMigration.pendingTransactions(root: store.root).isEmpty)
        }
    }

    func testMigrationCrashAndRestartReplaysEveryRenameAndPartialBotUpdates() throws {
        let (store, original, linked) = try legacyFixture()
        let bots = BotStore(directory: support)
        let signing = ProjectSigningStore(directory: support)
        let key = ProjectLayout.stableSigningKey(for: original)
        try signing.save(ProjectSigningConfig(projectKey: original.path, autoSignEnabled: true))
        var originals = [String: BotProjectBinding]()
        for folder in ["Original", "Sibling"] {
            let bot = BotIdentity(name: folder, avatar: "mascot:A1")
            try bots.upsert(bot)
            originals[bot.id] = try BotWorkspace.bind(botID: bot.id,
                target: BotWorkspaceTarget(folderID: folder, projectID: "Original", isMainWorktree: folder == "Original",
                                           worktreeAdminName: folder == "Original" ? nil : folder, isRepository: true),
                projectStore: store, store: bots)
        }
        let config = try Data(contentsOf: original.appendingPathComponent(".git/config"))
        let index = try Data(contentsOf: original.appendingPathComponent(".git/index"))
        let pointer = try BotWorkspace.gitFingerprint(linked)
        let mainID = try BotWorkspace.directoryFingerprint(original)
        let gitID = try BotWorkspace.gitFingerprint(original)
        for stage in [ProjectMigration.FailureStage.beforeFirstMove, .afterGitMove, .afterMainMove,
                      .afterStageAssembly, .afterOriginalParked, .afterLinkedRewrite, .afterSwapBeforeVerification,
                      .afterBotWrite, .duringMetadataUpdate, .beforeRollback, .afterUnpublish,
                      .afterReplacementParked, .afterGitRestored] {
            let hooks = ProjectMigration.Hooks(injectFailure: { current in
                if current == stage { throw ProjectMigration.Interrupted() }
                if current == .duringMetadataUpdate { throw Failure("begin rollback") }
            })
            XCTAssertThrowsError(try ProjectMigration.migrate(projectID: "Original", in: store,
                botStore: bots, signingStore: signing, hooks: hooks)) {
                XCTAssertFalse($0.localizedDescription.contains("已自动回滚"), stage.rawValue)
            }
            let tx = try XCTUnwrap(ProjectMigration.pendingTransactions(root: store.root).first, stage.rawValue)
            XCTAssertEqual(try Data(contentsOf: tx.backup.appendingPathComponent(".git/index")), index)
            XCTAssertEqual(try Data(contentsOf: tx.backup.appendingPathComponent(".untracked")), Data("hidden".utf8))
            let restarted = try ProjectStore(documents: docs, botStore: bots, signingStore: signing)
            XCTAssertEqual(restarted.migrationRecoveryIssues, [], stage.rawValue)
            XCTAssertTrue(try ProjectMigration.pendingTransactions(root: store.root).isEmpty, stage.rawValue)
            XCTAssertEqual(try BotWorkspace.directoryFingerprint(original), mainID)
            XCTAssertEqual(try BotWorkspace.gitFingerprint(original), gitID)
            XCTAssertEqual(try BotWorkspace.gitFingerprint(linked), pointer)
            XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent(".git/config")), config)
            XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent(".git/index")), index)
            XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent("note")), Data("dirty".utf8))
            XCTAssertEqual(try Data(contentsOf: linked.appendingPathComponent("dirty")), Data("sibling".utf8))
            XCTAssertNil(signing.explicitConfig(projectKey: key))
            XCTAssertTrue(signing.load(projectKey: original.path).autoSignEnabled)
            for (id, before) in originals {
                XCTAssertEqual(try BotWorkspace.loadBinding(botID: id, store: bots), before)
                XCTAssertTrue(BotWorkspace.resolve(botID: id, store: bots, projectStore: restarted).isBoundHealthy)
            }
        }
        XCTAssertEqual(try runGit(["show", ":note"], in: original), "staged")
        XCTAssertEqual(try runGit(["branch", "--show-current"], in: linked), "sibling")
    }

    func testMigrationSameNameConflictKeepsBothDirectoriesUntilRetry() throws {
        let (store, original, _) = try legacyFixture()
        let originalID = try BotWorkspace.directoryFingerprint(original)
        try fm.createDirectory(at: store.root.appendingPathComponent("Other"), withIntermediateDirectories: false)
        let hooks = ProjectMigration.Hooks(injectFailure: { stage in
            if stage == .afterMainMove {
                try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
                try Data("new owner".utf8).write(to: original.appendingPathComponent("keep"))
            }
        })
        XCTAssertThrowsError(try ProjectMigration.migrate(projectID: "Original", in: store,
            botStore: nil, signingStore: nil, hooks: hooks)) {
            XCTAssertTrue($0.localizedDescription.contains("恢复未完成"), $0.localizedDescription)
            XCTAssertFalse($0.localizedDescription.contains("已自动回滚"))
        }
        let tx = try XCTUnwrap(ProjectMigration.pendingTransactions(root: store.root).first)
        let blocked = try ProjectStore(documents: docs, botStore: nil, signingStore: nil)
        XCTAssertEqual(blocked.migrationRecoveryIssues.count, 1)
        XCTAssertEqual(try blocked.projects().map(\.id), ["Other"])
        XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent("keep")), Data("new owner".utf8))
        XCTAssertEqual(try BotWorkspace.directoryFingerprint(tx.stage.appendingPathComponent("main")), originalID)
        try ProjectMigration.Backup.compare(tx.stage.appendingPathComponent("main"), tx.backup)
        try fm.moveItem(at: original, to: store.root.appendingPathComponent("NewOwner"))
        let restarted = try ProjectStore(documents: docs, botStore: nil, signingStore: nil)
        XCTAssertTrue(restarted.migrationRecoveryIssues.isEmpty)
        XCTAssertEqual(try BotWorkspace.directoryFingerprint(original), originalID)
        XCTAssertEqual(try runGit(["show", ":note"], in: original), "staged")
        XCTAssertEqual(try Data(contentsOf: store.root.appendingPathComponent("NewOwner/keep")), Data("new owner".utf8))
    }

    func testMigrationRejectsReplacedLinkedPointerAndRetainsParkedOriginal() throws {
        let (store, original, linked) = try legacyFixture()
        let pointer = linked.appendingPathComponent(".git")
        let before = try BotWorkspace.gitFingerprint(linked)
        let hooks = ProjectMigration.Hooks(injectFailure: { stage in
            if stage == .afterLinkedRewrite {
                try Data("external edit".utf8).write(to: pointer, options: .atomic)
                throw Failure("stop")
            }
        })
        XCTAssertThrowsError(try ProjectMigration.migrate(projectID: "Original", in: store,
            botStore: nil, signingStore: nil, hooks: hooks)) {
            XCTAssertTrue($0.localizedDescription.contains("恢复未完成"), $0.localizedDescription)
        }
        XCTAssertEqual(try Data(contentsOf: pointer), Data("external edit".utf8))
        let tx = try XCTUnwrap(ProjectMigration.pendingTransactions(root: store.root).first)
        XCTAssertTrue(ProjectLayout.isDirectory(tx.stage.appendingPathComponent("git")))
        XCTAssertTrue(ProjectLayout.isDirectory(tx.backup.appendingPathComponent(".git")))
        try fm.moveItem(at: pointer, to: linked.appendingPathComponent("saved"))
        XCTAssertTrue(try ProjectMigration.recoverPending(root: store.root, botStore: nil, signingStore: nil).isEmpty)
        XCTAssertEqual(try BotWorkspace.gitFingerprint(linked), before)
        XCTAssertEqual(try runGit(["show", ":note"], in: original), "staged")
    }

    func testMigrationPublishedContainerReplacedByAnotherProjectDoesNotTouchIt() throws {
        let (store, original, _) = try legacyFixture()
        let movedAside = support.appendingPathComponent("moved")
        let mainID = try BotWorkspace.directoryFingerprint(original)
        let hooks = ProjectMigration.Hooks(injectFailure: { stage in
            if stage == .afterSwapBeforeVerification {
                try FileManager.default.moveItem(at: original, to: movedAside)
                try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
                try Data("other".utf8).write(to: original.appendingPathComponent("note"))
            }
        })
        XCTAssertThrowsError(try ProjectMigration.migrate(projectID: "Original", in: store, botStore: nil,
                                                         signingStore: nil, hooks: hooks)) {
            XCTAssertTrue($0.localizedDescription.contains("恢复未完成"), $0.localizedDescription)
        }
        XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent("note")), Data("other".utf8))
        XCTAssertEqual(try BotWorkspace.directoryFingerprint(movedAside.appendingPathComponent("main")), mainID)
        let tx = try XCTUnwrap(ProjectMigration.pendingTransactions(root: store.root).first)
        XCTAssertEqual(try Data(contentsOf: tx.backup.appendingPathComponent("note")), Data("dirty".utf8))
        try fm.moveItem(at: original, to: support.appendingPathComponent("other"))
        try fm.moveItem(at: movedAside, to: original)
        XCTAssertTrue(try ProjectMigration.recoverPending(root: store.root, botStore: nil, signingStore: nil).isEmpty)
        XCTAssertEqual(try BotWorkspace.directoryFingerprint(original), mainID)
    }

    func testMigrationSigningAndBotRecoveryConflictsAreReportedWithoutOverwritingNewValues() throws {
        let (store, original, _) = try legacyFixture()
        let bots = BotStore(directory: support)
        let signing = ProjectSigningStore(directory: support)
        let key = ProjectLayout.stableSigningKey(for: original)
        try signing.save(ProjectSigningConfig(projectKey: original.path, autoSignEnabled: true))
        let bot = BotIdentity(name: "Keeper", avatar: "mascot:A1")
        try bots.upsert(bot)
        let old = try BotWorkspace.bind(botID: bot.id, target: BotWorkspaceTarget(
            folderID: "Original", projectID: "Original", isMainWorktree: true, isRepository: true),
            projectStore: store, store: bots)
        let hooks = ProjectMigration.Hooks(injectFailure: { stage in
            if stage == .duringMetadataUpdate {
                try signing.save(ProjectSigningConfig(projectKey: key, bundleIdentifierOverride: "com.example.new"))
                try BotWorkspace.unbind(botID: bot.id, store: bots)
                throw Failure("simulated conflicting writes")
            }
        })
        XCTAssertThrowsError(try ProjectMigration.migrate(projectID: "Original", in: store, botStore: bots,
                                                         signingStore: signing, hooks: hooks)) {
            XCTAssertTrue($0.localizedDescription.contains("恢复未完成"))
            XCTAssertTrue($0.localizedDescription.contains("签名"))
            XCTAssertTrue($0.localizedDescription.contains("Bot"))
            XCTAssertFalse($0.localizedDescription.contains("已自动回滚"))
        }
        let restarted = try ProjectStore(documents: docs, botStore: bots, signingStore: signing)
        XCTAssertEqual(restarted.migrationRecoveryIssues.count, 1)
        XCTAssertEqual(signing.load(projectKey: key).bundleIdentifierOverride, "com.example.new")
        XCTAssertNil(try BotWorkspace.loadBinding(botID: bot.id, store: bots))
        let tx = try XCTUnwrap(ProjectMigration.pendingTransactions(root: store.root).first)
        XCTAssertEqual(tx.record.bots[bot.id], old)
        XCTAssertEqual(tx.record.signing?.config.autoSignEnabled, true)
        try ProjectMigration.Backup.compare(original, tx.backup)
    }
}
