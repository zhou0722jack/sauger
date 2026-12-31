import XCTest
import Foundation
@testable import SaugerCore

// MARK: - Ephemeral Test Doubles & Synthetic Fixtures (Zero Real Credentials)

private final class Stage4TestIdentityHandle: SigningIdentityHandle, @unchecked Sendable {}

private final class Stage4EphemeralSigningBackend: SigningIdentityBackend, @unchecked Sendable {
    let certDER: Data
    let secretSalt: Data
    var stored: (record: SigningCertificateRecord, persistentRef: Data)?

    init(certDER: Data, secretSalt: Data = Data("stage4-ephemeral-salt".utf8)) {
        self.certDER = certDER
        self.secretSalt = secretSalt
    }

    private func computeSignature(certificateDER: Data, message: Data, algRaw: String) -> Data {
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
            handle: Stage4TestIdentityHandle()
        )
    }

    func persistIdentity(_ parsed: ParsedPKCS12Identity, record: SigningCertificateRecord) throws -> Data {
        Data(("stage4-ref-" + record.sha256Fingerprint).utf8)
    }

    func verifyStoredIdentity(persistentRef: Data, expectedFingerprint: String) throws -> Bool {
        persistentRef == Data(("stage4-ref-" + expectedFingerprint).utf8)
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

private enum Stage4FixtureBuilder {
    static let fifteenCompilerLibsInTopologicalOrder: [String] = [
        "Frameworks/lib_CompilerSwiftSyntax.dylib",
        "Frameworks/lib_CompilerSwiftBasicFormat.dylib",
        "Frameworks/lib_CompilerSwiftDiagnostics.dylib",
        "Frameworks/lib_CompilerSwiftParser.dylib",
        "Frameworks/lib_CompilerSwiftIDEUtils.dylib",
        "Frameworks/lib_CompilerSwiftOperators.dylib",
        "Frameworks/lib_CompilerSwiftParserDiagnostics.dylib",
        "Frameworks/lib_CompilerSwiftSyntaxBuilder.dylib",
        "Frameworks/lib_CompilerSwiftIfConfig.dylib",
        "Frameworks/lib_CompilerSwiftLexicalLookup.dylib",
        "Frameworks/lib_CompilerSwiftSyntaxMacros.dylib",
        "Frameworks/lib_CompilerSwiftSyntaxMacroExpansion.dylib",
        "Frameworks/lib_CompilerSwiftCompilerPluginMessageHandling.dylib",
        "Frameworks/CoreCompiler.framework/CoreCompiler",
        "Frameworks/MobileDevelopmentKit.framework/MobileDevelopmentKit",
    ]

    static let fifteenLibDependencies: [String: [String]] = [
        "Frameworks/lib_CompilerSwiftSyntax.dylib": [],
        "Frameworks/lib_CompilerSwiftBasicFormat.dylib": ["@rpath/lib_CompilerSwiftSyntax.dylib"],
        "Frameworks/lib_CompilerSwiftDiagnostics.dylib": ["@rpath/lib_CompilerSwiftSyntax.dylib"],
        "Frameworks/lib_CompilerSwiftParser.dylib": ["@rpath/lib_CompilerSwiftDiagnostics.dylib", "@rpath/lib_CompilerSwiftSyntax.dylib"],
        "Frameworks/lib_CompilerSwiftIDEUtils.dylib": ["@rpath/lib_CompilerSwiftParser.dylib", "@rpath/lib_CompilerSwiftDiagnostics.dylib", "@rpath/lib_CompilerSwiftSyntax.dylib"],
        "Frameworks/lib_CompilerSwiftOperators.dylib": ["@rpath/lib_CompilerSwiftParser.dylib", "@rpath/lib_CompilerSwiftDiagnostics.dylib", "@rpath/lib_CompilerSwiftSyntax.dylib"],
        "Frameworks/lib_CompilerSwiftParserDiagnostics.dylib": ["@rpath/lib_CompilerSwiftBasicFormat.dylib", "@rpath/lib_CompilerSwiftParser.dylib", "@rpath/lib_CompilerSwiftDiagnostics.dylib", "@rpath/lib_CompilerSwiftSyntax.dylib"],
        "Frameworks/lib_CompilerSwiftSyntaxBuilder.dylib": ["@rpath/lib_CompilerSwiftParserDiagnostics.dylib", "@rpath/lib_CompilerSwiftBasicFormat.dylib", "@rpath/lib_CompilerSwiftParser.dylib", "@rpath/lib_CompilerSwiftDiagnostics.dylib", "@rpath/lib_CompilerSwiftSyntax.dylib"],
        "Frameworks/lib_CompilerSwiftIfConfig.dylib": ["@rpath/lib_CompilerSwiftSyntaxBuilder.dylib", "@rpath/lib_CompilerSwiftOperators.dylib", "@rpath/lib_CompilerSwiftParserDiagnostics.dylib"],
        "Frameworks/lib_CompilerSwiftLexicalLookup.dylib": ["@rpath/lib_CompilerSwiftIfConfig.dylib", "@rpath/lib_CompilerSwiftSyntaxBuilder.dylib"],
        "Frameworks/lib_CompilerSwiftSyntaxMacros.dylib": ["@rpath/lib_CompilerSwiftIfConfig.dylib", "@rpath/lib_CompilerSwiftSyntaxBuilder.dylib"],
        "Frameworks/lib_CompilerSwiftSyntaxMacroExpansion.dylib": ["@rpath/lib_CompilerSwiftSyntaxMacros.dylib", "@rpath/lib_CompilerSwiftIfConfig.dylib"],
        "Frameworks/lib_CompilerSwiftCompilerPluginMessageHandling.dylib": ["@rpath/lib_CompilerSwiftSyntaxMacroExpansion.dylib", "@rpath/lib_CompilerSwiftSyntaxMacros.dylib"],
        "Frameworks/CoreCompiler.framework/CoreCompiler": [
            "@rpath/lib_CompilerSwiftSyntax.dylib",
            "@rpath/lib_CompilerSwiftCompilerPluginMessageHandling.dylib",
            "@rpath/lib_CompilerSwiftLexicalLookup.dylib",
            "@rpath/lib_CompilerSwiftIDEUtils.dylib",
        ],
        "Frameworks/MobileDevelopmentKit.framework/MobileDevelopmentKit": [
            "@rpath/CoreCompiler.framework/CoreCompiler"
        ],
    ]

    private static func appendLE32(_ d: inout Data, _ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }

    private static func appendLE64(_ d: inout Data, _ v: UInt64) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }

    private static func fixedString16(_ s: String) -> Data {
        var bytes = Array(s.utf8.prefix(16))
        if bytes.count < 16 { bytes.append(contentsOf: [UInt8](repeating: 0, count: 16 - bytes.count)) }
        return Data(bytes)
    }

    static func makeArm64Dylib(installName: String, dependencies: [String]) -> Data {
        let pageSize: UInt64 = 0x4000
        let textFileSize: UInt64 = pageSize
        let linkeditFileOff: UInt64 = pageSize
        let linkeditFileSize: UInt64 = 0x200
        let textSectionOffset: UInt32 = 0x3F00

        var loadCmds = Data()
        var ncmds: UInt32 = 0

        // __TEXT
        do {
            var seg = Data()
            appendLE32(&seg, 0x19); appendLE32(&seg, 72 + 80)
            seg.append(fixedString16("__TEXT"))
            appendLE64(&seg, 0); appendLE64(&seg, textFileSize)
            appendLE64(&seg, 0); appendLE64(&seg, textFileSize)
            appendLE32(&seg, 5); appendLE32(&seg, 5)
            appendLE32(&seg, 1); appendLE32(&seg, 0)
            seg.append(fixedString16("__text"))
            seg.append(fixedString16("__TEXT"))
            appendLE64(&seg, UInt64(textSectionOffset)); appendLE64(&seg, 0x40)
            appendLE32(&seg, textSectionOffset); appendLE32(&seg, 2)
            appendLE32(&seg, 0); appendLE32(&seg, 0)
            appendLE32(&seg, 0x80000400); appendLE32(&seg, 0); appendLE32(&seg, 0); appendLE32(&seg, 0)
            loadCmds.append(seg)
            ncmds += 1
        }

        // __LINKEDIT
        do {
            var le = Data()
            appendLE32(&le, 0x19); appendLE32(&le, 72)
            le.append(fixedString16("__LINKEDIT"))
            appendLE64(&le, textFileSize); appendLE64(&le, pageSize)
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
            appendLE32(&bv, 2); appendLE32(&bv, 17 << 16); appendLE32(&bv, (26 << 16) | (5 << 8)); appendLE32(&bv, 0)
            loadCmds.append(bv)
            ncmds += 1
        }

        // LC_ID_DYLIB
        do {
            let bytes = Array(installName.utf8) + [0]
            let raw = 24 + bytes.count
            let aligned = ((raw + 7) / 8) * 8
            var cmd = Data()
            appendLE32(&cmd, 0x0D); appendLE32(&cmd, UInt32(aligned))
            appendLE32(&cmd, 24); appendLE32(&cmd, 2); appendLE32(&cmd, 0x10000); appendLE32(&cmd, 0x10000)
            cmd.append(contentsOf: bytes)
            if aligned > raw { cmd.append(contentsOf: [UInt8](repeating: 0, count: aligned - raw)) }
            loadCmds.append(cmd)
            ncmds += 1
        }

        // LC_LOAD_DYLIB for each dependency
        for dep in dependencies {
            let bytes = Array(dep.utf8) + [0]
            let raw = 24 + bytes.count
            let aligned = ((raw + 7) / 8) * 8
            var cmd = Data()
            appendLE32(&cmd, 0x0C); appendLE32(&cmd, UInt32(aligned))
            appendLE32(&cmd, 24); appendLE32(&cmd, 2); appendLE32(&cmd, 0x10000); appendLE32(&cmd, 0x10000)
            cmd.append(contentsOf: bytes)
            if aligned > raw { cmd.append(contentsOf: [UInt8](repeating: 0, count: aligned - raw)) }
            loadCmds.append(cmd)
            ncmds += 1
        }

        var binary = Data()
        appendLE32(&binary, 0xFEEDFACF)
        appendLE32(&binary, 0x0100000C)
        appendLE32(&binary, 0)
        appendLE32(&binary, 6) // MH_DYLIB
        appendLE32(&binary, ncmds)
        appendLE32(&binary, UInt32(loadCmds.count))
        appendLE32(&binary, 0x00100085)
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

    static func readRPaths(of machO: Data) -> [String] {
        let ncmds = Int(machO.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 16, as: UInt32.self)) })
        var off = 32
        var rpaths = [String]()
        for _ in 0..<ncmds {
            let cmd = machO.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: off, as: UInt32.self)) }
            let size = Int(machO.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: off + 4, as: UInt32.self)) })
            if cmd == 0x8000001C {
                let nameOff = Int(machO.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: off + 8, as: UInt32.self)) })
                let slice = machO[(off + nameOff)..<(off + size)].prefix { $0 != 0 }
                if let s = String(bytes: slice, encoding: .utf8) {
                    rpaths.append(s)
                }
            }
            off += size
        }
        return rpaths
    }

    static func makeCertificateDER(cn: String, ou: String, serial: [UInt8], keyTag: String, now: Date) -> Data {
        func name(cn: String, org: String?, ou: String?) -> [UInt8] {
            var body = [UInt8]()
            body += AppleDER.set(AppleDER.sequence(AppleDER.oid([0x55, 0x04, 0x03]) + AppleDER.utf8String(cn)))
            if let org { body += AppleDER.set(AppleDER.sequence(AppleDER.oid([0x55, 0x04, 0x0A]) + AppleDER.utf8String(org))) }
            if let ou { body += AppleDER.set(AppleDER.sequence(AppleDER.oid([0x55, 0x04, 0x0B]) + AppleDER.utf8String(ou))) }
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
        let sigAlg = AppleDER.sequence(AppleDER.oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B]) + AppleDER.null())
        let issuer = name(cn: "Apple Worldwide Developer Relations Stage4 Test CA", org: "Apple Inc.", ou: nil)
        let validity = AppleDER.sequence(genTime(now.addingTimeInterval(-3600)) + genTime(now.addingTimeInterval(86_400 * 180)))
        let subject = name(cn: cn, org: "Stage4 Ephemeral Org", ou: ou)
        let pubAlg = AppleDER.sequence(AppleDER.oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]) + AppleDER.null())
        let pubBits = AppleDER.tlv(0x03, [0x00] + Array(keyTag.utf8))
        let spki = AppleDER.sequence(pubAlg + pubBits)
        var exts = [UInt8]()
        exts += AppleDER.sequence(AppleDER.oid([0x55, 0x1D, 0x0F]) + AppleDER.octetString(AppleDER.tlv(0x03, [0x07, 0x80])))
        exts += AppleDER.sequence(AppleDER.oid([0x55, 0x1D, 0x25]) + AppleDER.octetString(AppleDER.sequence(AppleDER.oid([0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x03]))))
        let tbs = AppleDER.sequence(version + serialTLV + sigAlg + issuer + validity + subject + spki + AppleDER.tlv(0xA3, AppleDER.sequence(exts)))
        return Data(AppleDER.sequence(tbs + sigAlg + AppleDER.tlv(0x03, [0x00, 0xAA, 0xBB])))
    }

    static func makeZipArchive(files: [String: Data], at url: URL) throws {
        let crcTable: [UInt32] = (0..<256).map { i in
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) == 1 ? (c >> 1) ^ 0xEDB88320 : c >> 1 }
            return c
        }
        func crc32(_ data: Data) -> UInt32 {
            ~data.reduce(UInt32.max) { ($0 >> 8) ^ crcTable[Int(UInt8(truncatingIfNeeded: $0) ^ $1)] }
        }
        func u16(_ d: inout Data, _ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func u32(_ d: inout Data, _ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }

        var body = Data()
        var central = Data()
        var count: UInt16 = 0
        for rel in files.keys.sorted() {
            guard let content = files[rel] else { continue }
            let name = Data(rel.utf8)
            let crc = crc32(content)
            let offset = UInt32(body.count)
            let mode: UInt32 = rel.hasPrefix("Frameworks/") ? 0o100755 : 0o100644

            var hdr = Data()
            u16(&hdr, 20); u16(&hdr, 0x0800); u16(&hdr, 0)
            u16(&hdr, 0); u16(&hdr, 33)
            u32(&hdr, crc)
            u32(&hdr, UInt32(content.count)); u32(&hdr, UInt32(content.count))
            u16(&hdr, UInt16(name.count)); u16(&hdr, 0)

            u32(&body, 0x04034B50); body.append(hdr); body.append(name); body.append(content)

            u32(&central, 0x02014B50); u16(&central, 0x0314); central.append(hdr)
            u16(&central, 0); u16(&central, 0); u16(&central, 0)
            u32(&central, mode << 16); u32(&central, offset); central.append(name)
            count += 1
        }
        let cdOffset = UInt32(body.count)
        let cdSize = UInt32(central.count)
        body.append(central)
        u32(&body, 0x06054B50); u32(&body, 0)
        u16(&body, count); u16(&body, count)
        u32(&body, cdSize); u32(&body, cdOffset); u16(&body, 0)
        try body.write(to: url, options: .atomic)
    }

    static func buildNativeCompilerComponentZip(
        at zipURL: URL,
        declaredLibraries: [String] = fifteenCompilerLibsInTopologicalOrder,
        includeNativeToolchain: Bool = true
    ) throws {
        var files = [String: Data]()
        let manifest: [String: Any] = [
            "format": "sauger.component.toolchain/v1",
            "id": "official.ios-native-compiler",
            "name": "iOS 原生编译器 (Stage 4 Test)",
            "version": "0.11.4",
            "summary": "测试用 15 库侧载原生编译器组件",
            "min_sauger_version": "1.2.0",
            "requires_host": ["keychain_sign", "native_dylib_resign"],
            "dependencies": [],
            "permissions": ["workspace_read", "workspace_write", "keychain_sign"],
            "secrets": [],
            "checksums": "checksums.sha256",
            "toolchain": [
                "role": "native_dylib",
                "languages": ["swift", "c", "cpp", "objc", "objcpp"],
                "libraries": declaredLibraries,
                "native_toolchain": "NativeToolchain",
            ],
        ]
        files["sauger.toolchain.json"] = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        files["LICENSE"] = Data("MIT License - Ephemeral Stage 4 Test Fixture\n".utf8)

        for rel in fifteenCompilerLibsInTopologicalOrder {
            let installName = "@rpath/" + String(rel.dropFirst("Frameworks/".count))
            let deps = fifteenLibDependencies[rel] ?? []
            files[rel] = makeArm64Dylib(installName: installName, dependencies: deps)
        }

        if includeNativeToolchain {
            files["NativeToolchain/swift/clang/include/stddef.h"] = Data("typedef unsigned long size_t;\n".utf8)
            files["NativeToolchain/swift/shims/module.modulemap"] = Data("module SwiftShims {}\n".utf8)
            files["NativeToolchain/swift/module.modulemap"] = Data("module SwiftOverlay {}\n".utf8)
            files["NativeToolchain/lib/libclang_rt.ios.a"] = Data("!<arch>\n".utf8)
        }

        let checksumLines = files.keys.sorted().map { rel in
            "\(AppleCodeSigningDigest.sha256Hex(files[rel]!))  \(rel)"
        }.joined(separator: "\n") + "\n"
        files["checksums.sha256"] = Data(checksumLines.utf8)

        try makeZipArchive(files: files, at: zipURL)
    }

    /// Synthesizes a standard OpenSSL 3.x style PKCS#12 PFX using PBES2 + PBKDF2 + chosen cipher + MAC hash,
    /// optionally using BER indefinite-length (0x80 ... 00 00) and constructed OCTET STRING chunks.
    static func makeSyntheticPBES2PKCS12(
        certDER: [UInt8],
        privateKeyInfoDER: [UInt8],
        password: String,
        prf: PKCS12CompatTranscoder.HashAlgorithm = .sha256,
        macHash: PKCS12CompatTranscoder.HashAlgorithm = .sha256,
        cipher: PKCS12CompatTranscoder.CipherKind = .aes256CBC,
        iterations: Int = 2048,
        useIndefiniteBER: Bool = false
    ) throws -> Data {
        let oidPKCS7Data: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x01]
        let oidPKCS7EncryptedData: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x06]
        let oidPBES2: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05, 0x0D]
        let oidPBKDF2: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05, 0x0C]
        let oidPKCS8ShroudedKeyBag: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x02]
        let oidCertBag: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x03]
        let oidX509Cert: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x16, 0x01]
        let oidLocalKeyID: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x15]
        let oidFriendlyName: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x14]

        func hmacOID(_ h: PKCS12CompatTranscoder.HashAlgorithm) -> [UInt8] {
            switch h {
            case .sha1: return [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x02, 0x07]
            case .sha256: return [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x02, 0x09]
            case .sha384: return [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x02, 0x0A]
            case .sha512: return [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x02, 0x0B]
            }
        }
        func digestOID(_ h: PKCS12CompatTranscoder.HashAlgorithm) -> [UInt8] {
            switch h {
            case .sha1: return [0x2B, 0x0E, 0x03, 0x02, 0x1A]
            case .sha256: return [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01]
            case .sha384: return [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x02]
            case .sha512: return [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x03]
            }
        }
        func cipherOID(_ c: PKCS12CompatTranscoder.CipherKind) -> [UInt8] {
            switch c {
            case .aes128CBC: return [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x01, 0x02]
            case .aes192CBC: return [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x01, 0x16]
            case .aes256CBC: return [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x01, 0x2A]
            case .desEDE3CBC: return [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x03, 0x07]
            }
        }
        func indef(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
            [tag, 0x80] + body + [0x00, 0x00]
        }

        let pwUTF8 = Array(password.utf8)
        let bmpPw: [UInt8] = password.isEmpty
            ? [0x00, 0x00]
            : password.utf16.flatMap { [UInt8(($0 >> 8) & 0xFF), UInt8($0 & 0xFF)] } + [0x00, 0x00]

        let keyIDAttr = AppleDER.sequence(
            AppleDER.oid(oidLocalKeyID) + AppleDER.set(AppleDER.octetString([0x01, 0x02, 0x03, 0x04]))
        )
        let friendlyBMP: [UInt8] = "Stage4Test".utf16.flatMap { [UInt8(($0 >> 8) & 0xFF), UInt8($0 & 0xFF)] }
        let friendlyAttr = AppleDER.sequence(
            AppleDER.oid(oidFriendlyName) + AppleDER.set(AppleDER.tlv(0x1E, friendlyBMP))
        )
        let attrs = AppleDER.set(keyIDAttr + friendlyAttr)

        func makePBES2AlgAndEncrypt(_ plaintext: [UInt8], salt: [UInt8], iv: [UInt8]) throws -> ([UInt8], [UInt8]) {
            let derivedKey = PKCS12CompatTranscoder.pbkdf2(
                hash: prf,
                password: pwUTF8,
                salt: salt,
                iterations: iterations,
                keyLength: cipher.keyLength
            )
            let ct = try PKCS12CompatTranscoder.cbcEncrypt(cipher: cipher, key: derivedKey, iv: iv, plaintext: plaintext)
            let prfAlg = AppleDER.sequence(AppleDER.oid(hmacOID(prf)) + AppleDER.null())
            let kdfParams = AppleDER.sequence(AppleDER.octetString(salt) + AppleDER.integer(Int64(iterations)) + prfAlg)
            let kdfAlg = AppleDER.sequence(AppleDER.oid(oidPBKDF2) + kdfParams)
            let encAlg = AppleDER.sequence(AppleDER.oid(cipherOID(cipher)) + AppleDER.octetString(iv))
            let pbes2 = AppleDER.sequence(AppleDER.oid(oidPBES2) + AppleDER.sequence(kdfAlg + encAlg))
            return (pbes2, ct)
        }

        let certSalt: [UInt8] = [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88]
        let certIV = [UInt8](repeating: 0x3A, count: cipher.blockSize)
        let certBagVal = AppleDER.sequence(
            AppleDER.oid(oidX509Cert) + AppleDER.tlv(0xA0, AppleDER.octetString(certDER))
        )
        let certSafeContents = AppleDER.sequence(
            AppleDER.sequence(AppleDER.oid(oidCertBag) + AppleDER.tlv(0xA0, certBagVal) + attrs)
        )
        let (certAlgDER, certCT) = try makePBES2AlgAndEncrypt(certSafeContents, salt: certSalt, iv: certIV)
        let encryptedContentField: [UInt8]
        if useIndefiniteBER {
            let split = certCT.count / 2
            let chunk1 = AppleDER.octetString(Array(certCT[..<split]))
            let chunk2 = AppleDER.octetString(Array(certCT[split...]))
            encryptedContentField = indef(0xA0, chunk1 + chunk2)
        } else {
            encryptedContentField = AppleDER.tlv(0x80, certCT)
        }
        let certECI = AppleDER.sequence(AppleDER.oid(oidPKCS7Data) + certAlgDER + encryptedContentField)
        let certED = useIndefiniteBER
            ? indef(0x30, AppleDER.integer(0) + certECI)
            : AppleDER.sequence(AppleDER.integer(0) + certECI)
        let certsCI = useIndefiniteBER
            ? indef(0x30, AppleDER.oid(oidPKCS7EncryptedData) + indef(0xA0, certED))
            : AppleDER.sequence(AppleDER.oid(oidPKCS7EncryptedData) + AppleDER.tlv(0xA0, certED))

        let keySalt: [UInt8] = [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x01, 0x02]
        let keyIV = [UInt8](repeating: 0x5C, count: cipher.blockSize)
        let (keyAlgDER, keyCT) = try makePBES2AlgAndEncrypt(privateKeyInfoDER, salt: keySalt, iv: keyIV)
        let epki = AppleDER.sequence(keyAlgDER + AppleDER.octetString(keyCT))
        let keySafeContents = AppleDER.sequence(
            AppleDER.sequence(AppleDER.oid(oidPKCS8ShroudedKeyBag) + AppleDER.tlv(0xA0, epki) + attrs)
        )
        let keysCI = AppleDER.sequence(
            AppleDER.oid(oidPKCS7Data) + AppleDER.tlv(0xA0, AppleDER.octetString(keySafeContents))
        )

        let authSafeBytes = AppleDER.sequence(certsCI + keysCI)
        let authSafeOctet = useIndefiniteBER
            ? indef(0x24, AppleDER.octetString(Array(authSafeBytes[..<(authSafeBytes.count / 2)]))
                + AppleDER.octetString(Array(authSafeBytes[(authSafeBytes.count / 2)...])))
            : AppleDER.octetString(authSafeBytes)
        let authSafeCI = useIndefiniteBER
            ? indef(0x30, AppleDER.oid(oidPKCS7Data) + indef(0xA0, authSafeOctet))
            : AppleDER.sequence(AppleDER.oid(oidPKCS7Data) + AppleDER.tlv(0xA0, authSafeOctet))

        let macSalt: [UInt8] = [0x91, 0x82, 0x73, 0x64, 0x55, 0x46, 0x37, 0x28]
        let macKey = PKCS12CompatTranscoder.pkcs12KDF(
            hash: macHash,
            id: 3,
            bmpPassword: bmpPw,
            salt: macSalt,
            iterations: iterations,
            outputLength: macHash.digestLength
        )
        let macDigest = PKCS12CompatTranscoder.hmac(hash: macHash, key: macKey, message: authSafeBytes)
        let digestInfo = AppleDER.sequence(
            AppleDER.sequence(AppleDER.oid(digestOID(macHash)) + AppleDER.null()) + AppleDER.octetString(macDigest)
        )
        let macData = AppleDER.sequence(
            digestInfo + AppleDER.octetString(macSalt) + AppleDER.integer(Int64(iterations))
        )

        let pfx = useIndefiniteBER
            ? indef(0x30, AppleDER.integer(3) + authSafeCI + macData)
            : AppleDER.sequence(AppleDER.integer(3) + authSafeCI + macData)
        return Data(pfx)
    }
}

