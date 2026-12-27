import XCTest
import Foundation
@testable import SaugerCore

// MARK: - Ephemeral Test Helpers for Guest Mach-O Patching & Resigning

private enum GuestTestFixture {
    static func appendLE32(_ d: inout Data, _ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }

    static func appendLE64(_ d: inout Data, _ v: UInt64) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }

    static func appendBE32(_ d: inout Data, _ v: UInt32) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
    }

    static func appendBE64(_ d: inout Data, _ v: UInt64) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
    }

    static func readLE32(_ d: Data, at offset: Int) -> UInt32 {
        d.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    static func readLE64(_ d: Data, at offset: Int) -> UInt64 {
        d.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }

    static func fixedString16(_ s: String) -> Data {
        var bytes = Array(s.utf8.prefix(16))
        if bytes.count < 16 { bytes.append(contentsOf: [UInt8](repeating: 0, count: 16 - bytes.count)) }
        return Data(bytes)
    }

    /// Synthesizes an arm64 Mach-O (executable or dylib) with customizable subtype,
    /// `__text` section offset (for testing tight header padding), and load dylib commands.
    static func makeArm64MachO(
        isExecutable: Bool,
        cpuSubtype: UInt32 = 0,
        textSectionOffset: UInt32 = 0x3F00,
        installName: String? = nil,
        loadDylibs: [(cmd: UInt32, path: String)] = []
    ) -> Data {
        let pageSize: UInt64 = 0x4000
        let textFileSize: UInt64 = pageSize
        let linkeditFileOff: UInt64 = pageSize
        let linkeditFileSize: UInt64 = 0x200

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

        // LC_SEGMENT_64 __TEXT with __text section at textSectionOffset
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

        // LC_SEGMENT_64 __LINKEDIT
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

        // LC_BUILD_VERSION (iOS 17.0, SDK 26.5)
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

        for item in loadDylibs {
            var ld = Data()
            let pathBytes = Array(item.path.utf8) + [0]
            let rawSize = 24 + pathBytes.count
            let aligned = ((rawSize + 7) / 8) * 8
            appendLE32(&ld, item.cmd); appendLE32(&ld, UInt32(aligned))
            appendLE32(&ld, 24); appendLE32(&ld, 2); appendLE32(&ld, 0x10000); appendLE32(&ld, 0x10000)
            ld.append(contentsOf: pathBytes)
            if aligned > rawSize { ld.append(contentsOf: [UInt8](repeating: 0, count: aligned - rawSize)) }
            loadCmds.append(ld)
            ncmds += 1
        }

        var binary = Data()
        appendLE32(&binary, 0xFEEDFACF)
        appendLE32(&binary, 0x0100000C)
        appendLE32(&binary, cpuSubtype)
        appendLE32(&binary, isExecutable ? 2 : 6)
        appendLE32(&binary, ncmds)
        appendLE32(&binary, UInt32(loadCmds.count))
        appendLE32(&binary, 0x00200085) // MH_NOUNDEFS | MH_DYLDLINK | MH_TWOLEVEL | MH_PIE
        appendLE32(&binary, 0)
        binary.append(loadCmds)

        let totalSize = Int(linkeditFileOff + linkeditFileSize)
        if binary.count < totalSize {
            binary.append(contentsOf: [UInt8](repeating: 0, count: totalSize - binary.count))
        }
        let retBytes: [UInt8] = [0xC0, 0x03, 0x5F, 0xD6]
        let codeStart = Int(textSectionOffset)
        if codeStart + 32 <= binary.count {
            for i in 0..<8 {
                binary.replaceSubrange((codeStart + i * 4)..<(codeStart + (i + 1) * 4), with: retBytes)
            }
        }
        return binary
    }

    /// Wraps one or more architecture slices into a standard Apple big-endian Fat binary (32-bit or 64-bit).
    static func makeFatBinary(
        slices: [(cpuType: UInt32, cpuSubtype: UInt32, data: Data)],
        useFat64: Bool = false
    ) -> Data {
        let align: Int = 0x4000
        let entrySize = useFat64 ? 32 : 20
        let headerSize = 8 + slices.count * entrySize
        var cursor = ((headerSize + align - 1) / align) * align

        var offsets = [Int]()
        for slice in slices {
            offsets.append(cursor)
            cursor = ((cursor + slice.data.count + align - 1) / align) * align
        }

        var out = Data()
        appendBE32(&out, useFat64 ? GuestMachOPatcher.fatMagic64 : GuestMachOPatcher.fatMagic)
        appendBE32(&out, UInt32(slices.count))
        for (idx, slice) in slices.enumerated() {
            appendBE32(&out, slice.cpuType)
            appendBE32(&out, slice.cpuSubtype)
            if useFat64 {
                appendBE64(&out, UInt64(offsets[idx]))
                appendBE64(&out, UInt64(slice.data.count))
                appendBE32(&out, 14) // 2^14 = 0x4000
                appendBE32(&out, 0)
            } else {
                appendBE32(&out, UInt32(offsets[idx]))
                appendBE32(&out, UInt32(slice.data.count))
                appendBE32(&out, 14)
            }
        }
        for (idx, slice) in slices.enumerated() {
            if out.count < offsets[idx] {
                out.append(contentsOf: [UInt8](repeating: 0, count: offsets[idx] - out.count))
            }
            out.append(slice.data)
        }
        return out
    }

    static func makeDummyX86_64Slice(size: Int = 0x4000) -> Data {
        var d = Data(count: max(size, 64))
        var magic = UInt32(0xFEEDFACF).littleEndian
        var cpu = UInt32(0x01000007).littleEndian // CPU_TYPE_X86_64
        withUnsafeBytes(of: &magic) { d.replaceSubrange(0..<4, with: $0) }
        withUnsafeBytes(of: &cpu) { d.replaceSubrange(4..<8, with: $0) }
        return d
    }

    static func makeCertificateDER(
        cn: String,
        ou: String,
        serial: [UInt8],
        keyTag: String,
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
        let issuer = name(cn: "Apple Worldwide Developer Relations Test CA", org: "Apple Inc.", ou: nil)
        let validity = AppleDER.sequence(genTime(notBefore) + genTime(notAfter))
        let subject = name(cn: cn, org: "Ephemeral Org", ou: ou)
        let pubAlg = AppleDER.sequence(oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]) + AppleDER.null())
        let pubBits = AppleDER.tlv(0x03, [0x00] + Array(keyTag.utf8))
        let spki = AppleDER.sequence(pubAlg + pubBits)

        var exts = [UInt8]()
        exts += AppleDER.sequence(oid([0x55, 0x1D, 0x0F]) + AppleDER.octetString(AppleDER.tlv(0x03, [0x07, 0x80])))
        exts += AppleDER.sequence(oid([0x55, 0x1D, 0x25]) + AppleDER.octetString(AppleDER.sequence(oid([0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x03]))))
        let tbs = AppleDER.sequence(version + serialTLV + sigAlg + issuer + validity + subject + spki + AppleDER.tlv(0xA3, AppleDER.sequence(exts)))
        return Data(AppleDER.sequence(tbs + sigAlg + AppleDER.tlv(0x03, [0x00, 0xAA, 0xBB])))
    }

    static func loadCommands(of machO: Data) -> [(cmd: UInt32, offset: Int, size: Int, bytes: Data)] {
        let ncmds = Int(readLE32(machO, at: 16))
        var offset = 32
        var result = [(UInt32, Int, Int, Data)]()
        for _ in 0..<ncmds {
            let cmd = readLE32(machO, at: offset)
            let size = Int(readLE32(machO, at: offset + 4))
            result.append((cmd, offset, size, Data(machO[offset..<(offset + size)])))
            offset += size
        }
        return result
    }
}

