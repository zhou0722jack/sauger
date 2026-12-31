import XCTest
import Foundation
@testable import SaugerCore

final class ComponentExternalRuntimeTests: XCTestCase {
    private static let allHosts = Set(ComponentHostCapability.allCases)
    private static let validWasmStub = Data([0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00])

    private struct ZipEntry {
        let name: String
        let data: Data
        static func text(_ name: String, _ content: String) -> ZipEntry {
            ZipEntry(name: name, data: Data(content.utf8))
        }
    }

    private final class SyncRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var items = [(payload: EngineAssetsSyncPayload, json: String)]()

        func record(_ payload: EngineAssetsSyncPayload, _ json: String) -> Bool {
            lock.lock()
            items.append((payload, json))
            lock.unlock()
            return true
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return items.count
        }

        var last: (payload: EngineAssetsSyncPayload, json: String)? {
            lock.lock()
            defer { lock.unlock() }
            return items.last
        }
    }

    private func tempDirectory(_ label: String = "stage3") throws -> URL {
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
        hosts: Set<ComponentHostCapability> = allHosts,
        recorder: SyncRecorder? = nil
    ) -> (core: ComponentCore, docs: URL, support: URL) {
        let docs = root.appendingPathComponent("Documents", isDirectory: true)
        let support = root.appendingPathComponent("Support", isDirectory: true)
        let backend = InMemoryComponentSecretBackend()
        let statuses = ComponentHostCapability.allCases.map { cap in
            HostCapabilityStatus(capability: cap, available: hosts.contains(cap), detail: cap.rawValue)
        }
        let handler: (@Sendable (EngineAssetsSyncPayload, String) -> Bool)? = recorder.map { rec in
            { @Sendable payload, json in rec.record(payload, json) }
        }
        let core = ComponentCore(
            documentsDirectory: docs,
            supportDirectory: support,
            secretVault: ComponentSecretVault(backend: backend),
            hostCapabilitiesProvider: { statuses },
            engineSyncHandler: handler
        )
        return (core, docs, support)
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

    // MARK: - 1. syncEngineAssets collection, scoping, and tamper rejection

    func testSyncEngineAssetsCollectsActiveTrustedAssetsAndRespectsScopeAndTamper() throws {
        let root = try tempDirectory("sync-assets")
        let recorder = SyncRecorder()
        let (core, _, _) = makeCore(root: root, recorder: recorder)

        // 1. Python runtime component
        let pyZip = root.appendingPathComponent("py.zip")
        try buildZip(at: pyZip, entries: [
            .text("sauger.runtime.json", """
            {
              "format": "sauger.component.runtime/v1",
              "id": "test.python-wasi",
              "name": "Python WASI",
              "version": "3.11.3",
              "summary": "Python WASI fixture",
              "min_sauger_version": "1.2.0",
              "requires_host": ["wasi"],
              "permissions": ["workspace_read"],
              "checksums": "checksums.sha256",
              "runtime": {
                "language": "python",
                "engine": "wasi",
                "wasm": "bin/python-3.11.3.wasm",
                "sysroot": "sysroot/python-3.11.3.tar.gz",
                "commands": ["python", "python3"]
              }
            }
            """),
            ZipEntry(name: "bin/python-3.11.3.wasm", data: Self.validWasmStub),
            .text("sysroot/python-3.11.3.tar.gz", "fake-tar-gz"),
        ])
        _ = try core.installArchive(at: pyZip)

        // 2. Clang WASI compiler toolchain component (C + C++)
        let clangZip = root.appendingPathComponent("clang.zip")
        try buildZip(at: clangZip, entries: [
            .text("sauger.toolchain.json", """
            {
              "format": "sauger.component.toolchain/v1",
              "id": "test.clang-wasi",
              "name": "Clang WASI",
              "version": "0.10.3",
              "summary": "Clang WASI fixture",
              "min_sauger_version": "1.2.0",
              "requires_host": ["wasi"],
              "permissions": ["workspace_read"],
              "checksums": "checksums.sha256",
              "toolchain": {
                "role": "wasi_compiler",
                "languages": ["c", "cpp"],
                "compiler_wasm": "bin/clang.wasm",
                "linker_wasm": "bin/wasm-ld.wasm",
                "sysroot": "sysroot/clang-fs.tar.gz"
              }
            }
            """),
            ZipEntry(name: "bin/clang.wasm", data: Self.validWasmStub),
            ZipEntry(name: "bin/wasm-ld.wasm", data: Self.validWasmStub),
            .text("sysroot/clang-fs.tar.gz", "fake-clang-sysroot"),
        ])
        _ = try core.installArchive(at: clangZip)

        // 3. Web Preview frontend component
        let webZip = root.appendingPathComponent("web-preview.zip")
        try buildZip(at: webZip, entries: [
            .text("sauger.workspace.json", """
            {
              "format": "sauger.component.workspace/v1",
              "id": "test.web-preview",
              "name": "Web Preview",
              "version": "1.0.0",
              "summary": "Vue/React frontend assets fixture",
              "min_sauger_version": "1.2.0",
              "requires_host": ["wasi", "wkwebview"],
              "permissions": ["workspace_read"],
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
            """),
            .text("frontend/compiler.js", "() => ({ code: '', css: '' })"),
            .text("frontend/vue.js", "export const createApp = () => {};"),
            .text("frontend/react.js", "export default {};"),
            .text("frontend/jsx.js", "export const jsx = () => {};"),
            .text("frontend/dom.js", "export const createRoot = () => {};"),
        ])
        _ = try core.installArchive(at: webZip)

        // Sync global scope
        XCTAssertTrue(core.syncEngineAssets())
        let first = try XCTUnwrap(recorder.last)
        let langs = Set(first.payload.runtimes.map(\.language))
        XCTAssertEqual(langs, Set(["python", "c", "cpp"]))
        let pyEntry = try XCTUnwrap(first.payload.runtimes.first(where: { $0.language == "python" }))
        XCTAssertEqual(pyEntry.wasm, "bin/python-3.11.3.wasm")
        XCTAssertEqual(pyEntry.sysroot, "sysroot/python-3.11.3.tar.gz")
        let cppEntry = try XCTUnwrap(first.payload.runtimes.first(where: { $0.language == "cpp" }))
        XCTAssertEqual(cppEntry.wasm, "bin/clang.wasm")
        XCTAssertEqual(cppEntry.linkerWasm, "bin/wasm-ld.wasm")
        XCTAssertEqual(cppEntry.sysroot, "sysroot/clang-fs.tar.gz")
        XCTAssertTrue(first.payload.frontendDir.hasSuffix("frontend"))
        XCTAssertTrue(first.json.contains("\"frontend_dir\""))
        XCTAssertTrue(first.json.contains("\"linker_wasm\""))

        // Project-level disable removes python for that project only
        try core.setProjectEnabled(false, projectKey: "projA", componentID: "test.python-wasi")
        XCTAssertTrue(core.syncEngineAssets(projectKey: "projA"))
        let projASync = try XCTUnwrap(recorder.last)
        XCTAssertEqual(Set(projASync.payload.runtimes.map(\.language)), Set(["c", "cpp"]))
        XCTAssertTrue(core.hasExternalRuntime(for: "python"))
        XCTAssertFalse(core.hasExternalRuntime(for: "python", projectKey: "projA"))

        // Tampering with python wasm on disk immediately omits it from sync payload via SHA-256 verification
        let pyDir = core.installer.installDirectory(domain: .runtime, id: "test.python-wasi")
        try Data([0x00, 0x61, 0x73, 0x6D, 0xFF, 0xFF, 0xFF, 0xFF])
            .write(to: pyDir.appendingPathComponent("bin/python-3.11.3.wasm"))
        XCTAssertTrue(core.syncEngineAssets())
        let afterTamper = try XCTUnwrap(recorder.last)
        XCTAssertFalse(afterTamper.payload.runtimes.contains(where: { $0.language == "python" }))
    }

    // MARK: - 2. Lite capability flags, missing messages, and execution hooks

    func testLiteCapabilityFlagMissingPromptsAndPreExecutionSyncHooks() async throws {
        let root = try tempDirectory("lite-hooks")
        let recorder = SyncRecorder()
        let (core, _, _) = makeCore(root: root, recorder: recorder)

        // Non-lite Windows test build reports isLiteBuild == false
        #if SAUGER_LITE
        XCTAssertTrue(ComponentCore.isLiteBuild)
        #else
        XCTAssertFalse(ComponentCore.isLiteBuild)
        #endif

        // Missing runtime messages mention 「设置 → 组件中心」 and language display names
        for (lang, expectedName) in [
            ("python", "Python"),
            ("unittest", "Python"),
            ("js", "JavaScript"),
            ("node", "Node.js / QuickJS"),
            ("go", "Go"),
            ("c", "C"),
            ("cpp", "C++"),
            ("swift", "Swift"),
            ("rust", "Rust"),
            ("objc", "Objective-C"),
            ("objcpp", "Objective-C++"),
        ] {
            let msg = ComponentCore.liteMissingRuntimeMessage(for: lang)
            XCTAssertTrue(msg.contains("当前轻量化版本未内置"), msg)
            XCTAssertTrue(msg.contains("「\(expectedName)」"), msg)
            XCTAssertTrue(msg.contains("设置 → 组件中心"), msg)
        }

        // Lite frontend availability guard throws when missing Vue/React component
        XCTAssertThrowsError(
            try Frontend.validateLiteFrontendAvailability(
                files: ["src/App.vue": "<template><div/></template>"],
                componentCore: core,
                isLiteBuild: true
            )
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("设置 → 组件中心"))
            XCTAssertTrue(error.localizedDescription.contains("Vue/React"))
        }

        // Plain JS without framework imports is allowed even without web_preview component
        XCTAssertNoThrow(
            try Frontend.validateLiteFrontendAvailability(
                files: ["src/main.js": "console.log('plain esm');"],
                componentCore: core,
                isLiteBuild: true
            )
        )

        // ProgramRequest.perform triggers componentCore.syncEngineAssets before attempting execution
        let req = ProgramRequest(
            language: "js",
            entry: "main.js",
            sources: [],
            files: ["main.js": "console.log(1)"],
            args: [],
            stdin: ""
        )
        let beforeCount = recorder.count
        _ = try? await req.perform(io: nil, projectKey: "demo-proj", componentCore: core)
        XCTAssertEqual(recorder.count, beforeCount + 1)

        // Frontend.bundle also triggers componentCore.syncEngineAssets before bundling
        let entry = try XCTUnwrap(Frontend.entry("<script type=module src='/src/main.js'></script>"))
        let beforeFrontCount = recorder.count
        _ = try? Frontend.bundle(entry, files: ["src/main.js": "console.log(1)"], assets: [], componentCore: core)
        XCTAssertEqual(recorder.count, beforeFrontCount + 1)
    }

    // MARK: - 3. Validate all official generated component ZIP packs via ComponentInspector & ComponentInstaller

    func testOfficialComponentPackZipsInspectVerifyAndInstall() throws {
        let packsDir = repoRootURL().appendingPathComponent("xtool/dist/component-packs", isDirectory: true)
        guard FileManager.default.fileExists(atPath: packsDir.path) else {
            throw XCTSkip("xtool/dist/component-packs not generated yet; run python3 xtool/component_packs.py first")
        }

        let expectedPacks: [(file: String, kind: ComponentPackageKind, id: String)] = [
            ("official.python-3.11-wasi-3.11.3.zip", .runtime, "official.python-3.11-wasi"),
            ("official.quickjs-wasi-0.10.3.zip", .runtime, "official.quickjs-wasi"),
            ("official.go-yaegi-wasi-1.0.0.zip", .runtime, "official.go-yaegi-wasi"),
            ("official.clang-wasi-0.10.3.zip", .toolchain, "official.clang-wasi"),
            ("official.vue-react-preview-1.0.0.zip", .workspace, "official.vue-react-preview"),
            ("official.starter-bundle-1.0.0.zip", .bundle, "official.starter-bundle"),
            ("official.ios-native-compiler-0.11.4.zip", .toolchain, "official.ios-native-compiler"),
        ]

        // 1. Verify SHA256SUMS.txt matches every generated ZIP byte-for-byte
        let sumsURL = packsDir.appendingPathComponent("SHA256SUMS.txt")
        let sumsText = try String(contentsOf: sumsURL, encoding: .utf8)
        var recordedSums = [String: String]()
        for line in sumsText.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            let parts = line.components(separatedBy: "  ")
            XCTAssertEqual(parts.count, 2, "invalid SHA256SUMS line: \(line)")
            recordedSums[parts[1]] = parts[0]
        }
        XCTAssertEqual(Set(recordedSums.keys), Set(expectedPacks.map(\.file)))

        // 2. Inspect EVERY official ZIP with ComponentInspector (zero-extraction pre-flight check)
        for spec in expectedPacks {
            let zipURL = packsDir.appendingPathComponent(spec.file)
            XCTAssertTrue(FileManager.default.fileExists(atPath: zipURL.path), "Missing \(spec.file)")
            let actualHash = try ComponentTrustVault.sha256(of: zipURL)
            XCTAssertEqual(actualHash, recordedSums[spec.file], "SHA256SUMS mismatch for \(spec.file)")

            let report = try ComponentInspector.inspectArchive(
                at: zipURL,
                availableHostCapabilities: Self.allHosts
            )
            XCTAssertEqual(report.kind, spec.kind, spec.file)
            XCTAssertEqual(report.manifest.id, spec.id, spec.file)
            XCTAssertFalse(report.isLegacyFallback, spec.file)
            XCTAssertTrue(report.hasChecksumsFile, spec.file)
            XCTAssertTrue(report.canInstallOnCurrentHost, spec.file)

            if spec.id == "official.quickjs-wasi" {
                let cmds = Set(report.manifest.runtime?.commands ?? [])
                XCTAssertTrue(Set(["js", "qjs", "quickjs", "node"]).isSubset(of: cmds))
            }
            if spec.id == "official.clang-wasi" {
                XCTAssertEqual(report.manifest.toolchain?.role, .wasiCompiler)
                XCTAssertEqual(Set(report.manifest.toolchain?.languages ?? []), Set(["c", "cpp"]))
            }
            if spec.id == "official.ios-native-compiler" {
                XCTAssertEqual(report.manifest.toolchain?.role, .nativeDylib)
                XCTAssertEqual(report.manifest.toolchain?.libraries.count, 15)
                XCTAssertEqual(report.manifest.toolchain?.nativeToolchain, "NativeToolchain")
                XCTAssertTrue(Set(report.manifest.requiresHost).isSuperset(of: [.keychainSign, .nativeDylibResign]))
            }
            if spec.id == "official.vue-react-preview" {
                XCTAssertEqual(report.manifest.workspace?.surface, .webPreview)
                XCTAssertEqual(report.manifest.workspace?.frontendAssets.count, 5)
            }
            if spec.id == "official.starter-bundle" {
                XCTAssertEqual(report.subcomponents.count, 4)
                let subIDs = Set(report.subcomponents.map(\.id))
                XCTAssertEqual(subIDs, Set([
                    "official.quickjs-wasi",
                    "official.vue-react-preview",
                    "example.swift-conventions",
                    "example.sim-devices",
                ]))
            }
        }

        // 3. Install official.starter-bundle into a Lite-like host WITHOUT live_process:
        // required components (quickjs, vue-react-preview, swift-conventions) install & sync cleanly,
        // while optional sim-devices is gracefully skipped!
        let liteRoot = try tempDirectory("install-starter-lite")
        let liteRecorder = SyncRecorder()
        let liteHosts: Set<ComponentHostCapability> = [.wasi, .wkwebview, .libgit2, .packager, .keychainSign]
        let (liteCore, _, _) = makeCore(root: liteRoot, hosts: liteHosts, recorder: liteRecorder)

        let starterURL = packsDir.appendingPathComponent("official.starter-bundle-1.0.0.zip")
        let installResult = try liteCore.installArchive(at: starterURL)
        XCTAssertEqual(Set(installResult.installed.map(\.id)), Set([
            "official.quickjs-wasi",
            "official.vue-react-preview",
            "example.swift-conventions",
        ]))
        XCTAssertEqual(installResult.skippedOptional.count, 1)
        XCTAssertTrue(installResult.skippedOptional[0].relativePath.contains("sim-devices"))

        XCTAssertTrue(liteCore.syncEngineAssets())
        let synced = try XCTUnwrap(liteRecorder.last)
        XCTAssertEqual(synced.payload.runtimes.map(\.language), ["js"])
        XCTAssertFalse(synced.payload.frontendDir.isEmpty)
        XCTAssertNoThrow(
            try Frontend.validateLiteFrontendAvailability(
                files: ["src/App.vue": "<template><div/></template>"],
                componentCore: liteCore,
                isLiteBuild: true
            )
        )
    }
}