// MARK: - Stage 4 Tests

final class Stage4NativeDylibAndPKCS12Tests: XCTestCase {
    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sauger-stage4-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeComponentCore(in root: URL) -> ComponentCore {
        let docs = root.appendingPathComponent("Documents", isDirectory: true)
        let support = root.appendingPathComponent("Support", isDirectory: true)
        let allHosts: [HostCapabilityStatus] = ComponentHostCapability.allCases.map {
            HostCapabilityStatus(capability: $0, available: true, detail: "test")
        }
        return ComponentCore(
            documentsDirectory: docs,
            supportDirectory: support,
            secretVault: ComponentSecretVault(backend: InMemoryComponentSecretBackend()),
            hostCapabilitiesProvider: { allHosts }
        )
    }

    private func makeSigningManager(teamID: String, now: Date) throws -> SigningCertificateManager {
        let cert = Stage4FixtureBuilder.makeCertificateDER(
            cn: "Apple Development: Stage4 Signer (\(teamID))",
            ou: teamID,
            serial: [0x01, 0x23, 0x45, 0x67],
            keyTag: "stage4-key-\(teamID)",
            now: now
        )
        let backend = Stage4EphemeralSigningBackend(certDER: cert)
        let mgr = SigningCertificateManager(backend: backend)
        _ = try mgr.importPKCS12(data: Data("ephemeral".utf8), password: "pw", fileName: "test.p12", now: now)
        return mgr
    }