private final class GuestEphemeralHandle: SigningIdentityHandle, @unchecked Sendable {}

private final class GuestEphemeralBackend: SigningIdentityBackend, @unchecked Sendable {
    let certDER: Data
    let secretSalt: Data
    var stored: (record: SigningCertificateRecord, persistentRef: Data)?

    init(certDER: Data, secretSalt: Data = Data("guest-ephemeral-salt".utf8)) {
        self.certDER = certDER
        self.secretSalt = secretSalt
    }

    func computeSignature(certificateDER: Data, message: Data, algRaw: String) -> Data {
        let spki = (try? X509CertificateInspector.parse(certificateDER).subjectPublicKeyInfoDER) ?? certificateDER
        var payload = Data()
        payload.append(secretSalt)
        payload.append(Data(algRaw.utf8))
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
            handle: GuestEphemeralHandle()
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
        return computeSignature(certificateDER: certDER, message: derSignedAttrsSet, algRaw: algorithm.rawValue)
    }

    func verifyCodeDirectoryCMSSignature(
        certificateDER: Data,
        derSignedAttrsSet: Data,
        signature: Data,
        algorithm: CodeSigningKeyAlgorithm
    ) throws -> Bool {
        signature == computeSignature(certificateDER: certificateDER, message: derSignedAttrsSet, algRaw: algorithm.rawValue)
    }

