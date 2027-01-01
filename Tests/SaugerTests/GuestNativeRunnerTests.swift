import XCTest
import Foundation
@testable import SaugerCore

// MARK: - Ephemeral Fixtures & Mock Backend for Phase 3 Tests

private enum RunnerTestFixture {
    static func appendLE32(_ d: inout Data, _ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }

    static func appendLE64(_ d: inout Data, _ v: UInt64) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }

    static func readLE32(_ d: Data, at offset: Int) -> UInt32 {
        d.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    static func fixedString16(_ s: String) -> Data {
        var bytes = Array(s.utf8.prefix(16))
        if bytes.count < 16 { bytes.append(contentsOf: [UInt8](repeating: 0, count: 16 - bytes.count)) }
        return Data(bytes)
    }

    static func makeArm64MachO(isExecutable: Bool, installName: String? = nil) -> Data {
        let pageSize: UInt64 = 0x4000
        let textFileSize: UInt64 = pageSize
        let linkeditFileOff: UInt64 = pageSize
        let linkeditFileSize: UInt64 = 0x200
        let textSectionOffset: UInt32 = 0x3F00

        var loadCmds = Data()
        var ncmds: UInt32 = 0

        if isExecutable {
            var pz = Data()
            appendLE32(&pz, 0x19); appendLE32(&pz, 72)
            pz.append(fixedString16("__PAGEZERO"))
            appendLE64(&pz, 0); appendLE64(&pz, 0x100000000)
            appendLE64(&pz, 0); appendLE64(&pz, 0)
            appendLE32(&pz, 0); appendLE32(&pz, 0); appendLE32(&pz, 0); appendLE32(&pz, 0)
            loadCmds.append(pz)
            ncmds += 1
        }

        do {
            var seg = Data()
            appendLE32(&seg, 0x19); appendLE32(&seg, 72 + 80)
            seg.append(fixedString16("__TEXT"))
            let vmaddr: UInt64 = isExecutable ? 0x100000000 : 0
            appendLE64(&seg, vmaddr); appendLE64(&seg, textFileSize)
            appendLE64(&seg, 0); appendLE64(&seg, textFileSize)
            appendLE32(&seg, 5); appendLE32(&seg, 5)
            appendLE32(&seg, 1); appendLE32(&seg, 0)
            seg.append(fixedString16("__text"))
            seg.append(fixedString16("__TEXT"))
            appendLE64(&seg, vmaddr + UInt64(textSectionOffset)); appendLE64(&seg, 0x40)
            appendLE32(&seg, textSectionOffset); appendLE32(&seg, 2)
            appendLE32(&seg, 0); appendLE32(&seg, 0)
            appendLE32(&seg, 0x80000400); appendLE32(&seg, 0); appendLE32(&seg, 0); appendLE32(&seg, 0)
            loadCmds.append(seg)
            ncmds += 1
        }

        do {
            var le = Data()
            appendLE32(&le, 0x19); appendLE32(&le, 72)
            le.append(fixedString16("__LINKEDIT"))
            let vmaddr: UInt64 = (isExecutable ? 0x100000000 : 0) + textFileSize
            appendLE64(&le, vmaddr); appendLE64(&le, pageSize)
            appendLE64(&le, linkeditFileOff); appendLE64(&le, linkeditFileSize)
            appendLE32(&le, 1); appendLE32(&le, 1)
            appendLE32(&le, 0); appendLE32(&le, 0)
            loadCmds.append(le)
            ncmds += 1
        }

        do {
            var bv = Data()
            appendLE32(&bv, 0x32); appendLE32(&bv, 24)
            appendLE32(&bv, 2)
            appendLE32(&bv, 17 << 16)
            appendLE32(&bv, (26 << 16) | (5 << 8))
            appendLE32(&bv, 0)
            loadCmds.append(bv)
            ncmds += 1
        }

        if isExecutable {
            var lcMain = Data()
            appendLE32(&lcMain, 0x80000028); appendLE32(&lcMain, 24)
            appendLE64(&lcMain, UInt64(textSectionOffset)); appendLE64(&lcMain, 0)
            loadCmds.append(lcMain)
            ncmds += 1
        } else if let installName {
            let nameBytes = Array(installName.utf8) + [0]
            let rawSize = 24 + nameBytes.count
            let aligned = ((rawSize + 7) / 8) * 8
            var idCmd = Data()
            appendLE32(&idCmd, 0x0D); appendLE32(&idCmd, UInt32(aligned))
            appendLE32(&idCmd, 24); appendLE32(&idCmd, 2); appendLE32(&idCmd, 0x10000); appendLE32(&idCmd, 0x10000)
            idCmd.append(contentsOf: nameBytes)
            if aligned > rawSize { idCmd.append(contentsOf: [UInt8](repeating: 0, count: aligned - rawSize)) }
            loadCmds.append(idCmd)
            ncmds += 1
        }

        var binary = Data()
        appendLE32(&binary, 0xFEEDFACF)
        appendLE32(&binary, 0x0100000C)
        appendLE32(&binary, 0)
        appendLE32(&binary, isExecutable ? 2 : 6)
        appendLE32(&binary, ncmds)
        appendLE32(&binary, UInt32(loadCmds.count))
        appendLE32(&binary, 0x00200085)
        appendLE32(&binary, 0)
        binary.append(loadCmds)

        let totalSize = Int(linkeditFileOff + linkeditFileSize)
        if binary.count < totalSize {
            binary.append(contentsOf: [UInt8](repeating: 0, count: totalSize - binary.count))
        }
        let retBytes: [UInt8] = [0xC0, 0x03, 0x5F, 0xD6]
        let codeStart = Int(textSectionOffset)
        for i in 0..<8 {
            binary.replaceSubrange((codeStart + i * 4)..<(codeStart + (i + 1) * 4), with: retBytes)
        }
        return binary
    }

    static func makeUnsignedIPA(
        at ipaURL: URL,
        appName: String = "DemoApp",
        bundleID: String = "local.sauger.demoapp",
        executableData: Data? = nil
    ) throws -> String {
        let infoPlist = try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleIdentifier": bundleID,
                "CFBundleDisplayName": appName,
                "CFBundleName": appName,
                "CFBundleExecutable": appName,
                "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": "1.0",
                "CFBundleVersion": "1",
                "CFBundleSupportedPlatforms": ["iPhoneOS"]
            ],
            format: .binary,
            options: 0
        )
        let fwPlist = try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleIdentifier": bundleID + ".kit",
                "CFBundleExecutable": "DemoKit",
                "CFBundlePackageType": "FMWK",
                "CFBundleShortVersionString": "1.0",
                "CFBundleVersion": "1"
            ],
            format: .binary,
            options: 0
        )
        let exec = executableData ?? makeArm64MachO(isExecutable: true)
        let fwBin = makeArm64MachO(isExecutable: false, installName: "@rpath/DemoKit.framework/DemoKit")

        try FileManager.default.createDirectory(at: ipaURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var zip = try NativeZip(ipaURL)
        try zip.add("Payload/\(appName).app/Info.plist", infoPlist)
        try zip.add("Payload/\(appName).app/\(appName)", exec, executable: true)
        try zip.add("Payload/\(appName).app/Frameworks/DemoKit.framework/Info.plist", fwPlist)
        try zip.add("Payload/\(appName).app/Frameworks/DemoKit.framework/DemoKit", fwBin, executable: true)
        _ = try zip.finish()

        let ipaBytes = try Data(contentsOf: ipaURL)
        return NativeZip.digest(ipaBytes)
    }

    static func makeCertificateDER(teamID: String, keyTag: String, now: Date) -> Data {
        func oid(_ bytes: [UInt8]) -> [UInt8] { AppleDER.oid(bytes) }
        func name(cn: String, org: String?, ou: String?) -> [UInt8] {
            var body = [UInt8]()
            body += AppleDER.set(AppleDER.sequence(oid([0x55, 0x04, 0x03]) + AppleDER.utf8String(cn)))
            if let org { body += AppleDER.set(AppleDER.sequence(oid([0x55, 0x04, 0x0A]) + AppleDER.utf8String(org))) }
            if let ou { body += AppleDER.set(AppleDER.sequence(oid([0x55, 0x04, 0x0B]) + AppleDER.utf8String(ou))) }
            return AppleDER.sequence(body)
        }
        func genTime(_ date: Date) -> [UInt8] {
            let fmt = DateFormatter()
            fmt.calendar = Calendar(identifier: .gregorian)
            fmt.timeZone = TimeZone(secondsFromGMT: 0)
            fmt.dateFormat = "yyyyMMddHHmmss'Z'"
            return AppleDER.tlv(0x18, Array(fmt.string(from: date).utf8))
        }

        let version = AppleDER.tlv(0xA0, AppleDER.tlv(0x02, [0x02]))
        let serial = AppleDER.tlv(0x02, Array(keyTag.utf8.prefix(6)))
        let sigAlg = AppleDER.sequence(oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B]) + AppleDER.null())
        let issuer = name(cn: "Apple Worldwide Developer Relations Test CA", org: "Apple Inc.", ou: nil)
        let validity = AppleDER.sequence(genTime(now.addingTimeInterval(-3600)) + genTime(now.addingTimeInterval(86_400 * 180)))
        let subject = name(cn: "Apple Development: Phase3 (\(teamID))", org: "Phase3 Org", ou: teamID)
        let pubAlg = AppleDER.sequence(oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]) + AppleDER.null())
        let pubBits = AppleDER.tlv(0x03, [0x00] + Array(keyTag.utf8))
        let spki = AppleDER.sequence(pubAlg + pubBits)
        var exts = [UInt8]()
        exts += AppleDER.sequence(oid([0x55, 0x1D, 0x0F]) + AppleDER.octetString(AppleDER.tlv(0x03, [0x07, 0x80])))
        exts += AppleDER.sequence(oid([0x55, 0x1D, 0x25]) + AppleDER.octetString(AppleDER.sequence(oid([0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x03]))))
        let tbs = AppleDER.sequence(version + serial + sigAlg + issuer + validity + subject + spki + AppleDER.tlv(0xA3, AppleDER.sequence(exts)))
        return Data(AppleDER.sequence(tbs + sigAlg + AppleDER.tlv(0x03, [0x00, 0xAA, 0xBB])))
    }

    static func makeReadyProbe(
        compiled: Bool = true,
        extensionPresent: Bool = true,
        extensionResolved: Bool = true,
        hostGetTaskAllow: Bool? = true,
        extensionGetTaskAllow: Bool? = true,
        hostTeamID: String? = "TEAM3PHASE"
    ) -> LiveProcessProbeReport {
        LiveProcessProbeReport(
            compiledWithLiveProcess: compiled,
            stage: compiled ? "phase3_ready" : "disabled",
            launchedNativeBinary: false,
            hostBundleID: "local.sauger.mobile",
            expectedExtensionBundleID: "local.sauger.mobile.LiveProcess",
            extensionBundleExists: extensionPresent,
            extensionExecutableExists: extensionPresent,
            extensionBundleID: extensionPresent ? "local.sauger.mobile.LiveProcess" : "",
            extensionPointID: "com.apple.ar.viewer",
            nsExtensionClassAvailable: compiled,
            extensionResolved: extensionResolved,
            extensionResolveError: extensionResolved ? nil : "extension not resolved",
            hostGetTaskAllow: hostGetTaskAllow,
            hostTeamID: hostTeamID,
            hostApplicationIdentifier: hostTeamID.map { "\($0).local.sauger.mobile" },
            extensionGetTaskAllow: extensionGetTaskAllow,
            canAttemptPing: compiled && extensionPresent,
            diagnostics: [],
            checkedAt: Date()
        )
    }
}

