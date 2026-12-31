import XCTest
import Foundation
@testable import SaugerCore

// MARK: - Ephemeral Test Helpers (Zero Real User Credentials)

private final class TestDERBuilder {
    static func tlv(_ tag: UInt8, _ value: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [tag]
        let len = value.count
        if len < 0x80 {
            out.append(UInt8(len))
        } else if len < 0x100 {
            out.append(0x81); out.append(UInt8(len))
        } else if len < 0x10000 {
            out.append(0x82); out.append(UInt8((len >> 8) & 0xFF)); out.append(UInt8(len & 0xFF))
        } else {
            out.append(0x83)
            out.append(UInt8((len >> 16) & 0xFF))
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
        }
        out.append(contentsOf: value)
        return out
    }

    static func seq(_ body: [UInt8]) -> [UInt8] { tlv(0x30, body) }
    static func set(_ body: [UInt8]) -> [UInt8] { tlv(0x31, body) }
    static func oid(_ bytes: [UInt8]) -> [UInt8] { tlv(0x06, bytes) }
    static func utf8(_ text: String) -> [UInt8] { tlv(0x0C, Array(text.utf8)) }
    static func generalizedTime(_ date: Date) -> [UInt8] {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyyMMddHHmmss'Z'"
        return tlv(0x18, Array(fmt.string(from: date).utf8))
    }

    static func name(cn: String, org: String? = nil, ou: String? = nil) -> [UInt8] {
        var body = [UInt8]()
        body += set(seq(oid([0x55, 0x04, 0x03]) + utf8(cn)))
        if let org { body += set(seq(oid([0x55, 0x04, 0x0A]) + utf8(org))) }
        if let ou { body += set(seq(oid([0x55, 0x04, 0x0B]) + utf8(ou))) }
        return seq(body)
    }

    static func makeCertificateDER(
        cn: String,
        org: String = "Test Org",
        ou: String = "TEAM123456",
        notBefore: Date,
        notAfter: Date,
        codeSigningEKU: Bool = true
    ) -> Data {
        let version = tlv(0xA0, tlv(0x02, [0x02]))
        let serial = tlv(0x02, [0x11, 0x22, 0x33, 0x44])
        let sigAlg = seq(oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B]) + tlv(0x05, []))
        let issuer = name(cn: "Apple Worldwide Developer Relations Test CA", org: "Apple Inc.")
        let validity = seq(generalizedTime(notBefore) + generalizedTime(notAfter))
        let subject = name(cn: cn, org: org, ou: ou)
        let spki = seq(seq(oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]) + tlv(0x05, [])) + tlv(0x03, [0x00, 0x01, 0x02]))
        var exts = [UInt8]()
        // KeyUsage: digitalSignature
        exts += seq(oid([0x55, 0x1D, 0x0F]) + tlv(0x04, tlv(0x03, [0x07, 0x80])))
        if codeSigningEKU {
            let ekuSeq = seq(oid([0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x03]))
            exts += seq(oid([0x55, 0x1D, 0x25]) + tlv(0x04, ekuSeq))
        }
        let extField = tlv(0xA3, seq(exts))
        let tbs = seq(version + serial + sigAlg + issuer + validity + subject + spki + extField)
        return Data(seq(tbs + sigAlg + tlv(0x03, [0x00, 0xAA, 0xBB])))
    }

    static func makeCMSMobileProvision(
        uuid: String,
        name: String,
        teamID: String,
        appID: String,
        certDERs: [Data],
        devices: [String],
        getTaskAllow: Bool = true,
        provisionsAllDevices: Bool = false,
        extraEntitlements: [String: Any] = [:],
        creationDate: Date,
        expirationDate: Date,
        indefiniteChunked: Bool = false
    ) throws -> Data {
        var entitlements: [String: Any] = [
            "application-identifier": appID,
            "com.apple.developer.team-identifier": teamID,
            "get-task-allow": getTaskAllow
        ]
        for (k, v) in extraEntitlements { entitlements[k] = v }

        var plistDict: [String: Any] = [
            "UUID": uuid,
            "Name": name,
            "AppIDName": name + " AppID",
            "TeamIdentifier": [teamID],
            "TeamName": "Test Team",
            "ApplicationIdentifierPrefix": [teamID],
            "CreationDate": creationDate,
            "ExpirationDate": expirationDate,
            "DeveloperCertificates": certDERs,
            "Entitlements": entitlements
        ]
        if !devices.isEmpty { plistDict["ProvisionedDevices"] = devices }
        if provisionsAllDevices { plistDict["ProvisionsAllDevices"] = true }
        let xmlData = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
        let xmlBytes = Array(xmlData)

        let signedDataOID: [UInt8] = [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02]
        let dataOID: [UInt8] = [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x01]

        let encapContent: [UInt8]
        if indefiniteChunked {
            let mid = xmlBytes.count / 2
            let chunk1 = tlv(0x04, Array(xmlBytes[..<mid]))
            let chunk2 = tlv(0x04, Array(xmlBytes[mid...]))
            // Constructed OCTET STRING with BER indefinite length (0x24 0x80 ... 0x00 0x00)
            let constructed: [UInt8] = [0x24, 0x80] + chunk1 + chunk2 + [0x00, 0x00]
            let explicitContent: [UInt8] = [0xA0, 0x80] + constructed + [0x00, 0x00]
            encapContent = [0x30, 0x80] + dataOID + explicitContent + [0x00, 0x00]
            let signedDataBody: [UInt8] = [0x30, 0x80] + tlv(0x02, [0x01]) + set([]) + encapContent + [0x00, 0x00]
            let root: [UInt8] = [0x30, 0x80] + signedDataOID + [0xA0, 0x80] + signedDataBody + [0x00, 0x00, 0x00, 0x00]
            return Data(root)
        } else {
            let contentField = tlv(0xA0, tlv(0x04, xmlBytes))
            encapContent = seq(dataOID + contentField)
            let signedDataBody = seq(tlv(0x02, [0x01]) + set([]) + encapContent)
            return Data(seq(signedDataOID + tlv(0xA0, signedDataBody)))
        }
    }
}

