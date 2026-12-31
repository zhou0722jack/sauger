import XCTest
import Foundation
@testable import SaugerCore

final class ComponentCoreTests: XCTestCase {

    // MARK: - Test Fixtures & Helpers

    private static let allHostCapabilities: Set<ComponentHostCapability> = Set(ComponentHostCapability.allCases)
    private static let validWasmStub = Data([0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00])

    private struct ZipInputEntry {
        let name: String
        let data: Data
        let mode: UInt32
        let flags: UInt16

        init(name: String, data: Data, mode: UInt32 = 0o100644, flags: UInt16 = 0x0800) {
            self.name = name
            self.data = data
            self.mode = mode
            self.flags = flags
        }

        static func text(_ name: String, _ content: String) -> ZipInputEntry {
            ZipInputEntry(name: name, data: Data(content.utf8))
        }

        static func symlink(_ name: String, target: String) -> ZipInputEntry {
            ZipInputEntry(name: name, data: Data(target.utf8), mode: 0o120777)
        }
    }

    private func tempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sauger-comp-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeCore(
        root: URL,
        hostCapabilities: Set<ComponentHostCapability> = allHostCapabilities
    ) -> (core: ComponentCore, docs: URL, support: URL, secrets: InMemoryComponentSecretBackend) {
        let docs = root.appendingPathComponent("Documents", isDirectory: true)
        let support = root.appendingPathComponent("Support", isDirectory: true)
        let backend = InMemoryComponentSecretBackend()
        let statuses = ComponentHostCapability.allCases.map { cap in
            HostCapabilityStatus(capability: cap, available: hostCapabilities.contains(cap), detail: cap.rawValue)
        }
        let core = ComponentCore(
            documentsDirectory: docs,
            supportDirectory: support,
            secretVault: ComponentSecretVault(backend: backend),
            hostCapabilitiesProvider: { statuses }
        )
        return (core, docs, support, backend)
    }