    func evaluateCertificateChainTrust(certificatesDER: [Data], now: Date) -> (evaluated: Bool, trusted: Bool, detail: String) {
        (false, false, "测试环境未连接系统根证书信任库")
    }
}

// MARK: - Phase 1 Tests: GuestMachOPatcher, Recursive Resign & Isolated Container Prep

final class GuestMachOPatcherAndResignTests: XCTestCase {
    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sauger-guest-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeManager(teamID: String, keyTag: String, salt: String, now: Date) throws -> SigningCertificateManager {
        let cert = GuestTestFixture.makeCertificateDER(
            cn: "Apple Development: Guest Signer (\(teamID))",
            ou: teamID,
            serial: Array(keyTag.utf8.prefix(6)),
            keyTag: keyTag,
            notBefore: now.addingTimeInterval(-3600),
            notAfter: now.addingTimeInterval(86_400 * 180)
        )
        let backend = GuestEphemeralBackend(certDER: cert, secretSalt: Data(salt.utf8))
        let manager = SigningCertificateManager(backend: backend)
        _ = try manager.importPKCS12(data: Data("p12".utf8), password: "pass", fileName: "\(teamID).p12", now: now)
        return manager
    }

    func testThinAndFatPatchExecutableToDylibDeduplicationPagezeroAndBoundsSafety() throws {
        // 1. Synthetic thin arm64 MH_EXECUTE with duplicate dylib load commands
        let thinExec = GuestTestFixture.makeArm64MachO(
            isExecutable: true,
            loadDylibs: [
                (GuestMachOPatcher.lcLoadDylib, "/System/Library/Frameworks/UIKit.framework/UIKit"),
                (GuestMachOPatcher.lcLoadDylib, "@rpath/Kit.framework/Kit"),
                (GuestMachOPatcher.lcLoadDylib, "/System/Library/Frameworks/UIKit.framework/UIKit"), // duplicate!
                (GuestMachOPatcher.lcLoadWeakDylib, "@rpath/Kit.framework/Kit"), // duplicate path!
                (GuestMachOPatcher.lcLoadDylib, "/usr/lib/libSystem.B.dylib")
            ]
        )

        let (patchedThin, thinReport) = try GuestMachOPatcher.patchExecutableToDylib(thinExec, installName: "DemoApp")
        XCTAssertFalse(thinReport.extractedFromFat)
        XCTAssertEqual(thinReport.originalFileType, GuestMachOPatcher.mhExecute)
        XCTAssertEqual(thinReport.patchedFileType, GuestMachOPatcher.mhDylib)
        XCTAssertTrue(thinReport.pagezeroShrunk)
        XCTAssertTrue(thinReport.insertedIdDylib)
        XCTAssertEqual(thinReport.installName, "@rpath/DemoApp")
        XCTAssertFalse(thinReport.strippedCodeSignature)
        XCTAssertEqual(thinReport.deduplicatedDylibCount, 2)
        XCTAssertEqual(thinReport.preservedMainEntryOffset, 0x3F00)

        // Verify Mach-O header flags & type
        XCTAssertEqual(GuestTestFixture.readLE32(patchedThin, at: 12), GuestMachOPatcher.mhDylib)
        let patchedFlags = GuestTestFixture.readLE32(patchedThin, at: 24)
        XCTAssertEqual(patchedFlags & GuestMachOPatcher.mhFlagPIE, 0)
        XCTAssertNotEqual(patchedFlags & GuestMachOPatcher.mhFlagNoReexportedDylibs, 0)

        // Verify load commands: __PAGEZERO shrunk, LC_MAIN preserved, LC_ID_DYLIB inserted, duplicates removed
        let cmds = GuestTestFixture.loadCommands(of: patchedThin)
        XCTAssertTrue(cmds.allSatisfy { $0.size % 8 == 0 })
        let pagezero = try XCTUnwrap(cmds.first {
            $0.cmd == GuestMachOPatcher.lcSegment64
                && String(bytes: $0.bytes[8..<24].prefix { $0 != 0 }, encoding: .utf8) == "__PAGEZERO"
        })
        XCTAssertEqual(GuestTestFixture.readLE64(pagezero.bytes, at: 24), 0xFFFFC000)
        XCTAssertEqual(GuestTestFixture.readLE64(pagezero.bytes, at: 32), 0x4000)

        let lcMain = try XCTUnwrap(cmds.first { $0.cmd == GuestMachOPatcher.lcMain })
        XCTAssertEqual(GuestTestFixture.readLE64(lcMain.bytes, at: 8), 0x3F00)

        let idDylib = try XCTUnwrap(cmds.first { $0.cmd == GuestMachOPatcher.lcIdDylib })
        let idStr = String(bytes: idDylib.bytes[24...].prefix { $0 != 0 }, encoding: .utf8)
        XCTAssertEqual(idStr, "@rpath/DemoApp")

        let dylibDeps = cmds.filter {
            [GuestMachOPatcher.lcLoadDylib, GuestMachOPatcher.lcLoadWeakDylib,
             GuestMachOPatcher.lcReexportDylib, GuestMachOPatcher.lcLoadUpwardDylib].contains($0.cmd)
        }
        XCTAssertEqual(dylibDeps.count, 3)

        // 2. Fat binary (x86_64 + arm64 + arm64e) -> must prefer standard arm64 over arm64e
        let arm64eExec = GuestTestFixture.makeArm64MachO(isExecutable: true, cpuSubtype: 2)
        let fatMulti = GuestTestFixture.makeFatBinary(slices: [
            (0x01000007, 3, GuestTestFixture.makeDummyX86_64Slice()),
            (GuestMachOPatcher.cpuTypeArm64, 2, arm64eExec),
            (GuestMachOPatcher.cpuTypeArm64, 0, thinExec)
        ])
        let (patchedFat, fatReport) = try GuestMachOPatcher.patchExecutableToDylib(fatMulti, installName: "@rpath/DemoApp")
        XCTAssertTrue(fatReport.extractedFromFat)
        XCTAssertEqual(GuestTestFixture.readLE32(patchedFat, at: 0), GuestMachOPatcher.mhMagic64)
        XCTAssertEqual(GuestTestFixture.readLE32(patchedFat, at: 8) & 0x00FFFFFF, 0) // picked standard arm64!
        XCTAssertEqual(fatReport.deduplicatedDylibCount, 2)

        // 3. FAT_MAGIC_64 with arm64e-only slice -> extracts & normalizes CPU_SUBTYPE_LIB64
        let fat64Arm64e = GuestTestFixture.makeFatBinary(
            slices: [(GuestMachOPatcher.cpuTypeArm64, 2, arm64eExec)],
            useFat64: true
        )
        let (patchedArm64e, arm64eReport) = try GuestMachOPatcher.patchExecutableToDylib(fat64Arm64e, installName: "Arm64eApp")
        XCTAssertTrue(arm64eReport.extractedFromFat)
        XCTAssertTrue(arm64eReport.normalizedArm64eSubtype)
        XCTAssertEqual(GuestTestFixture.readLE32(patchedArm64e, at: 8), 0x80000002)

        // 4. Nested library prep normalizes arm64e without LIB64 bit
        let arm64eDylib = GuestTestFixture.makeArm64MachO(isExecutable: false, cpuSubtype: 2, installName: "@rpath/libfoo.dylib")
        let (preppedLib, libReport) = try GuestMachOPatcher.prepareNestedLibrary(arm64eDylib)
        XCTAssertTrue(libReport.normalizedArm64eSubtype)
        XCTAssertEqual(GuestTestFixture.readLE32(preppedLib, at: 8), 0x80000002)

        // 5. Reject x86_64-only Fat binary and corrupted Fat slice offsets
        let x86OnlyFat = GuestTestFixture.makeFatBinary(slices: [
            (0x01000007, 3, GuestTestFixture.makeDummyX86_64Slice())
        ])
        XCTAssertThrowsError(try GuestMachOPatcher.extractArm64Slice(x86OnlyFat))

        var corruptedFat = fatMulti
        // Corrupt arm64 slice offset to exceed file size
        GuestTestFixture.appendBE32(&corruptedFat, 0)
        var badOff = UInt32(0x7FFFFFFF).bigEndian
        withUnsafeBytes(of: &badOff) { corruptedFat.replaceSubrange(16..<20, with: $0) }
        XCTAssertThrowsError(try GuestMachOPatcher.extractArm64Slice(corruptedFat))

        // 6. Reject insufficient header padding for LC_ID_DYLIB without overwriting __text
        let tightExec = GuestTestFixture.makeArm64MachO(isExecutable: true, textSectionOffset: 0x1A0)
        let sizeofcmds = Int(GuestTestFixture.readLE32(tightExec, at: 20))
        XCTAssertGreaterThan(32 + sizeofcmds + 40, 0x1A0) // confirm padding is intentionally too tight
        XCTAssertThrowsError(try GuestMachOPatcher.patchExecutableToDylib(tightExec, installName: "@rpath/VeryLongExecutableName"))
    }