    private func makeProbe(
        compiled: Bool = true,
        hostGetTaskAllow: Bool? = true,
        hostTeamID: String? = "TEAM4STAGE"
    ) -> LiveProcessProbeReport {
        LiveProcessProbeReport(
            compiledWithLiveProcess: compiled,
            stage: compiled ? "phase3_ready" : "disabled",
            launchedNativeBinary: false,
            hostBundleID: "com.sauger.test",
            expectedExtensionBundleID: "com.sauger.test.LiveProcess",
            extensionBundleExists: compiled,
            extensionExecutableExists: compiled,
            extensionBundleID: compiled ? "com.sauger.test.LiveProcess" : "",
            extensionPointID: "com.apple.ar.viewer",
            nsExtensionClassAvailable: compiled,
            extensionResolved: compiled,
            extensionResolveError: nil,
            hostGetTaskAllow: hostGetTaskAllow,
            hostTeamID: hostTeamID,
            hostApplicationIdentifier: hostTeamID.map { "\($0).com.sauger.test" },
            extensionGetTaskAllow: hostGetTaskAllow,
            canAttemptPing: compiled,
            diagnostics: [],
            checkedAt: Date()
        )
    }

    // MARK: - 1. NativeDylib Manifest Validation

    func testNativeDylibManifestValidation() throws {
        // Missing native_dylib_resign in requires_host -> rejected
        let missingHostJSON = """
        {
          "format": "sauger.component.toolchain/v1",
          "id": "test.native.badhost",
          "name": "Bad Host",
          "version": "1.0.0",
          "summary": "missing host capability",
          "min_sauger_version": "1.2.0",
          "requires_host": ["keychain_sign"],
          "toolchain": {
            "role": "native_dylib",
            "libraries": ["Frameworks/lib_a.dylib"]
          }
        }
        """
        XCTAssertThrowsError(try ComponentManifest.decode(from: Data(missingHostJSON.utf8), expectedFileName: "sauger.toolchain.json"))

        // Empty libraries -> rejected
        let emptyLibsJSON = """
        {
          "format": "sauger.component.toolchain/v1",
          "id": "test.native.emptylibs",
          "name": "Empty Libs",
          "version": "1.0.0",
          "summary": "empty libraries",
          "min_sauger_version": "1.2.0",
          "requires_host": ["keychain_sign", "native_dylib_resign"],
          "toolchain": {
            "role": "native_dylib",
            "libraries": []
          }
        }
        """
        XCTAssertThrowsError(try ComponentManifest.decode(from: Data(emptyLibsJSON.utf8), expectedFileName: "sauger.toolchain.json"))

        // Traversal in native_toolchain -> rejected
        let traversalJSON = """
        {
          "format": "sauger.component.toolchain/v1",
          "id": "test.native.traversal",
          "name": "Traversal",
          "version": "1.0.0",
          "summary": "path traversal",
          "min_sauger_version": "1.2.0",
          "requires_host": ["keychain_sign", "native_dylib_resign"],
          "toolchain": {
            "role": "native_dylib",
            "libraries": ["Frameworks/lib_a.dylib"],
            "native_toolchain": "../Outside"
          }
        }
        """
        XCTAssertThrowsError(try ComponentManifest.decode(from: Data(traversalJSON.utf8), expectedFileName: "sauger.toolchain.json"))

        // Valid libraries + native_toolchain -> accepted
        let validJSON = """
        {
          "format": "sauger.component.toolchain/v1",
          "id": "test.native.valid",
          "name": "Valid Native Dylib",
          "version": "0.11.4",
          "summary": "valid native_dylib manifest",
          "min_sauger_version": "1.2.0",
          "requires_host": ["keychain_sign", "native_dylib_resign"],
          "toolchain": {
            "role": "native_dylib",
            "languages": ["swift", "c"],
            "libraries": ["Frameworks/lib_a.dylib"],
            "native_toolchain": "NativeToolchain"
          }
        }
        """
        let decoded = try ComponentManifest.decode(from: Data(validJSON.utf8), expectedFileName: "sauger.toolchain.json")
        XCTAssertEqual(decoded.toolchain?.role, .nativeDylib)
        XCTAssertEqual(decoded.toolchain?.libraries, ["Frameworks/lib_a.dylib"])
        XCTAssertEqual(decoded.toolchain?.nativeToolchain, "NativeToolchain")
        XCTAssertTrue(decoded.referencedFilePaths.contains("Frameworks/lib_a.dylib"))
        XCTAssertTrue(decoded.referencedFlexiblePaths.contains("NativeToolchain"))
    }