private final class Phase3IdentityHandle: SigningIdentityHandle, @unchecked Sendable {}

private final class Phase3SigningBackend: SigningIdentityBackend, @unchecked Sendable {
    let certDER: Data
    let salt: Data
    var stored: (record: SigningCertificateRecord, persistentRef: Data)?

    init(certDER: Data, salt: Data = Data("phase3-test-salt".utf8)) {
        self.certDER = certDER
        self.salt = salt
    }

    private func computeSig(cert: Data, message: Data, alg: String) -> Data {
        let spki = (try? X509CertificateInspector.parse(cert).subjectPublicKeyInfoDER) ?? cert
        var payload = Data()
        payload.append(salt)
        payload.append(Data(alg.utf8))
        payload.append(spki)
        payload.append(message)
        let h1 = AppleCodeSigningDigest.sha256(payload)
        let h2 = AppleCodeSigningDigest.sha256(h1 + payload)
        return h1 + h2
    }

    func parsePKCS12(data: Data, password: String) throws -> ParsedPKCS12Identity {
        ParsedPKCS12Identity(
            certificateDER: certDER,
            subjectSummaryFallback: nil,
            hasPrivateKey: true,
            keyAlgorithm: "RSA",
            keySizeBits: 2048,
            handle: Phase3IdentityHandle()
        )
    }

    func persistIdentity(_ parsed: ParsedPKCS12Identity, record: SigningCertificateRecord) throws -> Data {
        Data(("ref-" + record.sha256Fingerprint).utf8)
    }

    func verifyStoredIdentity(persistentRef: Data, expectedFingerprint: String) throws -> Bool {
        persistentRef == Data(("ref-" + expectedFingerprint).utf8)
    }

    func deleteStoredIdentity(persistentRef: Data) throws {}
    func loadStoredMetadata() throws -> (record: SigningCertificateRecord, persistentRef: Data)? { stored }
    func saveStoredMetadata(record: SigningCertificateRecord, persistentRef: Data) throws { stored = (record, persistentRef) }
    func clearStoredMetadata() throws { stored = nil }

    func loadSigningContext(persistentRef: Data, record: SigningCertificateRecord) throws -> KeychainSigningContext {
        KeychainSigningContext(
            record: record,
            certificateDER: certDER,
            certificateChainDER: [certDER],
            algorithm: .rsaSHA256
        )
    }

    func signCodeDirectoryCMSAttributes(
        persistentRef: Data,
        expectedFingerprint: String,
        derSignedAttrsSet: Data,
        algorithm: CodeSigningKeyAlgorithm
    ) throws -> Data {
        try AppleCMSAttributeGuard.validate(derSignedAttrsSet)
        return computeSig(cert: certDER, message: derSignedAttrsSet, alg: algorithm.rawValue)
    }

    func verifyCodeDirectoryCMSSignature(
        certificateDER: Data,
        derSignedAttrsSet: Data,
        signature: Data,
        algorithm: CodeSigningKeyAlgorithm
    ) throws -> Bool {
        signature == computeSig(cert: certificateDER, message: derSignedAttrsSet, alg: algorithm.rawValue)
    }