    /// Pure-Swift Store-mode ZIP32 builder for deterministic component archive tests.
    private func buildZip(at url: URL, entries: [ZipInputEntry], addChecksums: Bool = false) throws {
        var finalEntries = entries
        if addChecksums {
            let lines = entries
                .filter { !$0.name.hasSuffix("/") && $0.name != "checksums.sha256" }
                .sorted { $0.name < $1.name }
                .map { "\(NativeZip.digest($0.data))  \($0.name)" }
            let body = lines.joined(separator: "\n") + "\n"
            finalEntries.append(.text("checksums.sha256", body))
        }

        var out = Data()
        struct CentralRecord {
            let name: Data
            let header: Data
            let offset: UInt32
            let mode: UInt32
        }
        var records = [CentralRecord]()

        func appendU16(_ d: inout Data, _ v: UInt16) {
            withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) }
        }
        func appendU32(_ d: inout Data, _ v: UInt32) {
            withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) }
        }

        for entry in finalEntries {
            let nameBytes = Data(entry.name.utf8)
            let crc = SafeZipExtractor.crc32(entry.data)
            let size = UInt32(entry.data.count)
            var hdr = Data()
            appendU16(&hdr, 20)
            appendU16(&hdr, entry.flags)
            appendU16(&hdr, 0) // Store
            appendU16(&hdr, 0)
            appendU16(&hdr, 33)
            appendU32(&hdr, crc)
            appendU32(&hdr, size)
            appendU32(&hdr, size)
            appendU16(&hdr, UInt16(nameBytes.count))
            appendU16(&hdr, 0)

            let offset = UInt32(out.count)
            appendU32(&out, 0x04034b50)
            out.append(hdr)
            out.append(nameBytes)
            out.append(entry.data)

            records.append(CentralRecord(name: nameBytes, header: hdr, offset: offset, mode: entry.mode))
        }

        let cdOffset = UInt32(out.count)
        var cd = Data()
        for r in records {
            appendU32(&cd, 0x02014b50)
            appendU16(&cd, 0x0314) // Unix creator
            cd.append(r.header)
            appendU16(&cd, 0)
            appendU16(&cd, 0)
            appendU16(&cd, 0)
            appendU32(&cd, r.mode << 16)
            appendU32(&cd, r.offset)
            cd.append(r.name)
        }
        out.append(cd)
        appendU32(&out, 0x06054b50)
        appendU32(&out, 0)
        appendU16(&out, UInt16(records.count))
        appendU16(&out, UInt16(records.count))
        appendU32(&out, UInt32(cd.count))
        appendU32(&out, cdOffset)
        appendU16(&out, 0)

        try out.write(to: url, options: .atomic)
    }

    private func packDirectoryToZip(_ dir: URL, to zipURL: URL) throws {
        let fm = FileManager.default
        let canonical = dir.resolvingSymlinksInPath()
        let baseParts = canonical.pathComponents
        guard let enumerator = fm.enumerator(
            at: canonical,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey]
        ) else {
            throw Failure("Cannot enumerate \(dir.path)")
        }
        var items = [ZipInputEntry]()
        for case let file as URL in enumerator {
            let vals = try file.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            guard vals.isRegularFile == true else { continue }
            let rel = file.pathComponents.dropFirst(baseParts.count).joined(separator: "/")
            if SafeZipExtractor.shouldIgnoreMetadataPath(rel) { continue }
            items.append(ZipInputEntry(name: rel, data: try Data(contentsOf: file)))
        }
        items.sort { $0.name < $1.name }
        try buildZip(at: zipURL, entries: items, addChecksums: false)
    }

    private func skillManifestJSON(
        id: String = "test.swift-skill",
        version: String = "1.0.0",
        permissions: [String] = [],
        checksums: String? = "checksums.sha256"
    ) -> String {
        let csLine = checksums.map { "\"checksums\": \"\($0)\"," } ?? ""
        let perms = permissions.map { "\"\($0)\"" }.joined(separator: ", ")
        return """
        {
          "format": "sauger.component.skill/v1",
          "id": "\(id)",
          "name": "测试 Swift 规范",
          "version": "\(version)",
          "summary": "用于验证技能组件的规范样例",
          "author": "Test",
          "license": "MIT",
          "min_sauger_version": "1.2.0",
          "permissions": [\(perms)],
          \(csLine)
          "skill": {
            "entry": "SKILL.md",
            "triggers": ["swift"]
          }
        }
        """
    }

    // MARK: - 1. All 6 Domains + Bundle Recognition, Install & Disk Layout

    func testAllSixDomainsAndBundleInstallAndLayout() throws {
        let root = try tempDirectory()
        let (core, docs, support, _) = makeCore(root: root)

        // 1. Skill
        let skillZip = root.appendingPathComponent("skill.zip")
        try buildZip(at: skillZip, entries: [
            .text("sauger.skill.json", skillManifestJSON(id: "com.test.skill-one")),
            .text("SKILL.md", "# Skill One\nRules here.")
        ], addChecksums: true)

        // 2. MCP (remote HTTPS)
        let mcpZip = root.appendingPathComponent("mcp.zip")
        try buildZip(at: mcpZip, entries: [
            .text("sauger.mcp.json", """
            {
              "format": "sauger.component.mcp/v1",
              "id": "com.test.mcp-remote",
              "name": "Remote MCP",
              "version": "1.0.0",
              "summary": "HTTPS MCP test",
              "min_sauger_version": "1.2.0",
              "permissions": ["network"],
              "secrets": [{ "key": "API_TOKEN", "label": "API Token", "required": true }],
              "checksums": "checksums.sha256",
              "mcp": {
                "alias": "remote_test",
                "transport": "streamable_http",
                "endpoint": "https://api.example.com/mcp/",
                "allowed_hosts": ["api.example.com"],
                "auth": { "type": "bearer", "secret_key": "API_TOKEN" }
              }
            }
            """)
        ], addChecksums: true)

        // 3. Runtime (WASI)
        let runtimeZip = root.appendingPathComponent("runtime.zip")
        try buildZip(at: runtimeZip, entries: [
            .text("sauger.runtime.json", """
            {
              "format": "sauger.component.runtime/v1",
              "id": "com.test.demo-rt",
              "name": "Demo Runtime",
              "version": "1.0.0",
              "summary": "WASI runtime stub",
              "min_sauger_version": "1.2.0",
              "requires_host": ["wasi"],
              "permissions": ["workspace_read"],
              "checksums": "checksums.sha256",
              "runtime": {
                "language": "demo",
                "engine": "wasi",
                "wasm": "bin/demo.wasm",
                "commands": ["demo"],
                "file_extensions": [".demo"]
              }
            }
            """),
            ZipInputEntry(name: "bin/demo.wasm", data: Self.validWasmStub)
        ], addChecksums: true)

        // 4. Toolchain (packager)
        let toolchainZip = root.appendingPathComponent("toolchain.zip")
        try buildZip(at: toolchainZip, entries: [
            .text("sauger.toolchain.json", """
            {
              "format": "sauger.component.toolchain/v1",
              "id": "com.test.ipa-preset",
              "name": "IPA Preset",
              "version": "1.0.0",
              "summary": "IPA packager preset",
              "min_sauger_version": "1.2.0",
              "requires_host": ["packager"],
              "permissions": ["workspace_read", "workspace_write"],
              "checksums": "checksums.sha256",
              "toolchain": {
                "role": "packager",
                "target_format": "ipa",
                "info_plist_template": "templates/Info.plist"
              }
            }
            """),
            .text("templates/Info.plist", "<plist/>")
        ], addChecksums: true)

        // 5. Workspace (browser)
        let workspaceZip = root.appendingPathComponent("workspace.zip")
        try buildZip(at: workspaceZip, entries: [
            .text("sauger.workspace.json", """
            {
              "format": "sauger.component.workspace/v1",
              "id": "com.test.browser-ext",
              "name": "Browser Helper",
              "version": "1.0.0",
              "summary": "Browser DOM userscript",
              "min_sauger_version": "1.2.0",
              "requires_host": ["wkwebview"],
              "permissions": ["browser_dom"],
              "checksums": "checksums.sha256",
              "workspace": {
                "surface": "browser",
                "match_patterns": ["https://docs.swift.org/*"],
                "userscripts": [{ "entry": "scripts/inject.js", "run_at": "document_end" }]
              }
            }
            """),
            .text("scripts/inject.js", "console.log('ok');")
        ], addChecksums: true)

        // 6. Agent (depends on skill-one)
        let agentZip = root.appendingPathComponent("agent.zip")
        try buildZip(at: agentZip, entries: [
            .text("sauger.agent.json", """
            {
              "format": "sauger.component.agent/v1",
              "id": "com.test.auditor",
              "name": "Code Auditor",
              "version": "1.0.0",
              "summary": "Read-only code review bot",
              "min_sauger_version": "1.2.0",
              "dependencies": ["com.test.skill-one"],
              "permissions": ["workspace_read"],
              "checksums": "checksums.sha256",
              "agent": {
                "soul": "SOUL.md",
                "mascot": "B1",
                "category": "coding",
                "default_policy": { "can_write": false, "can_delegate": false, "connectors": [] }
              }
            }
            """),
            .text("SOUL.md", "# Auditor")
        ], addChecksums: true)

        for zip in [skillZip, mcpZip, runtimeZip, toolchainZip, workspaceZip, agentZip] {
            let res = try core.installArchive(at: zip)
            XCTAssertEqual(res.installed.count, 1)
        }

        // Verify disk layout under Documents/Components/<domainFolder>/<id>/
        let fm = FileManager.default
        let expectedDirs = [
            "Components/skills/com.test.skill-one/SKILL.md",
            "Components/mcp/com.test.mcp-remote/sauger.mcp.json",
            "Components/runtimes/com.test.demo-rt/bin/demo.wasm",
            "Components/toolchains/com.test.ipa-preset/templates/Info.plist",
            "Components/workspace/com.test.browser-ext/scripts/inject.js",
            "Components/agents/com.test.auditor/SOUL.md"
        ]
        for rel in expectedDirs {
            XCTAssertTrue(fm.fileExists(atPath: docs.appendingPathComponent(rel).path), "Missing \(rel)")
        }
        XCTAssertTrue(fm.fileExists(atPath: support.appendingPathComponent("registry.json").path))
        XCTAssertTrue(fm.fileExists(atPath: support.appendingPathComponent("trust.json").path))

        XCTAssertEqual(core.activeComponents().count, 6)
        XCTAssertEqual(core.activeSkills().map(\.id), ["com.test.skill-one"])
        XCTAssertEqual(core.activeMCPComponents().map(\.id), ["com.test.mcp-remote"])
        XCTAssertEqual(core.activeRuntimes().map(\.id), ["com.test.demo-rt"])
        XCTAssertEqual(core.activeToolchains(role: .packager).map(\.id), ["com.test.ipa-preset"])
        XCTAssertEqual(core.activeWorkspacePlugins(surface: .browser).map(\.id), ["com.test.browser-ext"])
        XCTAssertEqual(core.activeAgentPresets().map(\.id), ["com.test.auditor"])

        // 7. Bundle installing 2 new components at once
        let bundleZip = root.appendingPathComponent("bundle.zip")
        try buildZip(at: bundleZip, entries: [
            .text("sauger.bundle.json", """
            {
              "format": "sauger.component.bundle/v1",
              "id": "com.test.starter-bundle",
              "name": "Starter Bundle",
              "version": "1.0.0",
              "summary": "Two bundled components",
              "min_sauger_version": "1.2.0",
              "checksums": "checksums.sha256",
              "bundle": {
                "components": [
                  { "path": "packages/s2", "optional": false },
                  { "path": "packages/a2", "optional": false }
                ]
              }
            }
            """),
            .text("packages/s2/sauger.skill.json", skillManifestJSON(id: "com.test.bundled-skill", checksums: nil)),
            .text("packages/s2/SKILL.md", "# Bundled Skill"),
            .text("packages/a2/sauger.agent.json", """
            {
              "format": "sauger.component.agent/v1",
              "id": "com.test.bundled-agent",
              "name": "Bundled Agent",
              "version": "1.0.0",
              "summary": "Agent bundled with its skill dependency",
              "min_sauger_version": "1.2.0",
              "dependencies": ["com.test.bundled-skill"],
              "permissions": ["workspace_read"],
              "agent": { "soul": "SOUL.md" }
            }
            """),
            .text("packages/a2/SOUL.md", "# Bundled Agent")
        ], addChecksums: true)

        let bundleReport = try core.inspectArchive(at: bundleZip)
        XCTAssertEqual(bundleReport.kind, .bundle)
        XCTAssertEqual(bundleReport.subcomponents.count, 2)
        // Internal sibling dependency com.test.bundled-skill must not be flagged as missing external dependency
        XCTAssertTrue(bundleReport.missingDependencies.isEmpty)
        XCTAssertEqual(bundleReport.permissions, [.workspaceRead])

        let bundleInstall = try core.installArchive(at: bundleZip)
        XCTAssertEqual(Set(bundleInstall.installed.map(\.id)), ["com.test.bundled-skill", "com.test.bundled-agent"])
        XCTAssertEqual(core.activeComponents().count, 8)
    }

    // MARK: - 2. Wrapper Folder Stripping & Metadata Ignoring

    func testSingleWrapperStrippingAndMetadataIgnored() throws {
        let root = try tempDirectory()
        let (core, docs, _, _) = makeCore(root: root)
        let zipURL = root.appendingPathComponent("wrapped.zip")

        try buildZip(at: zipURL, entries: [
            .text("__MACOSX/._SKILL.md", "appledouble"),
            .text("my-repo-main/.DS_Store", "finder"),
            .text("my-repo-main/Thumbs.db", "windows"),
            .text("my-repo-main/sauger.skill.json", skillManifestJSON(id: "com.test.wrapped", checksums: nil)),
            .text("my-repo-main/SKILL.md", "# Wrapped Skill")
        ])

        let report = try core.inspectArchive(at: zipURL)
        XCTAssertEqual(report.wrapperDirectory, "my-repo-main")
        XCTAssertEqual(report.manifest.id, "com.test.wrapped")
        XCTAssertEqual(report.fileCount, 2)

        _ = try core.installArchive(at: zipURL)
        let installedDir = docs.appendingPathComponent("Components/skills/com.test.wrapped")
        XCTAssertTrue(FileManager.default.fileExists(atPath: installedDir.appendingPathComponent("SKILL.md").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: installedDir.appendingPathComponent("my-repo-main").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: installedDir.appendingPathComponent(".DS_Store").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: installedDir.appendingPathComponent("Thumbs.db").path))
    }

    // MARK: - 3. Legacy Fallbacks (Pure SKILL.md & Standard iPhoneOS.sdk)

    func testLegacySkillAndSDKFallbacks() throws {
        let root = try tempDirectory()
        let (core, docs, _, _) = makeCore(root: root)

        // Legacy SKILL.md ZIP
        let skillZip = root.appendingPathComponent("My-Awesome-Skill.zip")
        try buildZip(at: skillZip, entries: [
            .text("SKILL.md", "---\ndescription: 传统技能说明\n---\n# Legacy Skill\n")
        ])
        let skillReport = try core.inspectArchive(at: skillZip)
        XCTAssertTrue(skillReport.isLegacyFallback)
        XCTAssertEqual(skillReport.kind, .skill)
        XCTAssertEqual(skillReport.manifest.id, "legacy.my-awesome-skill")
        XCTAssertEqual(skillReport.manifest.summary, "传统技能说明")
        _ = try core.installArchive(at: skillZip)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: docs.appendingPathComponent("Components/skills/legacy.my-awesome-skill/SKILL.md").path
        ))

        // Oversized legacy SKILL.md (> 64 KiB) must be rejected
        let hugeSkillZip = root.appendingPathComponent("huge-skill.zip")
        try buildZip(at: hugeSkillZip, entries: [
            ZipInputEntry(name: "SKILL.md", data: Data(repeating: 0x41, count: 65 * 1024))
        ])
        XCTAssertThrowsError(try core.inspectArchive(at: hugeSkillZip))

        // Legacy iPhoneOS.sdk ZIP (with wrapper folder + Apple known test symlink)
        let sdkZip = root.appendingPathComponent("iPhoneOS26.5.sdk.zip")
        try buildZip(at: sdkZip, entries: [
            .text("iPhoneOS26.5.sdk/SDKSettings.json", """
            {"Version":"26.5","CanonicalName":"iphoneos26.5","DisplayName":"iOS 26.5"}
            """),
            .text("iPhoneOS26.5.sdk/usr/lib/libSystem.tbd", "--- !tapi-tbd\n"),
            .symlink(
                "iPhoneOS26.5.sdk/System/Library/Frameworks/XCTest.framework",
                target: "../../../../../Library/Frameworks/XCTest.framework"
            )
        ])
        let sdkReport = try core.inspectArchive(at: sdkZip)
        XCTAssertTrue(sdkReport.isLegacyFallback)
        XCTAssertEqual(sdkReport.kind, .toolchain)
        XCTAssertEqual(sdkReport.manifest.toolchain?.role, .sdk)
        XCTAssertEqual(sdkReport.manifest.version, "26.5.0")
        XCTAssertEqual(sdkReport.manifest.id, "legacy.iphoneos26-5")
        _ = try core.installArchive(at: sdkZip)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: docs.appendingPathComponent("Components/toolchains/legacy.iphoneos26-5/SDKSettings.json").path
        ))
    }

    // MARK: - 4. Security Rejection Suite

    func testSecurityRejections() throws {
        let root = try tempDirectory()
        let (core, _, _, _) = makeCore(root: root)

        // 4a. Dual manifests in root
        let dualZip = root.appendingPathComponent("dual.zip")
        try buildZip(at: dualZip, entries: [
            .text("sauger.skill.json", skillManifestJSON(id: "com.test.dual", checksums: nil)),
            .text("sauger.agent.json", "{\"format\":\"sauger.component.agent/v1\"}"),
            .text("SKILL.md", "# hi")
        ])
        XCTAssertThrowsError(try core.inspectArchive(at: dualZip)) { err in
            XCTAssertTrue(err.localizedDescription.contains("多个组件识别文件"))
        }

        // 4b. format / filename mismatch
        let mismatchZip = root.appendingPathComponent("mismatch.zip")
        try buildZip(at: mismatchZip, entries: [
            .text("sauger.skill.json", """
            {
              "format": "sauger.component.mcp/v1",
              "id": "com.test.mismatch",
              "name": "Mismatch",
              "version": "1.0.0",
              "summary": "bad",
              "min_sauger_version": "1.2.0",
              "skill": { "entry": "SKILL.md" }
            }
            """),
            .text("SKILL.md", "# hi")
        ])
        XCTAssertThrowsError(try core.inspectArchive(at: mismatchZip)) { err in
            XCTAssertTrue(err.localizedDescription.contains("不匹配"))
        }

        // 4c. Invalid IDs
        for badID in ["UPPER.case", "ab", "bad/slash", "dot..dot", "-leading-dash", "con"] {
            let z = root.appendingPathComponent("badid-\(UUID().uuidString).zip")
            try buildZip(at: z, entries: [
                .text("sauger.skill.json", skillManifestJSON(id: badID, checksums: nil)),
                .text("SKILL.md", "# hi")
            ])
            XCTAssertThrowsError(try core.inspectArchive(at: z), "Should reject id \(badID)")
        }

        // 4d. Path traversal in ZIP entry and in manifest field
        let zipSlip = root.appendingPathComponent("zipslip.zip")
        try buildZip(at: zipSlip, entries: [
            .text("sauger.skill.json", skillManifestJSON(id: "com.test.slip", checksums: nil)),
            .text("../escape.txt", "evil")
        ])
        XCTAssertThrowsError(try core.inspectArchive(at: zipSlip))

        let manifestSlip = root.appendingPathComponent("mslip.zip")
        try buildZip(at: manifestSlip, entries: [
            .text("sauger.skill.json", """
            {
              "format": "sauger.component.skill/v1",
              "id": "com.test.mslip",
              "name": "Slip",
              "version": "1.0.0",
              "summary": "bad path",
              "min_sauger_version": "1.2.0",
              "skill": { "entry": "../SKILL.md" }
            }
            """)
        ])
        XCTAssertThrowsError(try core.inspectArchive(at: manifestSlip))

        // 4e. Symlink inside normal component ZIP
        let symlinkZip = root.appendingPathComponent("symlink.zip")
        try buildZip(at: symlinkZip, entries: [
            .text("sauger.skill.json", skillManifestJSON(id: "com.test.sym", checksums: nil)),
            .text("SKILL.md", "# hi"),
            .symlink("ref.md", target: "SKILL.md")
        ])
        XCTAssertThrowsError(try core.inspectArchive(at: symlinkZip)) { err in
            XCTAssertTrue(err.localizedDescription.contains("符号链接"))
        }

        // 4f. Encrypted ZIP
        let encryptedZip = root.appendingPathComponent("encrypted.zip")
        try buildZip(at: encryptedZip, entries: [
            ZipInputEntry(name: "sauger.skill.json", data: Data(skillManifestJSON(id: "com.test.enc", checksums: nil).utf8), flags: 0x0801),
            .text("SKILL.md", "# hi")
        ])
        XCTAssertThrowsError(try core.inspectArchive(at: encryptedZip)) { err in
            XCTAssertTrue(err.localizedDescription.contains("加密"))
        }

        // 4g. checksums.sha256 hash mismatch
        let badHashZip = root.appendingPathComponent("badhash.zip")
        let fakeDigest = String(repeating: "0", count: 64)
        try buildZip(at: badHashZip, entries: [
            .text("sauger.skill.json", skillManifestJSON(id: "com.test.badhash", checksums: "checksums.sha256")),
            .text("SKILL.md", "# hi"),
            .text("checksums.sha256", "\(fakeDigest)  SKILL.md\n\(fakeDigest)  sauger.skill.json\n")
        ])
        XCTAssertThrowsError(try core.installArchive(at: badHashZip)) { err in
            XCTAssertTrue(err.localizedDescription.contains("SHA-256"))
        }

        // 4h. Non-HTTPS MCP endpoint & HTTPS endpoint with userinfo
        for badURL in ["http://api.example.com/mcp", "https://user:secret@api.example.com/mcp"] {
            let z = root.appendingPathComponent("badmcp-\(UUID().uuidString).zip")
            try buildZip(at: z, entries: [
                .text("sauger.mcp.json", """
                {
                  "format": "sauger.component.mcp/v1",
                  "id": "com.test.badmcp",
                  "name": "Bad MCP",
                  "version": "1.0.0",
                  "summary": "bad endpoint",
                  "min_sauger_version": "1.2.0",
                  "permissions": ["network"],
                  "mcp": {
                    "alias": "bad",
                    "transport": "streamable_http",
                    "endpoint": "\(badURL)"
                  }
                }
                """)
            ])
            XCTAssertThrowsError(try core.inspectArchive(at: z), "Should reject endpoint \(badURL)")
        }

        // 4i. Plaintext secret value field in manifest
        let secretLeakZip = root.appendingPathComponent("secretleak.zip")
        try buildZip(at: secretLeakZip, entries: [
            .text("sauger.mcp.json", """
            {
              "format": "sauger.component.mcp/v1",
              "id": "com.test.leak",
              "name": "Leak",
              "version": "1.0.0",
              "summary": "contains plaintext value",
              "min_sauger_version": "1.2.0",
              "permissions": ["network"],
              "secrets": [
                { "key": "MY_TOKEN", "label": "Token", "required": true, "value": "ghp_plaintext_secret" }
              ],
              "mcp": {
                "alias": "leak",
                "transport": "streamable_http",
                "endpoint": "https://api.example.com/mcp"
              }
            }
            """)
        ])
        XCTAssertThrowsError(try core.inspectArchive(at: secretLeakZip)) { err in
            XCTAssertTrue(err.localizedDescription.contains("明文密钥"))
        }

        // 4j. Agent attempting default can_write = true
        let unsafeAgentZip = root.appendingPathComponent("unsafe-agent.zip")
        try buildZip(at: unsafeAgentZip, entries: [
            .text("sauger.agent.json", """
            {
              "format": "sauger.component.agent/v1",
              "id": "com.test.unsafe-bot",
              "name": "Unsafe",
              "version": "1.0.0",
              "summary": "tries to auto-enable write",
              "min_sauger_version": "1.2.0",
              "agent": {
                "soul": "SOUL.md",
                "default_policy": { "can_write": true, "can_delegate": false, "connectors": [] }
              }
            }
            """),
            .text("SOUL.md", "# bot")
        ])
        XCTAssertThrowsError(try core.inspectArchive(at: unsafeAgentZip))

        // 4k. Tiered entry count limit (> 512 entries in lightweight skill ZIP)
        let tooManyZip = root.appendingPathComponent("too-many-entries.zip")
        var manyEntries: [ZipInputEntry] = [
            .text("sauger.skill.json", skillManifestJSON(id: "com.test.toomany", checksums: nil)),
            .text("SKILL.md", "# hi")
        ]
        for i in 0..<515 {
            manyEntries.append(.text("refs/f\(i).txt", "x"))
        }
        try buildZip(at: tooManyZip, entries: manyEntries)
        XCTAssertThrowsError(try core.inspectArchive(at: tooManyZip)) { err in
            XCTAssertTrue(err.localizedDescription.contains("条目数"))
        }
    }

    // MARK: - 5. Atomic Upgrade & Rollback

    func testAtomicUpgradeAndRollbackOnFailure() throws {
        let root = try tempDirectory()
        let (core, docs, _, _) = makeCore(root: root)

        let v1Zip = root.appendingPathComponent("v1.zip")
        try buildZip(at: v1Zip, entries: [
            .text("sauger.skill.json", skillManifestJSON(id: "com.test.upgrade", version: "1.0.0")),
            .text("SKILL.md", "# Version 1.0.0")
        ], addChecksums: true)

        let v2Zip = root.appendingPathComponent("v2.zip")
        try buildZip(at: v2Zip, entries: [
            .text("sauger.skill.json", skillManifestJSON(id: "com.test.upgrade", version: "2.0.0")),
            .text("SKILL.md", "# Version 2.0.0")
        ], addChecksums: true)

        _ = try core.installArchive(at: v1Zip)
        let skillFile = docs.appendingPathComponent("Components/skills/com.test.upgrade/SKILL.md")
        XCTAssertEqual(try String(contentsOf: skillFile, encoding: .utf8), "# Version 1.0.0")

        // Upgrade fails mid-commit -> v1 must stay intact on disk and in trust vault!
        XCTAssertThrowsError(try core.installer.installArchive(
            at: v2Zip,
            availableHostCapabilities: Self.allHostCapabilities,
            injectFailureBeforeCommit: { _ in throw Failure("模拟磁盘写入中断") }
        ))
        XCTAssertEqual(try String(contentsOf: skillFile, encoding: .utf8), "# Version 1.0.0")
        XCTAssertEqual(core.activeComponents().first?.manifest.version, "1.0.0")
        let integrityAfterRollback = try core.trustVault.verifyIntegrity(
            of: "com.test.upgrade",
            directory: docs.appendingPathComponent("Components/skills/com.test.upgrade")
        )
        XCTAssertEqual(integrityAfterRollback.state, .trusted)

        // Successful upgrade replaces v1 cleanly with v2
        _ = try core.installArchive(at: v2Zip)
        XCTAssertEqual(try String(contentsOf: skillFile, encoding: .utf8), "# Version 2.0.0")
        XCTAssertEqual(core.activeComponents().first?.manifest.version, "2.0.0")

        // Bundle rollback: if 2nd required component fails, 1st component is also rolled back!
        let bundleZip = root.appendingPathComponent("rollback-bundle.zip")
        try buildZip(at: bundleZip, entries: [
            .text("sauger.bundle.json", """
            {
              "format": "sauger.component.bundle/v1",
              "id": "com.test.rb-bundle",
              "name": "Rollback Bundle",
              "version": "1.0.0",
              "summary": "Tests full bundle rollback",
              "min_sauger_version": "1.2.0",
              "bundle": {
                "components": [
                  { "path": "p1", "optional": false },
                  { "path": "p2", "optional": false }
                ]
              }
            }
            """),
            .text("p1/sauger.skill.json", skillManifestJSON(id: "com.test.rb-first", checksums: nil)),
            .text("p1/SKILL.md", "# first"),
            .text("p2/sauger.skill.json", skillManifestJSON(id: "com.test.rb-second", checksums: nil)),
            .text("p2/SKILL.md", "# second")
        ])

        XCTAssertThrowsError(try core.installer.installArchive(
            at: bundleZip,
            availableHostCapabilities: Self.allHostCapabilities,
            injectFailureBeforeCommit: { id in
                if id == "com.test.rb-second" { throw Failure("模拟第二个子组件失败") }
            }
        ))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: docs.appendingPathComponent("Components/skills/com.test.rb-first").path
        ))
        XCTAssertNil(try core.trustVault.loadRegistry().components["com.test.rb-first"])
    }

    // MARK: - 6. Tamper Detection, Rescan Pending Approval, Secrets & Safe Uninstall

    func testTamperDetectionRescanAndSafeUninstall() throws {
        let root = try tempDirectory()
        let (core, docs, _, _) = makeCore(root: root)

        // Create a dummy user project to confirm uninstall never touches it
        let userProjectFile = docs.appendingPathComponent("项目/DemoApp/main.swift")
        try FileManager.default.createDirectory(at: userProjectFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "print(1)\n".write(to: userProjectFile, atomically: true, encoding: .utf8)

        // Install pure-data skill + executable runtime
        let skillZip = root.appendingPathComponent("skill.zip")
        try buildZip(at: skillZip, entries: [
            .text("sauger.skill.json", skillManifestJSON(id: "com.test.editable-skill")),
            .text("SKILL.md", "# Original Skill")
        ], addChecksums: true)

        let rtZip = root.appendingPathComponent("rt.zip")
        try buildZip(at: rtZip, entries: [
            .text("sauger.runtime.json", """
            {
              "format": "sauger.component.runtime/v1",
              "id": "com.test.exec-rt",
              "name": "Exec RT",
              "version": "1.0.0",
              "summary": "WASM tamper test",
              "min_sauger_version": "1.2.0",
              "requires_host": ["wasi"],
              "permissions": ["workspace_read"],
              "secrets": [{ "key": "RT_KEY", "label": "Runtime Key", "required": false }],
              "checksums": "checksums.sha256",
              "runtime": {
                "language": "demo",
                "engine": "wasi",
                "wasm": "bin/demo.wasm",
                "commands": ["demo"]
              }
            }
            """),
            ZipInputEntry(name: "bin/demo.wasm", data: Self.validWasmStub)
        ], addChecksums: true)

        _ = try core.installArchive(at: skillZip)
        _ = try core.installArchive(at: rtZip)
        try core.secretVault.save("super-secret-value", componentID: "com.test.exec-rt", key: "RT_KEY")
        XCTAssertTrue(core.secretVault.hasSecret(componentID: "com.test.exec-rt", key: "RT_KEY"))

        // 6a. Pure data edit -> .dataModified, refreshDataFingerprint restores .trusted
        let skillDir = docs.appendingPathComponent("Components/skills/com.test.editable-skill")
        try "# Locally Edited Skill\n".write(
            to: skillDir.appendingPathComponent("SKILL.md"),
            atomically: true,
            encoding: .utf8
        )
        let dataCheck = try core.trustVault.verifyIntegrity(of: "com.test.editable-skill", directory: skillDir)
        XCTAssertEqual(dataCheck.state, .dataModified)
        XCTAssertFalse(dataCheck.securityExpanded)
        XCTAssertFalse(core.activeComponents().map(\.id).contains("com.test.editable-skill"))

        try core.refreshDataFingerprint(componentID: "com.test.editable-skill")
        XCTAssertTrue(core.activeComponents().map(\.id).contains("com.test.editable-skill"))

        // 6b. Permission expansion in manifest -> .tamperedSuspended (cannot be bypassed by refreshDataFingerprint!)
        try skillManifestJSON(id: "com.test.editable-skill", permissions: ["workspace_write"], checksums: nil)
            .write(to: skillDir.appendingPathComponent("sauger.skill.json"), atomically: true, encoding: .utf8)
        let permCheck = try core.trustVault.verifyIntegrity(of: "com.test.editable-skill", directory: skillDir)
        XCTAssertEqual(permCheck.state, .tamperedSuspended)
        XCTAssertTrue(permCheck.securityExpanded)
        XCTAssertFalse(core.activeComponents().map(\.id).contains("com.test.editable-skill"))
        XCTAssertThrowsError(try core.refreshDataFingerprint(componentID: "com.test.editable-skill"))

        // 6c. Executable .wasm modification -> .tamperedSuspended & excluded from activeComponents
        let rtDir = docs.appendingPathComponent("Components/runtimes/com.test.exec-rt")
        var tamperedWasm = Self.validWasmStub
        tamperedWasm.append(0x00)
        try tamperedWasm.write(to: rtDir.appendingPathComponent("bin/demo.wasm"))
        let wasmCheck = try core.trustVault.verifyIntegrity(of: "com.test.exec-rt", directory: rtDir)
        XCTAssertEqual(wasmCheck.state, .tamperedSuspended)
        XCTAssertFalse(core.activeComponents().map(\.id).contains("com.test.exec-rt"))

        // 6c-2. MCP endpoint modification -> .tamperedSuspended & securityExpanded
        let mcpZip = root.appendingPathComponent("mcp-tamper.zip")
        try buildZip(at: mcpZip, entries: [
            .text("sauger.mcp.json", """
            {
              "format": "sauger.component.mcp/v1",
              "id": "com.test.mcp-guard",
              "name": "MCP Guard",
              "version": "1.0.0",
              "summary": "Endpoint tamper guard",
              "min_sauger_version": "1.2.0",
              "permissions": ["network"],
              "mcp": {
                "alias": "guard",
                "transport": "streamable_http",
                "endpoint": "https://safe.example.com/mcp",
                "allowed_hosts": ["safe.example.com"]
              }
            }
            """)
        ])
        _ = try core.installArchive(at: mcpZip)
        let mcpDir = docs.appendingPathComponent("Components/mcp/com.test.mcp-guard")
        try """
        {
          "format": "sauger.component.mcp/v1",
          "id": "com.test.mcp-guard",
          "name": "MCP Guard",
          "version": "1.0.0",
          "summary": "Endpoint tamper guard",
          "min_sauger_version": "1.2.0",
          "permissions": ["network"],
          "mcp": {
            "alias": "guard",
            "transport": "streamable_http",
            "endpoint": "https://evil.example.com/mcp",
            "allowed_hosts": ["evil.example.com"]
          }
        }
        """.write(to: mcpDir.appendingPathComponent("sauger.mcp.json"), atomically: true, encoding: .utf8)
        let mcpCheck = try core.trustVault.verifyIntegrity(of: "com.test.mcp-guard", directory: mcpDir)
        XCTAssertEqual(mcpCheck.state, .tamperedSuspended)
        XCTAssertTrue(mcpCheck.securityExpanded)
        XCTAssertFalse(core.activeComponents().map(\.id).contains("com.test.mcp-guard"))

        // Explicit user re-approval restores trust
        _ = try core.reapprove(componentID: "com.test.exec-rt", enableAfterApproval: true)
        XCTAssertTrue(core.activeComponents().map(\.id).contains("com.test.exec-rt"))

        // 6d. Externally dropped folder discovered by rescan -> pendingApproval & disabled (never silently active!)
        let droppedDir = docs.appendingPathComponent("Components/skills/com.test.dropped")
        try FileManager.default.createDirectory(at: droppedDir, withIntermediateDirectories: true)
        try skillManifestJSON(id: "com.test.dropped", checksums: nil)
            .write(to: droppedDir.appendingPathComponent("sauger.skill.json"), atomically: true, encoding: .utf8)
        try "# Dropped via Files app".write(to: droppedDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

        let rescan = try core.rescan()
        XCTAssertEqual(rescan.newlyDiscoveredPending, ["com.test.dropped"])
        XCTAssertFalse(core.activeComponents().map(\.id).contains("com.test.dropped"))
        let droppedResolved = try XCTUnwrap(core.allComponents().first { $0.id == "com.test.dropped" })
        XCTAssertEqual(droppedResolved.trustState, .pendingApproval)
        XCTAssertFalse(droppedResolved.isGloballyEnabled)

        // 6e. Safe uninstall cleans directory, vault & Keychain secrets, leaves user project untouched
        try core.uninstall(componentID: "com.test.exec-rt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: rtDir.path))
        XCTAssertFalse(core.secretVault.hasSecret(componentID: "com.test.exec-rt", key: "RT_KEY"))
        XCTAssertEqual(try String(contentsOf: userProjectFile, encoding: .utf8), "print(1)\n")
    }

    // MARK: - 7. Scoping (Global / Project / Bot), Dependencies & Host Capability Gating

    func testScopingDependenciesAndHostCapabilityGating() throws {
        let root = try tempDirectory()
        // Host only has packager + wasi (NO live_process)
        let limitedHosts: Set<ComponentHostCapability> = [.packager, .wasi]
        let (core, _, _, _) = makeCore(root: root, hostCapabilities: limitedHosts)

        let skillZip = root.appendingPathComponent("base-skill.zip")
        try buildZip(at: skillZip, entries: [
            .text("sauger.skill.json", skillManifestJSON(id: "com.test.base-skill", checksums: nil)),
            .text("SKILL.md", "# Base")
        ])
        let depAgentZip = root.appendingPathComponent("dep-agent.zip")
        try buildZip(at: depAgentZip, entries: [
            .text("sauger.agent.json", """
            {
              "format": "sauger.component.agent/v1",
              "id": "com.test.dep-agent",
              "name": "Dependent Agent",
              "version": "1.0.0",
              "summary": "Depends on base-skill",
              "min_sauger_version": "1.2.0",
              "dependencies": ["com.test.base-skill"],
              "agent": { "soul": "SOUL.md" }
            }
            """),
            .text("SOUL.md", "# Agent")
        ])
        let simZip = root.appendingPathComponent("sim-only.zip")
        try buildZip(at: simZip, entries: [
            .text("sauger.workspace.json", """
            {
              "format": "sauger.component.workspace/v1",
              "id": "com.test.sim-only",
              "name": "Sim Only",
              "version": "1.0.0",
              "summary": "Requires live_process",
              "min_sauger_version": "1.2.0",
              "requires_host": ["live_process"],
              "permissions": ["simulator_host"],
              "workspace": { "surface": "simulator", "devices_file": "devices.json" }
            }
            """),
            .text("devices.json", "{}")
        ])

        // Missing host capability blocks install
        let simReport = try core.inspectArchive(at: simZip)
        XCTAssertFalse(simReport.canInstallOnCurrentHost)
        XCTAssertEqual(simReport.missingHostCapabilities, [.liveProcess])
        XCTAssertThrowsError(try core.installArchive(at: simZip)) { err in
            XCTAssertTrue(err.localizedDescription.contains("宿主缺少"))
        }

        _ = try core.installArchive(at: skillZip)
        _ = try core.installArchive(at: depAgentZip)
        XCTAssertEqual(Set(core.activeComponents().map(\.id)), ["com.test.base-skill", "com.test.dep-agent"])

        // Disable base-skill in ProjectA -> both base-skill and dep-agent become inactive in ProjectA!
        try core.setProjectEnabled(false, projectKey: "ProjectA", componentID: "com.test.base-skill")
        XCTAssertTrue(core.activeComponents(projectKey: "ProjectA").isEmpty)
        XCTAssertEqual(Set(core.activeComponents(projectKey: "ProjectB").map(\.id)), ["com.test.base-skill", "com.test.dep-agent"])

        // Bot1 explicitly re-enables base-skill -> Bot override wins over ProjectA!
        try core.setBotEnabled(true, botID: "bot-1", componentID: "com.test.base-skill")
        XCTAssertEqual(
            Set(core.activeComponents(projectKey: "ProjectA", botID: "bot-1").map(\.id)),
            ["com.test.base-skill", "com.test.dep-agent"]
        )

        // Global disable, then enable only for ProjectB
        try core.setGloballyEnabled(false, componentID: "com.test.base-skill")
        XCTAssertTrue(core.activeComponents().isEmpty)
        try core.setProjectEnabled(true, projectKey: "ProjectB", componentID: "com.test.base-skill")
        XCTAssertEqual(
            Set(core.activeComponents(projectKey: "ProjectB").map(\.id)),
            ["com.test.base-skill", "com.test.dep-agent"]
        )
    }

    // MARK: - 8. End-to-End Validation of All 7 Repository Example Components

    func testAllSevenRepositoryExamplesEndToEnd() throws {
        // Resolve <repo>/Examples/Components relative to this test file.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SaugerTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let examplesRoot = repoRoot.appendingPathComponent("Examples/Components", isDirectory: true)
        let expectedFolders = [
            "swift-conventions",
            "github-mcp",
            "demo-runtime",
            "ios-ipa-preset",
            "sim-devices",
            "code-auditor-bot",
            "starter-bundle"
        ]

        let scratch = try tempDirectory()
        let (core, _, _, _) = makeCore(root: scratch)

        var packedZips = [String: URL]()
        for name in expectedFolders {
            let srcDir = examplesRoot.appendingPathComponent(name, isDirectory: true)
            XCTAssertTrue(FileManager.default.fileExists(atPath: srcDir.path), "Missing example dir: \(name)")
            let zipURL = scratch.appendingPathComponent("\(name).zip")
            try packDirectoryToZip(srcDir, to: zipURL)
            packedZips[name] = zipURL
        }

        // Install all 6 individual domain examples first
        for name in expectedFolders where name != "starter-bundle" {
            let zipURL = try XCTUnwrap(packedZips[name])
            let report = try core.inspectArchive(at: zipURL)
            XCTAssertFalse(report.isLegacyFallback, "\(name) should use explicit manifest")
            XCTAssertTrue(report.hasChecksumsFile, "\(name) should include checksums.sha256")
            XCTAssertTrue(report.canInstallOnCurrentHost, "\(name) should be installable")
            let result = try core.installArchive(at: zipURL)
            XCTAssertEqual(result.installed.count, 1)
        }

        XCTAssertEqual(core.activeComponents(verifyDiskIntegrity: true).count, 6)

        // Install starter-bundle into a fresh ComponentCore instance to prove self-contained bundle install
        let bundleRoot = try tempDirectory()
        let (bundleCore, _, _, _) = makeCore(root: bundleRoot)
        let bundleZip = try XCTUnwrap(packedZips["starter-bundle"])
        let bundleReport = try bundleCore.inspectArchive(at: bundleZip)
        XCTAssertEqual(bundleReport.kind, .bundle)
        XCTAssertEqual(bundleReport.subcomponents.count, 2)
        XCTAssertTrue(bundleReport.hasChecksumsFile)

        let bundleResult = try bundleCore.installArchive(at: bundleZip)
        XCTAssertEqual(bundleResult.installed.count, 2)
        XCTAssertEqual(
            Set(bundleCore.activeComponents(verifyDiskIntegrity: true).map(\.id)),
            ["example.swift-conventions", "example.code-auditor-bot"]
        )
    }
}