private final class StubIdentityHandle: SigningIdentityHandle, @unchecked Sendable {}

private final class InMemorySigningBackend: SigningIdentityBackend, @unchecked Sendable {
    var stored: (record: SigningCertificateRecord, persistentRef: Data)?
    var validRef = true
    var certDER: Data?

    func parsePKCS12(data: Data, password: String) throws -> ParsedPKCS12Identity {
        guard password == "test-pass", let der = certDER else { throw Failure("P12 密码错误") }
        return ParsedPKCS12Identity(
            certificateDER: der,
            subjectSummaryFallback: nil,
            hasPrivateKey: true,
            keyAlgorithm: "RSA",
            keySizeBits: 2048,
            handle: StubIdentityHandle()
        )
    }

    func persistIdentity(_ parsed: ParsedPKCS12Identity, record: SigningCertificateRecord) throws -> Data {
        Data(("ref-" + record.sha256Fingerprint).utf8)
    }

    func verifyStoredIdentity(persistentRef: Data, expectedFingerprint: String) throws -> Bool {
        validRef && persistentRef == Data(("ref-" + expectedFingerprint).utf8)
    }

    func deleteStoredIdentity(persistentRef: Data) throws {}
    func loadStoredMetadata() throws -> (record: SigningCertificateRecord, persistentRef: Data)? { stored }
    func saveStoredMetadata(record: SigningCertificateRecord, persistentRef: Data) throws { stored = (record, persistentRef) }
    func clearStoredMetadata() throws { stored = nil }
}

// MARK: - Tests