    // MARK: - 2. Fail-Closed Precondition Blocking

    func testNativeDylibLoaderBlocksMissingGetTaskAllowTeamMismatchAndTampering() throws {
        let root = try makeTempDir("fail-closed")
        let core = makeComponentCore(in: root)
        let now = Date()
        let zipURL = root.appendingPathComponent("compiler.zip")
        try Stage4FixtureBuilder.buildNativeCompilerComponentZip(at: zipURL)
        _ = try core.installArchive(at: zipURL)

        let mgrTeamA = try makeSigningManager(teamID: "TEAM4STAGE", now: now)
        let mgrTeamB = try makeSigningManager(teamID: "OTHERTEAM9", now: now)

        final class Counter: @unchecked Sendable { var calls = 0 }
        let loadCounter = Counter()
        let neverCalledLoader: @Sendable ([String]) throws -> Void = { _ in
            loadCounter.calls += 1
        }

        // Case A: SAUGER_LIVE_PROCESS disabled
        let disabledLoader = NativeDylibToolchainLoader(
            componentCore: core,
            certificateManager: mgrTeamA,
            liveProcessCompiledProvider: { false },
            probeProvider: { self.makeProbe(compiled: false, hostGetTaskAllow: true, hostTeamID: "TEAM4STAGE") },
            loadLibrariesHandler: neverCalledLoader
        )
        XCTAssertThrowsError(try disabledLoader.prepareAndLoad(now: now)) { err in
            XCTAssertTrue(err.localizedDescription.contains("SAUGER_LIVE_PROCESS"))
        }
        XCTAssertEqual(loadCounter.calls, 0)

        // Case B: get-task-allow == false
        let noGTALoader = NativeDylibToolchainLoader(
            componentCore: core,
            certificateManager: mgrTeamA,
            liveProcessCompiledProvider: { true },
            probeProvider: { self.makeProbe(compiled: true, hostGetTaskAllow: false, hostTeamID: "TEAM4STAGE") },
            loadLibrariesHandler: neverCalledLoader
        )
        XCTAssertThrowsError(try noGTALoader.prepareAndLoad(now: now)) { err in
            XCTAssertTrue(err.localizedDescription.contains("get-task-allow"))
        }
        XCTAssertEqual(loadCounter.calls, 0)

        // Case C: Team ID mismatch
        let mismatchLoader = NativeDylibToolchainLoader(
            componentCore: core,
            certificateManager: mgrTeamB,
            liveProcessCompiledProvider: { true },
            probeProvider: { self.makeProbe(compiled: true, hostGetTaskAllow: true, hostTeamID: "TEAM4STAGE") },
            loadLibrariesHandler: neverCalledLoader
        )
        XCTAssertThrowsError(try mismatchLoader.prepareAndLoad(now: now)) { err in
            XCTAssertTrue(err.localizedDescription.contains("Team ID"))
        }
        XCTAssertEqual(loadCounter.calls, 0)

        // Case D: Disk tampering of one dylib immediately blocks dlopen
        let installDir = core.installer.installDirectory(domain: .toolchain, id: "official.ios-native-compiler")
        let victimDylib = installDir.appendingPathComponent("Frameworks/lib_CompilerSwiftSyntax.dylib")
        var raw = try Data(contentsOf: victimDylib)
        raw.append(0xFF)
        try raw.write(to: victimDylib, options: .atomic)

        let tamperedLoader = NativeDylibToolchainLoader(
            componentCore: core,
            certificateManager: mgrTeamA,
            liveProcessCompiledProvider: { true },
            probeProvider: { self.makeProbe(compiled: true, hostGetTaskAllow: true, hostTeamID: "TEAM4STAGE") },
            loadLibrariesHandler: neverCalledLoader
        )
        XCTAssertThrowsError(try tamperedLoader.prepareAndLoad(now: now)) { err in
            XCTAssertTrue(err.localizedDescription.contains("篡改") || err.localizedDescription.contains("修改") || err.localizedDescription.contains("暂停"))
        }
        XCTAssertEqual(loadCounter.calls, 0)
    }

