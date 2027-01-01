import XCTest
import Foundation
@testable import SaugerCore

// MARK: - Ephemeral Test Cryptographic & Mach-O Fixtures (Zero Real User Credentials)

private enum TestSigningFixture {
    // MARK: Minimal Synthetic Unsigned arm64 iOS Mach-O Builder (Accepted by NativeMachO + AppleMachOCodeSigner)

    static func makeUnsignedArm64MachO(
        isExecutable: Bool,
        installName: String? = nil,
        extraLoadDylibs: [String] = []
    ) -> Data {
        func appendLE32(_ d: inout Data, _ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func appendLE64(_ d: inout Data, _ v: UInt64) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func fixedString16(_ s: String) -> Data {
            var bytes = Array(s.utf8.prefix(16))
            if bytes.count < 16 { bytes.append(contentsOf: [UInt8](repeating: 0, count: 16 - bytes.count)) }
            return Data(bytes)
        }

        let pageSize: UInt64 = 0x4000
        let textFileSize: UInt64 = pageSize
        let linkeditFileOff: UInt64 = pageSize
        let linkeditFileSize: UInt64 = 0x200

        var loadCmds = Data()
        var ncmds: UInt32 = 0

        if isExecutable {
            // LC_SEGMENT_64 __PAGEZERO
            var pz = Data()
            appendLE32(&pz, 0x19); appendLE32(&pz, 72)
            pz.append(fixedString16("__PAGEZERO"))
            appendLE64(&pz, 0); appendLE64(&pz, 0x100000000)
            appendLE64(&pz, 0); appendLE64(&pz, 0)
            appendLE32(&pz, 0); appendLE32(&pz, 0); appendLE32(&pz, 0); appendLE32(&pz, 0)
            loadCmds.append(pz)
            ncmds += 1
        }

        // LC_SEGMENT_64 __TEXT with 1 section (__text at offset 0x3F00, leaving generous header pad for LC_CODE_SIGNATURE)
        do {
            var seg = Data()
            let cmdsize: UInt32 = 72 + 80
            appendLE32(&seg, 0x19); appendLE32(&seg, cmdsize)
            seg.append(fixedString16("__TEXT"))
            let vmaddr: UInt64 = isExecutable ? 0x100000000 : 0
            appendLE64(&seg, vmaddr); appendLE64(&seg, textFileSize)
            appendLE64(&seg, 0); appendLE64(&seg, textFileSize)
            appendLE32(&seg, 5); appendLE32(&seg, 5) // r-x
            appendLE32(&seg, 1); appendLE32(&seg, 0)
            // section_64 __text
            seg.append(fixedString16("__text"))
            seg.append(fixedString16("__TEXT"))
            appendLE64(&seg, vmaddr + 0x3F00); appendLE64(&seg, 0x40)
            appendLE32(&seg, 0x3F00); appendLE32(&seg, 2)
            appendLE32(&seg, 0); appendLE32(&seg, 0)
            appendLE32(&seg, 0x80000400); appendLE32(&seg, 0); appendLE32(&seg, 0); appendLE32(&seg, 0)
            loadCmds.append(seg)
            ncmds += 1
        }

        // LC_SEGMENT_64 __LINKEDIT
        do {
            var le = Data()
            appendLE32(&le, 0x19); appendLE32(&le, 72)
            le.append(fixedString16("__LINKEDIT"))
            let vmaddr: UInt64 = (isExecutable ? 0x100000000 : 0) + textFileSize
            appendLE64(&le, vmaddr); appendLE64(&le, pageSize)
            appendLE64(&le, linkeditFileOff); appendLE64(&le, linkeditFileSize)
            appendLE32(&le, 1); appendLE32(&le, 1) // r--
            appendLE32(&le, 0); appendLE32(&le, 0)
            loadCmds.append(le)
            ncmds += 1
        }

        // LC_BUILD_VERSION (iOS platform=2, minos=17.0.0, sdk=26.5.0)
        do {
            var bv = Data()
            appendLE32(&bv, 0x32); appendLE32(&bv, 24)
            appendLE32(&bv, 2) // PLATFORM_IOS
            appendLE32(&bv, 17 << 16) // 17.0.0
            appendLE32(&bv, (26 << 16) | (5 << 8)) // 26.5.0
            appendLE32(&bv, 0)
            loadCmds.append(bv)
            ncmds += 1
        }

        if isExecutable {
            // LC_MAIN (0x80000028) pointing into __text (0x3F00)
            var lcMain = Data()
            appendLE32(&lcMain, 0x80000028); appendLE32(&lcMain, 24)
            appendLE64(&lcMain, 0x3F00); appendLE64(&lcMain, 0)
            loadCmds.append(lcMain)
            ncmds += 1

            // LC_RPATH (0x8000001C) -> @executable_path/Frameworks
            let rpathBytes = Array("@executable_path/Frameworks".utf8) + [0]
            let rpathRaw = 12 + rpathBytes.count
            let rpathAligned = ((rpathRaw + 7) / 8) * 8
            var rp = Data()
            appendLE32(&rp, 0x8000001C); appendLE32(&rp, UInt32(rpathAligned))
            appendLE32(&rp, 12)
            rp.append(contentsOf: rpathBytes)
            if rpathAligned > rpathRaw { rp.append(contentsOf: [UInt8](repeating: 0, count: rpathAligned - rpathRaw)) }
            loadCmds.append(rp)
            ncmds += 1
        } else if let installName {
            // LC_ID_DYLIB (0x0D)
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

        // Optional LC_LOAD_DYLIB commands
        for dylibPath in extraLoadDylibs {
            var ld = Data()
            let pathBytes = Array(dylibPath.utf8) + [0]
            let rawSize = 24 + pathBytes.count
            let aligned = ((rawSize + 7) / 8) * 8
            appendLE32(&ld, 0x0C); appendLE32(&ld, UInt32(aligned))
            appendLE32(&ld, 24); appendLE32(&ld, 2); appendLE32(&ld, 0x10000); appendLE32(&ld, 0x10000)
            ld.append(contentsOf: pathBytes)
            if aligned > rawSize { ld.append(contentsOf: [UInt8](repeating: 0, count: aligned - rawSize)) }
            loadCmds.append(ld)
            ncmds += 1
        }

        var binary = Data()
        appendLE32(&binary, 0xFEEDFACF) // MH_MAGIC_64
        appendLE32(&binary, 0x0100000C) // CPU_TYPE_ARM64
        appendLE32(&binary, 0)          // CPU_SUBTYPE_ARM64_ALL
        appendLE32(&binary, isExecutable ? 2 : 6) // MH_EXECUTE or MH_DYLIB
        appendLE32(&binary, ncmds)
        appendLE32(&binary, UInt32(loadCmds.count))
        appendLE32(&binary, 0x00200085) // MH_NOUNDEFS | MH_DYLDLINK | MH_TWOLEVEL | MH_PIE
        appendLE32(&binary, 0)
        binary.append(loadCmds)

        let totalSize = Int(linkeditFileOff + linkeditFileSize)
        if binary.count < totalSize {
            binary.append(contentsOf: [UInt8](repeating: 0, count: totalSize - binary.count))
        }
        // Write recognizable arm64 RET instructions into __text at 0x3F00
        let retBytes: [UInt8] = [0xC0, 0x03, 0x5F, 0xD6] // ARM64 RET
        for i in 0..<8 {
            binary.replaceSubrange((0x3F00 + i * 4)..<(0x3F00 + (i + 1) * 4), with: retBytes)
        }
        return binary
    }

    // MARK: Ephemeral X.509 Certificate & Signed CMS .mobileprovision Builders

    static func makeCertificateDER(
        cn: String,
        issuerCN: String = "Apple Worldwide Developer Relations Test CA",
        org: String = "Ephemeral Test Org",
        ou: String = "TEAMTEST01",
        serial: [UInt8] = [0x11, 0x22, 0x33, 0x44],
        keyTag: String = "key-rsa-1",
        isEC: Bool = false,
        notBefore: Date,
        notAfter: Date
    ) -> Data {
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
        let serialTLV = AppleDER.tlv(0x02, serial)
        let sigAlg = AppleDER.sequence(oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B]) + AppleDER.null())
        let issuer = name(cn: issuerCN, org: "Apple Inc.", ou: nil)
        let validity = AppleDER.sequence(genTime(notBefore) + genTime(notAfter))
        let subject = name(cn: cn, org: org, ou: ou)
        let pubAlg = isEC
            ? AppleDER.sequence(oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]) + oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]))
            : AppleDER.sequence(oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]) + AppleDER.null())
        let pubBits = AppleDER.tlv(0x03, [0x00] + Array(keyTag.utf8))
        let spki = AppleDER.sequence(pubAlg + pubBits)

        var exts = [UInt8]()
        exts += AppleDER.sequence(oid([0x55, 0x1D, 0x0F]) + AppleDER.octetString(AppleDER.tlv(0x03, [0x07, 0x80])))
        exts += AppleDER.sequence(oid([0x55, 0x1D, 0x25]) + AppleDER.octetString(AppleDER.sequence(oid([0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x03]))))
        let tbs = AppleDER.sequence(version + serialTLV + sigAlg + issuer + validity + subject + spki + AppleDER.tlv(0xA3, AppleDER.sequence(exts)))
        return Data(AppleDER.sequence(tbs + sigAlg + AppleDER.tlv(0x03, [0x00, 0xAB, 0xCD])))
    }

    /// Builds a cryptographically signed CMS `.mobileprovision` using the test signer function
    /// so `AppleProvisioningProfileCMSVerifier` verifies real CMS structure + messageDigest + signature.
    static func makeSignedMobileProvision(
        uuid: String,
        name: String,
        teamID: String,
        appID: String,
        devCertDERs: [Data],
        profileSignerCertDER: Data,
        devices: [String],
        getTaskAllow: Bool = true,
        extraEntitlements: [String: Any] = [:],
        creationDate: Date,
        expirationDate: Date,
        indefiniteChunked: Bool = false,
        signMessage: (Data, Data) -> Data // (signerCertDER, message) -> signature
    ) throws -> Data {
        var entitlements: [String: Any] = [
            "application-identifier": appID,
            "com.apple.developer.team-identifier": teamID,
            "get-task-allow": getTaskAllow
        ]
        for (k, v) in extraEntitlements { entitlements[k] = v }

        let plistDict: [String: Any] = [
            "UUID": uuid,
            "Name": name,
            "AppIDName": name + " AppID",
            "TeamIdentifier": [teamID],
            "TeamName": "Ephemeral Test Team",
            "ApplicationIdentifierPrefix": [teamID],
            "CreationDate": creationDate,
            "ExpirationDate": expirationDate,
            "DeveloperCertificates": devCertDERs,
            "ProvisionedDevices": devices,
            "Entitlements": entitlements
        ]
        let xmlData = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
        let xmlBytes = Array(xmlData)

        let oidSignedData: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02]
        let oidData: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x01]
        let oidSHA256: [UInt8] = [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01]
        let oidContentType: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x03]
        let oidMessageDigest: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x04]

        let digest = AppleCodeSigningDigest.sha256(xmlData)
        let attrCT = AppleDER.sequence(AppleDER.oid(oidContentType) + AppleDER.set(AppleDER.oid(oidData)))
        let attrMD = AppleDER.sequence(AppleDER.oid(oidMessageDigest) + AppleDER.set(AppleDER.octetString(Array(digest))))
        let sortedAttrs = [attrCT, attrMD].sorted { $0.lexicographicallyPrecedes($1) }
        let attrsConcat = sortedAttrs.flatMap { $0 }
        let signedAttrsSet = Data(AppleDER.set(attrsConcat))
        let signature = signMessage(profileSignerCertDER, signedAttrsSet)

        let signerSummary = try X509CertificateInspector.parse(profileSignerCertDER)
        let sha256AlgID = AppleDER.sequence(AppleDER.oid(oidSHA256) + AppleDER.null())
        let sigAlgID = AppleDER.sequence(AppleDER.oid(CodeSigningKeyAlgorithm.rsaSHA256.signatureAlgorithmOID) + AppleDER.null())
        let sid = AppleDER.sequence(Array(signerSummary.rawIssuerDER) + Array(signerSummary.rawSerialIntegerDER))
        let signerInfo = AppleDER.sequence(
            AppleDER.integer(1)
                + sid
                + sha256AlgID
                + AppleDER.tlv(0xA0, attrsConcat)
                + sigAlgID
                + AppleDER.octetString(Array(signature))
        )

        let encapContent: [UInt8]
        if indefiniteChunked {
            let mid = xmlBytes.count / 2
            let c1 = AppleDER.octetString(Array(xmlBytes[..<mid]))
            let c2 = AppleDER.octetString(Array(xmlBytes[mid...]))
            let constructed: [UInt8] = [0x24, 0x80] + c1 + c2 + [0x00, 0x00]
            let explicitContent: [UInt8] = [0xA0, 0x80] + constructed + [0x00, 0x00]
            encapContent = [0x30, 0x80] + AppleDER.oid(oidData) + explicitContent + [0x00, 0x00]
        } else {
            encapContent = AppleDER.sequence(AppleDER.oid(oidData) + AppleDER.tlv(0xA0, AppleDER.octetString(xmlBytes)))
        }

        let signedData = AppleDER.sequence(
            AppleDER.integer(1)
                + AppleDER.set(sha256AlgID)
                + encapContent
                + AppleDER.tlv(0xA0, Array(profileSignerCertDER))
                + AppleDER.set(signerInfo)
        )
        return Data(AppleDER.sequence(AppleDER.oid(oidSignedData) + AppleDER.tlv(0xA0, signedData)))
    }

    static func rewriteIPA(
        source: URL,
        destination: URL,
        mutate: (inout [String: NativeZipEntry]) throws -> Void
    ) throws {
        var entries = try NativeZipReader.readStoredEntries(from: source)
        try mutate(&entries)
        var zip = try NativeZip(destination)
        for path in entries.keys.sorted() {
            guard let entry = entries[path] else { continue }
            try zip.add(path, entry.data, executable: (entry.unixMode & 0o111) != 0)
        }
        _ = try zip.finish()
    }
}