final class AutoSigningAndNativeRunTests: XCTestCase {
    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sauger-ondevice-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testProvisioningProfileParserDefiniteAndIndefiniteCMSAndStore() throws {
        let base = try makeTempDir("profile")
        defer { try? FileManager.default.removeItem(at: base) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let certDER = TestDERBuilder.makeCertificateDER(
            cn: "Apple Development: Test Dev (TEAM998877)",
            ou: "TEAM998877",
            notBefore: now.addingTimeInterval(-3600),
            notAfter: now.addingTimeInterval(86_400 * 365)
        )
        let certSummary = try X509CertificateInspector.parse(certDER)

        for chunked in [false, true] {
            let profileData = try TestDERBuilder.makeCMSMobileProvision(
                uuid: "11111111-2222-3333-4444-555555555555",
                name: chunked ? "Indefinite Dev Profile" : "Definite Dev Profile",
                teamID: "TEAM998877",
                appID: "TEAM998877.com.example.*",
                certDERs: [certDER],
                devices: ["00008110-0011223344556677"],
                getTaskAllow: true,
                extraEntitlements: ["com.apple.security.application-groups": ["group.com.example.shared"]],
                creationDate: now.addingTimeInterval(-3600),
                expirationDate: now.addingTimeInterval(86_400 * 90),
                indefiniteChunked: chunked
            )

            let parsed = try ProvisioningProfileParser.parse(profileData, fileName: "dev.mobileprovision", importedAt: now)
            XCTAssertTrue(parsed.cmsVerifiedStructure)
            XCTAssertEqual(parsed.id, "11111111-2222-3333-4444-555555555555")
            XCTAssertEqual(parsed.primaryTeamID, "TEAM998877")
            XCTAssertEqual(parsed.profileKind, .development)
            XCTAssertTrue(parsed.developerCertificateFingerprints.contains(certSummary.sha256Fingerprint))
            XCTAssertTrue(parsed.matchesBundleID("com.example.hello"))
            XCTAssertTrue(parsed.matchesBundleID("com.example.nested.app"))
            XCTAssertFalse(parsed.matchesBundleID("com.other.hello"))
            XCTAssertTrue(parsed.supportsDevice("00008110-0011223344556677").supported)
            XCTAssertFalse(parsed.supportsDevice("00008110-UNKNOWN").supported)
            XCTAssertTrue(parsed.grantsEntitlement("com.apple.security.application-groups"))
            XCTAssertFalse(parsed.grantsEntitlement("com.apple.developer.in-app-payments"))
        }

        let store = ProvisioningProfileStore(directory: base)
        let validData = try TestDERBuilder.makeCMSMobileProvision(
            uuid: "AAAA-BBBB",
            name: "First Profile",
            teamID: "TEAM998877",
            appID: "TEAM998877.com.example.app",
            certDERs: [certDER],
            devices: ["UDID-1"],
            creationDate: now.addingTimeInterval(-60),
            expirationDate: now.addingTimeInterval(86_400 * 30)
        )
        let imported = try store.importProfile(data: validData, fileName: "first.mobileprovision", now: now)
        XCTAssertEqual(store.list().count, 1)
        XCTAssertEqual(try store.rawProfileData(id: imported.id), validData)

        XCTAssertThrowsError(try store.importProfile(data: Data("not-a-cms-profile".utf8), fileName: "bad.mobileprovision"))
        XCTAssertEqual(store.list().count, 1)

        try store.remove(id: imported.id)
        XCTAssertTrue(store.list().isEmpty)
    }

    func testSigningSuggestionsRespectOriginTeamValidityAndOptIn() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let key = try makeTempDir("signing-resolution")
        defer { try? FileManager.default.removeItem(at: key) }
        let store = ProjectSigningStore(directory: key)
        let cert = TestDERBuilder.makeCertificateDER(cn: "Apple Development: Alice (TEAM123456)", ou: "TEAM123456",
            notBefore: now.addingTimeInterval(-60), notAfter: now.addingTimeInterval(3600))
        let backend = InMemorySigningBackend()
        backend.certDER = cert
        let manager = SigningCertificateManager(backend: backend)
        _ = try manager.importPKCS12(data: Data("stub".utf8), password: "test-pass", fileName: "alice.p12", now: now)
        let status = manager.inspect(now: now)
        func profile(_ pattern: String, team: String = "TEAM123456", expiry: TimeInterval = 60) throws -> ProvisioningProfileMetadata {
            let data = try TestDERBuilder.makeCMSMobileProvision(uuid: UUID().uuidString, name: "Dev",
                teamID: team, appID: team + "." + pattern, certDERs: [cert], devices: ["AAA"],
                creationDate: now.addingTimeInterval(-120), expirationDate: now.addingTimeInterval(expiry))
            return try ProvisioningProfileParser.parse(data, fileName: "dev.mobileprovision", importedAt: now)
        }
        let app = "app.aurora7963.honey1287"
        let fixed = try profile(app)
        let wildcard = try profile("com.example.*")
        let invalid = try [profile(app, expiry: -10), profile(app, team: "BADTEAM123")]
        let legacy = "com.example.saugercounter"
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": legacy], format: .xml, options: 0)
        let file = key.appendingPathComponent("Info.plist")
        try plist.write(to: file)
        var cfg = store.resolved(projectKey: key.path, status: status, profiles: invalid + [fixed], now: now)
        XCTAssertEqual(cfg.selectedProfileID, fixed.id)
        XCTAssertEqual(cfg.bundleIdentifierOverride, app)
        XCTAssertFalse(cfg.autoSignEnabled)
        XCTAssertEqual(try Data(contentsOf: file), plist)
        cfg = store.load(projectKey: key.path)
        cfg.autoSignEnabled = true
        let report = SigningPreflightValidator.validate(projectKey: key.path, config: cfg, detectedBundleID: legacy,
            certificateStatus: status, profiles: [fixed], now: now)
        XCTAssertTrue(report.allRequirementsMet, report.summary)
        cfg.reconcile(status, profiles: [fixed, wildcard], now: now)
        XCTAssertNil(cfg.selectedProfileID)
        XCTAssertNil(cfg.bundleIdentifierOverride)
        cfg.reconcile(status, profiles: [wildcard], now: now)
        XCTAssertEqual(cfg.selectedProfileID, wildcard.id)
        XCTAssertNil(cfg.bundleIdentifierOverride)
        cfg.selectProfile(fixed.id)
        cfg.reconcile(status, profiles: [fixed, wildcard], now: now)
        XCTAssertEqual(cfg.bundleIdentifierOverride, app)
        cfg.setManualBundleID(legacy)
        cfg.reconcile(status, profiles: [fixed], now: now)
        XCTAssertEqual(cfg.bundleIdentifierOverride, legacy)
        cfg.setManualBundleID("")
        try store.save(cfg)
        XCTAssertNil(store.resolved(projectKey: key.path, status: status, profiles: [fixed], now: now).bundleIdentifierOverride)
        cfg.reconcile(.notConfigured, profiles: [wildcard], now: now)
        XCTAssertEqual(cfg.selectedProfileID, fixed.id)
        XCTAssertTrue(cfg.autoSignEnabled)
    }