    func testStripOldCodeSignatureResignAndTamperDetection() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let oldManager = try makeManager(teamID: "OLDTEAM001", keyTag: "old-key", salt: "old-salt", now: now)
        let newManager = try makeManager(teamID: "NEWTEAM002", keyTag: "new-key", salt: "new-salt", now: now)
        let oldSession = try oldManager.openActiveSigningSession(now: now)
        let newSession = try newManager.openActiveSigningSession(now: now)

        // 1. Sign an unsigned executable with OLDTEAM001 (simulating a pre-signed third-party binary)
        let unsignedExec = GuestTestFixture.makeArm64MachO(isExecutable: true)
        let oldSigned = try AppleMachOCodeSigner.signUnsignedMachO(
            unsignedExec,
            identifier: "com.thirdparty.app",
            teamID: "OLDTEAM001",
            infoPlistData: nil,
            codeResourcesData: nil,
            entitlementsDict: ["application-identifier": "OLDTEAM001.com.thirdparty.app",
                               "com.apple.developer.team-identifier": "OLDTEAM001"],
            session: oldSession,
            signingTime: now
        )
        XCTAssertNotNil(try AppleMachOCodeSigner.inspectLayout(oldSigned.signedData).existingCodeSigOffset)

        // 2. Strip old signature and verify idempotency on unsigned binary
        let (stripped, didStrip) = try AppleMachOCodeSigner.inspectLayout(oldSigned.signedData).existingCodeSigOffset != nil
            ? try GuestMachOPatcher.stripCodeSignature(oldSigned.signedData)
            : (Data(), false)
        XCTAssertTrue(didStrip)
        XCTAssertNil(try AppleMachOCodeSigner.inspectLayout(stripped).existingCodeSigOffset)
        let (strippedAgain, didStripAgain) = try GuestMachOPatcher.stripCodeSignature(stripped)
        XCTAssertFalse(didStripAgain)
        XCTAssertEqual(strippedAgain, stripped)