private final class EphemeralHandle: SigningIdentityHandle, @unchecked Sendable {}

/// Deterministic, key-bound ephemeral test backend (ZERO real credentials, ZERO key export).
/// Binds every signature cryptographically via SHA-256(secretSalt || certSPKI || algorithm || message)
/// and enforces `AppleCMSAttributeGuard` identically to `AppleSecuritySigningBackend`.
private final class EphemeralCryptoSigningBackend: SigningIdentityBackend, @unchecked Sendable {
    let certDER: Data
    let chainDER: [Data]
    let algorithm: CodeSigningKeyAlgorithm
    let secretSalt: Data
    var stored: (record: SigningCertificateRecord, persistentRef: Data)?
    var simulatedTrust: (evaluated: Bool, trusted: Bool, detail: String) = (
        false, false, "测试夹具隔离环境（未连接真实设备根信任库）"
    )
    var forceSignatureCorruption = false
    var signCallCount = 0

    init(
        certDER: Data,
        chainDER: [Data] = [],
        algorithm: CodeSigningKeyAlgorithm = .rsaSHA256,
        secretSalt: Data = Data("ephemeral-test-key-salt-only".utf8)
    ) {
        self.certDER = certDER
        self.chainDER = chainDER.isEmpty ? [certDER] : chainDER
        self.algorithm = algorithm
        self.secretSalt = secretSalt
    }

    func computeSignature(certificateDER: Data, message: Data, algRaw: String) -> Data {
        let spki = (try? X509CertificateInspector.parse(certificateDER).subjectPublicKeyInfoDER) ?? certificateDER
        var payload = Data()
        payload.append(secretSalt)
        payload.append(Data(algRaw.utf8))
        payload.append(spki)
        payload.append(message)
        // 64-byte deterministic signature tag bound to exact certificate SPKI + algorithm + message
        let h1 = AppleCodeSigningDigest.sha256(payload)
        let h2 = AppleCodeSigningDigest.sha256(h1 + payload)
        return h1 + h2
    }

    func parsePKCS12(data: Data, password: String) throws -> ParsedPKCS12Identity {
        guard password == "ephemeral-pass" else { throw Failure("P12 密码错误") }
        return ParsedPKCS12Identity(
            certificateDER: certDER,
            subjectSummaryFallback: nil,
            hasPrivateKey: true,
            keyAlgorithm: algorithm == .ecdsaSHA256 ? "EC" : "RSA",
            keySizeBits: algorithm == .ecdsaSHA256 ? 256 : 2048,
            handle: EphemeralHandle()
        )
    }

