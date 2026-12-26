import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

final class NativeSDKManagerTests: XCTestCase {
    private var root: URL!
    private var docs: URL!
    private var meta: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("s-\(UUID().uuidString.prefix(6))")
        docs = root.appendingPathComponent("D", isDirectory: true)
        meta = root.appendingPathComponent("M", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true)
        suiteName = "sauger.sdk.test.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        if let suiteName { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func manager() -> NativeSDKManager {
        NativeSDKManager(documentsDirectory: docs, metadataDirectory: meta, defaults: defaults)
    }

    // Minimal ZIP32 builder supporting Store (0), raw Deflate stored-block (8), and Unix symlinks.
    private struct TestZipEntry {
        let name: String
        let data: Data
        let isSymlink: Bool
        let deflate: Bool
        let corruptCRC: Bool
        let fakeUncompressedSize: UInt32?

        init(
            _ name: String,
            _ text: String = "",
            isSymlink: Bool = false,
            deflate: Bool = false,
            corruptCRC: Bool = false,
            fakeUncompressedSize: UInt32? = nil
        ) {
            self.name = name
            self.data = Data(text.utf8)
            self.isSymlink = isSymlink
            self.deflate = deflate
            self.corruptCRC = corruptCRC
            self.fakeUncompressedSize = fakeUncompressedSize
        }
    }

    /// Encodes bytes as a valid RFC 1951 raw DEFLATE stream using BTYPE=00 (non-compressed blocks)
    /// so tests exercise compression method 8 cleanly on every platform without external libraries.
    private func rawDeflateStoredStream(_ data: Data) -> Data {
        var out = Data()
        let bytes = Array(data)
        var offset = 0
        repeat {
            let chunkLen = min(65535, bytes.count - offset)
            let isFinal: UInt8 = (offset + chunkLen >= bytes.count) ? 1 : 0
            out.append(isFinal) // BFINAL=isFinal, BTYPE=00
            let len = UInt16(chunkLen)
            let nlen = ~len
            out.append(UInt8(len & 0xFF))
            out.append(UInt8(len >> 8))
            out.append(UInt8(nlen & 0xFF))
            out.append(UInt8(nlen >> 8))
            if chunkLen > 0 {
                out.append(contentsOf: bytes[offset..<(offset + chunkLen)])
            }
            offset += chunkLen
        } while offset < bytes.count
        return out
    }

    private func writeTestZip(_ entries: [TestZipEntry], to url: URL) throws {
        var archive = Data()
        var central = Data()
        func u16(_ d: inout Data, _ v: UInt16) { Swift.withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u32(_ d: inout Data, _ v: UInt32) { Swift.withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let payload = entry.deflate ? rawDeflateStoredStream(entry.data) : entry.data
            let method: UInt16 = entry.deflate ? 8 : 0
            let crc = SafeZipExtractor.crc32(entry.data) ^ (entry.corruptCRC ? 0xFFFFFFFF : 0)
            let uncompSize = entry.fakeUncompressedSize ?? UInt32(entry.data.count)
            let compSize = UInt32(payload.count)
            let localOffset = UInt32(archive.count)

            u32(&archive, 0x04034b50)
            u16(&archive, 20)
            u16(&archive, 0x0800)
            u16(&archive, method)
            u16(&archive, 0)
            u16(&archive, 33)
            u32(&archive, crc)
            u32(&archive, compSize)
            u32(&archive, uncompSize)
            u16(&archive, UInt16(nameData.count))
            u16(&archive, 0)
            archive.append(nameData)
            archive.append(payload)

            let unixMode: UInt32 = entry.isSymlink
                ? 0o120777
                : (entry.name.hasSuffix("/") ? 0o040755 : 0o100644)
            u32(&central, 0x02014b50)
            u16(&central, (3 << 8) | 20) // Unix creator
            u16(&central, 20)
            u16(&central, 0x0800)
            u16(&central, method)
            u16(&central, 0)
            u16(&central, 33)
            u32(&central, crc)
            u32(&central, compSize)
            u32(&central, uncompSize)
            u16(&central, UInt16(nameData.count))
            u16(&central, 0)
            u16(&central, 0)
            u16(&central, 0)
            u16(&central, 0)
            u32(&central, unixMode << 16)
            u32(&central, localOffset)
            central.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(central.count)
        archive.append(central)

        u32(&archive, 0x06054b50)
        u16(&archive, 0)
        u16(&archive, 0)
        u16(&archive, UInt16(entries.count))
        u16(&archive, UInt16(entries.count))
        u32(&archive, cdSize)
        u32(&archive, cdOffset)
        u16(&archive, 0)

        try archive.write(to: url)
    }

    private func validSDKEntries(
        prefix: String = "iPhoneOS26.5.sdk/",
        version: String = "26.5",
        swiftCompiler: String = "6.3.2",
        includeSwiftUI: Bool = true,
        deflate: Bool = true
    ) -> [TestZipEntry] {
        let settings = """
        {
          "DisplayName": "iOS \(version)",
          "CanonicalName": "iphoneos\(version)",
          "Version": "\(version)",
          "SupportedTargets": {
            "iphoneos": {
              "Archs": ["arm64e", "arm64"]
            }
          }
        }
        """
        let swiftHeader = """
        // swift-interface-format-version: 1.0
        // swift-compiler-version: Apple Swift version \(swiftCompiler) effective-5.10
        // swift-module-flags: -target arm64e-apple-ios\(version) -enable-objc-interop
        public struct Int {}
        """
        var list: [TestZipEntry] = [
            TestZipEntry(prefix + "SDKSettings.json", settings, deflate: deflate),
            TestZipEntry(prefix + "usr/include/stdio.h", "int puts(const char *);", deflate: deflate),
            TestZipEntry(prefix + "usr/lib/libSystem.B.tbd", "--- !tapi-tbd\n...", deflate: deflate),
            TestZipEntry(prefix + "usr/lib/swift/Swift.swiftmodule/arm64e-apple-ios.swiftinterface", swiftHeader, deflate: deflate)
        ]
        #if !os(Windows)
        list.append(TestZipEntry(prefix + "usr/lib/libSystem.tbd", "libSystem.B.tbd", isSymlink: true))
        #else
        list.append(TestZipEntry(prefix + "usr/lib/libSystem.tbd", "--- !tapi-tbd\n...", deflate: deflate))
        #endif
        if includeSwiftUI {
            list.append(TestZipEntry(
                prefix + "System/Library/Frameworks/SwiftUI.framework/Modules/SwiftUI.swiftmodule/arm64e-apple-ios.swiftinterface",
                swiftHeader,
                deflate: deflate
            ))
        }
        return list
    }

    func testManualNyxianPresetMigrationAndReset() throws {
        let mgr = manager()
        let preset = mgr.loadSourceConfig()
        XCTAssertEqual(preset.urlString, "https://nyxian.app/bootstrap/iPhoneOS26.5.sdk.zip")
        XCTAssertEqual(try preset.downloadSHA256(), NativeSDKManager.Reference.nyxianSHA256)
        XCTAssertNil(try preset.validatedSHA256()) // Manual ZIP import does not inherit the download pin.
        let hash = String(repeating: "c", count: 64)
        defaults.set("  ", forKey: "sauger.nativeSDK.sourceURL")
        defaults.set(hash, forKey: "sauger.nativeSDK.sourceSHA256")
        XCTAssertEqual(mgr.loadSourceConfig(), preset)
        let saved = NativeSDKManager.SourceConfig(urlString: "https://example.org/sdk", expectedSHA256: hash)
        mgr.saveSourceConfig(saved)
        var edited = mgr.loadSourceConfig()
        XCTAssertEqual(edited, saved)
        edited.editURL("https://example.org/other")
        XCTAssertNil(try edited.downloadSHA256())
        mgr.saveSourceConfig(.init())
        XCTAssertEqual(mgr.loadSourceConfig(), preset)
        XCTAssertEqual(mgr.inspectInstalled(), .missing)
    }

    func testLocalNyxianFixture() throws {
        guard let path = ProcessInfo.processInfo.environment["SAUGER_TEST_NYXIAN_ZIP"] else {
            throw XCTSkip("Optional local 26.5 ZIP")
        }
        let mgr = manager()
        let info = try mgr.installFromArchive(URL(fileURLWithPath: path),
            expectedSHA256: try mgr.loadSourceConfig().downloadSHA256()) { _ in }
        XCTAssertEqual(info.version, "26.5")
        XCTAssertEqual(info.swiftInterface, "Swift version 6.3.2")
        XCTAssertEqual(info.swiftUIInterface, "Swift version 6.3.2")
        XCTAssertTrue(info.compatibility.isCompatible)
        XCTAssertEqual(NativeEnvironment(tools: root, sdk: mgr.sdkURL, scratch: root).sdkVersion, "26.5")
    }

    func testSourceConfigValidationAndPersistence() throws {
        let mgr = manager()
        XCTAssertEqual(mgr.loadSourceConfig(), NativeSDKManager.SourceConfig())
        XCTAssertThrowsError(try NativeSDKManager.SourceConfig(urlString: "").validatedURL())
        XCTAssertThrowsError(try NativeSDKManager.SourceConfig(urlString: "http://example.com/sdk.zip").validatedURL())
        XCTAssertThrowsError(try NativeSDKManager.SourceConfig(urlString: "file:///tmp/sdk.zip").validatedURL())
        XCTAssertThrowsError(try NativeSDKManager.SourceConfig(urlString: "https://user:pass@example.com/sdk.zip").validatedURL())
        XCTAssertThrowsError(try NativeSDKManager.SourceConfig(urlString: "https://example.com/sdk.zip", expectedSHA256: "not-hex").validatedSHA256())

        let good = NativeSDKManager.SourceConfig(
            urlString: "https://sdk.example.invalid/iPhoneOS26.5.sdk.zip",
            expectedSHA256: String(repeating: "a", count: 64)
        )
        XCTAssertEqual(try good.validatedURL().host, "sdk.example.invalid")
        XCTAssertEqual(try good.validatedSHA256(), String(repeating: "a", count: 64))
        mgr.saveSourceConfig(good)
        XCTAssertEqual(mgr.loadSourceConfig(), good)
    }

    func testInstallValid265SDKArchiveAndCompilerDiscovery() throws {
        let mgr = manager()
        XCTAssertEqual(mgr.inspectInstalled(), .missing)

        let zipURL = root.appendingPathComponent("iPhoneOS26.5.sdk.zip")
        try writeTestZip(validSDKEntries(deflate: true), to: zipURL)
        let sha = NativeZip.digest(try Data(contentsOf: zipURL))

        let info = try mgr.installFromArchive(
            zipURL,
            sourceKind: "custom_https",
            sourceLabel: "用户自定义 HTTPS 来源：sdk.example.invalid（非 Apple 官方）",
            expectedSHA256: sha,
            requireVersion: "26.5"
        ) { _ in }

        XCTAssertEqual(info.version, "26.5")
        XCTAssertEqual(info.canonicalName, "iphoneos26.5")
        XCTAssertEqual(info.swiftInterface, "Swift version 6.3.2")
        XCTAssertEqual(info.swiftUIInterface, "Swift version 6.3.2")
        XCTAssertTrue(info.compatibility.isCompatible)

        // Confirm native_build's NativeEnvironment discovers the installed Documents/iPhoneOS.sdk cleanly!
        let env = NativeEnvironment(
            tools: root.appendingPathComponent("tools"),
            sdk: mgr.sdkURL,
            scratch: root.appendingPathComponent("scratch")
        )
        XCTAssertEqual(env.sdkVersion, "26.5")
        XCTAssertEqual(env.swiftInterface, "Swift version 6.3.2")
        XCTAssertNil(env.swiftIssue)

        if case .installed(let inspected) = mgr.inspectInstalled() {
            XCTAssertEqual(inspected.version, "26.5")
            XCTAssertEqual(inspected.sourceLabel, "用户自定义 HTTPS 来源：sdk.example.invalid（非 Apple 官方）")
        } else {
            XCTFail("Expected installed SDK state")
        }

        // Official Apple Xcode iPhoneOS26.5.sdk archives include 4 platform-relative XCTest symlinks.
        // Those exact stubs must be skipped cleanly (never written to Documents/iPhoneOS.sdk),
        // while any malicious target on the same path must still be rejected.
        let appleStubZip = root.appendingPathComponent("apple-xctest-stub.zip")
        try writeTestZip(
            validSDKEntries() + [
                TestZipEntry(
                    "iPhoneOS26.5.sdk/System/Library/Frameworks/XCTest.framework",
                    "../../../../../Library/Frameworks/XCTest.framework",
                    isSymlink: true
                )
            ],
            to: appleStubZip
        )
        let withStub = try mgr.installFromArchive(appleStubZip, requireVersion: "26.5") { _ in }
        XCTAssertEqual(withStub.version, "26.5")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: mgr.sdkURL.appendingPathComponent("System/Library/Frameworks/XCTest.framework").path
        ))

        let spoofedStubZip = root.appendingPathComponent("spoofed-xctest.zip")
        try writeTestZip(
            validSDKEntries() + [
                TestZipEntry(
                    "iPhoneOS26.5.sdk/System/Library/Frameworks/XCTest.framework",
                    "../../../../../etc/passwd",
                    isSymlink: true
                )
            ],
            to: spoofedStubZip
        )
        XCTAssertThrowsError(try mgr.installFromArchive(spoofedStubZip, requireVersion: "26.5") { _ in })

        // Safe removal cleans up Documents/iPhoneOS.sdk.
        try mgr.removeInstalledSDK()
        XCTAssertEqual(mgr.inspectInstalled(), .missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mgr.sdkURL.path))
    }

    func testRejectsPathTraversalMaliciousSymlinksBadCRCAndPreservesExistingSDK() throws {
        let mgr = manager()
        let goodZip = root.appendingPathComponent("good-26.5.zip")
        try writeTestZip(validSDKEntries(), to: goodZip)
        let initial = try mgr.installFromArchive(goodZip, requireVersion: "26.5") { _ in }
        XCTAssertEqual(initial.version, "26.5")

        // 1. Zip Slip path traversal
        let traversalZip = root.appendingPathComponent("traversal.zip")
        try writeTestZip(
            validSDKEntries() + [TestZipEntry("iPhoneOS26.5.sdk/../../escape.txt", "pwn")],
            to: traversalZip
        )
        XCTAssertThrowsError(try mgr.installFromArchive(traversalZip, requireVersion: "26.5") { _ in })

        // 2. Absolute symlink
        let absLinkZip = root.appendingPathComponent("abslink.zip")
        try writeTestZip(
            validSDKEntries() + [TestZipEntry("iPhoneOS26.5.sdk/usr/lib/bad.tbd", "/etc/passwd", isSymlink: true)],
            to: absLinkZip
        )
        XCTAssertThrowsError(try mgr.installFromArchive(absLinkZip, requireVersion: "26.5") { _ in })

        // 3. Relative escaping symlink
        let relEscapeZip = root.appendingPathComponent("relescape.zip")
        try writeTestZip(
            validSDKEntries() + [TestZipEntry("iPhoneOS26.5.sdk/usr/lib/escape.tbd", "../../../../etc/passwd", isSymlink: true)],
            to: relEscapeZip
        )
        XCTAssertThrowsError(try mgr.installFromArchive(relEscapeZip, requireVersion: "26.5") { _ in })

        // 4. CRC32 mismatch
        let badCRCZip = root.appendingPathComponent("badcrc.zip")
        try writeTestZip([TestZipEntry("iPhoneOS26.5.sdk/SDKSettings.json", "{}", corruptCRC: true)], to: badCRCZip)
        XCTAssertThrowsError(try mgr.installFromArchive(badCRCZip, requireVersion: "26.5") { _ in })

        // 5. SHA-256 mismatch
        XCTAssertThrowsError(try mgr.installFromArchive(
            goodZip,
            expectedSHA256: String(repeating: "0", count: 64),
            requireVersion: "26.5"
        ) { _ in })

        // 6. Incompatible Swift 6.4 (iPhoneOS 27.3) SDK
        let incompatibleZip = root.appendingPathComponent("sdk-27.3.zip")
        try writeTestZip(validSDKEntries(prefix: "iPhoneOS27.3.sdk/", version: "27.3", swiftCompiler: "6.4.4"), to: incompatibleZip)
        XCTAssertThrowsError(try mgr.installFromArchive(incompatibleZip, requireVersion: nil) { _ in })

        // 7. Missing SwiftUI interface
        let noSwiftUIZip = root.appendingPathComponent("noswiftui.zip")
        try writeTestZip(validSDKEntries(includeSwiftUI: false), to: noSwiftUIZip)
        XCTAssertThrowsError(try mgr.installFromArchive(noSwiftUIZip, requireVersion: "26.5") { _ in })

        // 8. Declared uncompressed size exceeding limit (zip bomb header)
        let bombZip = root.appendingPathComponent("bomb.zip")
        try writeTestZip([TestZipEntry("iPhoneOS26.5.sdk/big.bin", "a", fakeUncompressedSize: 200 * 1024 * 1024)], to: bombZip)
        XCTAssertThrowsError(try mgr.installFromArchive(bombZip, requireVersion: "26.5") { _ in })

        // Verify the previously installed 26.5 SDK is 100% intact after ALL failed attempts!
        if case .installed(let preserved) = mgr.inspectInstalled() {
            XCTAssertEqual(preserved.version, "26.5")
            XCTAssertEqual(preserved.settingsSHA256, initial.settingsSHA256)
        } else {
            XCTFail("Existing SDK must remain intact after failed installs")
        }
    }

    func testAtomicReplacementFailureRollsBackExistingSDK() throws {
        let mgr = manager()
        let goodZip = root.appendingPathComponent("good.zip")
        try writeTestZip(validSDKEntries(), to: goodZip)
        let original = try mgr.installFromArchive(goodZip, requireVersion: "26.5") { _ in }

        let stagedReplacement = docs.appendingPathComponent(".staged-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stagedReplacement, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stagedReplacement) }

        XCTAssertThrowsError(
            try mgr.commitAtomically(stagedSDK: stagedReplacement) {
                throw Failure("模拟替换期间磁盘写入中断")
            }
        )

        // Original 26.5 SDK must be rolled back to Documents/iPhoneOS.sdk completely intact.
        if case .installed(let restored) = mgr.inspectInstalled() {
            XCTAssertEqual(restored.version, "26.5")
            XCTAssertEqual(restored.settingsSHA256, original.settingsSHA256)
        } else {
            XCTFail("Expected automatic rollback to restore original SDK")
        }
    }

    func testManualFolderImportAndSymlinkProtection() throws {
        let mgr = manager()
        let folder = root.appendingPathComponent("ManualSDK", isDirectory: true)
        let zipURL = root.appendingPathComponent("seed.zip")
        try writeTestZip(validSDKEntries(prefix: "iPhoneOS26.5.sdk/"), to: zipURL)
        _ = try SafeZipExtractor.extract(archive: zipURL, to: folder)

        let imported = try mgr.importLocal(
            from: folder.appendingPathComponent("iPhoneOS26.5.sdk"),
            requireVersion: "26.5"
        ) { _ in }
        XCTAssertEqual(imported.version, "26.5")
        XCTAssertTrue(imported.sourceLabel.contains("手动导入"))

        #if !os(Windows)
        // Folder containing an escaping symlink must be rejected without touching existing SDK.
        let badFolder = root.appendingPathComponent("BadFolder", isDirectory: true)
        try FileManager.default.copyItem(at: folder.appendingPathComponent("iPhoneOS26.5.sdk"), to: badFolder)
        let outside = root.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: badFolder.appendingPathComponent("usr/lib/leak.tbd"),
            withDestinationURL: outside
        )
        XCTAssertThrowsError(try mgr.importLocal(from: badFolder, requireVersion: "26.5") { _ in })
        if case .installed(let kept) = mgr.inspectInstalled() {
            XCTAssertEqual(kept.version, "26.5")
        } else {
            XCTFail("Existing SDK should remain intact")
        }
        #endif
    }

    func testHTTPSDownloadAndCancellationProtection() async throws {
        let mgr = manager()
        let zipURL = root.appendingPathComponent("remote-26.5.zip")
        try writeTestZip(validSDKEntries(deflate: true), to: zipURL)
        let archiveBytes = try Data(contentsOf: zipURL)
        let digest = NativeZip.digest(archiveBytes)

        // Verify redirect downgrade policy explicitly.
        XCTAssertTrue(NativeSDKManager.isSafeRedirectURL(URL(string: "https://cdn.example.invalid/sdk.zip")))
        XCTAssertFalse(NativeSDKManager.isSafeRedirectURL(URL(string: "http://cdn.example.invalid/sdk.zip")))
        XCTAssertFalse(NativeSDKManager.isSafeRedirectURL(URL(string: "file:///etc/passwd")))

        let endpoint = "https://sdk.mock.invalid/iPhoneOS26.5.sdk.zip"
        let missingEndpoint = "https://sdk.mock.invalid/missing.zip"

        let downloader: NativeSDKManager.ArchiveDownloader = { request, progress in
            try Task.checkCancellation()
            let url = try XCTUnwrap(request.url)
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dl-\(UUID().uuidString.prefix(8)).zip")
            if url.absoluteString == endpoint {
                progress(Int64(archiveBytes.count / 2), Int64(archiveBytes.count))
                try archiveBytes.write(to: tmp)
                progress(Int64(archiveBytes.count), Int64(archiveBytes.count))
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (tmp, resp)
            }
            try Data().write(to: tmp)
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (tmp, resp)
        }

        // 1. Successful HTTPS download with SHA-256 verification installs into Documents/iPhoneOS.sdk.
        let stageRecorder = StageBox()
        let installed = try await mgr.downloadAndInstall(
            config: NativeSDKManager.SourceConfig(urlString: endpoint, expectedSHA256: digest),
            requireVersion: "26.5",
            downloader: downloader
        ) { stage in
            stageRecorder.append(stage)
        }
        XCTAssertEqual(installed.version, "26.5")
        XCTAssertTrue(installed.sourceLabel.contains("sdk.mock.invalid"))
        XCTAssertTrue(installed.sourceLabel.contains("非 Apple 官方"))
        XCTAssertTrue(stageRecorder.stages.contains(.verifyingChecksum))
        XCTAssertTrue(stageRecorder.stages.contains(.validatingSDK))
        XCTAssertTrue(stageRecorder.stages.contains(.installing))

        // 2. HTTP 404 failure does not corrupt previously installed SDK.
        do {
            _ = try await mgr.downloadAndInstall(
                config: NativeSDKManager.SourceConfig(urlString: missingEndpoint),
                requireVersion: "26.5",
                downloader: downloader
            ) { _ in }
            XCTFail("Expected HTTP 404 download failure")
        } catch {}

        // 3. Cancelled task aborts cleanly and preserves existing SDK.
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await mgr.downloadAndInstall(
                config: NativeSDKManager.SourceConfig(urlString: endpoint, expectedSHA256: digest),
                requireVersion: "26.5",
                downloader: downloader
            ) { _ in }
        }
        do {
            _ = try await cancelled.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {}

        if case .installed(let preserved) = mgr.inspectInstalled() {
            XCTAssertEqual(preserved.version, "26.5")
        } else {
            XCTFail("Existing SDK must survive failed/cancelled downloads")
        }
    }

    #if os(Linux)
    func testValidateRealLocal265SDK() throws {
        guard let sdkPath = ProcessInfo.processInfo.environment["SAUGER_TEST_IPHONEOS_SDK"], !sdkPath.isEmpty else {
            throw XCTSkip("Requires SAUGER_TEST_IPHONEOS_SDK pointing to a local authorized iPhoneOS 26.5 SDK")
        }
        let mgr = manager()
        let sdk = URL(fileURLWithPath: sdkPath).resolvingSymlinksInPath()
        let info = try mgr.validateSDK(
            at: sdk,
            requireVersion: "26.5",
            rejectIncompatible: true,
            allowExternalXcodeTestSymlinks: true,
            sourceLabel: "本地已验证 iPhoneOS 26.5 SDK",
            installedAt: nil
        )
        XCTAssertEqual(info.version, "26.5")
        XCTAssertEqual(info.canonicalName, "iphoneos26.5")
        XCTAssertEqual(info.settingsSHA256, NativeSDKManager.Reference.verifiedOfficialSettingsSHA256)
        XCTAssertTrue(info.matchesVerified265Settings)
        XCTAssertEqual(info.swiftInterface, "Swift version 6.3.2")
        XCTAssertEqual(info.swiftUIInterface, "Swift version 6.3.2")
        XCTAssertTrue(info.compatibility.isCompatible)
        XCTAssertGreaterThan(info.diskBytes, 50 * 1024 * 1024)
    }
    #endif
}

private final class StageBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items = [NativeSDKManager.Stage]()
    func append(_ stage: NativeSDKManager.Stage) {
        lock.lock()
        items.append(stage)
        lock.unlock()
    }
    var stages: [NativeSDKManager.Stage] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}