        // 3. Stage an unpacked Guest .app on disk with the old-signed executable + resources + nested framework
        let dir = try makeTempDir("resign-tamper")
        let appURL = dir.appendingPathComponent("ThirdParty.app", isDirectory: true)
        let fwURL = appURL.appendingPathComponent("Frameworks/Helper.framework", isDirectory: true)
        try FileManager.default.createDirectory(at: fwURL, withIntermediateDirectories: true)

        try oldSigned.signedData.write(to: appURL.appendingPathComponent("ThirdParty"))
        let infoPlist: [String: Any] = [
            "CFBundleIdentifier": "com.thirdparty.app",
            "CFBundleExecutable": "ThirdParty",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "2.0",
            "CFBundleVersion": "20"
        ]
        try PropertyListSerialization.data(fromPropertyList: infoPlist, format: .xml, options: 0)
            .write(to: appURL.appendingPathComponent("Info.plist"))
        try Data("hello-resource".utf8).write(to: appURL.appendingPathComponent("greeting.txt"))

        let oldFwSigned = try AppleMachOCodeSigner.signUnsignedMachO(
            GuestTestFixture.makeArm64MachO(isExecutable: false, installName: "@rpath/Helper.framework/Helper"),
            identifier: "com.thirdparty.helper",
            teamID: "OLDTEAM001",
            infoPlistData: nil,
            codeResourcesData: nil,
            entitlementsDict: nil,
            session: oldSession,
            signingTime: now
        )
        try oldFwSigned.signedData.write(to: fwURL.appendingPathComponent("Helper"))
        let fwPlist: [String: Any] = [
            "CFBundleIdentifier": "com.thirdparty.helper",
            "CFBundleExecutable": "Helper",
            "CFBundlePackageType": "FMWK"
        ]
        try PropertyListSerialization.data(fromPropertyList: fwPlist, format: .xml, options: 0)
            .write(to: fwURL.appendingPathComponent("Info.plist"))