    func persistIdentity(_ parsed: ParsedPKCS12Identity, record: SigningCertificateRecord) throws -> Data {
        Data(("ephemeral-ref-" + record.sha256Fingerprint).utf8)
    }

    func verifyStoredIdentity(persistentRef: Data, expectedFingerprint: String) throws -> Bool {
        persistentRef == Data(("ephemeral-ref-" + expectedFingerprint).utf8)
    }

    func deleteStoredIdentity(persistentRef: Data) throws {}
    func loadStoredMetadata() throws -> (record: SigningCertificateRecord, persistentRef: Data)? { stored }
    func saveStoredMetadata(record: SigningCertificateRecord, persistentRef: Data) throws { stored = (record, persistentRef) }
    func clearStoredMetadata() throws { stored = nil }

    func loadSigningContext(persistentRef: Data, record: SigningCertificateRecord) throws -> KeychainSigningContext {
        KeychainSigningContext(
            record: record,
            certificateDER: certDER,
            certificateChainDER: chainDER,
            algorithm: algorithm
        )
    }

    func signCodeDirectoryCMSAttributes(
        persistentRef: Data,
        expectedFingerprint: String,
        derSignedAttrsSet: Data,
        algorithm: CodeSigningKeyAlgorithm
    ) throws -> Data {
        try AppleCMSAttributeGuard.validate(derSignedAttrsSet)
        signCallCount += 1
        var sig = computeSignature(certificateDER: certDER, message: derSignedAttrsSet, algRaw: algorithm.rawValue)
        if forceSignatureCorruption { sig[0] ^= 0xFF }
        return sig
    }

    func verifyCodeDirectoryCMSSignature(
        certificateDER: Data,
        derSignedAttrsSet: Data,
        signature: Data,
        algorithm: CodeSigningKeyAlgorithm
    ) throws -> Bool {
        signature == computeSignature(certificateDER: certificateDER, message: derSignedAttrsSet, algRaw: algorithm.rawValue)
    }

    func verifyCMSSignature(
        certificateDER: Data,
        message: Data,
        signature: Data,
        algorithm: CMSVerificationAlgorithm
    ) throws -> Bool {
        signature == computeSignature(certificateDER: certificateDER, message: message, algRaw: algorithm.rawValue)
    }

    func evaluateCertificateChainTrust(certificatesDER: [Data], now: Date) -> (evaluated: Bool, trusted: Bool, detail: String) {
        simulatedTrust
    }
}

// MARK: - Comprehensive On-Device Code Signing & Independent Verification Tests

final class AppleCodeSigningTests: XCTestCase {
    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sauger-codesign-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func stageUnsignedApp(
        in ws: Workspace,
        appFolder: String = "Demo.app",
        executable: String = "Demo",
        bundleID: String = "com.example.demo"
    ) throws {
        let appURL = try ws.url(appFolder)
        let fwURL = appURL.appendingPathComponent("Frameworks/Kit.framework", isDirectory: true)
        let resURL = appURL.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: fwURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resURL, withIntermediateDirectories: true)

        let mainMachO = TestSigningFixture.makeUnsignedArm64MachO(
            isExecutable: true,
            extraLoadDylibs: ["@rpath/Kit.framework/Kit", "@rpath/libhelper.dylib"]
        )
        try mainMachO.write(to: appURL.appendingPathComponent(executable))
        let appInfo: [String: Any] = [
            "CFBundleExecutable": executable,
            "CFBundleIdentifier": bundleID,
            "CFBundleName": executable,
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "CFBundlePackageType": "APPL"
        ]
        try PropertyListSerialization.data(fromPropertyList: appInfo, format: .xml, options: 0)
            .write(to: appURL.appendingPathComponent("Info.plist"))

        // Nested framework (Kit.framework) + framework resource
        let fwMachO = TestSigningFixture.makeUnsignedArm64MachO(
            isExecutable: false,
            installName: "@rpath/Kit.framework/Kit"
        )
        try fwMachO.write(to: fwURL.appendingPathComponent("Kit"))
        let fwInfo: [String: Any] = [
            "CFBundleExecutable": "Kit",
            "CFBundleIdentifier": bundleID + ".kit",
            "CFBundlePackageType": "FMWK",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1"
        ]
        try PropertyListSerialization.data(fromPropertyList: fwInfo, format: .xml, options: 0)
            .write(to: fwURL.appendingPathComponent("Info.plist"))
        try Data("\"kit\" = \"framework-asset\";\n".utf8).write(to: fwURL.appendingPathComponent("kit.strings"))

        // Standalone nested dylib (libhelper.dylib)
        let dylibMachO = TestSigningFixture.makeUnsignedArm64MachO(
            isExecutable: false,
            installName: "@rpath/libhelper.dylib"
        )
        try dylibMachO.write(to: appURL.appendingPathComponent("Frameworks/libhelper.dylib"))

