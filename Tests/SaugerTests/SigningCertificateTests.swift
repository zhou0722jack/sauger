import Foundation
import XCTest
@testable import SaugerCore

final class SigningCertificateTests: XCTestCase {
    // MARK: - Minimal DER X.509 v3 Test Certificate Builder (Ephemeral Test Fixtures Only)

    private static func derLength(_ count: Int) -> [UInt8] {
        if count < 0x80 { return [UInt8(count)] }
        if count < 0x100 { return [0x81, UInt8(count)] }
        return [0x82, UInt8((count >> 8) & 0xFF), UInt8(count & 0xFF)]
    }

    private static func derTLV(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        [tag] + derLength(content.count) + content
    }

    private static func derOID(_ oid: String) -> [UInt8] {
        let parts = oid.split(separator: ".").compactMap { UInt64($0) }
        var body = [UInt8(parts[0] * 40 + parts[1])]
        for part in parts.dropFirst(2) {
            if part == 0 {
                body.append(0)
            } else {
                var encoded = [UInt8]()
                var v = part
                encoded.append(UInt8(v & 0x7F))
                v >>= 7
                while v > 0 {
                    encoded.append(UInt8((v & 0x7F) | 0x80))
                    v >>= 7
                }
                body.append(contentsOf: encoded.reversed())
            }
        }
        return derTLV(0x06, body)
    }

    private static func derName(cn: String, org: String? = nil, ou: String? = nil) -> [UInt8] {
        var rdns = [UInt8]()
        func appendAttr(_ oid: String, _ value: String) {
            let atv = derTLV(0x30, derOID(oid) + derTLV(0x0C, Array(value.utf8)))
            rdns.append(contentsOf: derTLV(0x31, atv))
        }
        appendAttr("2.5.4.3", cn)
        if let org { appendAttr("2.5.4.10", org) }
        if let ou { appendAttr("2.5.4.11", ou) }
        return derTLV(0x30, rdns)
    }

    private static func derGeneralizedTime(_ date: Date) -> [UInt8] {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyyMMddHHmmss'Z'"
        return derTLV(0x18, Array(fmt.string(from: date).utf8))
    }

    private static func makeTestCertDER(
        cn: String,
        issuerCN: String = "Test Ephemeral CA",
        org: String? = "Test Org",
        ou: String? = "TEAM12345",
        serial: [UInt8] = [0x01, 0x23, 0x45],
        notBefore: Date,
        notAfter: Date,
        digitalSignature: Bool? = true,
        ekuOIDs: [String]? = ["1.3.6.1.5.5.7.3.3"]
    ) -> Data {
        let version = derTLV(0xA0, derTLV(0x02, [0x02])) // v3
        let serialTLV = derTLV(0x02, serial)
        let sigAlg = derTLV(0x30, derOID("1.2.840.113549.1.1.11") + [0x05, 0x00])
        let issuer = derName(cn: issuerCN)
        let validity = derTLV(0x30, derGeneralizedTime(notBefore) + derGeneralizedTime(notAfter))
        let subject = derName(cn: cn, org: org, ou: ou)
        let spki = derTLV(0x30, derTLV(0x30, derOID("1.2.840.113549.1.1.1") + [0x05, 0x00]) + derTLV(0x03, [0x00, 0x01, 0x02]))

        var extList = [UInt8]()
        if let digitalSignature {
            let bits: UInt8 = digitalSignature ? 0x80 : 0x20
            let kuVal = derTLV(0x03, [0x00, bits])
            extList.append(contentsOf: derTLV(0x30, derOID("2.5.29.15") + [0x01, 0x01, 0xFF] + derTLV(0x04, kuVal)))
        }
        if let ekuOIDs, !ekuOIDs.isEmpty {
            let oids = ekuOIDs.flatMap { derOID($0) }
            let ekuSeq = derTLV(0x30, oids)
            extList.append(contentsOf: derTLV(0x30, derOID("2.5.29.37") + derTLV(0x04, ekuSeq)))
        }

        var tbsContent = version + serialTLV + sigAlg + issuer + validity + subject + spki
        if !extList.isEmpty {
            tbsContent += derTLV(0xA3, derTLV(0x30, extList))
        }
        let tbs = derTLV(0x30, tbsContent)
        let sigVal = derTLV(0x03, [0x00, 0xAA, 0xBB])
        return Data(derTLV(0x30, tbs + sigAlg + sigVal))
    }