    // MARK: - 3. 15-Library Topological Resign, Independent Verification, Cache Hit & NativeToolchain Fallback

    func testNativeDylibLoaderFifteenLibTopologicalResignVerifyCacheReuseAndToolchainFallback() throws {
        let root = try makeTempDir("happy-path")
        let core = makeComponentCore(in: root)
        let now = Date()
        let teamID = "TEAM4STAGE"
        let mgr = try makeSigningManager(teamID: teamID, now: now)

        // Intentionally shuffle the manifest libraries order to verify topological sorting restores DAG order!
        var shuffled = Stage4FixtureBuilder.fifteenCompilerLibsInTopologicalOrder
        shuffled.reverse()
        let zipURL = root.appendingPathComponent("official.ios-native-compiler-0.11.4.zip")
        try Stage4FixtureBuilder.buildNativeCompilerComponentZip(at: zipURL, declaredLibraries: shuffled)
        _ = try core.installArchive(at: zipURL)

        final class MockBridgeState: @unchecked Sendable {
            var loaded = false
            var loadCalls = 0
            var lastPaths = [String]()
            var lastStepPayload: String?
        }
        let bridge = MockBridgeState()

        let loader = NativeDylibToolchainLoader(
            componentCore: core,
            certificateManager: mgr,
            liveProcessCompiledProvider: { true },
            probeProvider: { self.makeProbe(compiled: true, hostGetTaskAllow: true, hostTeamID: teamID) },
            loadLibrariesHandler: { paths in
                bridge.loadCalls += 1
                bridge.lastPaths = paths
                bridge.loaded = true
            },
            isLoadedHandler: { bridge.loaded },
            stepHandler: { payload in
                bridge.lastStepPayload = payload
                return #"{"ok":true,"stage":"MDKPhaseEngine / CCJobGetTypeID (native_dylib)","diagnostics":"动态编译器组件测试通过"}"#
            }
        )

        // Before loading: SimulatorCapabilityReport reports installed & readyToLoad
        let capBefore = SimulatorCapabilityReport.inspect(
            certificateManager: mgr,
            nativeDylibLoader: loader,
            now: now
        )
        XCTAssertTrue(capBefore.nativeCompilerLinked)
        XCTAssertTrue(capBefore.nativeCompilerSummary.contains("待首次编译时自动"))

        // First load: cache miss -> resigns & independently verifies all 15 libraries
        let first = try loader.prepareAndLoad(now: now)
        XCTAssertFalse(first.reusedCache)
        XCTAssertEqual(first.resignedCount, 15)
        XCTAssertEqual(first.verifiedCount, 15)
        XCTAssertEqual(first.orderedRelativeLibraries.count, 15)
        XCTAssertEqual(bridge.loadCalls, 1)
        XCTAssertEqual(bridge.lastPaths.count, 15)

        // Verify strict topological ordering: every library's internal @rpath deps appear earlier!
        let posByRel = Dictionary(uniqueKeysWithValues: first.orderedRelativeLibraries.enumerated().map { ($1, $0) })
        for (lib, deps) in Stage4FixtureBuilder.fifteenLibDependencies {
            guard let libPos = posByRel[lib] else {
                XCTFail("Missing \(lib)")
                continue
            }
            for dep in deps {
                let depRel = "Frameworks/" + String(dep.dropFirst("@rpath/".count))
                guard let depPos = posByRel[depRel] else {
                    XCTFail("Missing dep \(depRel)")
                    continue
                }
                XCTAssertLessThan(depPos, libPos, "\(depRel) must load before \(lib)")
            }
        }
        XCTAssertEqual(first.orderedRelativeLibraries.first, "Frameworks/lib_CompilerSwiftSyntax.dylib")
        XCTAssertEqual(first.orderedRelativeLibraries.last, "Frameworks/MobileDevelopmentKit.framework/MobileDevelopmentKit")

        // Verify every cached Mach-O has valid Keychain signature AND proper @loader_path LC_RPATH!
        let verifyCtx = AppleCodeSignatureVerifier.VerifierContext.from(mgr)
        for (rel, cachedURL) in zip(first.orderedRelativeLibraries, first.orderedCachedLibraries) {
            let signedData = try Data(contentsOf: cachedURL)
            let rpaths = Stage4FixtureBuilder.readRPaths(of: signedData)
            if rel.contains(".framework/") {
                XCTAssertTrue(rpaths.contains("@loader_path/.."), "\(rel) must include @loader_path/..")
            } else {
                XCTAssertTrue(rpaths.contains("@loader_path"), "\(rel) must include @loader_path")
            }
            let expectedIdent: String
            if rel.contains("CoreCompiler.framework") {
                expectedIdent = "CoreCompiler"
            } else if rel.contains("MobileDevelopmentKit.framework") {
                expectedIdent = "MobileDevelopmentKit"
            } else {
                expectedIdent = (rel as NSString).lastPathComponent
            }
            let check = AppleCodeSignatureVerifier.verifyStandaloneDylib(
                signedData,
                expectedIdentifier: expectedIdent,
                expectedTeamID: teamID,
                context: verifyCtx,
                now: now
            )
            XCTAssertTrue(check.verified, "\(rel) failed standalone verify: \(check.error ?? "")")
        }

        // Invoke bridge step & verify capability report switches to .loaded
        let probeResp = try loader.invoke(["route": "probe"], now: now)
        XCTAssertEqual(probeResp["ok"] as? Bool, true)
        XCTAssertNotNil(bridge.lastStepPayload)

        let capAfter = SimulatorCapabilityReport.inspect(
            certificateManager: mgr,
            nativeDylibLoader: loader,
            now: now
        )
        XCTAssertTrue(capAfter.nativeCompilerLinked)
        XCTAssertTrue(capAfter.nativeCompilerSummary.contains("已动态加载"))

        // Second loader instance (simulating cold app restart): verifies and REUSES cache!
        bridge.loaded = false
        let loaderRestarted = NativeDylibToolchainLoader(
            componentCore: core,
            certificateManager: mgr,
            liveProcessCompiledProvider: { true },
            probeProvider: { self.makeProbe(compiled: true, hostGetTaskAllow: true, hostTeamID: teamID) },
            loadLibrariesHandler: { paths in
                bridge.loadCalls += 1
                bridge.lastPaths = paths
                bridge.loaded = true
            },
            isLoadedHandler: { bridge.loaded }
        )
        let second = try loaderRestarted.prepareAndLoad(now: now)
        XCTAssertTrue(second.reusedCache)
        XCTAssertEqual(second.resignedCount, 0)
        XCTAssertEqual(second.verifiedCount, 15)
        XCTAssertEqual(bridge.loadCalls, 2)

        // NativeEnvironment.resolveToolsDirectory fallback when Bundle.main lacks NativeToolchain
        let emptyBundle = root.appendingPathComponent("EmptyBundle.app", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyBundle, withIntermediateDirectories: true)
        let resolvedFallback = NativeEnvironment.resolveToolsDirectory(bundleURL: emptyBundle, componentLoader: loader)
        XCTAssertEqual(
            resolvedFallback.standardizedFileURL.resolvingSymlinksInPath().path,
            first.nativeToolchainDirectory?.standardizedFileURL.resolvingSymlinksInPath().path
        )
        let env = NativeEnvironment(tools: resolvedFallback, sdk: root, scratch: root)
        XCTAssertTrue(env.missing.isEmpty, "Fallback NativeToolchain should satisfy all required files: \(env.missing)")

        // When Bundle.main HAS NativeToolchain, prefer bundled copy (full -Nyxian build unchanged)
        let fullBundle = root.appendingPathComponent("FullBundle.app", isDirectory: true)
        let bundledNT = fullBundle.appendingPathComponent("NativeToolchain", isDirectory: true)
        for rel in ["swift/clang/include/stddef.h", "swift/shims/module.modulemap", "swift/module.modulemap", "lib/libclang_rt.ios.a"] {
            let dst = bundledNT.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("ok".utf8).write(to: dst)
        }
        let resolvedBundled = NativeEnvironment.resolveToolsDirectory(bundleURL: fullBundle, componentLoader: loader)
        XCTAssertEqual(
            resolvedBundled.standardizedFileURL.resolvingSymlinksInPath().path,
            bundledNT.standardizedFileURL.resolvingSymlinksInPath().path
        )
    }