        // App resource file (allowed asset extension in NativePackage)
        try Data("\"greeting\" = \"hello sauger\";\n".utf8).write(to: resURL.appendingPathComponent("Localizable.strings"))
    }

    func testDigestsRestrictedEntitlementsAndDERCodecRoundTrip() throws {
        // 1. Standard RFC 3174 SHA-1 & SHA-256 test vectors
        XCTAssertEqual(
            AppleCodeSigningDigest.sha1(Data("abc".utf8)).map { String(format: "%02x", $0) }.joined(),
            "a9993e364706816aba3e25717850c26c9cd0d89d"
        )
        XCTAssertEqual(
            AppleCodeSigningDigest.sha1(Data()).map { String(format: "%02x", $0) }.joined(),
            "da39a3ee5e6b4b0d3255bfef95601890afd80709"
        )
        XCTAssertEqual(
            AppleCodeSigningDigest.sha256Hex(Data("abc".utf8)),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )

        // 2. DER Entitlements (0xFADE7172) canonical encode/decode round-trip
        let sample: [String: Any] = [
            "application-identifier": "TEAMTEST01.com.example.demo",
            "com.apple.developer.team-identifier": "TEAMTEST01",
            "get-task-allow": true,
            "keychain-access-groups": ["TEAMTEST01.com.example.demo"],
            "com.apple.security.application-groups": ["group.com.example.shared"]
        ]
        let der = try AppleEntitlementsCodec.encodeDER(sample)
        XCTAssertEqual(der.first, 0x70) // APPLICATION CONSTRUCTED [16]
        let decoded = try AppleEntitlementsCodec.decodeDER(der)
        XCTAssertTrue(AppleEntitlementsCodec.areEqual(sample, decoded))

        // 3. Restricted entitlements derivation strictly honors profile grants and rejects private/escalation keys
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let devCert = TestSigningFixture.makeCertificateDER(
            cn: "Apple Development: Test Dev (TEAMTEST01)",
            notBefore: now.addingTimeInterval(-3600),
            notAfter: now.addingTimeInterval(86_400 * 180)
        )
        let profSigner = TestSigningFixture.makeCertificateDER(
            cn: "Apple iPhone OS Provisioning Profile Signing",
            serial: [0x99, 0x01],
            keyTag: "prof-signer",
            notBefore: now.addingTimeInterval(-3600),
            notAfter: now.addingTimeInterval(86_400 * 365)
        )
        let profileData = try TestSigningFixture.makeSignedMobileProvision(
            uuid: "ENT-PROF-1",
            name: "Dev Wildcard",
            teamID: "TEAMTEST01",
            appID: "TEAMTEST01.com.example.*",
            devCertDERs: [devCert],
            profileSignerCertDER: profSigner,
            devices: ["UDID-001"],
            getTaskAllow: true,
            extraEntitlements: [
                "keychain-access-groups": ["TEAMTEST01.*"],
                "com.apple.security.application-groups": ["group.com.example.shared"],
                "com.apple.private.security.no-sandbox": true
            ],
            creationDate: now.addingTimeInterval(-3600),
            expirationDate: now.addingTimeInterval(86_400 * 90),
            signMessage: { _, _ in Data([0x01, 0x02]) }
        )
        let profile = try ProvisioningProfileParser.parse(profileData, fileName: "dev.mobileprovision", importedAt: now)

        let derived = try AppleEntitlementsCodec.deriveRestrictedEntitlements(
            profile: profile,
            rawProfileData: profileData,
            effectiveBundleID: "com.example.demo",
            requestedEntitlements: ["keychain-access-groups", "com.apple.security.application-groups"]
        )
        XCTAssertEqual(derived["application-identifier"] as? String, "TEAMTEST01.com.example.demo")
        XCTAssertEqual(derived["keychain-access-groups"] as? [String], ["TEAMTEST01.com.example.demo"])
        XCTAssertEqual(derived["get-task-allow"] as? Bool, true)
        XCTAssertNil(derived["com.apple.private.security.no-sandbox"])

        // Reject forbidden private / privileged entitlements even if requested
        for forbidden in ["com.apple.private.security.no-sandbox", "task_for_pid-allow", "dynamic-codesigning", "platform-application"] {
            XCTAssertThrowsError(try AppleEntitlementsCodec.deriveRestrictedEntitlements(
                profile: profile,
                rawProfileData: profileData,
                effectiveBundleID: "com.example.demo",
                requestedEntitlements: [forbidden]
            ))
        }
        // Reject ungranted entitlement
        XCTAssertThrowsError(try AppleEntitlementsCodec.deriveRestrictedEntitlements(
            profile: profile,
            rawProfileData: profileData,
            effectiveBundleID: "com.example.demo",
            requestedEntitlements: ["com.apple.developer.in-app-payments"]
        ))
    }

    func testCMSAttributeGuardRejectsArbitraryDataSigning() throws {
        // 1. Plain text / arbitrary bytes MUST be rejected
        XCTAssertThrowsError(try AppleCMSAttributeGuard.validate(Data("sign this arbitrary user message please!!".utf8)))
        // 2. Arbitrary DER SEQUENCE (not SET 0x31) MUST be rejected
        XCTAssertThrowsError(try AppleCMSAttributeGuard.validate(Data(AppleDER.sequence(Array(repeating: 0x41, count: 80)))))
        // 3. DER SET missing Apple CDHashes OIDs MUST be rejected
        let oidCT: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x03]
        let oidMD: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x04]
        let oidData: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x01]
        let a1 = AppleDER.sequence(AppleDER.oid(oidCT) + AppleDER.set(AppleDER.oid(oidData)))
        let a2 = AppleDER.sequence(AppleDER.oid(oidMD) + AppleDER.set(AppleDER.octetString([UInt8](repeating: 0x11, count: 32))))
        XCTAssertThrowsError(try AppleCMSAttributeGuard.validate(Data(AppleDER.set(a1 + a2))))

        // 4. Valid 4-OID Apple CodeDirectory CMS attribute set passes, and trailing garbage is rejected
        let oidCD1: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x63, 0x64, 0x09, 0x01]
        let oidCD2: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x63, 0x64, 0x09, 0x02]
        let a3 = AppleDER.sequence(AppleDER.oid(oidCD1) + AppleDER.set(AppleDER.octetString([UInt8](repeating: 0x22, count: 20))))
        let a4 = AppleDER.sequence(AppleDER.oid(oidCD2) + AppleDER.set(AppleDER.octetString([UInt8](repeating: 0x33, count: 32))))
        let validSet = Data(AppleDER.set(a1 + a2 + a3 + a4))
        XCTAssertNoThrow(try AppleCMSAttributeGuard.validate(validSet))
        XCTAssertThrowsError(try AppleCMSAttributeGuard.validate(validSet + Data([0x00])))
    }

    func testEndToEndSignedVsUnsignedExportVerificationTamperDetectionAndFailClosed() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for alg in [CodeSigningKeyAlgorithm.rsaSHA256, CodeSigningKeyAlgorithm.ecdsaSHA256] {
            let base = try makeTempDir("e2e-\(alg.rawValue)")
            let projDir = base.appendingPathComponent("Project", isDirectory: true)
            try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)
            let ws = try Workspace(projDir)
            try stageUnsignedApp(in: ws)

            let devCert = TestSigningFixture.makeCertificateDER(
                cn: "Apple Development: Ephemeral Dev (TEAMTEST01)",
                ou: "TEAMTEST01",
                serial: alg == .ecdsaSHA256 ? [0x22, 0x01] : [0x11, 0x01],
                keyTag: "dev-key-\(alg.rawValue)",
                isEC: alg == .ecdsaSHA256,
                notBefore: now.addingTimeInterval(-3600),
                notAfter: now.addingTimeInterval(86_400 * 180)
            )
            let profSignerCert = TestSigningFixture.makeCertificateDER(
                cn: "Apple iPhone OS Provisioning Profile Signing",
                serial: [0x99, 0x02],
                keyTag: "apple-prof-signer",
                isEC: false,
                notBefore: now.addingTimeInterval(-3600),
                notAfter: now.addingTimeInterval(86_400 * 365)
            )

            let backend = EphemeralCryptoSigningBackend(certDER: devCert, algorithm: alg)
            let certManager = SigningCertificateManager(backend: backend)
            _ = try certManager.importPKCS12(data: Data("p12".utf8), password: "ephemeral-pass", fileName: "dev.p12", now: now)

            let profileData = try TestSigningFixture.makeSignedMobileProvision(
                uuid: "PROF-\(alg.rawValue)",
                name: "Demo Development",
                teamID: "TEAMTEST01",
                appID: "TEAMTEST01.com.example.*",
                devCertDERs: [devCert],
                profileSignerCertDER: profSignerCert,
                devices: ["UDID-TEST-01"],
                getTaskAllow: true,
                extraEntitlements: ["keychain-access-groups": ["TEAMTEST01.*"]],
                creationDate: now.addingTimeInterval(-3600),
                expirationDate: now.addingTimeInterval(86_400 * 90),
                indefiniteChunked: alg == .ecdsaSHA256,
                signMessage: { signerCert, msg in
                    backend.computeSignature(certificateDER: signerCert, message: msg, algRaw: CMSVerificationAlgorithm.rsaSHA256.rawValue)
                }
            )
            let profileStore = ProvisioningProfileStore(directory: base.appendingPathComponent("profiles", isDirectory: true))
            let importedProfile = try profileStore.importProfile(data: profileData, fileName: "demo.mobileprovision", now: now)

            let signingStore = ProjectSigningStore(directory: base.appendingPathComponent("signing", isDirectory: true))
            let projectKey = ws.root.standardizedFileURL.resolvingSymlinksInPath().path
            let deps = NativeBuild.SigningDependencies(
                certificateManager: certManager,
                profileStore: profileStore,
                projectSigningStore: signingStore
            )

            // 1. Default opt-out: `signing=unsigned` and `signing=auto` both produce clean unsigned IPA
            let unsignedOut = try await NativeBuild.run(
                ["action": "package", "path": "Demo.app", "signing": "unsigned"],
                workspace: ws,
                signingDeps: deps,
                now: now
            )
            XCTAssertTrue(unsignedOut.hasPrefix("exit_code=0"), unsignedOut)
            XCTAssertTrue(unsignedOut.contains("signed=false"))
            let unsignedArtifact = try XCTUnwrap(extractArtifactRelPath(unsignedOut))
            let unsignedEntries = try NativeZipReader.readStoredEntries(from: ws.url(unsignedArtifact))
            XCTAssertNil(unsignedEntries["Payload/Demo.app/embedded.mobileprovision"])
            XCTAssertNil(unsignedEntries["Payload/Demo.app/_CodeSignature/CodeResources"])
            let unsignedMainLayout = try AppleMachOCodeSigner.inspectLayout(try XCTUnwrap(unsignedEntries["Payload/Demo.app/Demo"]?.data))
            XCTAssertNil(unsignedMainLayout.existingCodeSigOffset)

            // Fail-closed: requesting `signing=signed` while autoSignEnabled=false MUST fail without creating artifact
            let beforeFailDirs = try ws.list(".").filter { $0.hasPrefix("NativeBuild-") }
            let optOutSignedFail = try await NativeBuild.run(
                ["action": "package", "path": "Demo.app", "signing": "signed"],
                workspace: ws,
                signingDeps: deps,
                now: now
            )
            XCTAssertTrue(optOutSignedFail.hasPrefix("exit_code=1"), optOutSignedFail)
            XCTAssertFalse(optOutSignedFail.contains("artifact="))
            XCTAssertEqual(try ws.list(".").filter { $0.hasPrefix("NativeBuild-") }.count, beforeFailDirs.count)

            // 2. Enable per-project auto-signing -> `signing=auto` produces signed & verified IPA
            let cfg = ProjectSigningConfig(
                projectKey: projectKey,
                autoSignEnabled: true,
                selectedProfileID: importedProfile.id,
                bundleIdentifierOverride: "com.example.demo",
                targetDeviceUDID: "UDID-TEST-01",
                requestedEntitlements: ["keychain-access-groups"]
            )
            try signingStore.save(cfg)

            let signedOut = try await NativeBuild.run(
                ["action": "package", "path": "Demo.app", "signing": "auto"],
                workspace: ws,
                signingDeps: deps,
                now: now
            )
            XCTAssertTrue(signedOut.hasPrefix("exit_code=0"), signedOut)
            XCTAssertTrue(signedOut.contains("signed=true signing_verified=true"), signedOut)
            XCTAssertTrue(signedOut.contains("frameworks_signed=2"), signedOut)
            XCTAssertTrue(signedOut.contains("key_alg=\(alg.rawValue)"), signedOut)
            XCTAssertGreaterThanOrEqual(backend.signCallCount, 3) // main + Kit.framework + libhelper.dylib

            let signedArtifact = try XCTUnwrap(extractArtifactRelPath(signedOut))
            let signedURL = try ws.url(signedArtifact)
            let signedEntries = try NativeZipReader.readStoredEntries(from: signedURL)
            // Exercise both actual NativeBuild packaging paths using only this ephemeral test backend.
            let countBeforeImport = backend.signCallCount
            let library = IPAContainerStore(base: base.appendingPathComponent("Library"))
            let products = try await library.products(in: ws)
            for path in [unsignedArtifact, signedArtifact] {
                let product = try XCTUnwrap(products.first { $0.id == path })
                let item = try await library.add(product, in: ws)
                XCTAssertEqual(item.hasSignatureCommand, path == signedArtifact)
                let exported = try await library.export(item, in: ws)
                XCTAssertEqual(try Data(contentsOf: exported.url), try Data(contentsOf: ws.url(path)))
            }
            XCTAssertEqual(backend.signCallCount, countBeforeImport)
            XCTAssertNotNil(signedEntries["Payload/Demo.app/embedded.mobileprovision"])
            XCTAssertNotNil(signedEntries["Payload/Demo.app/_CodeSignature/CodeResources"])
            XCTAssertNotNil(signedEntries["Payload/Demo.app/Frameworks/Kit.framework/_CodeSignature/CodeResources"])

            // Verify concrete signed-vs-unsigned Mach-O diff
            let signedMainData = try XCTUnwrap(signedEntries["Payload/Demo.app/Demo"]?.data)
            let unsignedMainData = try XCTUnwrap(unsignedEntries["Payload/Demo.app/Demo"]?.data)
            XCTAssertGreaterThan(signedMainData.count, unsignedMainData.count)
            let signedMainLayout = try AppleMachOCodeSigner.inspectLayout(signedMainData)
            XCTAssertNotNil(signedMainLayout.existingCodeSigOffset)
            XCTAssertEqual(signedMainLayout.ncmds, unsignedMainLayout.ncmds + 1)

            // 3. Independent cryptographic verification passes cleanly
            let verifyReport = AppleCodeSignatureVerifier.verifySignedIPA(
                at: signedURL,
                expectedBundleID: "com.example.demo",
                expectedTeamID: "TEAMTEST01",
                context: .from(certManager),
                now: now
            )
            XCTAssertTrue(verifyReport.verified, "Verify failed: \(verifyReport.error ?? "nil")")
            XCTAssertEqual(verifyReport.keyAlgorithm, alg.rawValue)
            XCTAssertEqual(verifyReport.frameworksVerified, ["Kit.framework", "libhelper.dylib"])
            XCTAssertEqual(verifyReport.cdHashSHA256.count, 64)
            XCTAssertTrue(verifyReport.entitlementKeys.contains("keychain-access-groups"))

            // The install list pins the actual signed export, independently
            // of both library copies created above.
            let registry = LocalRunSessionRegistry()
            let run = registry.create(action: "export_signed_ipa", mode: .signedExport, stage: .completed,
                workspaceRoot: ws.root, projectName: "Demo", targetPath: ".", bundleID: verifyReport.bundleID)
            let digest = NativeZip.digest(try Data(contentsOf: signedURL))
            let signed = try XCTUnwrap(registry.update(runID: run.id, workspaceRoot: ws.root) {
                $0.ok = true
                $0.signed = true
                $0.signingVerified = verifyReport.verified
                $0.cdHashSHA256 = verifyReport.cdHashSHA256
                $0.artifactPath = signedArtifact
                $0.artifactSHA256 = digest
            })
            let target = try await library.inspectInstall(name: "Demo", run: signed, in: ws)
            XCTAssertEqual(target.cdHash, verifyReport.cdHashSHA256)
            XCTAssertEqual(target.sha256, digest)
            XCTAssertEqual(target.version, "1.0")
            XCTAssertEqual(target.build, "1")
            XCTAssertEqual(try target.record(in: ws, registry: registry), signed)

            // 4. Tamper Detection Suite: EVERY 1-byte tamper MUST fail independent verification!
            let tamperCases: [(String, (inout [String: NativeZipEntry]) throws -> Void)] = [
                ("main_text_byte", { entries in
                    var d = try XCTUnwrap(entries["Payload/Demo.app/Demo"]?.data)
                    d[0x3F00] ^= 0xFF
                    entries["Payload/Demo.app/Demo"] = NativeZipEntry(path: "Payload/Demo.app/Demo", data: d, unixMode: 0o100755)
                }),
                ("info_plist_byte", { entries in
                    var d = try XCTUnwrap(entries["Payload/Demo.app/Info.plist"]?.data)
                    d.append(contentsOf: Array(" ".utf8))
                    entries["Payload/Demo.app/Info.plist"] = NativeZipEntry(path: "Payload/Demo.app/Info.plist", data: d, unixMode: 0o100644)
                }),
                ("resource_byte", { entries in
                    var d = try XCTUnwrap(entries["Payload/Demo.app/Resources/Localizable.strings"]?.data)
                    d[0] ^= 0x01
                    entries["Payload/Demo.app/Resources/Localizable.strings"] = NativeZipEntry(path: "Payload/Demo.app/Resources/Localizable.strings", data: d, unixMode: 0o100644)
                }),
                ("nested_framework_byte", { entries in
                    var d = try XCTUnwrap(entries["Payload/Demo.app/Frameworks/Kit.framework/Kit"]?.data)
                    d[0x3F00] ^= 0xAA
                    entries["Payload/Demo.app/Frameworks/Kit.framework/Kit"] = NativeZipEntry(path: "Payload/Demo.app/Frameworks/Kit.framework/Kit", data: d, unixMode: 0o100755)
                }),
                ("embedded_profile_byte", { entries in
                    var d = try XCTUnwrap(entries["Payload/Demo.app/embedded.mobileprovision"]?.data)
                    let idx = d.count / 2
                    d[idx] ^= 0x01
                    entries["Payload/Demo.app/embedded.mobileprovision"] = NativeZipEntry(path: "Payload/Demo.app/embedded.mobileprovision", data: d, unixMode: 0o100644)
                }),
                ("cms_signature_byte", { entries in
                    var d = try XCTUnwrap(entries["Payload/Demo.app/Demo"]?.data)
                    let layout = try AppleMachOCodeSigner.inspectLayout(d)
                    let sigOff = try XCTUnwrap(layout.existingCodeSigDataOff)
                    let sbLen = Int(d.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: sigOff + 4, as: UInt32.self)) })
                    d[sigOff + sbLen - 10] ^= 0xFF
                    entries["Payload/Demo.app/Demo"] = NativeZipEntry(path: "Payload/Demo.app/Demo", data: d, unixMode: 0o100755)
                })
            ]
            for (label, mutate) in tamperCases {
                let tamperedURL = base.appendingPathComponent("tampered-\(label).ipa")
                try TestSigningFixture.rewriteIPA(source: signedURL, destination: tamperedURL, mutate: mutate)
                let tamperReport = AppleCodeSignatureVerifier.verifySignedIPA(
                    at: tamperedURL,
                    expectedBundleID: "com.example.demo",
                    expectedTeamID: "TEAMTEST01",
                    context: .from(certManager),
                    now: now
                )
                XCTAssertFalse(tamperReport.verified, "Expected tamper '\(label)' to FAIL verification!")
            }

            // 5. Fail-closed when independent verifier detects corrupted signature or untrusted chain
            let beforeCorruptCount = try ws.list(".").filter { $0.hasPrefix("NativeBuild-") }.count
            backend.forceSignatureCorruption = true
            let corruptOut = try await NativeBuild.run(
                ["action": "package", "path": "Demo.app", "signing": "signed"],
                workspace: ws,
                signingDeps: deps,
                now: now
            )
            backend.forceSignatureCorruption = false
            XCTAssertTrue(corruptOut.hasPrefix("exit_code=1"), corruptOut)
            XCTAssertFalse(corruptOut.contains("artifact="))
            XCTAssertEqual(try ws.list(".").filter { $0.hasPrefix("NativeBuild-") }.count, beforeCorruptCount)

            backend.simulatedTrust = (true, false, "测试模拟：不受信任的自签名根证书")
            let untrustedReport = AppleCodeSignatureVerifier.verifySignedIPA(
                at: signedURL,
                context: .from(certManager),
                now: now
            )
            XCTAssertFalse(untrustedReport.verified)
            backend.simulatedTrust = (false, false, "reset")
        }
    }

    func testRejectsUnsignedOrForgedProvisioningProfileBeforeSigning() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let base = try makeTempDir("forged-profile")
        let projDir = base.appendingPathComponent("Project", isDirectory: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)
        let ws = try Workspace(projDir)
        try stageUnsignedApp(in: ws)

        let devCert = TestSigningFixture.makeCertificateDER(
            cn: "Apple Development: Dev (TEAMTEST01)",
            notBefore: now.addingTimeInterval(-3600),
            notAfter: now.addingTimeInterval(86_400 * 180)
        )
        let backend = EphemeralCryptoSigningBackend(certDER: devCert, algorithm: .rsaSHA256)
        let certManager = SigningCertificateManager(backend: backend)
        _ = try certManager.importPKCS12(data: Data("p12".utf8), password: "ephemeral-pass", fileName: "dev.p12", now: now)

        // Forge an unsigned CMS wrapper (valid plist inside CMS SignedData, but ZERO certificates & ZERO SignerInfos!)
        let plist: [String: Any] = [
            "UUID": "FORGED-1",
            "Name": "Forged Unsigned Profile",
            "TeamIdentifier": ["TEAMTEST01"],
            "ApplicationIdentifierPrefix": ["TEAMTEST01"],
            "CreationDate": now.addingTimeInterval(-3600),
            "ExpirationDate": now.addingTimeInterval(86_400 * 30),
            "DeveloperCertificates": [devCert],
            "ProvisionedDevices": ["UDID-1"],
            "Entitlements": [
                "application-identifier": "TEAMTEST01.com.example.demo",
                "com.apple.developer.team-identifier": "TEAMTEST01",
                "get-task-allow": true
            ] as [String: Any]
        ]
        let xml = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let oidSignedData: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02]
        let oidData: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x01]
        let forgedCMS = Data(AppleDER.sequence(
            AppleDER.oid(oidSignedData) + AppleDER.tlv(0xA0, AppleDER.sequence(
                AppleDER.integer(1)
                    + AppleDER.set([])
                    + AppleDER.sequence(AppleDER.oid(oidData) + AppleDER.tlv(0xA0, AppleDER.octetString(Array(xml))))
            ))
        ))

        let profileStore = ProvisioningProfileStore(directory: base.appendingPathComponent("profiles", isDirectory: true))
        let prof = try profileStore.importProfile(data: forgedCMS, fileName: "forged.mobileprovision", now: now)
        let signingStore = ProjectSigningStore(directory: base.appendingPathComponent("signing", isDirectory: true))
        let projectKey = ws.root.standardizedFileURL.resolvingSymlinksInPath().path
        try signingStore.save(ProjectSigningConfig(
            projectKey: projectKey,
            autoSignEnabled: true,
            selectedProfileID: prof.id,
            bundleIdentifierOverride: "com.example.demo",
            targetDeviceUDID: "UDID-1"
        ))

        let out = try await NativeBuild.run(
            ["action": "package", "path": "Demo.app", "signing": "signed"],
            workspace: ws,
            signingDeps: NativeBuild.SigningDependencies(
                certificateManager: certManager,
                profileStore: profileStore,
                projectSigningStore: signingStore
            ),
            now: now
        )
        XCTAssertTrue(out.hasPrefix("exit_code=1"), out)
        XCTAssertFalse(out.contains("artifact="))
        XCTAssertEqual(backend.signCallCount, 0, "Must never invoke Keychain signer for an unsigned/forged provisioning profile")
    }

    func testAppRuntimeSignedExportVerifyNativeRunDecouplingAndToolsApprovalGate() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let base = try makeTempDir("app-runtime-signed")
        let projDir = base.appendingPathComponent("DemoProject", isDirectory: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)
        let ws = try Workspace(projDir)
        try stageUnsignedApp(in: ws)

        let devCert = TestSigningFixture.makeCertificateDER(
            cn: "Apple Development: Runtime Dev (TEAMTEST01)",
            notBefore: now.addingTimeInterval(-3600),
            notAfter: now.addingTimeInterval(86_400 * 180)
        )
        let profSigner = TestSigningFixture.makeCertificateDER(
            cn: "Apple iPhone OS Provisioning Profile Signing",
            serial: [0x99, 0x03],
            keyTag: "prof-signer-rt",
            notBefore: now.addingTimeInterval(-3600),
            notAfter: now.addingTimeInterval(86_400 * 365)
        )
        let backend = EphemeralCryptoSigningBackend(certDER: devCert, algorithm: .rsaSHA256)
        let certManager = SigningCertificateManager(backend: backend)
        _ = try certManager.importPKCS12(data: Data("p12".utf8), password: "ephemeral-pass", fileName: "dev.p12", now: now)

        let profileData = try TestSigningFixture.makeSignedMobileProvision(
            uuid: "PROF-RT-1",
            name: "Runtime Dev Profile",
            teamID: "TEAMTEST01",
            appID: "TEAMTEST01.com.example.demo",
            devCertDERs: [devCert],
            profileSignerCertDER: profSigner,
            devices: ["UDID-RT-1"],
            creationDate: now.addingTimeInterval(-3600),
            expirationDate: now.addingTimeInterval(86_400 * 90),
            signMessage: { signerCert, msg in
                backend.computeSignature(certificateDER: signerCert, message: msg, algRaw: CMSVerificationAlgorithm.rsaSHA256.rawValue)
            }
        )
        let profileStore = ProvisioningProfileStore(directory: base.appendingPathComponent("profiles", isDirectory: true))
        let prof = try profileStore.importProfile(data: profileData, fileName: "rt.mobileprovision", now: now)
        let signingStore = ProjectSigningStore(directory: base.appendingPathComponent("signing", isDirectory: true))
        let projectKey = ws.root.standardizedFileURL.resolvingSymlinksInPath().path
        try signingStore.save(ProjectSigningConfig(
            projectKey: projectKey,
            autoSignEnabled: true,
            selectedProfileID: prof.id,
            bundleIdentifierOverride: "com.example.demo",
            targetDeviceUDID: "UDID-RT-1"
        ))

        let signingDeps = NativeBuild.SigningDependencies(
            certificateManager: certManager,
            profileStore: profileStore,
            projectSigningStore: signingStore
        )
        let deps = AppRuntimeTool.Dependencies(
            certificateManager: certManager,
            profileStore: profileStore,
            projectSigningStore: signingStore,
            runRegistry: LocalRunSessionRegistry(),
            sdkManager: NativeSDKManager(documentsDirectory: base.appendingPathComponent("docs", isDirectory: true)),
            nativeExecutor: { args, workspace in
                try await NativeBuild.run(args, workspace: workspace, signingDeps: signingDeps, now: now)
            }
        )

        // 1. app_runtime export_signed_ipa succeeds honestly (signed=true, signing_verified=true, launched=false)
        let exportJSON = try await AppRuntimeTool.run(
            ["action": "export_signed_ipa", "path": "Demo.app"],
            workspace: ws,
            shellEnabled: true,
            approve: { _, _ in },
            deps: deps,
            now: now
        )
        let exportObj = try object(exportJSON)
        XCTAssertEqual(exportObj["ok"] as? Bool, true)
        XCTAssertEqual(exportObj["mode"] as? String, "signed_export")
        XCTAssertEqual(exportObj["signed"] as? Bool, true)
        XCTAssertEqual(exportObj["signing_verified"] as? Bool, true)
        XCTAssertEqual(exportObj["installed"] as? Bool, false)
        XCTAssertEqual(exportObj["launched"] as? Bool, false)
        XCTAssertEqual(exportObj["launched_native_binary"] as? Bool, false)
        XCTAssertEqual(exportObj["frameworks_signed_count"] as? Int, 2)
        let cdhash = try XCTUnwrap(exportObj["cdhash_sha256"] as? String)
        XCTAssertEqual(cdhash.count, 64)
        let artifactPath = try XCTUnwrap(exportObj["artifact_path"] as? String)

        // 2. app_runtime verify_signed_ipa independently re-verifies the exported signed IPA
        let verifyJSON = try await AppRuntimeTool.run(
            ["action": "verify_signed_ipa", "path": artifactPath],
            workspace: ws,
            shellEnabled: true,
            approve: { _, _ in },
            deps: deps,
            now: now
        )
        let verifyObj = try object(verifyJSON)
        XCTAssertEqual(verifyObj["verified"] as? Bool, true)
        XCTAssertEqual(verifyObj["cdhash_sha256"] as? String, cdhash)
        XCTAssertEqual(verifyObj["launched_native_binary"] as? Bool, false)

        // 3. app_runtime native_run (stage="auto") signs & verifies AND honestly halts at blocked_by_platform
        let runJSON = try await AppRuntimeTool.run(
            ["action": "native_run", "path": "Demo.app", "stage": "auto"],
            workspace: ws,
            shellEnabled: true,
            approve: { _, _ in },
            deps: deps,
            now: now
        )
        let runObj = try object(runJSON)
        XCTAssertEqual(runObj["ok"] as? Bool, false)
        XCTAssertEqual(runObj["stage"] as? String, "blocked_by_platform")
        XCTAssertEqual(runObj["compiled"] as? Bool, true)
        XCTAssertEqual(runObj["signed"] as? Bool, true)
        XCTAssertEqual(runObj["signing_verified"] as? Bool, true)
        XCTAssertEqual(runObj["installed"] as? Bool, false)
        XCTAssertEqual(runObj["launched"] as? Bool, false)
        XCTAssertEqual(runObj["launched_native_binary"] as? Bool, false)

        // 4. A turn grant skips review but does not enable signing in the live project store.
        var approvalPromptTitle: String?
        let tools = LocalTools(
            workspace: ws,
            shell: Shell(root: projDir, enabled: true),
            review: { req in
                approvalPromptTitle = req.title
                return nil // simulate user denying approval
            },
            emit: { _ in },
            fullAccess: { true }
        )
        let result = try await tools.run("native_build", ["action": "package", "path": "Demo.app", "signing": "signed"])
        XCTAssertNil(approvalPromptTitle)
        XCTAssertTrue((result as? String)?.contains("exit_code=1") == true)
        XCTAssertFalse((result as? String)?.contains("signed=true") == true)
    }

    #if os(Linux)
    /// Real cryptographic cross-verification against `/usr/bin/openssl` RSA-2048 & ECDSA P-256
    /// ephemeral keys and real arm64 iPhoneOS 26.5 Mach-O binaries compiled with clang + ld64.lld.
    /// Invoked only when `SAUGER_OPENSSL_SIGN_FIXTURE` is provided by our isolated WSL verification script.
    func testLinuxOpenSSLRealArm64CrossVerification() async throws {
        guard let fixturePath = ProcessInfo.processInfo.environment["SAUGER_OPENSSL_SIGN_FIXTURE"],
              !fixturePath.isEmpty else {
            throw XCTSkip("Requires SAUGER_OPENSSL_SIGN_FIXTURE prepared by WSL OpenSSL verification harness")
        }
        let fixtureDir = URL(fileURLWithPath: fixturePath, isDirectory: true)
        let ws = try Workspace(fixtureDir.appendingPathComponent("workspace", isDirectory: true))
        let outDir = fixtureDir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        final class OpenSSLEphemeralBackend: SigningIdentityBackend, @unchecked Sendable {
            let leafCertDER: Data
            let wwdrCertDER: Data
            let rootCAPEMPath: String
            let leafKeyPEMPath: String
            let algorithm: CodeSigningKeyAlgorithm
            var stored: (record: SigningCertificateRecord, persistentRef: Data)?

            init(leafCertDER: Data, wwdrCertDER: Data, rootCAPEMPath: String, leafKeyPEMPath: String, algorithm: CodeSigningKeyAlgorithm) {
                self.leafCertDER = leafCertDER
                self.wwdrCertDER = wwdrCertDER
                self.rootCAPEMPath = rootCAPEMPath
                self.leafKeyPEMPath = leafKeyPEMPath
                self.algorithm = algorithm
            }

            private func runOpenSSL(_ args: [String], stdinData: Data? = nil) throws -> (status: Int32, stdout: Data, stderr: Data) {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
                proc.arguments = args
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                if let stdinData {
                    let inPipe = Pipe()
                    proc.standardInput = inPipe
                    try proc.run()
                    inPipe.fileHandleForWriting.write(stdinData)
                    try inPipe.fileHandleForWriting.close()
                } else {
                    try proc.run()
                }
                let out = outPipe.fileHandleForReading.readDataToEndOfFile()
                let err = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                return (proc.terminationStatus, out, err)
            }

            func parsePKCS12(data: Data, password: String) throws -> ParsedPKCS12Identity {
                ParsedPKCS12Identity(
                    certificateDER: leafCertDER,
                    subjectSummaryFallback: nil,
                    hasPrivateKey: true,
                    keyAlgorithm: algorithm == .ecdsaSHA256 ? "EC" : "RSA",
                    keySizeBits: algorithm == .ecdsaSHA256 ? 256 : 2048,
                    handle: EphemeralHandle()
                )
            }
            func persistIdentity(_ parsed: ParsedPKCS12Identity, record: SigningCertificateRecord) throws -> Data {
                Data(("openssl-ref-" + record.sha256Fingerprint).utf8)
            }
            func verifyStoredIdentity(persistentRef: Data, expectedFingerprint: String) throws -> Bool { true }
            func deleteStoredIdentity(persistentRef: Data) throws {}
            func loadStoredMetadata() throws -> (record: SigningCertificateRecord, persistentRef: Data)? { stored }
            func saveStoredMetadata(record: SigningCertificateRecord, persistentRef: Data) throws { stored = (record, persistentRef) }
            func clearStoredMetadata() throws { stored = nil }

            func loadSigningContext(persistentRef: Data, record: SigningCertificateRecord) throws -> KeychainSigningContext {
                KeychainSigningContext(
                    record: record,
                    certificateDER: leafCertDER,
                    certificateChainDER: [leafCertDER, wwdrCertDER],
                    algorithm: algorithm
                )
            }

            func signCodeDirectoryCMSAttributes(
                persistentRef: Data,
                expectedFingerprint: String,
                derSignedAttrsSet: Data,
                algorithm: CodeSigningKeyAlgorithm
            ) throws -> Data {
                try AppleCMSAttributeGuard.validate(derSignedAttrsSet)
                let res = try runOpenSSL(["dgst", "-sha256", "-sign", leafKeyPEMPath], stdinData: derSignedAttrsSet)
                guard res.status == 0, !res.stdout.isEmpty else {
                    throw Failure("openssl dgst -sign failed: \(String(data: res.stderr, encoding: .utf8) ?? "")")
                }
                return res.stdout
            }

            func verifyCodeDirectoryCMSSignature(
                certificateDER: Data,
                derSignedAttrsSet: Data,
                signature: Data,
                algorithm: CodeSigningKeyAlgorithm
            ) throws -> Bool {
                try verifyCMSSignature(
                    certificateDER: certificateDER,
                    message: derSignedAttrsSet,
                    signature: signature,
                    algorithm: algorithm.verificationAlgorithm
                )
            }

            func verifyCMSSignature(
                certificateDER: Data,
                message: Data,
                signature: Data,
                algorithm: CMSVerificationAlgorithm
            ) throws -> Bool {
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ossl-ver-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: tmp) }
                let certFile = tmp.appendingPathComponent("cert.der")
                let pubFile = tmp.appendingPathComponent("pub.pem")
                let sigFile = tmp.appendingPathComponent("sig.bin")
                try certificateDER.write(to: certFile)
                try signature.write(to: sigFile)
                let pubRes = try runOpenSSL(["x509", "-inform", "DER", "-in", certFile.path, "-pubkey", "-noout"])
                guard pubRes.status == 0 else { return false }
                try pubRes.stdout.write(to: pubFile)
                let digestFlag = algorithm == .rsaSHA1 ? "-sha1" : "-sha256"
                let verRes = try runOpenSSL(["dgst", digestFlag, "-verify", pubFile.path, "-signature", sigFile.path], stdinData: message)
                return verRes.status == 0
            }

            func evaluateCertificateChainTrust(certificatesDER: [Data], now: Date) -> (evaluated: Bool, trusted: Bool, detail: String) {
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ossl-trust-\(UUID().uuidString)", isDirectory: true)
                do {
                    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
                    defer { try? FileManager.default.removeItem(at: tmp) }
                    guard let leaf = certificatesDER.first else { return (true, false, "empty chain") }
                    let leafDER = tmp.appendingPathComponent("leaf.der")
                    let leafPEM = tmp.appendingPathComponent("leaf.pem")
                    try leaf.write(to: leafDER)
                    let conv = try runOpenSSL(["x509", "-inform", "DER", "-in", leafDER.path, "-out", leafPEM.path])
                    guard conv.status == 0 else { return (true, false, "leaf PEM conversion failed") }
                    var args = ["verify", "-CAfile", rootCAPEMPath]
                    if certificatesDER.count > 1 {
                        var untrustedPEM = Data()
                        for extra in certificatesDER.dropFirst() {
                            let ed = tmp.appendingPathComponent("int-\(UUID().uuidString).der")
                            try extra.write(to: ed)
                            let r = try runOpenSSL(["x509", "-inform", "DER", "-in", ed.path])
                            if r.status == 0 { untrustedPEM.append(r.stdout) }
                        }
                        if !untrustedPEM.isEmpty {
                            let untrustedFile = tmp.appendingPathComponent("untrusted.pem")
                            try untrustedPEM.write(to: untrustedFile)
                            args += ["-untrusted", untrustedFile.path]
                        }
                    }
                    args.append(leafPEM.path)
                    let res = try runOpenSSL(args)
                    let ok = res.status == 0
                    let detail = String(data: ok ? res.stdout : res.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return (true, ok, "OpenSSL 独立链验签：\(detail)")
                } catch {
                    return (true, false, error.localizedDescription)
                }
            }
        }

        let wwdrDER = try Data(contentsOf: fixtureDir.appendingPathComponent("pki/wwdr.der"))
        let rootCAPEM = fixtureDir.appendingPathComponent("pki/root_ca.pem").path
        let profileData = try Data(contentsOf: fixtureDir.appendingPathComponent("pki/dev.mobileprovision"))

        // 1. Export baseline unsigned IPA
        let baseBackend = OpenSSLEphemeralBackend(
            leafCertDER: try Data(contentsOf: fixtureDir.appendingPathComponent("pki/dev_rsa.der")),
            wwdrCertDER: wwdrDER,
            rootCAPEMPath: rootCAPEM,
            leafKeyPEMPath: fixtureDir.appendingPathComponent("pki/dev_rsa.key").path,
            algorithm: .rsaSHA256
        )
        let unsignedOut = try await NativeBuild.run(
            ["action": "package", "path": "Demo.app", "signing": "unsigned"],
            workspace: ws,
            signingDeps: NativeBuild.SigningDependencies(
                certificateManager: SigningCertificateManager(backend: baseBackend),
                profileStore: ProvisioningProfileStore(directory: fixtureDir.appendingPathComponent("store-u-p", isDirectory: true)),
                projectSigningStore: ProjectSigningStore(directory: fixtureDir.appendingPathComponent("store-u-s", isDirectory: true))
            )
        )
        XCTAssertTrue(unsignedOut.hasPrefix("exit_code=0"), unsignedOut)
        let unsignedRel = try XCTUnwrap(extractArtifactRelPath(unsignedOut))
        try FileManager.default.copyItem(at: ws.url(unsignedRel), to: outDir.appendingPathComponent("Demo-unsigned.ipa"))

        // 2. Sign & independently verify with BOTH RSA-2048 and ECDSA P-256!
        let variants: [(label: String, certFile: String, keyFile: String, alg: CodeSigningKeyAlgorithm)] = [
            ("rsa", "pki/dev_rsa.der", "pki/dev_rsa.key", .rsaSHA256),
            ("ecdsa", "pki/dev_ecdsa.der", "pki/dev_ecdsa.key", .ecdsaSHA256)
        ]
        for v in variants {
            let backend = OpenSSLEphemeralBackend(
                leafCertDER: try Data(contentsOf: fixtureDir.appendingPathComponent(v.certFile)),
                wwdrCertDER: wwdrDER,
                rootCAPEMPath: rootCAPEM,
                leafKeyPEMPath: fixtureDir.appendingPathComponent(v.keyFile).path,
                algorithm: v.alg
            )
            let certMgr = SigningCertificateManager(backend: backend)
            _ = try certMgr.importPKCS12(data: Data("p12".utf8), password: "ok", fileName: "\(v.label).p12")

            let pStore = ProvisioningProfileStore(directory: fixtureDir.appendingPathComponent("pstore-\(v.label)", isDirectory: true))
            let importedProf = try pStore.importProfile(data: profileData, fileName: "dev.mobileprovision")
            let sStore = ProjectSigningStore(directory: fixtureDir.appendingPathComponent("sstore-\(v.label)", isDirectory: true))
            let projectKey = ws.root.standardizedFileURL.resolvingSymlinksInPath().path
            try sStore.save(ProjectSigningConfig(
                projectKey: projectKey,
                autoSignEnabled: true,
                selectedProfileID: importedProf.id,
                bundleIdentifierOverride: "com.example.saugerdemo",
                targetDeviceUDID: "00008110-0011223344556677",
                requestedEntitlements: ["keychain-access-groups"]
            ))

            let signedOut = try await NativeBuild.run(
                ["action": "package", "path": "Demo.app", "signing": "signed"],
                workspace: ws,
                signingDeps: NativeBuild.SigningDependencies(
                    certificateManager: certMgr,
                    profileStore: pStore,
                    projectSigningStore: sStore
                )
            )
            XCTAssertTrue(signedOut.hasPrefix("exit_code=0"), "Failed \(v.label): \(signedOut)")
            XCTAssertTrue(signedOut.contains("signed=true signing_verified=true"), signedOut)
            let rel = try XCTUnwrap(extractArtifactRelPath(signedOut))
            let signedURL = try ws.url(rel)
            try FileManager.default.copyItem(at: signedURL, to: outDir.appendingPathComponent("Demo-\(v.label)-signed.ipa"))

            let rep = AppleCodeSignatureVerifier.verifySignedIPA(
                at: signedURL,
                expectedBundleID: "com.example.saugerdemo",
                expectedTeamID: "TESTTEAM01",
                context: .from(certMgr)
            )
            XCTAssertTrue(rep.verified, "Verify failed for \(v.label): \(rep.error ?? "")")
            XCTAssertTrue(rep.chainTrustEvaluated)
            XCTAssertTrue(rep.chainTrustedBySystem, rep.chainTrustDetail)
            XCTAssertEqual(rep.frameworksVerified, ["Kit.framework", "libhelper.dylib"])
        }
    }
    #endif

    private func extractArtifactRelPath(_ output: String) -> String? {
        for line in output.split(separator: "\n") {
            if line.hasPrefix("artifact=") {
                return String(line.dropFirst("artifact=".count).prefix { $0 != " " })
            }
        }
        return nil
    }
}