    func testProfileSelectionExplainsRejectionsAmbiguityAndManualRecovery() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cert = TestDERBuilder.makeCertificateDER(cn: "Apple Development: Alice (TEAM123456)",
            notBefore: now.addingTimeInterval(-120), notAfter: now.addingTimeInterval(3600))
        let other = TestDERBuilder.makeCertificateDER(cn: "Apple Development: Bob (TEAM123456)",
            notBefore: now.addingTimeInterval(-120), notAfter: now.addingTimeInterval(3600))
        let backend = InMemorySigningBackend()
        backend.certDER = cert
        let manager = SigningCertificateManager(backend: backend)
        _ = try manager.importPKCS12(data: Data("stub".utf8), password: "test-pass", fileName: "alice.p12", now: now)
        let status = manager.inspect(now: now)
        func profile(team: String = "TEAM123456", expired: Bool = false, wrongCert: Bool = false) throws -> ProvisioningProfileMetadata {
            let data = try TestDERBuilder.makeCMSMobileProvision(uuid: UUID().uuidString, name: "Dev",
                teamID: team, appID: team + ".com.example.demo", certDERs: [wrongCert ? other : cert], devices: ["AAA"],
                creationDate: now.addingTimeInterval(-120), expirationDate: now.addingTimeInterval(expired ? -1 : 60))
            return try ProvisioningProfileParser.parse(data, fileName: "dev.mobileprovision", importedAt: now)
        }
        var config = ProjectSigningConfig(projectKey: "demo", autoSignEnabled: true)
        func detail(_ profiles: [ProvisioningProfileMetadata]) throws -> String {
            let report = SigningPreflightValidator.validate(projectKey: "demo", config: config,
                detectedBundleID: "com.example.demo", certificateStatus: status, profiles: profiles, now: now)
            XCTAssertFalse(report.allRequirementsMet)
            XCTAssertFalse(report.profileReady)
            return try XCTUnwrap(report.checks.first { $0.id == "profile_validity" }?.detail)
        }
        XCTAssertTrue(try detail([]).contains("尚未导入"))
        let rejected = try [profile(expired: true), profile(team: "BADTEAM123"), profile(wrongCert: true)]
        let none = try detail(rejected)
        for reason in ["无匹配", "已过期", "团队", "证书指纹"] { XCTAssertTrue(none.contains(reason), none) }
        let first = try profile(), second = try profile()
        let many = try detail(rejected + [first, second])
        XCTAssertTrue(many.contains("2 个有效描述文件"))
        XCTAssertTrue(many.contains("选择其中一个"))
        config.selectProfile(first.id)
        config.reconcile(status, profiles: [second], now: now)
        XCTAssertEqual(config.selectedProfileID, first.id)
        XCTAssertTrue(try detail([second]).contains("恢复自动匹配"))
        XCTAssertTrue(try detail([]).contains("已不存在"))
        config.selectProfile(nil)
        config.reconcile(status, profiles: rejected + [second], now: now)
        XCTAssertEqual(config.automaticProfileID, second.id)
        XCTAssertTrue(config.autoSignEnabled)
    }

    func testWWDRAndTrustedCMSPath() throws {
        let g3 = try XCTUnwrap(AppleSigningIntermediates.g3)
        XCTAssertEqual(NativeZip.digest(g3), AppleSigningIntermediates.g3SHA256)
        let leaf = Data([1]), root = Data([2])
        XCTAssertEqual(try AppleSigningIntermediates.cmsChain(leaf: leaf, trustedPath: [leaf, g3, root]), [leaf, g3])
        for path in [[leaf], [g3, root], [leaf, g3, g3]] {
            XCTAssertThrowsError(try AppleSigningIntermediates.cmsChain(leaf: leaf, trustedPath: path))
        }
    }

    func testSigningPreflightValidatorChecksOptInCertProfileTeamBundleDeviceAndEntitlements() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let certDER = TestDERBuilder.makeCertificateDER(
            cn: "Apple Development: Alice (TEAM123456)",
            ou: "TEAM123456",
            notBefore: now.addingTimeInterval(-3600),
            notAfter: now.addingTimeInterval(86_400 * 180)
        )
        let backend = InMemorySigningBackend()
        backend.certDER = certDER
        let manager = SigningCertificateManager(backend: backend)
        _ = try manager.importPKCS12(data: Data("stub".utf8), password: "test-pass", fileName: "alice.p12", now: now)
        let certStatus = manager.inspect(now: now)
        XCTAssertTrue(certStatus.isIdentityReady)

        let profileData = try TestDERBuilder.makeCMSMobileProvision(
            uuid: "PROF-1",
            name: "HelloSwiftUI Dev",
            teamID: "TEAM123456",
            appID: "TEAM123456.com.example.hello",
            certDERs: [certDER],
            devices: ["DEVICE-AAA"],
            getTaskAllow: true,
            extraEntitlements: ["keychain-access-groups": ["TEAM123456.*"]],
            creationDate: now.addingTimeInterval(-3600),
            expirationDate: now.addingTimeInterval(86_400 * 60)
        )
        let profile = try ProvisioningProfileParser.parse(profileData, fileName: "hello.mobileprovision", importedAt: now)

        // 1. Default opt-out -> manual unsigned export mode
        let disabledCfg = ProjectSigningConfig(projectKey: "/proj", autoSignEnabled: false, selectedProfileID: profile.id)
        let disabledReport = SigningPreflightValidator.validate(
            projectKey: "/proj",
            config: disabledCfg,
            detectedBundleID: "com.example.hello",
            certificateStatus: certStatus,
            profiles: [profile],
            now: now
        )
        XCTAssertFalse(disabledReport.allRequirementsMet)
        XCTAssertFalse(disabledReport.autoSignEnabled)

        // 2. Explicit opt-in with all matching fields -> local preflight passes cleanly with zero Mac dependency
        let validCfg = ProjectSigningConfig(
            projectKey: "/proj",
            autoSignEnabled: true,
            selectedProfileID: profile.id,
            bundleIdentifierOverride: "com.example.hello",
            targetDeviceUDID: "DEVICE-AAA",
            requestedEntitlements: ["keychain-access-groups"]
        )
        let validReport = SigningPreflightValidator.validate(
            projectKey: "/proj",
            config: validCfg,
            detectedBundleID: "com.example.other",
            certificateStatus: certStatus,
            profiles: [profile],
            now: now
        )
        XCTAssertTrue(validReport.allRequirementsMet, "Errors: \(validReport.errorMessages)")
        XCTAssertEqual(validReport.teamID, "TEAM123456")
        let redactedObj = validReport.toRedactedObject()
        XCTAssertEqual(redactedObj["signed"] as? Bool, false)
        XCTAssertEqual(redactedObj["signing_verified"] as? Bool, false)
        XCTAssertNil(redactedObj["paired_mac_configured"])

        // 3. Mismatched Bundle ID -> fails
        var badBundle = validCfg
        badBundle.bundleIdentifierOverride = "com.wrong.app"
        let badBundleReport = SigningPreflightValidator.validate(
            projectKey: "/proj", config: badBundle, detectedBundleID: "com.wrong.app",
            certificateStatus: certStatus, profiles: [profile], now: now
        )
        XCTAssertFalse(badBundleReport.allRequirementsMet)
        XCTAssertTrue(badBundleReport.errorMessages.contains { $0.contains("Bundle ID") })

        // 4. Unregistered device UDID -> fails
        var badDevice = validCfg
        badDevice.targetDeviceUDID = "DEVICE-ZZZ"
        let badDeviceReport = SigningPreflightValidator.validate(
            projectKey: "/proj", config: badDevice, detectedBundleID: "com.example.hello",
            certificateStatus: certStatus, profiles: [profile], now: now
        )
        XCTAssertFalse(badDeviceReport.allRequirementsMet)
        XCTAssertTrue(badDeviceReport.errorMessages.contains { $0.contains("设备") })

        // 5. Unentitled capability requested -> fails
        var badEntitlement = validCfg
        badEntitlement.requestedEntitlements = ["com.apple.developer.applesignin"]
        let badEntReport = SigningPreflightValidator.validate(
            projectKey: "/proj", config: badEntitlement, detectedBundleID: "com.example.hello",
            certificateStatus: certStatus, profiles: [profile], now: now
        )
        XCTAssertFalse(badEntReport.allRequirementsMet)
        XCTAssertTrue(badEntReport.errorMessages.contains { $0.contains("授权") })

        // 6. Expired profile at future date -> fails
        let futureReport = SigningPreflightValidator.validate(
            projectKey: "/proj", config: validCfg, detectedBundleID: "com.example.hello",
            certificateStatus: certStatus, profiles: [profile], now: now.addingTimeInterval(86_400 * 90)
        )
        XCTAssertFalse(futureReport.allRequirementsMet)
        XCTAssertTrue(futureReport.errorMessages.contains { $0.contains("过期") })

        // 7. Mismatched certificate not in profile's DeveloperCertificates -> fails
        let otherCertDER = TestDERBuilder.makeCertificateDER(
            cn: "Apple Development: Bob (OTHERTEAM1)",
            ou: "OTHERTEAM1",
            notBefore: now.addingTimeInterval(-3600),
            notAfter: now.addingTimeInterval(86_400 * 180)
        )
        let otherBackend = InMemorySigningBackend()
        otherBackend.certDER = otherCertDER
        let otherManager = SigningCertificateManager(backend: otherBackend)
        _ = try otherManager.importPKCS12(data: Data("stub".utf8), password: "test-pass", fileName: "bob.p12", now: now)
        let mismatchReport = SigningPreflightValidator.validate(
            projectKey: "/proj", config: validCfg, detectedBundleID: "com.example.hello",
            certificateStatus: otherManager.inspect(now: now), profiles: [profile], now: now
        )
        XCTAssertFalse(mismatchReport.allRequirementsMet)
        XCTAssertTrue(mismatchReport.errorMessages.contains { $0.contains("证书与描述文件") })
        XCTAssertTrue(mismatchReport.errorMessages.contains { $0.contains("团队") })
    }

    func testLocalRuntimeServiceCompileExportPipelineRedactionIsolationAndStop() async throws {
        let base = try makeTempDir("local-runtime")
        defer { try? FileManager.default.removeItem(at: base) }
        let projA = base.appendingPathComponent("ProjA", isDirectory: true)
        let projB = base.appendingPathComponent("ProjB", isDirectory: true)
        try FileManager.default.createDirectory(at: projA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projB, withIntermediateDirectories: true)
        try "import SwiftUI\n@main struct DemoApp: App { var body: some Scene { WindowGroup { Text(\"Hi\") } } }\n"
            .write(to: projA.appendingPathComponent("DemoApp.swift"), atomically: true, encoding: .utf8)

        let wsA = try Workspace(projA)
        let registry = LocalRunSessionRegistry()
        let service = LocalAppRuntimeService(
            certificateManager: SigningCertificateManager(backend: InMemorySigningBackend()),
            profileStore: ProvisioningProfileStore(directory: base.appendingPathComponent("profiles", isDirectory: true)),
            projectSigningStore: ProjectSigningStore(directory: base.appendingPathComponent("signing", isDirectory: true)),
            runRegistry: registry,
            sdkManager: NativeSDKManager(documentsDirectory: base.appendingPathComponent("docs", isDirectory: true)),
            nativeExecutor: { args, ws in
                let action = args["action"] as? String ?? ""
                if action == "link" {
                    return """
                    exit_code=0 elapsed_ms=120
                    artifact=NativeBuild-1111/App bytes=12345 SHA256=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
                    Authorization: Bearer secret-token-value
                    p12_password=my-secret-pass
                    -----BEGIN PRIVATE KEY-----
                    PRIVATE_KEY_BODY
                    -----END PRIVATE KEY-----
                    path=\(ws.root.path)/DemoApp.swift
                    """
                }
                if action == "package" {
                    return """
                    exit_code=0 elapsed_ms=180
                    artifact=NativeBuild-2222/SaugerDemo.ipa bytes=54321 SHA256=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
                    打包开始 · 源码链接产物 · 未签名
                    """
                }
                return "exit_code=0 elapsed_ms=10\nok"
            }
        )

        // 1. Local native compile succeeds, redacts secrets & paths, never claims signed/launched
        let compiled = try await service.runNativeCompile(workspace: wsA, path: ".", stage: "link", sdk: "iphoneos")
        XCTAssertTrue(compiled.ok)
        XCTAssertTrue(compiled.compiled)
        XCTAssertEqual(compiled.stage, .completed)
        XCTAssertEqual(compiled.artifactPath, "NativeBuild-1111/App")
        XCTAssertFalse(compiled.signed)
        XCTAssertFalse(compiled.signingVerified)
        XCTAssertFalse(compiled.launched)
        XCTAssertFalse(compiled.launchedNativeBinary)
        XCTAssertFalse(compiled.logs.contains("secret-token-value"))
        XCTAssertFalse(compiled.logs.contains("my-secret-pass"))
        XCTAssertFalse(compiled.logs.contains("PRIVATE_KEY_BODY"))
        XCTAssertTrue(compiled.logs.contains("[REDACTED_PRIVATE_KEY]"))
        XCTAssertFalse(compiled.logs.contains(projA.path))

        // 2. Unsigned IPA export succeeds, stays explicitly unsigned and unlaunched
        let exported = try await service.exportUnsignedIPA(workspace: wsA, path: ".", sdk: "iphoneos")
        XCTAssertTrue(exported.ok)
        XCTAssertEqual(exported.mode, .unsignedExport)
        XCTAssertEqual(exported.artifactPath, "NativeBuild-2222/SaugerDemo.ipa")
        XCTAssertFalse(exported.signed)
        XCTAssertFalse(exported.signingVerified)
        XCTAssertFalse(exported.launched)
        XCTAssertFalse(exported.launchedNativeBinary)

        // 3. Pure on-device native pipeline runs preflight + link, then halts honestly at iOS blockers
        let pipeline = try await service.runLocalNativePipeline(workspace: wsA, path: ".", compileStage: "link", sdk: "iphoneos")
        XCTAssertFalse(pipeline.ok)
        XCTAssertTrue(pipeline.compiled)
        XCTAssertEqual(pipeline.stage, .blockedByPlatform)
        XCTAssertEqual(pipeline.blockers.count, 4)
        XCTAssertFalse(pipeline.signed)
        XCTAssertFalse(pipeline.signingVerified)
        XCTAssertFalse(pipeline.installed)
        XCTAssertFalse(pipeline.launched)
        XCTAssertFalse(pipeline.launchedNativeBinary)

        // 4. Incremental log offset reading & strict cross-workspace isolation
        let fullLogs = try registry.logs(runID: pipeline.id, workspaceRoot: projA, offset: 0)
        XCTAssertGreaterThan(fullLogs.totalLength, 0)
        let tailLogs = try registry.logs(runID: pipeline.id, workspaceRoot: projA, offset: fullLogs.nextOffset)
        XCTAssertEqual(tailLogs.slice, "")

        XCTAssertThrowsError(try registry.record(runID: pipeline.id, workspaceRoot: projB))
        XCTAssertThrowsError(try registry.logs(runID: pipeline.id, workspaceRoot: projB))
        XCTAssertThrowsError(try registry.stop(runID: pipeline.id, workspaceRoot: projB))

        // 5. Stop cancels an active in-flight local compile task cleanly
        let slowRegistry = LocalRunSessionRegistry()
        let slowService = LocalAppRuntimeService(
            certificateManager: SigningCertificateManager(backend: InMemorySigningBackend()),
            profileStore: ProvisioningProfileStore(directory: base.appendingPathComponent("profiles2", isDirectory: true)),
            projectSigningStore: ProjectSigningStore(directory: base.appendingPathComponent("signing2", isDirectory: true)),
            runRegistry: slowRegistry,
            sdkManager: NativeSDKManager(documentsDirectory: base.appendingPathComponent("docs2", isDirectory: true)),
            nativeExecutor: { _, _ in
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return "exit_code=0"
            }
        )
        let runningTask = Task {
            try await slowService.runNativeCompile(workspace: wsA, path: ".", stage: "link", sdk: "iphoneos")
        }
        var activeID: String?
        for _ in 0..<40 {
            if let latest = slowRegistry.latestRecord(workspaceRoot: projA), latest.stage.isActive {
                activeID = latest.id
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let runID = try XCTUnwrap(activeID)
        let stopped = try slowRegistry.stop(runID: runID, workspaceRoot: projA)
        XCTAssertEqual(stopped.stage, .stopped)
        XCTAssertFalse(stopped.launched)
        let completedAfterStop = try await runningTask.value
        XCTAssertEqual(completedAfterStop.stage, .stopped)
        XCTAssertFalse(completedAfterStop.ok)
    }

    func testAppRuntimeAgentToolPureOnDeviceActionsIsolationApprovalAndHonesty() async throws {
        // 1. Registered in Tools.specs when shellEnabled, hidden otherwise
        XCTAssertTrue(Tools.specs(customPatch: false, shellEnabled: true).contains { $0["name"] as? String == "app_runtime" })
        XCTAssertFalse(Tools.specs(customPatch: false, shellEnabled: false).contains { $0["name"] as? String == "app_runtime" })

        let base = try makeTempDir("tool")
        defer { try? FileManager.default.removeItem(at: base) }
        let projectDir = base.appendingPathComponent("HelloSwiftUI", isDirectory: true)
        let otherDir = base.appendingPathComponent("OtherProject", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        try """
        import SwiftUI
        @main struct HelloApp: App {
            var body: some Scene { WindowGroup { Text("Hello Agent") } }
        }
        """.write(to: projectDir.appendingPathComponent("HelloApp.swift"), atomically: true, encoding: .utf8)

        let ws = try Workspace(projectDir)
        let otherWS = try Workspace(otherDir)
        let backend = InMemorySigningBackend()
        let certManager = SigningCertificateManager(backend: backend)
        let profileStore = ProvisioningProfileStore(directory: base.appendingPathComponent("profiles", isDirectory: true))
        let signingStore = ProjectSigningStore(directory: base.appendingPathComponent("signing", isDirectory: true))
        let registry = LocalRunSessionRegistry()
        let deps = AppRuntimeTool.Dependencies(
            certificateManager: certManager,
            profileStore: profileStore,
            projectSigningStore: signingStore,
            runRegistry: registry,
            sdkManager: NativeSDKManager(documentsDirectory: base.appendingPathComponent("docs", isDirectory: true)),
            nativeExecutor: { args, _ in
                let action = args["action"] as? String ?? ""
                return "exit_code=0 elapsed_ms=42\nartifact=NativeBuild-DEMO/\(action == "package" ? "SaugerDemo.ipa" : "App") bytes=2048 SHA256=cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
            }
        )

        // 2. capabilities: strictly pure on-device, zero remote/Mac fields, lists entries & blockers
        let capsJSON = try await AppRuntimeTool.run(
            ["action": "capabilities"], workspace: ws, shellEnabled: true, approve: { _, _ in }, deps: deps
        )
        let capsObj = try object(capsJSON)
        XCTAssertEqual(capsObj["runtime_topology"] as? String, "on_device_only")
        XCTAssertEqual(capsObj["remote_backend_used"] as? Bool, false)
        XCTAssertEqual(capsObj["uploads_source_code"] as? Bool, false)
        XCTAssertEqual(capsObj["secrets_exposed"] as? Bool, false)
        let modes = try XCTUnwrap(capsObj["modes"] as? Object)
        let signedExportMode = try XCTUnwrap(modes["signed_export"] as? Object)
        XCTAssertEqual(signedExportMode["key_export_required"] as? Bool, false)
        XCTAssertEqual(signedExportMode["arbitrary_data_signing_allowed"] as? Bool, false)
        XCTAssertEqual(signedExportMode["independent_post_sign_verification"] as? Bool, true)
        let nativeRunMode = try XCTUnwrap(modes["native_run"] as? Object)
        XCTAssertEqual(nativeRunMode["supported_on_device"] as? Bool, false)
        XCTAssertEqual(nativeRunMode["launched_native_binary"] as? Bool, false)
        XCTAssertNil(nativeRunMode["paired_mac"])
        let blockers = try XCTUnwrap(nativeRunMode["blockers"] as? [Object])
        XCTAssertEqual(blockers.count, 4)

        // 3. preview_validate: succeeds for SwiftUI entry and honestly sets launched_native_binary = false
        let previewJSON = try await AppRuntimeTool.run(
            ["action": "preview_validate", "path": "."], workspace: ws, shellEnabled: true, approve: { _, _ in }, deps: deps
        )
        let previewObj = try object(previewJSON)
        XCTAssertEqual(previewObj["ok"] as? Bool, true)
        XCTAssertEqual(previewObj["launched"] as? Bool, false)
        XCTAssertEqual(previewObj["launched_native_binary"] as? Bool, false)
        XCTAssertEqual(previewObj["is_native_app_running"] as? Bool, false)

        // 4. Approval gate blocks mutating actions when user denies
        do {
            _ = try await AppRuntimeTool.run(
                ["action": "native_compile", "path": "."],
                workspace: ws,
                shellEnabled: true,
                approve: { _, _ in throw Failure("用户拒绝") },
                deps: deps
            )
            XCTFail("Expected denied approval to block native_compile")
        } catch {}

        // Disabled LiveProcess must distinguish an explicit request from auto fallback.
        XCTAssertEqual(nativeRunMode["live_process_enabled"] as? Bool, false)
        do {
            _ = try await AppRuntimeTool.run(
                ["action": "native_run", "path": ".", "stage": "live_process"],
                workspace: ws, shellEnabled: true, approve: { _, detail in
                    XCTAssertTrue(detail.contains("stage=live_process"))
                    XCTAssertTrue(detail.contains("直接报错"))
                    XCTAssertTrue(detail.contains("不安装到桌面"))
                }, deps: deps)
            XCTFail("An explicit LiveProcess request must not fall back to linking")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("未启用 SAUGER_LIVE_PROCESS"))
        }
        XCTAssertNil(registry.latestRecord(workspaceRoot: ws.root))

        // 5. native_run defaults to auto and only links when signing is disabled.
        let runJSON = try await AppRuntimeTool.run(
            ["action": "native_run", "path": "."],
            workspace: ws,
            shellEnabled: true,
            approve: { _, detail in
                XCTAssertTrue(detail.contains("stage=auto"))
                XCTAssertTrue(detail.contains("当前工作区源码"))
                XCTAssertTrue(detail.contains("仅链接"))
                XCTAssertTrue(detail.contains("签名打包并验签"))
            },
            deps: deps
        )
        let runObj = try object(runJSON)
        XCTAssertTrue((runObj["logs"] as? String)?.contains("action=link") == true)
        XCTAssertEqual(runObj["installed"] as? Bool, false)
        XCTAssertEqual(runObj["scene_activated"] as? Bool, false)
        XCTAssertNil(runObj["guest_pid"])
        let alternatives = try XCTUnwrap(runObj["available_local_alternatives"] as? [String])
        XCTAssertTrue(alternatives.contains("preview_validate"))
        XCTAssertTrue(Set(alternatives).isSubset(of: AppRuntimeTool.readOnlyActions.union(AppRuntimeTool.mutatingActions)))
        XCTAssertEqual(runObj["ok"] as? Bool, false)
        XCTAssertEqual(runObj["stage"] as? String, "blocked_by_platform")
        XCTAssertEqual(runObj["compiled"] as? Bool, true)
        XCTAssertEqual(runObj["signed"] as? Bool, false)
        XCTAssertEqual(runObj["signing_verified"] as? Bool, false)
        XCTAssertEqual(runObj["launched"] as? Bool, false)
        XCTAssertEqual(runObj["launched_native_binary"] as? Bool, false)
        XCTAssertEqual(runObj["remote_backend_used"] as? Bool, false)
        let runID = try XCTUnwrap(runObj["run_id"] as? String)

        // 6. run_status, run_logs, run_stop work on current workspace and reject cross-workspace access
        let statusJSON = try await AppRuntimeTool.run(
            ["action": "run_status", "run_id": runID], workspace: ws, shellEnabled: true, approve: { _, _ in }, deps: deps
        )
        let statusObj = try object(statusJSON)
        XCTAssertEqual(statusObj["run_id"] as? String, runID)
        XCTAssertEqual(statusObj["stage"] as? String, "blocked_by_platform")

        let logsJSON = try await AppRuntimeTool.run(
            ["action": "run_logs", "run_id": runID, "offset": 0], workspace: ws, shellEnabled: true, approve: { _, _ in }, deps: deps
        )
        let logsObj = try object(logsJSON)
        XCTAssertEqual(logsObj["redacted"] as? Bool, true)
        XCTAssertTrue((logsObj["logs"] as? String ?? "").contains("no_public_offline_ipa_installer"))

        do {
            _ = try await AppRuntimeTool.run(
                ["action": "run_logs", "run_id": runID], workspace: otherWS, shellEnabled: true, approve: { _, _ in }, deps: deps
            )
            XCTFail("Expected cross-workspace denial")
        } catch {}

        let stopJSON = try await AppRuntimeTool.run(
            ["action": "run_stop", "run_id": runID], workspace: ws, shellEnabled: true, approve: { _, _ in }, deps: deps
        )
        let stopObj = try object(stopJSON)
        XCTAssertEqual(stopObj["stage"] as? String, "stopped")
        XCTAssertEqual(stopObj["launched"] as? Bool, false)

        // 7. Isolation checks: readOnly and isolated LocalTools must block app_runtime
        let readOnlyTools = LocalTools(workspace: ws, shell: Shell(root: projectDir, enabled: true), review: { _ in "ok" }, emit: { _ in }, readOnly: true)
        do {
            _ = try await readOnlyTools.run("app_runtime", ["action": "capabilities"])
            XCTFail("Expected readOnly rejection")
        } catch {}

        let isolatedTools = LocalTools(workspace: ws, shell: Shell(root: projectDir, enabled: true), review: { _ in "ok" }, emit: { _ in }, isolated: true)
        do {
            _ = try await isolatedTools.run("app_runtime", ["action": "capabilities"])
            XCTFail("Expected isolated replica rejection")
        } catch {}

        // 8. BotRuntime in .botIsolated must deny app_runtime
        let botStore = BotStore(directory: base.appendingPathComponent("bots", isDirectory: true))
        let bot = BotIdentity(name: "StandaloneBot")
        try botStore.upsert(bot)
        let conn = try Connection("https://demo.invalid/v1/responses", model: "demo", key: "k")
        let botDir = base.appendingPathComponent("bot-space", isDirectory: true)
        try FileManager.default.createDirectory(at: botDir, withIntermediateDirectories: true)
        let isolatedRuntime = try BotRuntime(
            bot: bot,
            agent: Agent(connection: conn),
            root: botDir,
            store: botStore,
            documentsDirectory: base.appendingPathComponent("bot-docs", isDirectory: true),
            workspaceMode: .botIsolated
        )
        XCTAssertFalse(isolatedRuntime.permits("app_runtime"))

        // 9. Sensitive file restrictions preserved in Workspace & ChatAttachment
        XCTAssertThrowsError(try ws.url("team.mobileprovision"))
        XCTAssertThrowsError(try ws.url("signing.p12"))
        XCTAssertThrowsError(try ChatAttachment.checkName("team.mobileprovision"))
        XCTAssertThrowsError(try ChatAttachment.checkName("signing.p12"))
    }
}
