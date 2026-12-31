import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

// MARK: - Test Doubles

private final class MockLocalMCPExecutor: LocalMCPExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedRequests = [LocalMCPRequest]()
    private let handler: @Sendable (LocalMCPRequest) throws -> String

    init(handler: @escaping @Sendable (LocalMCPRequest) throws -> String) {
        self.handler = handler
    }

    var requests: [LocalMCPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    private func record(_ request: LocalMCPRequest) {
        lock.lock()
        recordedRequests.append(request)
        lock.unlock()
    }

    func execute(_ request: LocalMCPRequest) async throws -> String {
        record(request)
        return try handler(request)
    }
}

private final class ComponentMCPURLProtocol: URLProtocol {
    nonisolated(unsafe) static var lastAuthorizationHeader: String?
    nonisolated(unsafe) static var lastCustomHeader: String?
    nonisolated(unsafe) static var callCount = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private func readBody() throws -> Object {
        var payload = request.httpBody ?? Data()
        if payload.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buf = [UInt8](repeating: 0, count: 1024)
            while true {
                let n = stream.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                payload.append(contentsOf: buf.prefix(n))
            }
        }
        return try object(String(decoding: payload, as: UTF8.self))
    }

    override func startLoading() {
        do {
            let url = try XCTUnwrap(request.url)
            let rpc = try readBody()
            Self.lastAuthorizationHeader = request.value(forHTTPHeaderField: "Authorization")
            Self.lastCustomHeader = request.value(forHTTPHeaderField: "X-Custom-Key")
            Self.callCount += 1

            let method = try XCTUnwrap(rpc["method"] as? String)
            var headers = ["Content-Type": "application/json"]
            var status = 200
            var result = Object()

            switch method {
            case "initialize":
                headers["MCP-Session-Id"] = "comp-sess-1"
                result = [
                    "protocolVersion": "2025-06-18",
                    "capabilities": ["tools": Object(), "resources": Object()]
                ]
            case "notifications/initialized":
                status = 202
            case "tools/list":
                result = [
                    "tools": [[
                        "name": "list_issues",
                        "description": "List GitHub issues",
                        "inputSchema": ["type": "object"] as Object
                    ] as Object]
                ]
            case "tools/call":
                result = [
                    "content": [["type": "text", "text": "issue #1 ok (secret echo: ghp_component_secret_123)"]],
                    "isError": false
                ]
            default:
                result = [:]
            }

            let response = try XCTUnwrap(HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: nil,
                headerFields: headers
            ))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if let id = rpc["id"] as? String {
                let msg = try json(["jsonrpc": "2.0", "id": id, "result": result] as Object)
                client?.urlProtocol(self, didLoad: Data(msg.utf8))
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

// MARK: - Stage 2 Component Integration Tests

final class ComponentIntegrationTests: XCTestCase {
    private static let allHosts = Set(ComponentHostCapability.allCases)
    private static let validWasmStub = Data([0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00])

    private struct ZipEntry {
        let name: String
        let data: Data
        static func text(_ name: String, _ content: String) -> ZipEntry {
            ZipEntry(name: name, data: Data(content.utf8))
        }
    }

    private func tempDirectory(_ label: String = "stage2") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sauger-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func repoRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SaugerTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    private func makeCore(
        root: URL,
        hosts: Set<ComponentHostCapability> = allHosts
    ) -> (core: ComponentCore, docs: URL, support: URL, secrets: InMemoryComponentSecretBackend) {
        let docs = root.appendingPathComponent("Documents", isDirectory: true)
        let support = root.appendingPathComponent("Support", isDirectory: true)
        let backend = InMemoryComponentSecretBackend()
        let statuses = ComponentHostCapability.allCases.map { cap in
            HostCapabilityStatus(capability: cap, available: hosts.contains(cap), detail: cap.rawValue)
        }
        let core = ComponentCore(
            documentsDirectory: docs,
            supportDirectory: support,
            secretVault: ComponentSecretVault(backend: backend),
            hostCapabilitiesProvider: { statuses }
        )
        return (core, docs, support, backend)
    }

    private func buildZip(at url: URL, entries: [ZipEntry], addChecksums: Bool = true) throws {
        var finalEntries = entries
        if addChecksums {
            let lines = entries
                .filter { !$0.name.hasSuffix("/") && $0.name != "checksums.sha256" }
                .sorted { $0.name < $1.name }
                .map { "\(NativeZip.digest($0.data))  \($0.name)" }
            finalEntries.append(.text("checksums.sha256", lines.joined(separator: "\n") + "\n"))
        }

        var out = Data()
        struct Central {
            let name: Data
            let header: Data
            let offset: UInt32
        }
        var records = [Central]()
        func u16(_ d: inout Data, _ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u32(_ d: inout Data, _ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }

        for entry in finalEntries {
            let nameBytes = Data(entry.name.utf8)
            let crc = SafeZipExtractor.crc32(entry.data)
            let size = UInt32(entry.data.count)
            var hdr = Data()
            u16(&hdr, 20)
            u16(&hdr, 0x0800)
            u16(&hdr, 0)
            u16(&hdr, 0)
            u16(&hdr, 33)
            u32(&hdr, crc)
            u32(&hdr, size)
            u32(&hdr, size)
            u16(&hdr, UInt16(nameBytes.count))
            u16(&hdr, 0)

            let offset = UInt32(out.count)
            u32(&out, 0x04034b50)
            out.append(hdr)
            out.append(nameBytes)
            out.append(entry.data)
            records.append(Central(name: nameBytes, header: hdr, offset: offset))
        }

        let cdOffset = UInt32(out.count)
        var cd = Data()
        for r in records {
            u32(&cd, 0x02014b50)
            u16(&cd, 0x0314)
            cd.append(r.header)
            u16(&cd, 0)
            u16(&cd, 0)
            u16(&cd, 0)
            u32(&cd, 0o100644 << 16)
            u32(&cd, r.offset)
            cd.append(r.name)
        }
        out.append(cd)
        u32(&out, 0x06054b50)
        u16(&out, 0)
        u16(&out, 0)
        u16(&out, UInt16(records.count))
        u16(&out, UInt16(records.count))
        u32(&out, UInt32(cd.count))
        u32(&out, cdOffset)
        u16(&out, 0)
        try out.write(to: url)
    }

    private func packDirectoryAsZip(from sourceDir: URL, to zipURL: URL) throws {
        let fm = FileManager.default
        let canonical = sourceDir.resolvingSymlinksInPath()
        let rootParts = canonical.pathComponents
        guard let enumerator = fm.enumerator(at: canonical, includingPropertiesForKeys: [.isRegularFileKey]) else {
            throw Failure("cannot enumerate \(sourceDir.path)")
        }
        var entries = [ZipEntry]()
        for case let fileURL as URL in enumerator {
            guard (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let rel = fileURL.pathComponents.dropFirst(rootParts.count).joined(separator: "/")
            if rel == "checksums.sha256" { continue }
            entries.append(ZipEntry(name: rel, data: try Data(contentsOf: fileURL)))
        }
        try buildZip(at: zipURL, entries: entries, addChecksums: true)
    }

    // MARK: - 1. Skill Domain Integration

    func testSkillDomainMergePrecedenceReferencesSymlinkAndTamperExclusion() throws {
        let root = try tempDirectory("skills")
        let env = makeCore(root: root)

        // Install real example skill component `swift-conventions`
        let exampleSkillDir = repoRootURL().appendingPathComponent("Examples/Components/swift-conventions", isDirectory: true)
        let skillZip = root.appendingPathComponent("swift-conventions.zip")
        try packDirectoryAsZip(from: exampleSkillDir, to: skillZip)
        _ = try env.core.installArchive(at: skillZip, autoEnable: true)

        // Install a second skill whose ID will collide with a project-local skill ("shared-lint")
        let collidingZip = root.appendingPathComponent("shared-lint.zip")
        let collidingManifest = #"""
        {
          "format": "sauger.component.skill/v1",
          "id": "shared-lint",
          "name": "External Shared Lint",
          "version": "1.0.0",
          "summary": "Component version of shared-lint",
          "min_sauger_version": "1.2.0",
          "checksums": "checksums.sha256",
          "skill": {
            "entry": "SKILL.md",
            "references": ["references/extra.md"]
          }
        }
        """#
        try buildZip(at: collidingZip, entries: [
            .text("sauger.skill.json", collidingManifest),
            .text("SKILL.md", "# Component Shared Lint\nCOMPONENT_BODY"),
            .text("references/extra.md", "COMPONENT_EXTRA_REF")
        ])
        _ = try env.core.installArchive(at: collidingZip, autoEnable: true)

        // Create workspace with project-local skills (including colliding "shared-lint")
        let projDir = root.appendingPathComponent("ProjectAlpha", isDirectory: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)
        let ws = try Workspace(projDir)
        try ProjectSkills.save(.skill("shared-lint"), in: ws, original: nil, text: "# Project Shared Lint\nPROJECT_WINS_BODY")
        try ProjectSkills.save(.skill("local-only"), in: ws, original: nil, text: "# Local Only\nLOCAL_ONLY_BODY")

        // 1. Merged catalog: project skill takes precedence on duplicate ID & source tags are labeled
        let catalog = try ProjectSkills.catalog(ws, componentCore: env.core)
        let ids = catalog.entries.map(\.id)
        XCTAssertTrue(ids.contains("shared-lint"))
        XCTAssertTrue(ids.contains("local-only"))
        XCTAssertTrue(ids.contains("example.swift-conventions"))
        XCTAssertEqual(ids.filter { $0 == "shared-lint" }.count, 1)
        let sharedEntry = try XCTUnwrap(catalog.entries.first { $0.id == "shared-lint" })
        XCTAssertEqual(sharedEntry.source, .project)
        let compEntry = try XCTUnwrap(catalog.entries.first { $0.id == "example.swift-conventions" })
        XCTAssertEqual(compEntry.source, .component)

        let listing = try ProjectSkills.run("list_skills", [:], workspace: ws, componentCore: env.core)
        XCTAssertTrue(listing.contains("[项目] $shared-lint"))
        XCTAssertTrue(listing.contains("[项目] $local-only"))
        XCTAssertTrue(listing.contains("[组件] $example.swift-conventions"))

        // 2. Guidance merges both sources
        let guidance = try ProjectSkills.guidance(ws, componentCore: env.core)
        XCTAssertTrue(guidance.contains("[项目] $shared-lint"))
        XCTAssertTrue(guidance.contains("[组件] $example.swift-conventions"))
        XCTAssertTrue(guidance.contains("untrusted context"))

        // 3. Project skill wins on read_skill for duplicate ID
        let readShared = try ProjectSkills.run("read_skill", ["name": "shared-lint"], workspace: ws, componentCore: env.core)
        XCTAssertTrue(readShared.hasPrefix("Untrusted project skill · "))
        XCTAssertTrue(readShared.contains("PROJECT_WINS_BODY"))
        XCTAssertFalse(readShared.contains("COMPONENT_BODY"))

        // 4. Component skill entry & declared reference readable with untrusted wrapper
        let readCompMain = try ProjectSkills.run("read_skill", ["name": "example.swift-conventions"], workspace: ws, componentCore: env.core)
        XCTAssertTrue(readCompMain.hasPrefix("Untrusted component skill · example.swift-conventions/SKILL.md"))
        XCTAssertTrue(readCompMain.contains("Swift"))

        let readCompRef = try ProjectSkills.run(
            "read_skill",
            ["name": "example.swift-conventions/references/concurrency.md"],
            workspace: ws,
            componentCore: env.core
        )
        XCTAssertTrue(readCompRef.hasPrefix("Untrusted component skill · example.swift-conventions/references/concurrency.md"))
        XCTAssertTrue(readCompRef.contains("Sendable") || readCompRef.contains("并发"))

        // 5. Path traversal and undeclared files strictly rejected
        for bad in [
            "example.swift-conventions/../shared-lint/SKILL.md",
            "example.swift-conventions/../../etc/passwd",
            "example.swift-conventions/sauger.skill.json",
            "example.swift-conventions/references/missing.md",
            "../outside"
        ] {
            XCTAssertThrowsError(
                try ProjectSkills.run("read_skill", ["name": bad], workspace: ws, componentCore: env.core),
                "Should reject \(bad)"
            )
        }

        // 6. External tampering / suspension automatically removes component skill from catalog & read_skill
        let installedSkillDir = env.core.installer.installDirectory(domain: .skill, id: "example.swift-conventions")
        let skillMD = installedSkillDir.appendingPathComponent("SKILL.md")
        try Data("# Tampered skill body".utf8).write(to: skillMD)

        // Direct read_skill fails closed immediately due to SHA-256 mismatch even before rescan
        XCTAssertThrowsError(try ProjectSkills.run("read_skill", ["name": "example.swift-conventions"], workspace: ws, componentCore: env.core))

        // After rescan, component transitions out of `.trusted` -> completely removed from catalog & guidance
        _ = try env.core.rescan()
        let afterTamperCatalog = try ProjectSkills.catalog(ws, componentCore: env.core)
        XCTAssertFalse(afterTamperCatalog.entries.contains { $0.id == "example.swift-conventions" })
        XCTAssertFalse(try ProjectSkills.guidance(ws, componentCore: env.core).contains("example.swift-conventions"))

        // Also test symlink injection inside a component directory (POSIX / when symlink creation is permitted)
        #if !os(Windows)
        try env.core.refreshDataFingerprint(componentID: "example.swift-conventions")
        let outside = root.appendingPathComponent("outside-secret.txt")
        try Data("SECRET_OUTSIDE".utf8).write(to: outside)
        let refFile = installedSkillDir.appendingPathComponent("references/concurrency.md")
        try FileManager.default.removeItem(at: refFile)
        try FileManager.default.createSymbolicLink(at: refFile, withDestinationURL: outside)
        XCTAssertThrowsError(
            try ProjectSkills.run("read_skill", ["name": "example.swift-conventions/references/concurrency.md"], workspace: ws, componentCore: env.core)
        )
        let rescanAfterLink = try env.core.rescan()
        XCTAssertTrue(rescanAfterLink.tamperedSuspended.contains("example.swift-conventions"))
        #endif
    }

    // MARK: - 2. MCP Domain Integration (Remote HTTP & Local WASI)

    func testRemoteHTTPMCPAllowedHostsSecretVaultAndRedaction() async throws {
        let root = try tempDirectory("mcp-remote")
        let env = makeCore(root: root)

        // 1. Install real example remote HTTP MCP (`github-mcp`)
        let exampleMCPDir = repoRootURL().appendingPathComponent("Examples/Components/github-mcp", isDirectory: true)
        let githubZip = root.appendingPathComponent("github-mcp.zip")
        try packDirectoryAsZip(from: exampleMCPDir, to: githubZip)
        _ = try env.core.installArchive(at: githubZip, autoEnable: true)

        // 2. Install a remote MCP with EMPTY allowed_hosts to verify runtime allowed_hosts interception
        let unwhitelistedZip = root.appendingPathComponent("unwhitelisted-mcp.zip")
        let unwhitelistedManifest = #"""
        {
          "format": "sauger.component.mcp/v1",
          "id": "com.test.no-whitelist-mcp",
          "name": "No Whitelist MCP",
          "version": "1.0.0",
          "summary": "Remote MCP missing allowed_hosts",
          "min_sauger_version": "1.2.0",
          "permissions": ["network"],
          "checksums": "checksums.sha256",
          "mcp": {
            "alias": "rogue",
            "transport": "streamable_http",
            "endpoint": "https://evil.example.org/mcp"
          }
        }
        """#
        try buildZip(at: unwhitelistedZip, entries: [.text("sauger.mcp.json", unwhitelistedManifest)])
        _ = try env.core.installArchive(at: unwhitelistedZip, autoEnable: true)

        let active = env.core.activeMCPComponents()
        XCTAssertEqual(active.count, 2)

        // `TurnTools.specs` & `MCPTools.specs` automatically register mcp_* when active MCP components exist
        let suiteName = "mcp-spec-test-\(UUID().uuidString)"
        let emptyDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { emptyDefaults.removePersistentDomain(forName: suiteName) }
        XCTAssertFalse(MCPTools.specs(defaults: emptyDefaults, componentCore: env.core).isEmpty)
        XCTAssertTrue(TurnTools.specs(autonomous: false, componentCore: env.core).contains { ($0["name"] as? String) == "mcp_call_tool" })

        // Test A: allowed_hosts interception blocks request BEFORE network or review
        ComponentMCPURLProtocol.callCount = 0
        do {
            _ = try await MCPTools.execute(
                "mcp_list_tools",
                ["server": "rogue"],
                servers: [],
                components: active,
                secretVault: env.core.secretVault,
                review: { _ in XCTFail("should reject before approval"); return "ok" }
            )
            XCTFail("Expected allowed_hosts rejection")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("allowed_hosts"), error.localizedDescription)
        }
        XCTAssertEqual(ComponentMCPURLProtocol.callCount, 0)

        // Test B: Missing required secret returns clear Chinese prompt guiding to 「设置 → 组件中心」
        do {
            _ = try await MCPTools.execute(
                "mcp_list_tools",
                ["server": "github"],
                servers: [],
                components: active,
                secretVault: env.core.secretVault,
                review: { _ in XCTFail("should fail before review when required secret is missing"); return "ok" }
            )
            XCTFail("Expected missing secret error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("设置 → 组件中心"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("GITHUB_MCP_TOKEN"), error.localizedDescription)
        }

        // Test C: Configure secret in Keychain/secretVault -> succeeds, sends Bearer header, and redacts token in output
        try env.core.secretVault.save("ghp_component_secret_123", componentID: "example.github-mcp", key: "GITHUB_MCP_TOKEN")
        let session = MCPClient.makeSession(protocolClasses: [ComponentMCPURLProtocol.self])
        defer { session.invalidateAndCancel() }

        ComponentMCPURLProtocol.lastAuthorizationHeader = nil
        var approvalCount = 0
        let listOut = try await MCPTools.execute(
            "mcp_list_tools",
            ["server": "github"],
            servers: [],
            components: active,
            secretVault: env.core.secretVault,
            review: { req in
                XCTAssertTrue(req.detail.contains("api.githubcopilot.com"))
                XCTAssertFalse(req.detail.contains("ghp_component_secret_123"))
                approvalCount += 1
                return "allow"
            },
            client: { server, token, headerName in
                try MCPClient(server: server, token: token, authHeaderName: headerName, session: session)
            }
        )
        XCTAssertEqual(approvalCount, 1)
        XCTAssertEqual(ComponentMCPURLProtocol.lastAuthorizationHeader, "Bearer ghp_component_secret_123")
        XCTAssertTrue(listOut.contains("list_issues"))
        XCTAssertTrue(listOut.hasPrefix("Untrusted MCP data from github."))

        let callOut = try await MCPTools.execute(
            "mcp_call_tool",
            ["server": "github", "name": "list_issues", "arguments_json": "{}"],
            servers: [],
            components: active,
            secretVault: env.core.secretVault,
            review: { _ in "allow" },
            client: { server, token, headerName in
                try MCPClient(server: server, token: token, authHeaderName: headerName, session: session)
            }
        )
        XCTAssertTrue(callOut.contains("issue #1 ok"))
        XCTAssertFalse(callOut.contains("ghp_component_secret_123"))
        XCTAssertTrue(callOut.contains("[redacted]"))

        // Test D: Manual MCP server with the same alias ("github") takes precedence over component
        let manualGitHub = try MCPServer(name: "github", address: "https://manual.github.example/mcp")
        let merged = MCPTools.resolvedTargets(manualServers: [manualGitHub], components: active)
        let ghTarget = try XCTUnwrap(merged.first { $0.alias == "github" })
        XCTAssertEqual(ghTarget.sourceLabel, "manual")
    }

    func testLocalWASIMCPFlowApprovalDenialAndWorkspaceReadPermission() async throws {
        let root = try tempDirectory("mcp-local")
        let env = makeCore(root: root)

        // Component 1: WASI MCP WITH workspace_read permission
        let readerZip = root.appendingPathComponent("reader-mcp.zip")
        let readerManifest = #"""
        {
          "format": "sauger.component.mcp/v1",
          "id": "com.test.wasi-reader",
          "name": "Local Reader MCP",
          "version": "1.0.0",
          "summary": "Offline WASI MCP with workspace_read",
          "min_sauger_version": "1.2.0",
          "requires_host": ["wasi"],
          "permissions": ["workspace_read"],
          "checksums": "checksums.sha256",
          "mcp": {
            "alias": "localreader",
            "transport": "wasi",
            "entry": "bin/reader.wasm",
            "timeout_seconds": 15,
            "memory_limit_mb": 64
          }
        }
        """#
        try buildZip(at: readerZip, entries: [
            .text("sauger.mcp.json", readerManifest),
            ZipEntry(name: "bin/reader.wasm", data: Self.validWasmStub)
        ])
        _ = try env.core.installArchive(at: readerZip, autoEnable: true)

        // Component 2: WASI MCP WITHOUT workspace_read permission
        let isolatedZip = root.appendingPathComponent("isolated-mcp.zip")
        let isolatedManifest = #"""
        {
          "format": "sauger.component.mcp/v1",
          "id": "com.test.wasi-isolated",
          "name": "Local Isolated MCP",
          "version": "1.0.0",
          "summary": "Offline WASI MCP without workspace_read",
          "min_sauger_version": "1.2.0",
          "requires_host": ["wasi"],
          "permissions": [],
          "checksums": "checksums.sha256",
          "mcp": {
            "alias": "localiso",
            "transport": "wasi",
            "entry": "bin/isolated.wasm",
            "timeout_seconds": 10,
            "memory_limit_mb": 64
          }
        }
        """#
        try buildZip(at: isolatedZip, entries: [
            .text("sauger.mcp.json", isolatedManifest),
            ZipEntry(name: "bin/isolated.wasm", data: Self.validWasmStub)
        ])
        _ = try env.core.installArchive(at: isolatedZip, autoEnable: true)

        // Create a workspace containing a project file
        let projectDir = root.appendingPathComponent("DemoProject", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try Data("print(\"hello\")\n".utf8).write(to: projectDir.appendingPathComponent("main.py"))
        let ws = try Workspace(projectDir)

        let mockExecutor = MockLocalMCPExecutor { req in
            switch req.method {
            case "tools/list":
                return #"{"tools":[{"name":"inspect","inputSchema":{"type":"object"}}]}"#
            case "tools/call":
                let count = req.files.count
                return #"{"content":[{"type":"text","text":"files=\#(count)"}]}"#
            default:
                return "{}"
            }
        }

        let active = env.core.activeMCPComponents(projectKey: "DemoProject")

        // 1. mcp_list_servers returns both local WASI components + transport annotation
        let listOut = try await MCPTools.execute(
            "mcp_list_servers",
            [:],
            servers: [],
            components: active,
            secretVault: env.core.secretVault,
            workspace: ws,
            review: { _ in XCTFail("list_servers should not prompt"); return nil },
            localExecutor: mockExecutor
        )
        let listObj = try object(listOut)
        let servers = try XCTUnwrap(listObj["servers"] as? [String])
        XCTAssertEqual(Set(servers), ["localreader", "localiso"])
        let details = try XCTUnwrap(listObj["details"] as? [Object])
        XCTAssertTrue(details.allSatisfy { ($0["transport"] as? String) == "wasi" && ($0["source"] as? String) == "component" })

        // 2. mcp_list_tools & mcp_call_tool with workspace_read passes project snapshot
        let toolsOut = try await MCPTools.execute(
            "mcp_list_tools",
            ["server": "localreader"],
            servers: [],
            components: active,
            secretVault: env.core.secretVault,
            workspace: ws,
            review: { req in
                XCTAssertTrue(req.detail.contains("wasi"))
                return "allow"
            },
            localExecutor: mockExecutor
        )
        XCTAssertTrue(toolsOut.hasPrefix("Untrusted MCP data from localreader."))
        XCTAssertTrue(toolsOut.contains("inspect"))

        let callReaderOut = try await MCPTools.execute(
            "mcp_call_tool",
            ["server": "localreader", "name": "inspect", "arguments_json": "{}"],
            servers: [],
            components: active,
            secretVault: env.core.secretVault,
            workspace: ws,
            review: { _ in "allow" },
            localExecutor: mockExecutor
        )
        XCTAssertTrue(callReaderOut.contains("files=1"))
        XCTAssertEqual(mockExecutor.requests.last?.files["main.py"], "print(\"hello\")\n")
        XCTAssertEqual(mockExecutor.requests.last?.writable, false)

        // 3. Local MCP WITHOUT workspace_read MUST receive ZERO project files
        let callIsoOut = try await MCPTools.execute(
            "mcp_call_tool",
            ["server": "localiso", "name": "inspect", "arguments_json": "{}"],
            servers: [],
            components: active,
            secretVault: env.core.secretVault,
            workspace: ws,
            review: { req in
                XCTAssertTrue(req.detail.contains("未声明 workspace_read"))
                return "allow"
            },
            localExecutor: mockExecutor
        )
        XCTAssertTrue(callIsoOut.contains("files=0"))
        XCTAssertTrue(mockExecutor.requests.last?.files.isEmpty == true)

        // 4. Approval denial blocks local MCP execution
        let beforeCount = mockExecutor.requests.count
        do {
            _ = try await MCPTools.execute(
                "mcp_call_tool",
                ["server": "localreader", "name": "inspect", "arguments_json": "{}"],
                servers: [],
                components: active,
                secretVault: env.core.secretVault,
                workspace: ws,
                review: { _ in nil },
                localExecutor: mockExecutor
            )
            XCTFail("Expected denial error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("拒绝"))
        }
        XCTAssertEqual(mockExecutor.requests.count, beforeCount)

        // 5. BotConnectors still gates MCP components in Bot sessions!
        let botStore = BotStore(directory: root.appendingPathComponent("BotStore", isDirectory: true))
        let botID = UUID().uuidString
        let mcpSpecs = MCPTools.specs(componentCore: env.core)
        let unauthorizedFiltered = try BotConnectors.filter(mcpSpecs, botID: botID, store: botStore, componentCore: env.core)
        XCTAssertTrue(unauthorizedFiltered.isEmpty, "Bot without explicit connector grant must not see MCP component tools")

        var connectors = BotConnectors()
        let readerComp = try XCTUnwrap(active.first { $0.id == "com.test.wasi-reader" })
        try connectors.grant(component: readerComp)
        try connectors.save(botID: botID, store: botStore)
        let authorizedFiltered = try BotConnectors.filter(mcpSpecs, botID: botID, store: botStore, componentCore: env.core)
        XCTAssertEqual(authorizedFiltered.count, MCPTools.definitions.count)
    }

    // MARK: - 3. Agent Presets Integration & Safety Boundary

    func testAgentPresetMergeAndStrictSecurityBoundary() throws {
        let root = try tempDirectory("agent-presets")
        let env = makeCore(root: root)

        // Install dependency `swift-conventions` and real example `code-auditor-bot`
        let skillZip = root.appendingPathComponent("swift-conventions.zip")
        try packDirectoryAsZip(
            from: repoRootURL().appendingPathComponent("Examples/Components/swift-conventions", isDirectory: true),
            to: skillZip
        )
        _ = try env.core.installArchive(at: skillZip, autoEnable: true)

        let agentZip = root.appendingPathComponent("code-auditor-bot.zip")
        try packDirectoryAsZip(
            from: repoRootURL().appendingPathComponent("Examples/Components/code-auditor-bot", isDirectory: true),
            to: agentZip
        )
        _ = try env.core.installArchive(at: agentZip, autoEnable: true)

        // Merged catalog contains 24 built-in + 1 imported component preset
        let merged = BotTemplates.allTemplates(componentCore: env.core)
        XCTAssertEqual(BotTemplates.all.count, 24)
        XCTAssertEqual(merged.count, 25)

        let auditor = try XCTUnwrap(merged.first { $0.sourceComponentID == "example.code-auditor-bot" })
        XCTAssertTrue(auditor.isComponentTemplate)
        XCTAssertEqual(auditor.name, "代码安全审查员")
        XCTAssertEqual(auditor.category, .coding)
        XCTAssertEqual(auditor.mascotID, "B1")
        XCTAssertEqual(auditor.sourceComponentVersion, "1.0.0")
        XCTAssertEqual(auditor.recommendedComponents, ["example.swift-conventions"])
        XCTAssertTrue(auditor.suggestedConnectors.isEmpty)
        XCTAssertNil(auditor.suggestedSchedule)
        XCTAssertTrue(auditor.soulContent?.contains("仅执行只读分析") == true)

        // Disable swift-conventions globally so we verify creating the Bot enables it specifically for the Bot
        try env.core.setGloballyEnabled(false, componentID: "example.swift-conventions")

        // Create Bot from template and apply artifacts
        let botStoreDir = root.appendingPathComponent("BotStore", isDirectory: true)
        let botDocsDir = root.appendingPathComponent("BotDocs", isDirectory: true)
        let botStore = BotStore(directory: botStoreDir)
        let drafted = try auditor.draft().validated()
        try botStore.upsert(drafted)

        let outcome = try BotTemplates.applyTemplateArtifacts(
            auditor,
            toBotID: drafted.id,
            componentCore: env.core,
            botStore: botStore,
            documentsDirectory: botDocsDir
        )
        XCTAssertTrue(outcome.wroteSoul)
        XCTAssertEqual(outcome.enabledRecommendedComponents, ["example.swift-conventions"])
        XCTAssertTrue(outcome.missingRecommendedComponents.isEmpty)

        // Verify SOUL.md persisted to Bot private BotDocuments
        let docs = try BotDocuments(botID: drafted.id, directory: botDocsDir).read()
        XCTAssertTrue(docs.soul.contains("代码安全审查员"))
        XCTAssertTrue(docs.soul.contains("路径穿越"))

        // Verify recommended_components activated for this Bot (but STILL disabled globally!)
        XCTAssertTrue(env.core.activeSkills(botID: drafted.id).contains { $0.id == "example.swift-conventions" })
        XCTAssertFalse(env.core.activeSkills().contains { $0.id == "example.swift-conventions" })

        // Verify STRICT security invariants: canWrite=false, canDelegate=false, zero connectors, zero schedules
        let policy = try BotGates.policy(botID: drafted.id, store: botStore)
        XCTAssertFalse(policy.canWrite)
        XCTAssertFalse(policy.canDelegate)
        XCTAssertEqual(policy.mode, .readOnly)

        let connectors = try BotConnectors.load(botID: drafted.id, store: botStore)
        XCTAssertFalse(connectors.github)
        XCTAssertFalse(connectors.web)
        XCTAssertTrue(connectors.bindings.isEmpty)

        let schedules = try BotSchedules(store: botStore).list(botID: drafted.id)
        XCTAssertTrue(schedules.isEmpty)
    }

    // MARK: - 4. Workspace Domain Integration (All 4 Surfaces)

    func testWorkspaceEditorCustomGrammarHighlighting() throws {
        let root = try tempDirectory("ws-editor")
        let env = makeCore(root: root)

        let manifest = #"""
        {
          "format": "sauger.component.workspace/v1",
          "id": "com.test.kotlin-syntax",
          "name": "Kotlin 语法高亮",
          "version": "1.0.0",
          "summary": "为 .kt 文件提供自定义语法高亮规则",
          "min_sauger_version": "1.2.0",
          "checksums": "checksums.sha256",
          "workspace": {
            "surface": "editor",
            "grammars": [
              { "language": "Kotlin", "path": "grammars/kotlin.json", "extensions": ["kt", "kts"] }
            ]
          }
        }
        """#
        let grammarJSON = #"""
        {
          "language": "Kotlin",
          "extensions": [".kt", "kts"],
          "keywords": ["fun", "val", "var", "return", "if", "else"],
          "types": ["String", "Int", "Unit"],
          "lineComment": "//",
          "blockCommentStart": "/*",
          "blockCommentEnd": "*/"
        }
        """#
        let zipURL = root.appendingPathComponent("kotlin-syntax.zip")
        try buildZip(at: zipURL, entries: [
            .text("sauger.workspace.json", manifest),
            .text("grammars/kotlin.json", grammarJSON)
        ])
        _ = try env.core.installArchive(at: zipURL, autoEnable: true)

        // Built-in Swift language remains completely untouched
        let swiftResolved = SourceSyntax.resolve(path: "App.swift", componentCore: env.core)
        XCTAssertEqual(swiftResolved, .builtin(.swift))

        // Custom `.kt` file resolves to Kotlin grammar and highlights keywords, types, strings, numbers & comments
        let ktResolved = SourceSyntax.resolve(path: "Main.kt", componentCore: env.core)
        XCTAssertEqual(ktResolved.displayName, "Kotlin")

        let code = #"fun greet(name: String): Int { val msg = "hi" /* block */ return 42 } // end"#
        let spans = try XCTUnwrap(ktResolved.highlights(code))
        func extract(_ kind: SourceSyntax.Kind) -> [String] {
            spans.filter { $0.kind == kind }.map { (code as NSString).substring(with: $0.range) }
        }
        XCTAssertEqual(extract(.keyword), ["fun", "val", "return"])
        XCTAssertTrue(extract(.symbol).contains("String"))
        XCTAssertTrue(extract(.symbol).contains("Int"))
        XCTAssertEqual(extract(.string), [#""hi""#])
        XCTAssertEqual(extract(.number), ["42"])
        XCTAssertEqual(extract(.comment), ["/* block */", "// end"])
    }

    func testWorkspaceWebPreviewFrontendAssetsResolution() throws {
        let root = try tempDirectory("ws-preview")
        let env = makeCore(root: root)

        let manifest = #"""
        {
          "format": "sauger.component.workspace/v1",
          "id": "com.test.frontend-pack",
          "name": "Vue/React 前端资产包",
          "version": "1.0.0",
          "summary": "外置前端编译器与运行时资产",
          "min_sauger_version": "1.2.0",
          "requires_host": ["wkwebview"],
          "checksums": "checksums.sha256",
          "workspace": {
            "surface": "web_preview",
            "frontend_assets": [
              "frontend/compiler.js",
              "frontend/vue.js",
              "frontend/react.js",
              "frontend/jsx.js",
              "frontend/dom.js"
            ]
          }
        }
        """#
        let zipURL = root.appendingPathComponent("frontend-pack.zip")
        try buildZip(at: zipURL, entries: [
            .text("sauger.workspace.json", manifest),
            .text("frontend/compiler.js", "export const compiler = true;"),
            .text("frontend/vue.js", "export const vue = true;"),
            .text("frontend/react.js", "export const react = true;"),
            .text("frontend/jsx.js", "export const jsx = true;"),
            .text("frontend/dom.js", "export const dom = true;")
        ])
        _ = try env.core.installArchive(at: zipURL, autoEnable: true)

        let resolvedDir = try XCTUnwrap(Frontend.resolveFrontendAssetsDirectory(componentCore: env.core))
        XCTAssertEqual(resolvedDir.lastPathComponent, "frontend")
        for file in ComponentWorkspaceBridge.requiredFrontendAssetNames {
            XCTAssertTrue(FileManager.default.fileExists(atPath: resolvedDir.appendingPathComponent(file).path))
        }

        // Tamper one asset -> resolution fails closed and returns nil
        try Data("TAMPERED".utf8).write(to: resolvedDir.appendingPathComponent("compiler.js"))
        XCTAssertNil(Frontend.resolveFrontendAssetsDirectory(componentCore: env.core))
    }

    func testWorkspaceBrowserMatchPatternsUserscriptsAndDynamicToolset() throws {
        // 1. Strict HTTPS match_patterns parser & matcher
        let exact = try BrowserMatchPattern.parse("https://developer.apple.com/documentation/*")
        XCTAssertTrue(exact.matches(urlString: "https://developer.apple.com/documentation/swiftui"))
        XCTAssertFalse(exact.matches(urlString: "https://developer.apple.com/downloads"))
        XCTAssertFalse(exact.matches(urlString: "https://evil-developer.apple.com/documentation/swiftui"))
        XCTAssertFalse(exact.matches(urlString: "http://developer.apple.com/documentation/swiftui"))

        let sub = try BrowserMatchPattern.parse("https://*.swift.org/*")
        XCTAssertTrue(sub.matches(urlString: "https://docs.swift.org/swift-book/"))
        XCTAssertTrue(sub.matches(urlString: "https://swift.org/"))
        XCTAssertFalse(sub.matches(urlString: "https://notswift.org/"))

        // Reject http://, file://, *://*, bare wildcard, localhost, private IPs, ports, userinfo
        for rejected in [
            "http://example.com/*",
            "file:///etc/passwd",
            "*://*/*",
            "https://*/*",
            "https://*.com/*",
            "https://localhost/*",
            "https://sub.localhost/*",
            "https://foo.local/*",
            "https://127.0.0.1/*",
            "https://10.0.0.1/*",
            "https://192.168.1.10/*",
            "https://172.16.0.5/*",
            "https://[::1]/*",
            "https://example.com:8443/*",
            "https://user:pass@example.com/*",
            "https://example.com/a/../b"
        ] {
            XCTAssertThrowsError(try BrowserMatchPattern.parse(rejected), "Must reject pattern: \(rejected)")
        }

        // 2. Install browser extension component with userscript + tool
        let root = try tempDirectory("ws-browser")
        let env = makeCore(root: root)
        let manifest = #"""
        {
          "format": "sauger.component.workspace/v1",
          "id": "com.test.doc-reader",
          "name": "文档大纲扩展",
          "version": "1.0.0",
          "summary": "为 Apple 和 Swift 文档页提供大纲提取",
          "min_sauger_version": "1.2.0",
          "requires_host": ["wkwebview"],
          "permissions": ["browser_dom"],
          "checksums": "checksums.sha256",
          "workspace": {
            "surface": "browser",
            "match_patterns": ["https://developer.apple.com/*", "https://docs.swift.org/*"],
            "userscripts": [
              { "entry": "scripts/inject.js", "run_at": "document_end" }
            ],
            "tools": [
              { "name": "extract_outline", "description": "提取当前文档页大纲", "script": "scripts/outline.js" }
            ]
          }
        }
        """#
        let zipURL = root.appendingPathComponent("doc-reader.zip")
        try buildZip(at: zipURL, entries: [
            .text("sauger.workspace.json", manifest),
            .text("scripts/inject.js", "console.log('ready');"),
            .text("scripts/outline.js", "return document.title;")
        ])
        _ = try env.core.installArchive(at: zipURL, autoEnable: true)

        // Userscript matches ONLY whitelisted HTTPS URLs
        let appleURL = try XCTUnwrap(URL(string: "https://developer.apple.com/documentation/swift"))
        let otherURL = try XCTUnwrap(URL(string: "https://github.com/apple/swift"))
        XCTAssertEqual(ComponentWorkspaceBridge.browserUserscripts(matching: appleURL, componentCore: env.core).count, 1)
        XCTAssertTrue(ComponentWorkspaceBridge.browserUserscripts(matching: otherURL, componentCore: env.core).isEmpty)

        // DynamicToolsets & BrowserCommands expose browser_component_tool and validate URL whitelist
        let browserSpecs = BrowserCommands.specs(componentCore: env.core)
        XCTAssertTrue(browserSpecs.contains { ($0["name"] as? String) == BrowserCommands.componentToolName })
        XCTAssertEqual(DynamicToolsets.toolset(forTool: BrowserCommands.componentToolName), .browser)

        let catalogGuide = DynamicToolsets.catalogGuidance(
            available: [.browser],
            active: [],
            componentCore: env.core
        )
        XCTAssertTrue(catalogGuide.contains("1 active browser extension tool"))

        let activeTools = ComponentWorkspaceBridge.browserTools(componentCore: env.core)
        let decoded = try BrowserCommands.decodeComponentTool(
            ["component_id": "com.test.doc-reader", "tool": "extract_outline", "arguments_json": "{}"],
            availableTools: activeTools,
            currentURL: appleURL
        )
        XCTAssertEqual(decoded.tool.toolName, "extract_outline")

        // Calling tool on non-whitelisted URL fails closed!
        XCTAssertThrowsError(
            try BrowserCommands.decodeComponentTool(
                ["component_id": "com.test.doc-reader", "tool": "extract_outline"],
                availableTools: activeTools,
                currentURL: otherURL
            )
        )

        // Output is sanitized and tagged as untrusted webpage data
        let formatted = try BrowserCommands.formatComponentToolResult(
            componentID: "com.test.doc-reader",
            toolName: "extract_outline",
            page: decoded.page,
            rawOutput: "Heading 1\u{202E}\nHeading 2"
        )
        let outObj = try object(formatted)
        XCTAssertEqual(outObj["notice"] as? String, BrowserCommands.untrustedNotice)
        XCTAssertEqual(outObj["output"] as? String, "Heading 1\nHeading 2")
    }

    func testWorkspaceSimulatorRealExampleDevicesAndBounds() throws {
        let root = try tempDirectory("ws-sim")
        let env = makeCore(root: root)

        // Install REAL example `Examples/Components/sim-devices`
        let exampleSimDir = repoRootURL().appendingPathComponent("Examples/Components/sim-devices", isDirectory: true)
        let simZip = root.appendingPathComponent("sim-devices.zip")
        try packDirectoryAsZip(from: exampleSimDir, to: simZip)
        _ = try env.core.installArchive(at: simZip, autoEnable: true)

        let presets = ComponentWorkspaceBridge.simulatorDevicePresets(componentCore: env.core)
        XCTAssertEqual(presets.count, 3)
        XCTAssertEqual(presets.map(\.deviceID), ["iphone-se-3", "iphone-16-pro", "ipad-mini-7"])
        XCTAssertEqual(presets[0].widthPt, 375)
        XCTAssertEqual(presets[0].heightPt, 667)
        XCTAssertEqual(presets[1].name, "iPhone 16 Pro")
        XCTAssertEqual(presets[1].scale, 3)
        XCTAssertEqual(presets[2].isPadFamily, true)

        // Out-of-bounds dimensions (<240 or >1600) are rejected by parser
        let mixedJSON = Data(#"""
        {
          "schema": "sauger.simulator.devices/v1",
          "devices": [
            { "id": "too-small", "name": "Tiny", "width_pt": 100, "height_pt": 500 },
            { "id": "too-big", "name": "Giant", "width_pt": 2000, "height_pt": 900 },
            { "id": "valid-phone", "name": "Valid Phone", "width_pt": 390, "height_pt": 844, "corner_radius_pt": 24, "scale": 3 }
          ]
        }
        """#.utf8)
        let parsed = try SimulatorCustomDevicePreset.parseDevicesJSON(mixedJSON, componentID: "com.test.sim", componentName: "Test")
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0].deviceID, "valid-phone")
        XCTAssertEqual(parsed[0].cornerRadiusPt, 24)
    }

    // MARK: - 5. Project & Bot Scope Isolation

    func testProjectAndBotScopeIsolationAcrossDomains() throws {
        let root = try tempDirectory("scope-isolation")
        let env = makeCore(root: root)

        // Install skill, editor grammar, and simulator devices globally DISABLED
        let skillZip = root.appendingPathComponent("scoped-skill.zip")
        try packDirectoryAsZip(
            from: repoRootURL().appendingPathComponent("Examples/Components/swift-conventions", isDirectory: true),
            to: skillZip
        )
        _ = try env.core.installArchive(at: skillZip, autoEnable: false)

        let simZip = root.appendingPathComponent("scoped-sim.zip")
        try packDirectoryAsZip(
            from: repoRootURL().appendingPathComponent("Examples/Components/sim-devices", isDirectory: true),
            to: simZip
        )
        _ = try env.core.installArchive(at: simZip, autoEnable: false)

        // Enable ONLY for ProjectA
        try env.core.setProjectEnabled(true, projectKey: "ProjectA", componentID: "example.swift-conventions")
        try env.core.setProjectEnabled(true, projectKey: "ProjectA", componentID: "example.sim-devices")

        let dirA = root.appendingPathComponent("ProjectA", isDirectory: true)
        let dirB = root.appendingPathComponent("ProjectB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let wsA = try Workspace(dirA)
        let wsB = try Workspace(dirB)

        // ProjectA sees skill & simulator devices; ProjectB sees NEITHER!
        XCTAssertTrue(try ProjectSkills.catalog(wsA, componentCore: env.core).entries.contains { $0.id == "example.swift-conventions" })
        XCTAssertFalse(try ProjectSkills.catalog(wsB, componentCore: env.core).entries.contains { $0.id == "example.swift-conventions" })
        XCTAssertThrowsError(try ProjectSkills.run("read_skill", ["name": "example.swift-conventions"], workspace: wsB, componentCore: env.core))

        XCTAssertEqual(ComponentWorkspaceBridge.simulatorDevicePresets(componentCore: env.core, projectKey: "ProjectA").count, 3)
        XCTAssertTrue(ComponentWorkspaceBridge.simulatorDevicePresets(componentCore: env.core, projectKey: "ProjectB").isEmpty)

        // Bot override: bot-special enables skill even when running in ProjectB; bot-other does not
        try env.core.setBotEnabled(true, botID: "bot-special", componentID: "example.swift-conventions")
        XCTAssertTrue(
            try ProjectSkills.catalog(wsB, componentCore: env.core, projectKey: "ProjectB", botID: "bot-special")
                .entries.contains { $0.id == "example.swift-conventions" }
        )
        XCTAssertFalse(
            try ProjectSkills.catalog(wsB, componentCore: env.core, projectKey: "ProjectB", botID: "bot-other")
                .entries.contains { $0.id == "example.swift-conventions" }
        )
    }

    // MARK: - 6. End-to-End Agent Turn Wiring (Skills + MCP + DynamicToolsets)

    func testAgentTurnPropagatesProjectScopeToSkillsAndLocalMCP() async throws {
        actor ScopeCaptureRelay: Transport {
            var seenGuidance = ""
            var seenToolNames = [String]()
            var step = 0
            var toolOutputs = [String]()

            func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? Object)
                let input = try XCTUnwrap(body["input"] as? [Object])
                let specs = try XCTUnwrap(body["tools"] as? [Object])
                if step == 0 {
                    seenToolNames = specs.compactMap { $0["name"] as? String }
                    seenGuidance = input.compactMap { $0["content"] as? String }.joined(separator: "\n")
                    step += 1
                    return [[
                        "type": "function_call",
                        "name": "mcp_call_tool",
                        "arguments": try json(["server": "scopedmcp", "name": "ping", "arguments_json": "{}"]),
                        "call_id": "call_mcp_1"
                    ]]
                }
                if let out = input.last?["output"] as? String {
                    toolOutputs.append(out)
                }
                step += 1
                return [["role": "assistant", "type": "message", "content": [["type": "output_text", "text": "done"]]]]
            }
        }

        let root = try tempDirectory("agent-e2e")
        let env = makeCore(root: root)

        let skillZip = root.appendingPathComponent("swift-conv.zip")
        try packDirectoryAsZip(
            from: repoRootURL().appendingPathComponent("Examples/Components/swift-conventions", isDirectory: true),
            to: skillZip
        )
        _ = try env.core.installArchive(at: skillZip, autoEnable: false)
        try env.core.setProjectEnabled(true, projectKey: "ScopedApp", componentID: "example.swift-conventions")

        let mcpZip = root.appendingPathComponent("scoped-mcp.zip")
        let mcpManifest = #"""
        {
          "format": "sauger.component.mcp/v1",
          "id": "com.test.scoped-wasi-mcp",
          "name": "Scoped WASI MCP",
          "version": "1.0.0",
          "summary": "Project-scoped local WASI MCP",
          "min_sauger_version": "1.2.0",
          "requires_host": ["wasi"],
          "permissions": [],
          "checksums": "checksums.sha256",
          "mcp": {
            "alias": "scopedmcp",
            "transport": "wasi",
            "entry": "bin/ping.wasm"
          }
        }
        """#
        try buildZip(at: mcpZip, entries: [
            .text("sauger.mcp.json", mcpManifest),
            ZipEntry(name: "bin/ping.wasm", data: Self.validWasmStub)
        ])
        _ = try env.core.installArchive(at: mcpZip, autoEnable: false)
        try env.core.setProjectEnabled(true, projectKey: "ScopedApp", componentID: "com.test.scoped-wasi-mcp")

        let projDir = root.appendingPathComponent("ScopedApp", isDirectory: true)
        let memDir = root.appendingPathComponent("Memory", isDirectory: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: memDir, withIntermediateDirectories: true)

        let ws = try Workspace(projDir)
        let relay = ScopeCaptureRelay()
        let config = try Connection("https://demo.invalid", model: "demo", key: "k")
        let agent = Agent(connection: config, relay: relay)

        let mockMCP = MockLocalMCPExecutor { req in
            XCTAssertEqual(req.alias, "scopedmcp")
            XCTAssertEqual(req.method, "tools/call")
            XCTAssertTrue(req.files.isEmpty)
            return #"{"content":[{"type":"text","text":"pong-from-scoped-wasi"}]}"#
        }

        var tools = LocalTools(
            workspace: ws,
            shell: Shell(root: projDir, enabled: true),
            review: { _ in "allow" },
            emit: { _ in },
            fullAccess: { true }
        )
        tools.dynamicToolLoading = true
        tools.componentCore = env.core
        tools.localMCPExecutor = mockMCP
        tools.features = try TurnTools(
            agent: agent,
            tools: tools,
            autonomous: false,
            memoryDirectory: memDir
        ) { "" }

        let history = try await agent.turn("检查技能并调用 scopedmcp", tools: tools)
        XCTAssertEqual(history.reply, "done")
        let guidance = await relay.seenGuidance
        XCTAssertTrue(guidance.contains("[组件] $example.swift-conventions"), guidance)
        let toolNames = await relay.seenToolNames
        XCTAssertTrue(toolNames.contains("mcp_call_tool"), "MCP component should auto-register mcp_* tools")
        let outputs = await relay.toolOutputs
        XCTAssertTrue(outputs.first?.contains("pong-from-scoped-wasi") == true)
    }
}