    func evaluateCertificateChainTrust(certificatesDER: [Data], now: Date) -> (evaluated: Bool, trusted: Bool, detail: String) {
        (false, false, "unit-test")
    }
}

private final class MockGuestLaunchBackend: GuestLaunchBackend, @unchecked Sendable {
    private let lock = NSLock()
    var probeReport: LiveProcessProbeReport
    var nextResult: GuestLaunchResult
    var launchShouldThrow: Error?
    var earlyExit = false
    var bootstrapOutput: String?
    var bootstrapCode: Int32?
    private(set) var launchedRequests: [GuestLaunchRequest] = []
    var beforeLaunchReturns: (@Sendable () async -> Void)?
    var beforeTermination: (@Sendable (String) -> Void)?
    private var terminated: [String] = []
    var terminatedSessions: [String] { lock.withLock { terminated } }
    private(set) var foregroundEvents: [(String, Bool)] = []
    private var activeSessions: Set<String> = []
    private var exitHandler: (@Sendable (String, Int32, String) -> Void)?

    init(
        probeReport: LiveProcessProbeReport = RunnerTestFixture.makeReadyProbe(),
        nextResult: GuestLaunchResult = GuestLaunchResult(
            ok: true,
            sessionID: "sess-mock-1",
            pid: 9876,
            sceneActivated: true,
            iosBranch: "ios17_26",
            error: nil
        )
    ) {
        self.probeReport = probeReport
        self.nextResult = nextResult
    }

    func probeRuntime(now: Date) -> LiveProcessProbeReport {
        lock.lock()
        defer { lock.unlock() }
        return probeReport
    }

    func launch(
        request: GuestLaunchRequest,
        onExit: @escaping @Sendable (String, Int32, String) -> Void
    ) async throws -> GuestLaunchResult {
        let outcome: (Error?, GuestLaunchResult) = lock.withLock {
            launchedRequests.append(request)
            exitHandler = onExit
            let err = launchShouldThrow
            let res = nextResult
            if err == nil && res.ok && res.pid > 0 && res.sceneActivated {
                activeSessions.insert(res.sessionID)
            }
            return (err, res)
        }
        if let err = outcome.0 { throw err }
        await beforeLaunchReturns?()
        if let bootstrapOutput {
            try Data(bootstrapOutput.utf8).write(to: URL(fileURLWithPath: request.logFilePath))
            if let bootstrapCode {
                simulateExit(sessionID: outcome.1.sessionID, code: bootstrapCode,
                             reason: "LiveProcess 异常中断（可能是签名、权限或崩溃）")
            }
        }
        if earlyExit {
            try Data("bootstrap failure password=removed\n".utf8).write(to: URL(fileURLWithPath: request.logFilePath))
            simulateExit(sessionID: outcome.1.sessionID, code: 77, reason: "fixture exit")
        }
        return outcome.1
    }

    func simulateExit(sessionID: String, code: Int32, reason: String) {
        lock.lock()
        activeSessions.remove(sessionID)
        let handler = exitHandler
        lock.unlock()
        handler?(sessionID, code, reason)
    }

    func setForeground(sessionID: String, foreground: Bool) {
        lock.lock()
        foregroundEvents.append((sessionID, foreground))
        lock.unlock()
    }

    func terminate(sessionID: String) {
        beforeTermination?(sessionID)
        lock.lock()
        terminated.append(sessionID)
        activeSessions.remove(sessionID)
        lock.unlock()
    }

    func isRunning(sessionID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeSessions.contains(sessionID)
    }
}

private final class CollectedEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var _stages: [GuestLaunchStage] = []
    private var _logs: [String] = []
    private var _exits: [(String, Int32, String)] = []
    private var _attachments: [String] = []

    func recordAttachment(_ state: String) { lock.withLock { _attachments.append(state) } }
    var attachments: [String] { lock.withLock { _attachments } }

    func record(_ event: GuestRunnerEvent) {
        lock.lock()
        defer { lock.unlock() }
        switch event {
        case .stageChanged(let s): _stages.append(s)
        case .logAppended(let l): _logs.append(l)
        case .sessionStarted: break
        case .sessionExited(let sid, let code, let reason): _exits.append((sid, code, reason))
        }
    }

    var stages: [GuestLaunchStage] { lock.lock(); defer { lock.unlock() }; return _stages }
    var joinedLogs: String { lock.lock(); defer { lock.unlock() }; return _logs.joined(separator: "\n") }
    var exits: [(String, Int32, String)] { lock.lock(); defer { lock.unlock() }; return _exits }
}

// MARK: - Phase 3 Unit Tests

final class GuestNativeRunnerTests: XCTestCase {
    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sauger-p3-\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeCertManager(teamID: String, keyTag: String, now: Date) throws -> SigningCertificateManager {
        let certDER = RunnerTestFixture.makeCertificateDER(teamID: teamID, keyTag: keyTag, now: now)
        let backend = Phase3SigningBackend(certDER: certDER, salt: Data(("salt-" + teamID).utf8))
        let manager = SigningCertificateManager(backend: backend)
        _ = try manager.importPKCS12(data: Data("p12".utf8), password: "pass", fileName: "\(teamID).p12", now: now)
        return manager
    }

    // MARK: 1. Full One-Click Closed Loop (Compile -> Package -> Import -> Real Dylib Patch + Real Resign -> Mock Launch + Log Tail + Exit & Stop)