    // MARK: - 4. PKCS12CompatTranscoder Tests (PBES2 + AES-256-CBC + SHA-256 MAC & Variants)

    func testPKCS12CompatTranscoderPBES2AES256SHA256AndWrongPasswordAndCorruptData() throws {
        let now = Date()
        let certDER = Array(Stage4FixtureBuilder.makeCertificateDER(
            cn: "Apple Development: PKCS12 Test",
            ou: "TEAM12P12X",
            serial: [0x09, 0x08, 0x07],
            keyTag: "pkcs12-pubkey",
            now: now
        ))
        // Minimal valid DER PrivateKeyInfo SEQUENCE { version=0, algID, privateKey OCTET STRING }
        let pkiDER = AppleDER.sequence(
            AppleDER.integer(0)
                + AppleDER.sequence(AppleDER.oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]) + AppleDER.null())
                + AppleDER.octetString([0x30, 0x06, 0x02, 0x01, 0x00, 0x02, 0x01, 0x01])
        )

        // 1. OpenSSL 3.x default profile: PBES2 + PBKDF2(HMAC-SHA256, 2048) + AES-256-CBC + SHA-256 MAC (DER & indefinite BER)
        for indefinite in [false, true] {
            let modernP12 = try Stage4FixtureBuilder.makeSyntheticPBES2PKCS12(
                certDER: certDER,
                privateKeyInfoDER: pkiDER,
                password: "TestPassword!2026",
                prf: .sha256,
                macHash: .sha256,
                cipher: .aes256CBC,
                iterations: 2048,
                useIndefiniteBER: indefinite
            )

            // Correct password -> transcodes cleanly to legacy 3DES-CBC + SHA-1 MAC PKCS#12
            let legacyP12 = try PKCS12CompatTranscoder.transcodeToAppleCompatiblePKCS12(
                data: modernP12,
                password: "TestPassword!2026"
            )
            XCTAssertGreaterThan(legacyP12.count, 100)
            // Verify output contains legacy pbeWithSHA1And3-KeyTripleDES-CBC OID (1.2.840.113549.1.12.1.3) and SHA-1 OID
            let oid3DES = Data([0x06, 0x0A, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x01, 0x03])
            let oidSHA1 = Data([0x06, 0x05, 0x2B, 0x0E, 0x03, 0x02, 0x1A])
            XCTAssertNotNil(legacyP12.range(of: oid3DES))
            XCTAssertNotNil(legacyP12.range(of: oidSHA1))

            // Round-trip: legacy output can itself be decoded and re-transcoded with the same password
            let roundTrip = try PKCS12CompatTranscoder.transcodeToAppleCompatiblePKCS12(
                data: legacyP12,
                password: "TestPassword!2026",
                outputPassword: "ephemeral-out-pass"
            )
            // And wrong password against the output throws .wrongPassword
            XCTAssertThrowsError(
                try PKCS12CompatTranscoder.transcodeToAppleCompatiblePKCS12(data: roundTrip, password: "TestPassword!2026")
            ) { error in
                XCTAssertEqual(error as? PKCS12TranscodeError, .wrongPassword)
                XCTAssertTrue(error.localizedDescription.contains("P12 密码错误"))
            }

            // Wrong password on original OpenSSL 3.x P12 MUST throw .wrongPassword ("P12 密码错误")
            XCTAssertThrowsError(
                try PKCS12CompatTranscoder.transcodeToAppleCompatiblePKCS12(data: modernP12, password: "WrongPassword")
            ) { error in
                XCTAssertEqual(error as? PKCS12TranscodeError, .wrongPassword)
                XCTAssertTrue(error.localizedDescription.contains("P12 密码错误"))
            }
        }

        // 2. Additional cipher/hash combinations: AES-128-CBC, AES-192-CBC, 3DES-CBC, SHA-384, SHA-512, empty password
        let matrix: [(PKCS12CompatTranscoder.HashAlgorithm, PKCS12CompatTranscoder.HashAlgorithm, PKCS12CompatTranscoder.CipherKind, String)] = [
            (.sha1, .sha1, .aes128CBC, "pass-aes128"),
            (.sha384, .sha384, .aes192CBC, "pass-aes192"),
            (.sha512, .sha512, .desEDE3CBC, "pass-3des"),
            (.sha256, .sha256, .aes256CBC, ""),
        ]
        for (prf, macHash, cipher, pw) in matrix {
            let p12 = try Stage4FixtureBuilder.makeSyntheticPBES2PKCS12(
                certDER: certDER,
                privateKeyInfoDER: pkiDER,
                password: pw,
                prf: prf,
                macHash: macHash,
                cipher: cipher,
                iterations: 64
            )
            let out = try PKCS12CompatTranscoder.transcodeToAppleCompatiblePKCS12(data: p12, password: pw)
            XCTAssertGreaterThan(out.count, 100)
        }

        // 3. Truncated / corrupted data throws .invalidFormat (not .wrongPassword)
        XCTAssertThrowsError(
            try PKCS12CompatTranscoder.transcodeToAppleCompatiblePKCS12(data: Data([0x30, 0x82, 0x01, 0x00, 0x02]), password: "pw")
        ) { error in
            if case .invalidFormat = (error as? PKCS12TranscodeError) {
                // expected
            } else {
                XCTFail("Expected invalidFormat, got \(error)")
            }
        }
        XCTAssertThrowsError(
            try PKCS12CompatTranscoder.transcodeToAppleCompatiblePKCS12(data: Data("not-a-p12-file".utf8), password: "pw")
        ) { error in
            if case .invalidFormat = (error as? PKCS12TranscodeError) {
                // expected
            } else {
                XCTFail("Expected invalidFormat, got \(error)")
            }
        }
    }
}