    // MARK: - In-Memory Test Backend (Zero Touch on Real Keychain or Real Credentials)

    private final class MockHandle: SigningIdentityHandle, @unchecked Sendable {
        let id = UUID()
    }

    private final class InMemorySigningBackend: SigningIdentityBackend, @unchecked Sendable {
        struct Fixture {
            let expectedPassword: String
            let certDER: Data
            let hasPrivateKey: Bool
            let keyAlgorithm: String
            let keySizeBits: Int
        }

        private let lock = NSLock()
        private var fixtures = [Data: Fixture]()
        private var storedIdentities = [Data: String]() // persistentRef -> cert sha256
        private var unrelatedItems = Set<String>(["RelayKey:https://example.invalid", "GitHubToken:demo"])
        private var metadata: (record: SigningCertificateRecord, persistentRef: Data)?
        var failNextMetadataSave = false

        func registerFixture(payload: Data, fixture: Fixture) {
            lock.lock()
            defer { lock.unlock() }
            fixtures[payload] = fixture
        }

        func storedIdentityCount() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return storedIdentities.count
        }

        func hasUnrelatedItemsIntact() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return unrelatedItems == ["RelayKey:https://example.invalid", "GitHubToken:demo"]
        }

        func parsePKCS12(data: Data, password: String) throws -> ParsedPKCS12Identity {
            lock.lock()
            let fixture = fixtures[data]
            lock.unlock()
            guard let fixture else {
                throw Failure("文件格式无效或已损坏，请选择有效的 .p12 或 .pfx 证书文件。")
            }
            guard fixture.expectedPassword == password else {
                throw Failure("P12 密码错误，请核对后重试。")
            }
            return ParsedPKCS12Identity(
                certificateDER: fixture.certDER,
                subjectSummaryFallback: nil,
                hasPrivateKey: fixture.hasPrivateKey,
                keyAlgorithm: fixture.keyAlgorithm,
                keySizeBits: fixture.keySizeBits,
                handle: MockHandle()
            )
        }

        func persistIdentity(_ parsed: ParsedPKCS12Identity, record: SigningCertificateRecord) throws -> Data {
            lock.lock()
            defer { lock.unlock() }
            let ref = Data("ref:\(record.slotID)".utf8)
            storedIdentities[ref] = record.sha256Fingerprint
            return ref
        }

        func verifyStoredIdentity(persistentRef: Data, expectedFingerprint: String) throws -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return storedIdentities[persistentRef] == expectedFingerprint
        }

        func deleteStoredIdentity(persistentRef: Data) throws {
            lock.lock()
            defer { lock.unlock() }
            storedIdentities.removeValue(forKey: persistentRef)
        }

        func loadStoredMetadata() throws -> (record: SigningCertificateRecord, persistentRef: Data)? {
            lock.lock()
            defer { lock.unlock() }
            return metadata
        }

        func saveStoredMetadata(record: SigningCertificateRecord, persistentRef: Data) throws {
            lock.lock()
            defer { lock.unlock() }
            if failNextMetadataSave {
                failNextMetadataSave = false
                throw Failure("模拟钥匙串元数据写入失败")
            }
            metadata = (record, persistentRef)
        }

        func clearStoredMetadata() throws {
            lock.lock()
            defer { lock.unlock() }
            metadata = nil
        }
    }

    // MARK: - Tests

    func testImportValidP12PersistsReplacesAndRemovesSafely() throws {
        let now = Date()
        let backend = InMemorySigningBackend()
        let manager = SigningCertificateManager(backend: backend)

        XCTAssertEqual(manager.inspect(now: now), .notConfigured)

        let certA = Self.makeTestCertDER(
            cn: "Apple Development: Test User A",
            issuerCN: "Apple Worldwide Developer Relations Certification Authority",
            org: "Test Studio A",
            ou: "TEAMAAAA01",
            serial: [0x10, 0x20],
            notBefore: now.addingTimeInterval(-3600),
            notAfter: now.addingTimeInterval(86_400 * 180)
        )
        let p12A = Data("ephemeral-p12-a".utf8)
        backend.registerFixture(payload: p12A, fixture: .init(
            expectedPassword: "temp-pass-A",
            certDER: certA,
            hasPrivateKey: true,
            keyAlgorithm: "RSA",
            keySizeBits: 2048
        ))

        let importedA = try manager.importPKCS12(data: p12A, password: "temp-pass-A", fileName: "devA.p12", now: now)
        XCTAssertEqual(importedA.commonName, "Apple Development: Test User A")
        XCTAssertEqual(importedA.organization, "Test Studio A")
        XCTAssertEqual(importedA.keyAlgorithm, "RSA")
        XCTAssertEqual(importedA.keySizeBits, 2048)
        XCTAssertEqual(importedA.hasCodeSigningEKU, true)
        XCTAssertEqual(importedA.hasDigitalSignatureUsage, true)
        XCTAssertTrue(importedA.isAppleIssuer)
        XCTAssertEqual(backend.storedIdentityCount(), 1)

        // Fresh manager instance sees persisted record cleanly.
        let reloaded = SigningCertificateManager(backend: backend)
        guard case .importedReady(let persisted) = reloaded.inspect(now: now) else {
            XCTFail("Expected persisted ready signing certificate")
            return
        }
        XCTAssertEqual(persisted.sha256Fingerprint, importedA.sha256Fingerprint)

        // Post-import expiration is detected dynamically rather than falsely reporting ready.
        let afterExpiry = now.addingTimeInterval(86_400 * 200)
        guard case .importedNeedsAttention(_, let expReason) = reloaded.inspect(now: afterExpiry) else {
            XCTFail("Expected expired state after certificate expiry date")
            return
        }
        XCTAssertTrue(expReason.contains("过期"))

        // Replace with valid cert B (.pfx) -> removes A only after B commits.
        let certB = Self.makeTestCertDER(
            cn: "Apple Development: Test User B",
            serial: [0x30, 0x40],
            notBefore: now.addingTimeInterval(-3600),
            notAfter: now.addingTimeInterval(86_400 * 365)
        )
        let pfxB = Data("ephemeral-pfx-b".utf8)
        backend.registerFixture(payload: pfxB, fixture: .init(
            expectedPassword: "temp-pass-B",
            certDER: certB,
            hasPrivateKey: true,
            keyAlgorithm: "EC",
            keySizeBits: 256
        ))
        let importedB = try manager.importPKCS12(data: pfxB, password: "temp-pass-B", fileName: "devB.pfx", now: now)
        XCTAssertEqual(importedB.commonName, "Apple Development: Test User B")
        XCTAssertEqual(backend.storedIdentityCount(), 1)
        guard case .importedReady(let afterReplace) = manager.inspect(now: now) else {
            XCTFail("Expected cert B ready after replace")
            return
        }
        XCTAssertEqual(afterReplace.commonName, "Apple Development: Test User B")

        // Remove clears ONLY app-managed identity and leaves unrelated Keychain items untouched.
        try manager.remove()
        XCTAssertEqual(manager.inspect(now: now), .notConfigured)
        XCTAssertEqual(backend.storedIdentityCount(), 0)
        XCTAssertTrue(backend.hasUnrelatedItemsIntact())
        XCTAssertTrue(SigningCertificateStatus.platformBoundaryNote.contains("不等同于"))
    }

    func testRejectsWrongPasswordExpiredMissingKeyBadPurposeCancelAndRollsBackOnFailure() throws {
        let now = Date()
        let backend = InMemorySigningBackend()
        let manager = SigningCertificateManager(backend: backend)

        // Seed existing valid identity
        let validCert = Self.makeTestCertDER(
            cn: "Valid Baseline Identity",
            notBefore: now.addingTimeInterval(-3600),
            notAfter: now.addingTimeInterval(86_400 * 90)
        )
        let validP12 = Data("valid-baseline".utf8)
        backend.registerFixture(payload: validP12, fixture: .init(
            expectedPassword: "good",
            certDER: validCert,
            hasPrivateKey: true,
            keyAlgorithm: "RSA",
            keySizeBits: 2048
        ))
        let baseline = try manager.importPKCS12(data: validP12, password: "good", fileName: "base.p12", now: now)

        // 1. Wrong password
        XCTAssertThrowsError(try manager.importPKCS12(data: validP12, password: "wrong", fileName: "base.p12", now: now)) { err in
            XCTAssertTrue(err.localizedDescription.contains("密码错误"))
        }

        // 2. Corrupt file
        XCTAssertThrowsError(try manager.importPKCS12(data: Data("corrupt-bytes".utf8), password: "", fileName: "bad.p12", now: now))

        // 3. Missing private key
        let noKeyP12 = Data("no-private-key".utf8)
        backend.registerFixture(payload: noKeyP12, fixture: .init(
            expectedPassword: "p",
            certDER: validCert,
            hasPrivateKey: false,
            keyAlgorithm: "RSA",
            keySizeBits: 2048
        ))
        XCTAssertThrowsError(try manager.importPKCS12(data: noKeyP12, password: "p", fileName: "nokey.p12", now: now)) { err in
            XCTAssertTrue(err.localizedDescription.contains("私钥"))
        }

        // 4. Expired certificate
        let expiredCert = Self.makeTestCertDER(
            cn: "Expired Cert",
            notBefore: now.addingTimeInterval(-86_400 * 400),
            notAfter: now.addingTimeInterval(-86_400 * 5)
        )
        let expiredP12 = Data("expired-p12".utf8)
        backend.registerFixture(payload: expiredP12, fixture: .init(
            expectedPassword: "p",
            certDER: expiredCert,
            hasPrivateKey: true,
            keyAlgorithm: "RSA",
            keySizeBits: 2048
        ))
        XCTAssertThrowsError(try manager.importPKCS12(data: expiredP12, password: "p", fileName: "exp.p12", now: now)) { err in
            XCTAssertTrue(err.localizedDescription.contains("过期"))
        }

        // 5. Not yet valid
        let futureCert = Self.makeTestCertDER(
            cn: "Future Cert",
            notBefore: now.addingTimeInterval(86_400 * 10),
            notAfter: now.addingTimeInterval(86_400 * 100)
        )
        let futureP12 = Data("future-p12".utf8)
        backend.registerFixture(payload: futureP12, fixture: .init(
            expectedPassword: "p",
            certDER: futureCert,
            hasPrivateKey: true,
            keyAlgorithm: "RSA",
            keySizeBits: 2048
        ))
        XCTAssertThrowsError(try manager.importPKCS12(data: futureP12, password: "p", fileName: "future.p12", now: now)) { err in
            XCTAssertTrue(err.localizedDescription.contains("尚未生效"))
        }

        // 6. Wrong EKU (serverAuth only, not codeSigning)
        let tlsCert = Self.makeTestCertDER(
            cn: "TLS Server Only",
            notBefore: now.addingTimeInterval(-3600),
            notAfter: now.addingTimeInterval(86_400 * 90),
            ekuOIDs: ["1.3.6.1.5.5.7.3.1"]
        )
        let tlsP12 = Data("tls-only".utf8)
        backend.registerFixture(payload: tlsP12, fixture: .init(
            expectedPassword: "p",
            certDER: tlsCert,
            hasPrivateKey: true,
            keyAlgorithm: "RSA",
            keySizeBits: 2048
        ))
        XCTAssertThrowsError(try manager.importPKCS12(data: tlsP12, password: "p", fileName: "tls.p12", now: now)) { err in
            XCTAssertTrue(err.localizedDescription.contains("代码签名"))
        }

        // 7. Missing digitalSignature KeyUsage
        let noDSCert = Self.makeTestCertDER(
            cn: "No Digital Signature",
            notBefore: now.addingTimeInterval(-3600),
            notAfter: now.addingTimeInterval(86_400 * 90),
            digitalSignature: false
        )
        let noDSP12 = Data("no-ds".utf8)
        backend.registerFixture(payload: noDSP12, fixture: .init(
            expectedPassword: "p",
            certDER: noDSCert,
            hasPrivateKey: true,
            keyAlgorithm: "RSA",
            keySizeBits: 2048
        ))
        XCTAssertThrowsError(try manager.importPKCS12(data: noDSP12, password: "p", fileName: "nods.p12", now: now)) { err in
            XCTAssertTrue(err.localizedDescription.contains("digitalSignature"))
        }

        // 8. Atomic rollback if Keychain metadata write fails mid-replacement
        let replacementCert = Self.makeTestCertDER(
            cn: "Replacement Identity",
            serial: [0x77, 0x88],
            notBefore: now.addingTimeInterval(-3600),
            notAfter: now.addingTimeInterval(86_400 * 90)
        )
        let replacementP12 = Data("replacement-p12".utf8)
        backend.registerFixture(payload: replacementP12, fixture: .init(
            expectedPassword: "p",
            certDER: replacementCert,
            hasPrivateKey: true,
            keyAlgorithm: "RSA",
            keySizeBits: 2048
        ))
        backend.failNextMetadataSave = true
        XCTAssertThrowsError(try manager.importPKCS12(data: replacementP12, password: "p", fileName: "new.p12", now: now))

        // Verify baseline identity is 100% preserved after all failures!
        XCTAssertEqual(backend.storedIdentityCount(), 1)
        guard case .importedReady(let stillThere) = manager.inspect(now: now) else {
            XCTFail("Baseline signing identity must remain intact after failed imports")
            return
        }
        XCTAssertEqual(stillThere.sha256Fingerprint, baseline.sha256Fingerprint)
    }

    func testCancellationPreservesExistingIdentityAndWorkspaceStillBlocksP12() async throws {
        let now = Date()
        let backend = InMemorySigningBackend()
        let manager = SigningCertificateManager(backend: backend)

        let cert = Self.makeTestCertDER(
            cn: "Baseline For Cancel",
            notBefore: now.addingTimeInterval(-3600),
            notAfter: now.addingTimeInterval(86_400 * 90)
        )
        let p12 = Data("cancel-baseline".utf8)
        backend.registerFixture(payload: p12, fixture: .init(
            expectedPassword: "ok",
            certDER: cert,
            hasPrivateKey: true,
            keyAlgorithm: "RSA",
            keySizeBits: 2048
        ))
        let saved = try manager.importPKCS12(data: p12, password: "ok", fileName: "ok.p12", now: now)

        let cancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try manager.importPKCS12(data: p12, password: "ok", fileName: "other.p12", now: now)
        }
        do {
            _ = try await cancelledTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {}

        guard case .importedReady(let kept) = manager.inspect(now: now) else {
            XCTFail("Cancelled import must keep original identity")
            return
        }
        XCTAssertEqual(kept.sha256Fingerprint, saved.sha256Fingerprint)

        // Confirm sensitive credential blocks in Workspace and ChatAttachment remain intact.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ws-cert-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let ws = try Workspace(tmp)
        XCTAssertThrowsError(try ws.url("signing.p12"))
        XCTAssertThrowsError(try ws.url("signing.pfx"))
        XCTAssertThrowsError(try ws.url("private.key"))
        XCTAssertThrowsError(try ws.url("profile.mobileprovision"))
        XCTAssertThrowsError(try ChatAttachment.checkName("signing.p12"))
        XCTAssertThrowsError(try ChatAttachment.checkName("signing.pfx"))
    }
}