    func testExtensionEvidencePreservedAcrossSplitReadsAndRedacted() throws {
        let dir = try makeTempDir("split-log")
        let file = dir.appendingPathComponent("log")
        let tailer = GuestLogTailer(fileURL: file)
        let raw = "bootstrap /private/var/mobile/Containers/Data/Application/AA1122/Library/Application Support/Counter.app\n"
        try Data((raw + "Authorization: Bearer abc").utf8).write(to: file)
        let first = try XCTUnwrap(tailer.readNewText())
        XCTAssertFalse(first.contains("AA1122"))
        XCTAssertFalse(first.contains("abc"))
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("123\n[SaugerLiveProcess] dlopen(/var/mobile/secret) failed: file system sand".utf8))
        let second = try XCTUnwrap(tailer.readNewText())
        XCTAssertFalse(second.contains("123"))
        XCTAssertFalse(second.contains("secret"))
        try handle.write(contentsOf: Data("box blocked mmap()".utf8))
        let last = try XCTUnwrap(tailer.readNewText(final: true))
        XCTAssertTrue(last.contains("沙盒"))
        XCTAssertEqual(tailer.loadFailure, .sandbox)
        XCTAssertEqual(GuestDiagnostic.LoadFailure.detect("dlopen: code signature invalid"), .signature)
        XCTAssertEqual(GuestDiagnostic.LoadFailure.detect("dlopen: image not found"), .load)
        XCTAssertEqual(GuestDiagnostic.LoadFailure.detect("[SaugerLiveProcess] launch error: chdir(/var/mobile/foo) failed"), .dataAccess)
        XCTAssertEqual(
            GuestDiagnostic.LoadFailure.detect("[DyldLVBypass] mmap recovery failed for /var/mobile/foo (errno=13)"),
            .sandbox
        )
        XCTAssertNil(GuestDiagnostic.LoadFailure.detect("process exited -2"))
        XCTAssertNil(GuestDiagnostic.LoadFailure.detect("F_CHECK_LV passed"))
        XCTAssertFalse(GuestDiagnostic.LoadFailure.sandbox.rawValue.contains("匿名"))
        let renameFailure = GuestDiagnostic.clean(
            "[DyldLVBypass] rename /private/var/mobile/Containers/Data/Application/AA1122/App.app/App failed (errno=1); trying staged copy"
        )
        XCTAssertTrue(renameFailure.contains("<本机路径>"))
        XCTAssertFalse(renameFailure.contains("AA1122"))
        let interruption = GuestDiagnostic.failure(load: nil, fallback: "FBScene", exit: "进程提前退出（退出码 -2）：LiveProcess 异常中断（可能是签名、权限或崩溃）", workspace: nil)
        XCTAssertTrue(interruption.contains("-2"))
        XCTAssertFalse(interruption.contains("签名"))
        XCTAssertFalse(interruption.contains("沙盒"))
        let running = GuestLogTailer(fileURL: file)
        running.didFinishStartup()
        _ = running.readNewText(final: true)
        XCTAssertNil(running.loadFailure)
        XCTAssertEqual(running.abnormalExitFailure, .sandbox)
    }

    func testGuestSandboxTokensAreReadWriteAndJitlessMmapHasNoAnonymousFallback() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SaugerTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let host = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/LiveContainerBridge/GuestProcessHost.m"),
            encoding: .utf8
        )
        XCTAssertTrue(host.contains("com.apple.app-sandbox.read-write"))
        XCTAssertFalse(
            host.contains("com.apple.app-sandbox.read\""),
            "Guest bundle token must be read-write so the jitless rename path can move the executable"
        )
        XCTAssertTrue(host.contains("sg_issue_guest_sandbox_token"))
        XCTAssertTrue(host.contains("bundlePath.stringByDeletingLastPathComponent"))

        let dyld = try String(
            contentsOf: repoRoot.appendingPathComponent("LiveProcess/Bootstrap/Dyld.m"),
            encoding: .utf8
        )
        XCTAssertFalse(dyld.contains("SGDyldBypassMmapExecFallback"))
        XCTAssertFalse(dyld.contains("anonymous fallback"))
        XCTAssertTrue(dyld.contains("mmap recovered via rename"))
        XCTAssertTrue(dyld.contains("failed to restore"))
        XCTAssertTrue(dyld.contains("clonefile failed (errno=%d)"))
        XCTAssertTrue(dyld.contains("__mmap on staged copy failed (errno=%d)"))
        XCTAssertTrue(dyld.contains("return MAP_FAILED"))
    }

    func testFullOneClickCompilePackagePatchResignLaunchLogTailAndExit() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let dir = try makeTempDir("full-loop")
        let projectDir = dir.appendingPathComponent("HelloProject", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try "import SwiftUI\n@main struct HelloApp: App { var body: some Scene { WindowGroup { Text(\"Hi\") } } }\n"
            .write(to: projectDir.appendingPathComponent("App.swift"), atomically: true, encoding: .utf8)

        let workspace = try Workspace(projectDir)
        let store = IPAContainerStore(base: dir.appendingPathComponent("Containers", isDirectory: true))
        let certManager = try makeCertManager(teamID: "TEAM3PHASE", keyTag: "k-phase3", now: now)
        let mockBackend = MockGuestLaunchBackend(
            probeReport: RunnerTestFixture.makeReadyProbe(hostTeamID: "TEAM3PHASE"),
            nextResult: GuestLaunchResult(
                ok: true,
                sessionID: "sess-loop-1",
                pid: 4242,
                sceneActivated: true,
                iosBranch: "ios17_26",
                error: nil
            )
        )

        let runner = GuestNativeRunner(
            backend: mockBackend,
            containerStore: store,
            certificateManager: certManager,
            nativeExecutor: { args, ws in
                XCTAssertEqual(args["action"] as? String, "package")
                XCTAssertEqual(args["signing"] as? String, "unsigned")
                let outRel = "NativeBuild-\(UUID().uuidString)/DemoApp.ipa"
                let outURL = try ws.url(outRel)
                let sha = try RunnerTestFixture.makeUnsignedIPA(at: outURL, appName: "DemoApp", bundleID: "local.sauger.demoapp")
                return "exit_code=0 elapsed_ms=95\nartifact=\(outRel) bytes=8192 SHA256=\(sha)\n打包完成"
            },
            logPollIntervalNanoseconds: 25_000_000
        )

        let events = CollectedEvents()
        await runner.setEventSink { events.record($0) }

        let outcome = try await runner.compilePackageAndLaunch(
            workspace: workspace,
            targetPath: ".",
            sdk: "iphoneos",
            now: now
        )

        // Verify real Dylib patch + real Keychain recursive resign + independent verification succeeded
        XCTAssertEqual(outcome.container.origin, .project)
        XCTAssertTrue(outcome.prepared.runtimeState.patchedToDylib)
        XCTAssertEqual(outcome.prepared.runtimeState.resignedTeamID, "TEAM3PHASE")
        XCTAssertEqual(outcome.prepared.runtimeState.resignedCDHashSHA256?.count, 64)
        XCTAssertEqual(outcome.prepared.runtimeState.nestedBinariesSigned, 1)
        XCTAssertEqual(outcome.prepared.verificationReport?.verified, true)

        // Confirm on-disk Guest executable is genuinely patched to MH_DYLIB (6)
        let patchedBinary = try Data(contentsOf: outcome.prepared.executableURL)
        XCTAssertEqual(RunnerTestFixture.readLE32(patchedBinary, at: 12), GuestMachOPatcher.mhDylib)

        // Confirm Mock backend received exact runtime paths & log file
        XCTAssertEqual(mockBackend.launchedRequests.count, 1)
        let req = try XCTUnwrap(mockBackend.launchedRequests.first)
        XCTAssertEqual(req.executablePath, outcome.prepared.executableURL.path)
        XCTAssertEqual(req.bundlePath, outcome.prepared.appBundleURL.path)
        XCTAssertEqual(req.dataContainerPath, outcome.prepared.dataRootURL.path)
        XCTAssertTrue(req.logFilePath.hasSuffix("Runtime/Data/tmp/guest-stdout.log"))

        // Confirm active session & stage transitions
        XCTAssertEqual(outcome.session.pid, 4242)
        XCTAssertTrue(outcome.session.sceneActivated)
        let currentStage = await runner.stage
        XCTAssertEqual(currentStage, .running)
        XCTAssertTrue(events.stages.contains(.compiling))
        XCTAssertTrue(events.stages.contains(.packaging))
        XCTAssertTrue(events.stages.contains(.preparingRuntime))
        XCTAssertTrue(events.stages.contains(.spawningExtension))
        XCTAssertTrue(events.stages.contains(.activatingScene))
        XCTAssertEqual(events.stages.last, .running)

        // Test incremental real-time log tailing & secret redaction
        let logURL = URL(fileURLWithPath: outcome.session.logFilePath)
        let handle = try FileHandle(forWritingTo: logURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("Guest UI ready!\ndlopen(optional) failed: code signature invalid\nAuthorization: Bearer topsecret999\n".utf8))
        try handle.synchronize()
        try handle.close()

        var sawGuestLog = false
        for _ in 0..<40 {
            if events.joinedLogs.contains("Guest UI ready!") {
                sawGuestLog = true
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(sawGuestLog, "Expected real-time Guest log tailer to deliver stdout line")
        XCTAssertFalse(events.joinedLogs.contains("topsecret999"), "Expected Guest log output to redact bearer tokens")

        // Test foreground/background propagation
        await runner.setForeground(false)
        await runner.setForeground(true)
        XCTAssertEqual(mockBackend.foregroundEvents.count, 2)
        XCTAssertEqual(mockBackend.foregroundEvents[0].1, false)
        XCTAssertEqual(mockBackend.foregroundEvents[1].1, true)

        // Test exit callback propagation
        mockBackend.simulateExit(sessionID: "sess-loop-1", code: 42, reason: "simulated crash")
        var sawExit = false
        for _ in 0..<40 {
            if case .exited(let code) = await runner.stage, code == 42 {
                sawExit = true
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(sawExit)
        XCTAssertEqual(events.exits.first?.1, 42)
        XCTAssertEqual(events.exits.first?.2, "simulated crash")
        let activeAfterExit = await runner.activeSession
        XCTAssertNil(activeAfterExit)

        // Entry A: Relaunch same prepared container directly -> reuses prepared container without re-patching, then explicit stop
        mockBackend.nextResult = GuestLaunchResult(
            ok: true, sessionID: "sess-loop-2", pid: 5151, sceneActivated: true, iosBranch: "ios27_plus", error: nil
        )
        // No UI observer acknowledges embedding. A live session must outlast the old 8 s timeout.
        let observer = NotificationCenter.default.addObserver(forName: .guestSceneAttachment, object: nil, queue: nil) { note in
            guard (note.object as? GuestActiveSession)?.sessionID == "sess-loop-2",
                  let state = note.userInfo?["state"] as? String else { return }
            events.recordAttachment(state)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let relaunch = try await runner.launchContainer(outcome.container, in: workspace, now: now)
        XCTAssertEqual(relaunch.session.pid, 5151)
        XCTAssertNil(relaunch.prepared.patchReport, "Expected prepared container with matching Team ID to be reused")
        await runner.setForeground(false)
        try await Task.sleep(for: .milliseconds(8250))
        await runner.setForeground(true)
        let stillActive = await runner.activeSession
        XCTAssertEqual(stillActive, relaunch.session)
        XCTAssertEqual(events.stages.last, .running)
        XCTAssertEqual(events.attachments, ["attach"])
        XCTAssertEqual(mockBackend.foregroundEvents.suffix(2).map { $0.0 }, ["sess-loop-2", "sess-loop-2"])
        XCTAssertEqual(mockBackend.foregroundEvents.suffix(2).map { $0.1 }, [false, true])
        XCTAssertFalse(mockBackend.terminatedSessions.contains("sess-loop-2"))
        XCTAssertFalse(events.joinedLogs.contains("[窗口]"))
        XCTAssertFalse(events.joinedLogs.contains("场景触控路径受阻"))
        await runner.stopActiveSession()
        XCTAssertEqual(events.attachments, ["attach", "stopped"])
        XCTAssertTrue(mockBackend.terminatedSessions.contains("sess-loop-2"))
        let stageAfterStop = await runner.stage
        XCTAssertEqual(stageAfterStop, .idle)
        mockBackend.earlyExit = true
        do {
            _ = try await runner.launchContainer(outcome.container, in: workspace, now: now)
            XCTFail("early exit cannot report a launch")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("77"))
            XCTAssertTrue(events.joinedLogs.contains("bootstrap failure"))
            XCTAssertFalse(events.joinedLogs.contains("password=removed"))
        }
        let afterEarlyExit = await runner.activeSession
        XCTAssertNil(afterEarlyExit)

        // Two independent copies with the same bundle identifier. A loader
        // refusal wins over the subsequent interruption and any scene state.
        let second = try await store.importPickedFile(try workspace.url(try XCTUnwrap(outcome.artifactPath)), in: workspace)
        XCTAssertNotEqual(outcome.container.id, second.id)
        mockBackend.earlyExit = false
        mockBackend.bootstrapOutput = "[SaugerLiveProcess] dlopen(/private/var/mobile/App/Secret UUID/DemoApp) failed: file system sandbox blocked mmap()"
        for (index, selected) in [outcome.container,second].enumerated() {
            mockBackend.bootstrapCode = index == 0 ? -2 : nil
            do {
                _ = try await runner.launchContainer(selected, in: workspace, now: now)
                XCTFail("rejected executable must not be reported as running")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("扩展加载拒绝"), error.localizedDescription)
                XCTAssertFalse(error.localizedDescription.contains("可能是签名"))
                if index == 0 { XCTAssertTrue(error.localizedDescription.contains("-2")) }
                XCTAssertFalse(error.localizedDescription.contains("Secret UUID"))
            }
            let request = try XCTUnwrap(mockBackend.launchedRequests.last)
            XCTAssertTrue(request.bundlePath.contains(selected.id.uuidString))
            XCTAssertFalse(events.joinedLogs.contains("Secret UUID"))
            let active = await runner.activeSession
            XCTAssertNil(active)
        }

        // A stale or modified runtime must not inherit the old successful check.
        let stale = try await store.preparedRuntime(for: outcome.container, in: workspace, certificateFingerprint: "different")
        XCTAssertNil(stale)
        let stateFile = outcome.prepared.dataRootURL.appendingPathComponent("Documents/user-data")
        try Data("retained".utf8).write(to: stateFile)
        try Data(repeating: 0, count: 1024).write(to: outcome.prepared.executableURL)
        mockBackend.bootstrapOutput = nil
        let refreshed = try await runner.launchContainer(outcome.container, in: workspace, now: now)
        XCTAssertNotNil(refreshed.prepared.patchReport)
        XCTAssertEqual(try Data(contentsOf: stateFile), Data("retained".utf8))
        XCTAssertTrue(events.joinedLogs.contains("缓存失效"))
        await runner.stopActiveSession()
    }

    // MARK: 2. Prerequisite & Failure Blocking (Never Falsely Report launched_native_binary = true)

    private func makeDelayedLaunch(now: Date, events: CollectedEvents) throws
        -> (Workspace, MockGuestLaunchBackend, LocalAppRuntimeService) {
        let dir = try makeTempDir("delayed-loader")
        let project = dir.appendingPathComponent("Project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let workspace = try Workspace(project)
        let registry = LocalRunSessionRegistry()
        let backend = MockGuestLaunchBackend(probeReport: RunnerTestFixture.makeReadyProbe(hostTeamID: "TEAM_DELAY"))
        let service = LocalAppRuntimeService(
            certificateManager: try makeCertManager(teamID: "TEAM_DELAY", keyTag: "delayed", now: now),
            profileStore: ProvisioningProfileStore(directory: dir.appendingPathComponent("profiles")),
            projectSigningStore: ProjectSigningStore(directory: dir.appendingPathComponent("signing")),
            runRegistry: registry,
            sdkManager: NativeSDKManager(documentsDirectory: dir.appendingPathComponent("docs")),
            nativeExecutor: { _, ws in
                events.recordAttachment("compile")
                let path = "NativeBuild-\(UUID().uuidString)/Delayed.ipa"
                let sha = try RunnerTestFixture.makeUnsignedIPA(at: ws.url(path), appName: "Delayed")
                return "exit_code=0\nartifact=\(path) bytes=8192 SHA256=\(sha)"
            },
            guestLaunchBackend: backend,
            containerStore: IPAContainerStore(base: dir.appendingPathComponent("Containers"))
        )
        return (workspace, backend, service)
    }

    func testStopWaitsForLateGuestLaunchAndJoinsRepeatedRequests() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (workspace, backend, service) = try makeDelayedLaunch(now: now, events: CollectedEvents())
        let registry = service.runRegistry
        let (suspended, signal) = AsyncStream.makeStream(of: CheckedContinuation<Void, Never>.self)
        let (cancelled, cancellation) = AsyncStream.makeStream(of: Void.self)
        backend.beforeLaunchReturns = {
            // Model the native bridge, which can return a valid session after cancellation.
            await withTaskCancellationHandler {
                await withCheckedContinuation { signal.yield($0) }
            } onCancel: { cancellation.yield(()) }
        }
        let launch = Task {
            defer { signal.finish(); cancellation.finish() }
            return try await service.runLocalNativePipeline(
                workspace: workspace, path: ".", compileStage: "live_process", sdk: "iphoneos", now: now
            )
        }
        var bridge = suspended.makeAsyncIterator()
        guard let resume = await bridge.next() else { return XCTFail("Bridge was never reached") }
        let id = try XCTUnwrap(registry.latestRecord(workspaceRoot: workspace.root)?.id)
        let stop = Task { try await registry.stopAndWait(runID: id, workspaceRoot: workspace.root) }
        var requested = cancelled.makeAsyncIterator()
        _ = await requested.next()
        XCTAssertTrue(try registry.stop(runID: id, workspaceRoot: workspace.root).stage.isActive)
        XCTAssertTrue(try registry.record(runID: id, workspaceRoot: workspace.root).stage.isActive)
        XCTAssertTrue(backend.terminatedSessions.isEmpty)
        resume.resume()
        let stopped = try await stop.value
        XCTAssertEqual(stopped.stage, .stopped)
        XCTAssertEqual(backend.terminatedSessions, ["sess-mock-1"])
        let outcome = try await launch.value
        XCTAssertEqual(outcome.stage, .stopped)
        XCTAssertFalse(outcome.launched)
        XCTAssertEqual(outcome.logs.components(separatedBy: "[已停止]").count, 2)
    }

    func testDelayedLoaderFailureAfterAttachmentIsDiagnosedOnBackendExit() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let events = CollectedEvents()
        let (workspace, backend, service) = try makeDelayedLaunch(now: now, events: events)
        let registry = service.runRegistry
        let observer = NotificationCenter.default.addObserver(forName: .guestSceneAttachment, object: nil, queue: nil) { note in
            guard note.userInfo?["root"] as? String == workspace.root.path,
                  let state = note.userInfo?["state"] as? String else { return }
            events.recordAttachment(state)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let run = try await service.runLocalNativePipeline(
            workspace: workspace, path: ".", compileStage: "live_process", sdk: "iphoneos",
            onLaunchCreated: { _ in events.recordAttachment("registered") }, now: now
        )
        XCTAssertTrue(run.launched, run.error ?? "")
        XCTAssertEqual(events.attachments, ["registered", "compile", "attach"])
        let request = try XCTUnwrap(backend.launchedRequests.first)
        let file = URL(fileURLWithPath: request.logFilePath)
        let denial = "[SaugerLiveProcess] dlopen(/private/var/mobile/Secret UUID/App) failed: file system sandbox blocked mmap()\n"
        try Data(denial.utf8).write(to: file)
        func status() throws -> LocalRunRecord { try registry.record(runID: run.id, workspaceRoot: workspace.root) }
        for _ in 0..<80 {
            if try status().logs.contains("dlopen(") { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(try status().logs.contains("dlopen("))
        XCTAssertTrue(try status().launched, "Output alone must not stop the session")
        XCTAssertTrue(backend.terminatedSessions.isEmpty)
        backend.simulateExit(sessionID: try XCTUnwrap(run.guestSessionID), code: -2, reason: "扩展中断")
        for _ in 0..<80 {
            if events.attachments.last == "exited" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let exited = try status()
        XCTAssertEqual(events.attachments.last, "exited")
        XCTAssertEqual(exited.stage, .failed)
        XCTAssertFalse(exited.launchedNativeBinary)
        XCTAssertTrue(exited.error?.contains("扩展加载拒绝") == true, exited.error ?? "")
        XCTAssertTrue(exited.error?.contains("-2") == true)
        XCTAssertFalse(exited.logs.contains("Secret UUID"))
    }

    func testPrerequisiteFailuresBlockBeforeCompilingAndNeverClaimLaunched() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let dir = try makeTempDir("prereq-fail")
        let projectDir = dir.appendingPathComponent("AppProj", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let workspace = try Workspace(projectDir)
        let store = IPAContainerStore(base: dir.appendingPathComponent("Containers", isDirectory: true))
        let certManager = try makeCertManager(teamID: "TEAM_CERT_A", keyTag: "k-a", now: now)

        final class AtomicCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var _value = 0
            func increment() { lock.withLock { _value += 1 } }
            var value: Int { lock.withLock { _value } }
        }
        let compileCallCount = AtomicCounter()
        let countingExecutor: LocalAppRuntimeService.NativeBuildExecutor = { _, _ in
            compileCallCount.increment()
            return "exit_code=0"
        }

        // Case A: Missing get-task-allow (false)
        let noGtaBackend = MockGuestLaunchBackend(
            probeReport: RunnerTestFixture.makeReadyProbe(hostGetTaskAllow: false, hostTeamID: "TEAM_CERT_A")
        )
        let runnerA = GuestNativeRunner(
            backend: noGtaBackend,
            containerStore: store,
            certificateManager: certManager,
            nativeExecutor: countingExecutor
        )
        do {
            _ = try await runnerA.compilePackageAndLaunch(workspace: workspace, targetPath: ".", now: now)
            XCTFail("Expected get-task-allow=false to block launch")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("get-task-allow"))
        }
        XCTAssertEqual(compileCallCount.value, 0, "Preflight failure must abort BEFORE compiling")

        // Case B: Host Team ID != P12 Certificate Team ID
        let mismatchBackend = MockGuestLaunchBackend(
            probeReport: RunnerTestFixture.makeReadyProbe(hostGetTaskAllow: true, hostTeamID: "TEAM_HOST_B")
        )
        let runnerB = GuestNativeRunner(
            backend: mismatchBackend,
            containerStore: store,
            certificateManager: certManager,
            nativeExecutor: countingExecutor
        )
        do {
            _ = try await runnerB.compilePackageAndLaunch(workspace: workspace, targetPath: ".", now: now)
            XCTFail("Expected Team ID mismatch to block launch")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Team ID"))
        }
        XCTAssertEqual(compileCallCount.value, 0, "Team ID mismatch must abort BEFORE compiling")

        // Case C: Compile fails -> LocalAppRuntimeService reports launched_native_binary = false
        let readyBackend = MockGuestLaunchBackend(
            probeReport: RunnerTestFixture.makeReadyProbe(hostGetTaskAllow: true, hostTeamID: "TEAM_CERT_A")
        )
        let registry = LocalRunSessionRegistry()
        let failingCompileService = LocalAppRuntimeService(
            certificateManager: certManager,
            profileStore: ProvisioningProfileStore(directory: dir.appendingPathComponent("profiles", isDirectory: true)),
            projectSigningStore: ProjectSigningStore(directory: dir.appendingPathComponent("signing", isDirectory: true)),
            runRegistry: registry,
            sdkManager: NativeSDKManager(documentsDirectory: dir.appendingPathComponent("docs", isDirectory: true)),
            nativeExecutor: { _, _ in "exit_code=1 elapsed_ms=12\nSwift 编译报错" },
            guestLaunchBackend: readyBackend,
            containerStore: store
        )
        let compileFailedRec = try await failingCompileService.runLocalNativePipeline(
            workspace: workspace, path: ".", compileStage: "live_process", sdk: "iphoneos", now: now
        )
        XCTAssertEqual(compileFailedRec.stage, .failed)
        XCTAssertFalse(compileFailedRec.ok)
        XCTAssertFalse(compileFailedRec.launched)
        XCTAssertFalse(compileFailedRec.launchedNativeBinary)
        XCTAssertEqual(compileFailedRec.toObject()["launched_native_binary"] as? Bool, false)

        // Case D: Resign fails (invalid/corrupted IPA) -> launched_native_binary = false
        let badIPAService = LocalAppRuntimeService(
            certificateManager: certManager,
            profileStore: ProvisioningProfileStore(directory: dir.appendingPathComponent("profiles2", isDirectory: true)),
            projectSigningStore: ProjectSigningStore(directory: dir.appendingPathComponent("signing2", isDirectory: true)),
            runRegistry: registry,
            sdkManager: NativeSDKManager(documentsDirectory: dir.appendingPathComponent("docs2", isDirectory: true)),
            nativeExecutor: { _, ws in
                let rel = "NativeBuild-\(UUID().uuidString)/Broken.ipa"
                let url = try ws.url(rel)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let corrupt = Data("not-a-valid-zip-ipa-payload-0123456789".utf8)
                try corrupt.write(to: url)
                return "exit_code=0 elapsed_ms=5\nartifact=\(rel) bytes=\(corrupt.count) SHA256=\(NativeZip.digest(corrupt))"
            },
            guestLaunchBackend: readyBackend,
            containerStore: store
        )
        let resignFailedRec = try await badIPAService.runLocalNativePipeline(
            workspace: workspace, path: ".", compileStage: "live_process", sdk: "iphoneos", now: now
        )
        XCTAssertEqual(resignFailedRec.stage, .failed)
        XCTAssertFalse(resignFailedRec.launchedNativeBinary)
        XCTAssertEqual(resignFailedRec.toObject()["launched_native_binary"] as? Bool, false)

        // Case E: Extension spawns PID but scene fails to activate (sceneActivated == false) -> MUST NOT claim launched_native_binary = true
        let noSceneBackend = MockGuestLaunchBackend(
            probeReport: RunnerTestFixture.makeReadyProbe(hostGetTaskAllow: true, hostTeamID: "TEAM_CERT_A"),
            nextResult: GuestLaunchResult(
                ok: true,
                sessionID: "sess-unactivated",
                pid: 7777,
                sceneActivated: false,
                iosBranch: "ios17_26",
                error: "FBScene 激活失败"
            )
        )
        let noSceneService = LocalAppRuntimeService(
            certificateManager: certManager,
            profileStore: ProvisioningProfileStore(directory: dir.appendingPathComponent("profiles3", isDirectory: true)),
            projectSigningStore: ProjectSigningStore(directory: dir.appendingPathComponent("signing3", isDirectory: true)),
            runRegistry: registry,
            sdkManager: NativeSDKManager(documentsDirectory: dir.appendingPathComponent("docs3", isDirectory: true)),
            nativeExecutor: { _, ws in
                let rel = "NativeBuild-\(UUID().uuidString)/DemoApp.ipa"
                let url = try ws.url(rel)
                let sha = try RunnerTestFixture.makeUnsignedIPA(at: url, appName: "DemoApp")
                return "exit_code=0 elapsed_ms=20\nartifact=\(rel) bytes=8192 SHA256=\(sha)"
            },
            guestLaunchBackend: noSceneBackend,
            containerStore: store
        )
        let noSceneRec = try await noSceneService.runLocalNativePipeline(
            workspace: workspace, path: ".", compileStage: "live_process", sdk: "iphoneos", now: now
        )
        XCTAssertEqual(noSceneRec.stage, .failed)
        XCTAssertFalse(noSceneRec.ok)
        XCTAssertFalse(noSceneRec.launched)
        XCTAssertFalse(noSceneRec.launchedNativeBinary)
        XCTAssertEqual(noSceneRec.toObject()["launched_native_binary"] as? Bool, false)
        XCTAssertTrue(noSceneBackend.terminatedSessions.contains("sess-unactivated"), "Unactivated session must be terminated cleanly")
        noSceneBackend.bootstrapOutput = "[SaugerLiveProcess] dlopen(/private/var/mobile/Hidden) failed: file system sandbox blocked mmap()"
        noSceneBackend.bootstrapCode = -2
        let denied = try await noSceneService.runLocalNativePipeline(
            workspace: workspace, path: ".", compileStage: "live_process", sdk: "iphoneos", now: now)
        let status = try registry.record(runID: denied.id, workspaceRoot: workspace.root)
        XCTAssertFalse(status.launchedNativeBinary)
        XCTAssertFalse(status.sceneActivated)
        XCTAssertEqual(status.stage, .failed)
        XCTAssertTrue(status.error?.contains("扩展加载拒绝") == true)
        XCTAssertTrue(status.error?.contains("-2") == true)
        XCTAssertTrue(status.logs.contains("沙盒"))
        XCTAssertFalse(status.logs.contains("Hidden"))
        XCTAssertFalse(status.logs.contains("可能是签名"))
        XCTAssertFalse(status.logs.contains("窗口未挂载"))
    }

    // MARK: 3. Security Boundary: app_runtime Can ONLY Run Workspace-Built Source, NEVER Picker-Imported External IPAs

    func testAppRuntimeCannotTouchPickerImportedIPAsAndSetsLaunchedOnlyWhenSceneActivated() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let dir = try makeTempDir("security-boundary")
        let projectDir = dir.appendingPathComponent("WorkspaceApp", isDirectory: true)
        let otherDir = dir.appendingPathComponent("OtherApp", isDirectory: true)
        let externalDir = dir.appendingPathComponent("ExternalDownloads", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)

        try "import SwiftUI\n@main struct WSApp: App { var body: some Scene { WindowGroup { Text(\"WS\") } } }\n"
            .write(to: projectDir.appendingPathComponent("WSApp.swift"), atomically: true, encoding: .utf8)

        let workspace = try Workspace(projectDir)
        let otherWS = try Workspace(otherDir)
        let store = IPAContainerStore(base: dir.appendingPathComponent("PrivateContainers", isDirectory: true))

        // User imports an external IPA via system file picker
        let externalIPA = externalDir.appendingPathComponent("UserPrivateExternal.ipa")
        _ = try RunnerTestFixture.makeUnsignedIPA(
            at: externalIPA,
            appName: "UserPrivateExternal",
            bundleID: "com.thirdparty.privateapp"
        )
        let pickerRecord = try await store.importPickedFile(externalIPA, in: workspace)
        XCTAssertEqual(pickerRecord.origin, .picker)

        // Also drop an .ipa inside workspace to ensure app_runtime native_run rejects .ipa targets directly
        let wsIPA = projectDir.appendingPathComponent("DroppedExternal.ipa")
        _ = try RunnerTestFixture.makeUnsignedIPA(at: wsIPA, appName: "DroppedExternal")

        let certManager = try makeCertManager(teamID: "TEAM_SEC_1", keyTag: "k-sec", now: now)
        let mockBackend = MockGuestLaunchBackend(
            probeReport: RunnerTestFixture.makeReadyProbe(hostGetTaskAllow: true, hostTeamID: "TEAM_SEC_1"),
            nextResult: GuestLaunchResult(
                ok: true,
                sessionID: "sess-ws-only",
                pid: 6001,
                sceneActivated: true,
                iosBranch: "ios17_26",
                error: nil
            )
        )
        let registry = LocalRunSessionRegistry()
        let deps = AppRuntimeTool.Dependencies(
            certificateManager: certManager,
            profileStore: ProvisioningProfileStore(directory: dir.appendingPathComponent("profiles", isDirectory: true)),
            projectSigningStore: ProjectSigningStore(directory: dir.appendingPathComponent("signing", isDirectory: true)),
            runRegistry: registry,
            sdkManager: NativeSDKManager(documentsDirectory: dir.appendingPathComponent("docs", isDirectory: true)),
            nativeExecutor: { _, ws in
                let rel = "NativeBuild-\(UUID().uuidString)/WSApp.ipa"
                let url = try ws.url(rel)
                let sha = try RunnerTestFixture.makeUnsignedIPA(at: url, appName: "WSApp", bundleID: "local.sauger.wsapp")
                return "exit_code=0 elapsed_ms=33\nartifact=\(rel) bytes=8192 SHA256=\(sha)"
            },
            guestLaunchBackend: mockBackend,
            containerStore: store
        )

        // 1. capabilities must NOT expose picker-imported IPAs and must state picker_ipa_access_allowed = false
        let capsJSON = try await AppRuntimeTool.run(
            ["action": "capabilities"], workspace: workspace, shellEnabled: true, approve: { _, _ in }, deps: deps, now: now
        )
        XCTAssertFalse(capsJSON.contains("UserPrivateExternal"))
        XCTAssertFalse(capsJSON.contains("com.thirdparty.privateapp"))
        XCTAssertFalse(capsJSON.contains(pickerRecord.id.uuidString))
        let capsObj = try object(capsJSON)
        let modes = try XCTUnwrap(capsObj["modes"] as? Object)
        let nativeRunMode = try XCTUnwrap(modes["native_run"] as? Object)
        XCTAssertEqual(nativeRunMode["picker_ipa_access_allowed"] as? Bool, false)
        XCTAssertEqual(nativeRunMode["live_process_enabled"] as? Bool, true)
        XCTAssertEqual(nativeRunMode["live_process_preflight_passed"] as? Bool, true)

        // 2. native_run MUST reject any .ipa path (external or inside workspace)
        do {
            _ = try await AppRuntimeTool.run(
                ["action": "native_run", "path": "DroppedExternal.ipa", "stage": "live_process"],
                workspace: workspace,
                shellEnabled: true,
                approve: { _, _ in },
                deps: deps,
                now: now
            )
            XCTFail("Expected app_runtime native_run to reject .ipa file target")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("仅允许运行当前工作区源码"))
        }

        // 3. native_run on workspace source succeeds ONLY via LiveProcess with sceneActivated == true
        let runJSON = try await AppRuntimeTool.run(
            ["action": "native_run", "path": ".", "stage": "live_process"],
            workspace: workspace,
            shellEnabled: true,
            approve: { _, _ in },
            deps: deps,
            now: now
        )
        let runObj = try object(runJSON)
        XCTAssertEqual(runObj["ok"] as? Bool, true)
        XCTAssertEqual(runObj["stage"] as? String, "completed")
        XCTAssertEqual(runObj["launched"] as? Bool, true)
        XCTAssertEqual(runObj["launched_native_binary"] as? Bool, true)
        XCTAssertEqual(runObj["scene_activated"] as? Bool, true)
        XCTAssertEqual(runObj["guest_pid"] as? Int, 6001)
        XCTAssertEqual(runObj["installed"] as? Bool, false)
        XCTAssertEqual(runObj["guest_session_id"] as? String, "sess-ws-only")
        let runID = try XCTUnwrap(runObj["run_id"] as? String)

        // Verify the picker-imported external IPA was NEVER touched or prepared by app_runtime
        let pickerRuntime = try await store.preparedRuntime(for: pickerRecord, in: workspace)
        XCTAssertNil(pickerRuntime, "app_runtime must NEVER prepare or touch picker-imported external IPAs")
        XCTAssertEqual(mockBackend.launchedRequests.count, 1)
        XCTAssertEqual(mockBackend.launchedRequests[0].bundleID, "local.sauger.wsapp")

        // 4. Cross-workspace run_stop is rejected; same-workspace run_stop terminates the Guest session
        do {
            _ = try await AppRuntimeTool.run(
                ["action": "run_stop", "run_id": runID],
                workspace: otherWS,
                shellEnabled: true,
                approve: { _, _ in },
                deps: deps,
                now: now
            )
            XCTFail("Expected cross-workspace run_stop rejection")
        } catch {}

        mockBackend.beforeTermination = { sid in
            XCTAssertEqual(sid, "sess-ws-only")
            let current = try? registry.record(runID: runID, workspaceRoot: workspace.root)
            XCTAssertEqual(current?.launched, true, "A stop cannot be published before termination")
        }
        let stopJSON = try await AppRuntimeTool.run(
            ["action": "run_stop", "run_id": runID],
            workspace: workspace,
            shellEnabled: true,
            approve: { _, _ in },
            deps: deps,
            now: now
        )
        let stopObj = try object(stopJSON)
        XCTAssertEqual(stopObj["stage"] as? String, "stopped")
        XCTAssertEqual(stopObj["launched_native_binary"] as? Bool, false)
        XCTAssertEqual(mockBackend.terminatedSessions, ["sess-ws-only"])
        mockBackend.beforeTermination = nil

        // Auto must use the enabled container too, never the disabled-build link fallback.
        let autoJSON = try await AppRuntimeTool.run(
            ["action": "native_run", "path": ".", "stage": "auto"],
            workspace: workspace, shellEnabled: true, approve: { _, detail in
                XCTAssertTrue(detail.contains("LiveProcess"))
                XCTAssertTrue(detail.contains("重签"))
            }, deps: deps, now: now)
        let auto = try object(autoJSON)
        XCTAssertEqual(auto["launched_native_binary"] as? Bool, true, autoJSON)
        XCTAssertEqual(auto["scene_activated"] as? Bool, true)
        XCTAssertEqual(auto["installed"] as? Bool, false)
        XCTAssertEqual(mockBackend.launchedRequests.count, 2)
        // The mock reuses the backend ID. Retrying the old run must leave its successor live.
        try await registry.stopAndWait(runID: runID, workspaceRoot: workspace.root)
        XCTAssertTrue(mockBackend.isRunning(sessionID: "sess-ws-only"))
        XCTAssertEqual(mockBackend.terminatedSessions, ["sess-ws-only"])
        _ = try await AppRuntimeTool.run(
            ["action": "run_stop", "run_id": try XCTUnwrap(auto["run_id"] as? String)],
            workspace: workspace, shellEnabled: true, approve: { _, _ in }, deps: deps, now: now)
        XCTAssertEqual(mockBackend.terminatedSessions, ["sess-ws-only", "sess-ws-only"])
    }
}