        // 4. Resign Guest bundle with NEWTEAM002
        let outcome = try AppleGuestBundleResigner.resignGuestAppBundle(
            at: appURL,
            session: newSession,
            expectedHostTeamID: "NEWTEAM002",
            signingTime: now
        )
        XCTAssertTrue(outcome.verification.verified)
        XCTAssertTrue(outcome.mainPatchReport.strippedCodeSignature)
        XCTAssertEqual(outcome.mainPatchReport.patchedFileType, GuestMachOPatcher.mhDylib)
        XCTAssertEqual(outcome.teamID, "NEWTEAM002")
        XCTAssertEqual(outcome.nestedBinariesSigned, ["Frameworks/Helper.framework"])
        XCTAssertEqual(outcome.verification.entitlementKeys, [])

        // Independent verification with NEWTEAM002 passes, wrong expected Team ID fails
        let ctx = AppleCodeSignatureVerifier.VerifierContext.from(newManager)
        XCTAssertTrue(AppleCodeSignatureVerifier.verifyResignedGuestBundle(
            at: appURL,
            expectedTeamID: "NEWTEAM002",
            context: ctx,
            now: now
        ).verified)
        XCTAssertFalse(AppleCodeSignatureVerifier.verifyResignedGuestBundle(
            at: appURL,
            expectedTeamID: "OLDTEAM001",
            context: ctx,
            now: now
        ).verified)

        // 5. Tampering ANY resource file MUST fail independent verification
        let resURL = appURL.appendingPathComponent("greeting.txt")
        let origRes = try Data(contentsOf: resURL)
        try Data("tampered-resource".utf8).write(to: resURL)
        XCTAssertFalse(AppleCodeSignatureVerifier.verifyResignedGuestBundle(
            at: appURL,
            expectedTeamID: "NEWTEAM002",
            context: ctx,
            now: now
        ).verified)
        try origRes.write(to: resURL)
        XCTAssertTrue(AppleCodeSignatureVerifier.verifyResignedGuestBundle(
            at: appURL,
            expectedTeamID: "NEWTEAM002",
            context: ctx,
            now: now
        ).verified)

        // 6. Tampering a code page in the main Guest dylib MUST fail independent verification
        let mainURL = appURL.appendingPathComponent("ThirdParty")
        var tamperedMain = try Data(contentsOf: mainURL)
        tamperedMain[0x3F00] ^= 0xFF
        try tamperedMain.write(to: mainURL)
        XCTAssertFalse(AppleCodeSignatureVerifier.verifyResignedGuestBundle(
            at: appURL,
            expectedTeamID: "NEWTEAM002",
            context: ctx,
            now: now
        ).verified)
    }

    func testFullIPAContainerImportPrepareRuntimeIsolationAndTeamMismatchBlocking() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let dir = try makeTempDir("full-ipa-flow")
        let projectDir = dir.appendingPathComponent("Project", isDirectory: true)
        let libDir = dir.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let ws = try Workspace(projectDir)
        let store = IPAContainerStore(base: libDir)

        let oldManager = try makeManager(teamID: "OLDTEAM999", keyTag: "old-ipa-key", salt: "old-ipa-salt", now: now)
        let hostManager = try makeManager(teamID: "HOSTTEAM11", keyTag: "host-ipa-key", salt: "host-ipa-salt", now: now)
        let oldSession = try oldManager.openActiveSigningSession(now: now)

        // Build a complete realistic Fat IPA containing:
        // - Pre-signed Fat (x86_64 > 1MiB + arm64) main executable (also tests SafeZipExtractor.readEntryRange!)
        // - Pre-signed nested .framework with resource
        // - Pre-signed Fat arm64e standalone .dylib
        // - Regular app resource
        // - Skipped PlugIns/Widget.appex
        let mainThinSigned = try AppleMachOCodeSigner.signUnsignedMachO(
            GuestTestFixture.makeArm64MachO(
                isExecutable: true,
                loadDylibs: [
                    (GuestMachOPatcher.lcLoadDylib, "@rpath/Kit.framework/Kit"),
                    (GuestMachOPatcher.lcLoadDylib, "@rpath/Kit.framework/Kit"),
                    (GuestMachOPatcher.lcLoadDylib, "@rpath/libextra.dylib")
                ]
            ),
            identifier: "com.example.fatguest",
            teamID: "OLDTEAM999",
            infoPlistData: nil,
            codeResourcesData: nil,
            entitlementsDict: nil,
            session: oldSession,
            signingTime: now
        ).signedData
        let bigX86 = GuestTestFixture.makeDummyX86_64Slice(size: (1 << 20) + 0x4000)
        let mainFat = GuestTestFixture.makeFatBinary(slices: [
            (0x01000007, 3, bigX86),
            (GuestMachOPatcher.cpuTypeArm64, 0, mainThinSigned)
        ])

        let fwSigned = try AppleMachOCodeSigner.signUnsignedMachO(
            GuestTestFixture.makeArm64MachO(isExecutable: false, installName: "@rpath/Kit.framework/Kit"),
            identifier: "com.example.fatguest.kit",
            teamID: "OLDTEAM999",
            infoPlistData: nil,
            codeResourcesData: nil,
            entitlementsDict: nil,
            session: oldSession,
            signingTime: now
        ).signedData

        let dylibArm64eSigned = try AppleMachOCodeSigner.signUnsignedMachO(
            GuestTestFixture.makeArm64MachO(isExecutable: false, cpuSubtype: 2, installName: "@rpath/libextra.dylib"),
            identifier: "libextra.dylib",
            teamID: "OLDTEAM999",
            infoPlistData: nil,
            codeResourcesData: nil,
            entitlementsDict: nil,
            session: oldSession,
            signingTime: now
        ).signedData
        let dylibFat = GuestTestFixture.makeFatBinary(slices: [
            (0x01000007, 3, GuestTestFixture.makeDummyX86_64Slice()),
            (GuestMachOPatcher.cpuTypeArm64, 2, dylibArm64eSigned)
        ])

        let appPlist = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": "com.example.fatguest",
            "CFBundleExecutable": "FatGuest",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.2",
            "CFBundleVersion": "12",
            "CFBundleSupportedPlatforms": ["iPhoneOS"]
        ], format: .xml, options: 0)
        let fwPlist = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": "com.example.fatguest.kit",
            "CFBundleExecutable": "Kit",
            "CFBundlePackageType": "FMWK"
        ], format: .xml, options: 0)

        let ipaURL = dir.appendingPathComponent("FatGuest.ipa")
        var zip = try NativeZip(ipaURL)
        try zip.add("Payload/FatGuest.app/Info.plist", appPlist)
        try zip.add("Payload/FatGuest.app/FatGuest", mainFat, executable: true)
        try zip.add("Payload/FatGuest.app/Resources/Localizable.strings", Data("\"k\" = \"v\";\n".utf8))
        try zip.add("Payload/FatGuest.app/Frameworks/Kit.framework/Info.plist", fwPlist)
        try zip.add("Payload/FatGuest.app/Frameworks/Kit.framework/Kit", fwSigned, executable: true)
        try zip.add("Payload/FatGuest.app/Frameworks/Kit.framework/kit.txt", Data("kit-asset".utf8))
        try zip.add("Payload/FatGuest.app/Frameworks/libextra.dylib", dylibFat, executable: true)
        try zip.add("Payload/FatGuest.app/PlugIns/Widget.appex/Info.plist", Data("<plist/>".utf8))
        _ = try zip.finish()

        let originalIPABytes = try Data(contentsOf: ipaURL)
        let originalIPASHA256 = NativeZip.digest(originalIPABytes)

        // 1. Import Fat IPA (verifies IPAContainer.inspect supports Fat binaries with arm64 > 1MiB)
        let imported = try await store.importPickedFile(ipaURL, in: ws)
        XCTAssertEqual(imported.bundleID, "com.example.fatguest")
        XCTAssertEqual(imported.sha256, originalIPASHA256)
        XCTAssertTrue(imported.hasSignatureCommand)
        XCTAssertNil(imported.runtime)

        // 2. Team ID mismatch MUST block prepareForRuntime without corrupting store
        do {
            _ = try await store.prepareForRuntime(
                imported,
                in: ws,
                expectedHostTeamID: "WRONGHOST9",
                certificateManager: hostManager,
                now: now
            )
            XCTFail("Expected Team ID mismatch to block prepareForRuntime")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Team ID"))
        }
        let beforePrepare = try await store.preparedRuntime(for: imported, in: ws)
        XCTAssertNil(beforePrepare)

        // 3. Matching Team ID succeeds end-to-end
        let prepared = try await store.prepareForRuntime(
            imported,
            in: ws,
            expectedHostTeamID: "HOSTTEAM11",
            certificateManager: hostManager,
            now: now
        )
        XCTAssertTrue(prepared.runtimeState.patchedToDylib)
        XCTAssertEqual(prepared.runtimeState.resignedTeamID, "HOSTTEAM11")
        XCTAssertEqual(prepared.runtimeState.resignedCDHashSHA256?.count, 64)
        XCTAssertEqual(prepared.runtimeState.nestedBinariesSigned, 2)
        XCTAssertEqual(prepared.runtimeState.appBundleRelativePath, "Runtime/Bundle/FatGuest.app")
        XCTAssertEqual(prepared.runtimeState.executableRelativePath, "Runtime/Bundle/FatGuest.app/FatGuest")
        XCTAssertEqual(prepared.skippedItems, ["PlugIns/Widget.appex"])
        XCTAssertEqual(prepared.patchReport?.extractedFromFat, true)
        XCTAssertEqual(prepared.patchReport?.deduplicatedDylibCount, 1)
        XCTAssertEqual(prepared.verificationReport?.verified, true)

        // Verify isolated Bundle/ and Data/ directories exist
        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: prepared.appBundleURL.path))
        XCTAssertTrue(fm.fileExists(atPath: prepared.executableURL.path))
        for sub in ["Documents", "Library/Preferences", "Library/Caches", "tmp"] {
            var isDir: ObjCBool = false
            let subURL = prepared.dataRootURL.appendingPathComponent(sub)
            XCTAssertTrue(fm.fileExists(atPath: subURL.path, isDirectory: &isDir) && isDir.boolValue, "Missing \(sub)")
        }

        // Verify independent verification passes on final disk Runtime/Bundle/FatGuest.app
        let diskVerify = AppleCodeSignatureVerifier.verifyResignedGuestBundle(
            at: prepared.appBundleURL,
            expectedTeamID: "HOSTTEAM11",
            context: .from(hostManager),
            now: now
        )
        XCTAssertTrue(diskVerify.verified, diskVerify.error ?? "")
        XCTAssertEqual(diskVerify.frameworksVerified.sorted(), ["Frameworks/Kit.framework", "Frameworks/libextra.dylib"])

        // Verify original.ipa is strictly read-only and unchanged!
        try await store.verify(imported, in: ws)
        let exported = try await store.export(imported, in: ws)
        let exportedBytes = try Data(contentsOf: exported.url)
        XCTAssertEqual(NativeZip.digest(exportedBytes), originalIPASHA256)
        XCTAssertEqual(exportedBytes, originalIPABytes)

        // Verify persistence via list(in:) and preparedRuntime(for:in:)
        let reloadedList = try await store.list(in: ws)
        XCTAssertEqual(reloadedList.count, 1)
        XCTAssertEqual(reloadedList[0].runtime, prepared.runtimeState)
        let queried = try await store.preparedRuntime(for: reloadedList[0], in: ws)
        XCTAssertEqual(queried?.appBundleURL.standardizedFileURL, prepared.appBundleURL.standardizedFileURL)
        XCTAssertEqual(queried?.executableURL.standardizedFileURL, prepared.executableURL.standardizedFileURL)
        XCTAssertEqual(queried?.dataRootURL.standardizedFileURL, prepared.dataRootURL.standardizedFileURL)
        XCTAssertEqual(queried?.runtimeState, prepared.runtimeState)
    }

    func testBackwardCompatibleOldRecordJSONWithoutRuntimeField() throws {
        let oldJSON = """
        {
          "id": "11111111-2222-3333-4444-555555555555",
          "importedAt": 1000,
          "origin": "picker",
          "name": "Legacy",
          "bundleID": "com.example.legacy",
          "version": "1.0",
          "build": "1",
          "executable": "Legacy",
          "minimumOS": 1114112,
          "hasSignatureCommand": false,
          "fileCount": 2,
          "byteCount": 1024,
          "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          "matchesBuildRecord": false
        }
        """
        let decoded = try JSONDecoder().decode(IPAContainer.self, from: Data(oldJSON.utf8))
        XCTAssertEqual(decoded.bundleID, "com.example.legacy")
        XCTAssertNil(decoded.runtime)
    }
}
