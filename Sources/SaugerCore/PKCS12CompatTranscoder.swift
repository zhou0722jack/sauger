import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#endif
#if canImport(Security)
import Security
#endif

/// Structured errors for in-memory PKCS#12 compatibility transcoding.
enum PKCS12TranscodeError: Error, LocalizedError, Equatable, Sendable {
    case wrongPassword
    case unsupportedAlgorithm(String)
    case invalidFormat(String)

    var errorDescription: String? {
        switch self {
        case .wrongPassword:
            return "P12 密码错误，请核对后重试。"
        case .unsupportedAlgorithm(let detail):
            return "该 P12 使用了当前暂不支持的加密或摘要算法（\(detail)），请使用标准 PBES2 / 3DES 导出的 .p12 文件。"
        case .invalidFormat(let detail):
            return "文件格式无效或已损坏（\(detail)），请选择有效的 .p12 或 .pfx 证书文件。"
        }
    }
}

/// Pure-Swift in-memory PKCS#12 compatibility transcoder (zero OpenSSL, zero disk writes).
///
/// Decodes modern OpenSSL 3.x PKCS#12 archives (`PBES2` + `PBKDF2(HMAC-SHA1/256/384/512)` +
/// `AES-128/192/256-CBC` or `3DES-CBC` + `SHA-1/256/384/512` MAC, definite DER or indefinite BER)
/// and re-wraps the extracted X.509 certificates and PKCS#8 private key(s) purely in memory as a
/// standard RFC 7292 legacy PKCS#12 (`pbeWithSHA1And3-KeyTripleDES-CBC` + `SHA-1` MAC, iter=2048)
/// accepted natively by Apple's `SecPKCS12Import` on iOS/iPadOS.
///
/// All intermediate plaintext, key, IV, password, and decrypted bag buffers are zeroized in `defer`.
enum PKCS12CompatTranscoder {
    private static let maxInputBytes = 4 * 1024 * 1024
    private static let maxIterations = 2_000_000
    private static let outputIterations = 2048

    // MARK: - OID Constants

    private static let oidPKCS7Data: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x01]
    private static let oidPKCS7EncryptedData: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x06]

    private static let oidSHA1: [UInt8] = [0x2B, 0x0E, 0x03, 0x02, 0x1A]
    private static let oidSHA256: [UInt8] = [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01]
    private static let oidSHA384: [UInt8] = [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x02]
    private static let oidSHA512: [UInt8] = [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x03]

    private static let oidPBES2: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05, 0x0D]
    private static let oidPBKDF2: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05, 0x0C]

    private static let oidHMACWithSHA1: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x02, 0x07]
    private static let oidHMACWithSHA256: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x02, 0x09]
    private static let oidHMACWithSHA384: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x02, 0x0A]
    private static let oidHMACWithSHA512: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x02, 0x0B]

    private static let oidAES128CBC: [UInt8] = [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x01, 0x02]
    private static let oidAES192CBC: [UInt8] = [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x01, 0x16]
    private static let oidAES256CBC: [UInt8] = [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x01, 0x2A]
    private static let oidDESEDE3CBC: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x03, 0x07]

    private static let oidPBEWithSHA1And3Key3DESCBC: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x01, 0x03]
    private static let oidPBEWithSHA1And2Key3DESCBC: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x01, 0x04]

    private static let oidKeyBag: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x01]
    private static let oidPKCS8ShroudedKeyBag: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x02]
    private static let oidCertBag: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x03]
    private static let oidSafeContentsBag: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x06]
    private static let oidX509Cert: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x16, 0x01]

    // MARK: - Memory Zeroization & Random Helpers

    static func zeroize(_ bytes: inout [UInt8]) {
        guard !bytes.isEmpty else { return }
        bytes.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress else { return }
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for i in 0..<buf.count {
                ptr.advanced(by: i).pointee = 0
            }
            #if canImport(Darwin)
            memset_s(base, buf.count, 0, buf.count)
            #else
            memset(base, 0, buf.count)
            #endif
        }
        bytes.removeAll(keepingCapacity: false)
    }

    static func zeroize(_ data: inout Data) {
        guard !data.isEmpty else { return }
        data.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress else { return }
            #if canImport(Darwin)
            memset_s(base, buf.count, 0, buf.count)
            #else
            memset(base, 0, buf.count)
            #endif
        }
        data = Data()
    }

    static func generateEphemeralPassphraseBytes() -> [UInt8] {
        let raw = randomBytes(count: 24)
        let hex = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(48)
        for b in raw {
            out.append(hex[Int(b >> 4)])
            out.append(hex[Int(b & 0x0F)])
        }
        return out
    }

    private static func randomBytes(count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        #if canImport(Security)
        if SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess {
            return bytes
        }
        #endif
        var rng = SystemRandomNumberGenerator()
        for i in 0..<count {
            bytes[i] = UInt8.random(in: 0...255, using: &rng)
        }
        return bytes
    }

    // MARK: - Public Transcoding Entry Point

    /// Transcodes a modern (e.g. OpenSSL 3.x PBES2 + AES-256-CBC + SHA-256 MAC) or legacy
    /// PKCS#12 archive purely in memory into an Apple `SecPKCS12Import`-compatible RFC 7292
    /// legacy PKCS#12 (`pbeWithSHA1And3-KeyTripleDES-CBC` + `SHA-1` MAC, `iter = 2048`).
    static func transcodeToAppleCompatiblePKCS12(
        data: Data,
        password: String,
        outputPassword: String? = nil
    ) throws -> Data {
        guard !data.isEmpty, data.count <= maxInputBytes else {
            throw PKCS12TranscodeError.invalidFormat("文件为空或超过 4 MiB 上限")
        }

        let inputBytes = Array(data)
        let pfx = try BER.read(inputBytes, at: 0)
        guard pfx.tag == 0x30 else {
            throw PKCS12TranscodeError.invalidFormat("PFX 根节点不是 ASN.1 SEQUENCE")
        }
        let pfxChildren = try BER.children(inputBytes, of: pfx)
        guard pfxChildren.count >= 2, pfxChildren[0].tag == 0x02 else {
            throw PKCS12TranscodeError.invalidFormat("PFX 缺少 version 或 authSafe 字段")
        }
        let version = try BER.readInt(inputBytes, node: pfxChildren[0])
        guard version == 3 else {
            throw PKCS12TranscodeError.invalidFormat("不支持的 PKCS#12 PFX 版本（\(version)）")
        }

        // Parse authSafe ContentInfo (must be pkcs7-data).
        let authSafeNode = pfxChildren[1]
        guard authSafeNode.tag == 0x30 else {
            throw PKCS12TranscodeError.invalidFormat("authSafe 不是 ASN.1 SEQUENCE")
        }
        let authSafeFields = try BER.children(inputBytes, of: authSafeNode)
        guard authSafeFields.count >= 2, authSafeFields[0].tag == 0x06 else {
            throw PKCS12TranscodeError.invalidFormat("authSafe ContentInfo 缺少 contentType")
        }
        let authOID = BER.valueArray(inputBytes, node: authSafeFields[0])
        guard authOID == oidPKCS7Data else {
            throw PKCS12TranscodeError.unsupportedAlgorithm("authSafe contentType 非 pkcs7-data (\(formatOID(authOID)))")
        }
        guard authSafeFields[1].tag == 0xA0 else {
            throw PKCS12TranscodeError.invalidFormat("authSafe 缺少 [0] EXPLICIT content")
        }
        let authSafeContentInner = try BER.children(inputBytes, of: authSafeFields[1])
        guard let authOctetNode = authSafeContentInner.first else {
            throw PKCS12TranscodeError.invalidFormat("authSafe 内容为空")
        }
        let authSafeBytes = try BER.readOctetString(inputBytes, node: authOctetNode)

        var passwordUTF8 = Array(password.utf8)
        defer { zeroize(&passwordUTF8) }

        // 1. Verify MacData BEFORE decrypting any bags — immediately distinguishes wrong password.
        if pfxChildren.count >= 3 {
            let macDataNode = pfxChildren[2]
            guard macDataNode.tag == 0x30 else {
                throw PKCS12TranscodeError.invalidFormat("PFX MacData 不是 ASN.1 SEQUENCE")
            }
            try verifyMacData(
                inputBytes,
                macDataNode: macDataNode,
                authSafeBytes: authSafeBytes,
                password: password
            )
        }

        // 2. Parse AuthenticatedSafe (SEQUENCE OF ContentInfo) and extract all certBags & keyBags.
        let safeSeq = try BER.read(authSafeBytes, at: 0)
        guard safeSeq.tag == 0x30 else {
            throw PKCS12TranscodeError.invalidFormat("AuthenticatedSafe 不是 ASN.1 SEQUENCE")
        }
        let contentInfos = try BER.children(authSafeBytes, of: safeSeq)

        var extractedCerts = [ExtractedCertBag]()
        var extractedKeys = [ExtractedKeyBag]()
        defer {
            for idx in extractedKeys.indices {
                zeroize(&extractedKeys[idx].privateKeyInfoDER)
            }
        }

        for ci in contentInfos {
            guard ci.tag == 0x30 else {
                throw PKCS12TranscodeError.invalidFormat("AuthenticatedSafe 包含非 ContentInfo 项")
            }
            let ciFields = try BER.children(authSafeBytes, of: ci)
            guard ciFields.count >= 2, ciFields[0].tag == 0x06, ciFields[1].tag == 0xA0 else {
                throw PKCS12TranscodeError.invalidFormat("Safe ContentInfo 结构不完整")
            }
            let contentType = BER.valueArray(authSafeBytes, node: ciFields[0])
            let wrappedChildren = try BER.children(authSafeBytes, of: ciFields[1])
            guard let wrapped = wrappedChildren.first else { continue }

            if contentType == oidPKCS7Data {
                var safeContentsBytes = try BER.readOctetString(authSafeBytes, node: wrapped)
                defer { zeroize(&safeContentsBytes) }
                try collectSafeContents(
                    safeContentsBytes,
                    password: password,
                    passwordUTF8: passwordUTF8,
                    certs: &extractedCerts,
                    keys: &extractedKeys,
                    depth: 0
                )
            } else if contentType == oidPKCS7EncryptedData {
                var decrypted = try decryptPKCS7EncryptedData(
                    authSafeBytes,
                    encryptedDataNode: wrapped,
                    password: password,
                    passwordUTF8: passwordUTF8
                )
                defer { zeroize(&decrypted) }
                try collectSafeContents(
                    decrypted,
                    password: password,
                    passwordUTF8: passwordUTF8,
                    certs: &extractedCerts,
                    keys: &extractedKeys,
                    depth: 0
                )
            } else {
                throw PKCS12TranscodeError.unsupportedAlgorithm("不支持的 Safe ContentInfo 类型 \(formatOID(contentType))")
            }
        }

        guard !extractedCerts.isEmpty else {
            throw PKCS12TranscodeError.invalidFormat("P12 文件中未提取到任何 X.509 证书")
        }
        guard !extractedKeys.isEmpty else {
            throw PKCS12TranscodeError.invalidFormat("P12 文件中未提取到任何私钥")
        }

        // 3. Re-encode cleanly into Apple-compatible RFC 7292 legacy PKCS#12
        //    (pbeWithSHA1And3-KeyTripleDES-CBC + SHA-1 MAC, iter = 2048).
        let targetPassword = outputPassword ?? password
        return try buildLegacyApplePKCS12(
            certs: extractedCerts,
            keys: extractedKeys,
            password: targetPassword
        )
    }

    // MARK: - Extracted Bag Structures

    private struct ExtractedCertBag {
        let certDER: [UInt8]
        let attributesRawDER: [[UInt8]]
    }

    private struct ExtractedKeyBag {
        var privateKeyInfoDER: [UInt8]
        let attributesRawDER: [[UInt8]]
    }

    // MARK: - MacData Verification

    private static func verifyMacData(
        _ bytes: [UInt8],
        macDataNode: BER.Node,
        authSafeBytes: [UInt8],
        password: String
    ) throws {
        let fields = try BER.children(bytes, of: macDataNode)
        guard fields.count >= 2, fields[0].tag == 0x30 else {
            throw PKCS12TranscodeError.invalidFormat("MacData 缺少 mac 或 macSalt")
        }
        let digestInfoFields = try BER.children(bytes, of: fields[0])
        guard digestInfoFields.count >= 2, digestInfoFields[0].tag == 0x30 else {
            throw PKCS12TranscodeError.invalidFormat("MacData DigestInfo 结构无效")
        }
        let algFields = try BER.children(bytes, of: digestInfoFields[0])
        guard let algOIDNode = algFields.first, algOIDNode.tag == 0x06 else {
            throw PKCS12TranscodeError.invalidFormat("MacData 缺少摘要算法 OID")
        }
        let algOID = BER.valueArray(bytes, node: algOIDNode)
        guard let hashAlg = HashAlgorithm.fromDigestOID(algOID) else {
            throw PKCS12TranscodeError.unsupportedAlgorithm("MacData 摘要算法 \(formatOID(algOID))")
        }

        let expectedDigest = try BER.readOctetString(bytes, node: digestInfoFields[1])
        let salt = try BER.readOctetString(bytes, node: fields[1])
        let iterations: Int
        if fields.count >= 3 {
            iterations = try BER.readInt(bytes, node: fields[2])
        } else {
            iterations = 1
        }
        guard iterations >= 1, iterations <= maxIterations else {
            throw PKCS12TranscodeError.invalidFormat("MacData 迭代次数无效（\(iterations)）")
        }

        // Standard RFC 7292 BMPString password (UTF-16BE + 0x00 0x00).
        // For empty password "", also check 0-byte password convention if 0x00 0x00 does not match.
        var candidates: [[UInt8]] = [encodeBMPPassword(password, emptyAsNullTerminator: true)]
        if password.isEmpty {
            candidates.append([])
        }
        defer {
            for idx in candidates.indices { zeroize(&candidates[idx]) }
        }

        var matched = false
        for bmpPw in candidates {
            var macKey = pkcs12KDF(
                hash: hashAlg,
                id: 3,
                bmpPassword: bmpPw,
                salt: salt,
                iterations: iterations,
                outputLength: hashAlg.digestLength
            )
            defer { zeroize(&macKey) }
            var computed = hmac(hash: hashAlg, key: macKey, message: authSafeBytes)
            defer { zeroize(&computed) }
            if constantTimeEqual(computed, expectedDigest) {
                matched = true
                break
            }
        }

        guard matched else {
            throw PKCS12TranscodeError.wrongPassword
        }
    }

    // MARK: - SafeContents & Bag Decryption

    private static func decryptPKCS7EncryptedData(
        _ bytes: [UInt8],
        encryptedDataNode: BER.Node,
        password: String,
        passwordUTF8: [UInt8]
    ) throws -> [UInt8] {
        guard encryptedDataNode.tag == 0x30 else {
            throw PKCS12TranscodeError.invalidFormat("EncryptedData 不是 ASN.1 SEQUENCE")
        }
        let edFields = try BER.children(bytes, of: encryptedDataNode)
        guard edFields.count >= 2, edFields[1].tag == 0x30 else {
            throw PKCS12TranscodeError.invalidFormat("EncryptedData 缺少 encryptedContentInfo")
        }
        let eciFields = try BER.children(bytes, of: edFields[1])
        guard eciFields.count >= 3, eciFields[0].tag == 0x06, eciFields[1].tag == 0x30 else {
            throw PKCS12TranscodeError.invalidFormat("EncryptedContentInfo 字段缺失")
        }
        let scheme = try parseEncryptionScheme(bytes, algIDNode: eciFields[1])
        let ciphertext = try BER.readImplicitOctetString(bytes, node: eciFields[2], expectedPrimitiveTag: 0x80, expectedConstructedTag: 0xA0)
        return try decryptCiphertext(
            ciphertext: ciphertext,
            scheme: scheme,
            password: password,
            passwordUTF8: passwordUTF8
        )
    }

    private static func collectSafeContents(
        _ bytes: [UInt8],
        password: String,
        passwordUTF8: [UInt8],
        certs: inout [ExtractedCertBag],
        keys: inout [ExtractedKeyBag],
        depth: Int
    ) throws {
        guard depth <= 4 else {
            throw PKCS12TranscodeError.invalidFormat("SafeContents 嵌套层级过深")
        }
        let seq = try BER.read(bytes, at: 0)
        guard seq.tag == 0x30 else {
            throw PKCS12TranscodeError.invalidFormat("SafeContents 不是 ASN.1 SEQUENCE")
        }
        let bags = try BER.children(bytes, of: seq)
        for bag in bags {
            guard bag.tag == 0x30 else {
                throw PKCS12TranscodeError.invalidFormat("SafeBag 不是 ASN.1 SEQUENCE")
            }
            let fields = try BER.children(bytes, of: bag)
            guard fields.count >= 2, fields[0].tag == 0x06, fields[1].tag == 0xA0 else {
                throw PKCS12TranscodeError.invalidFormat("SafeBag 结构不完整")
            }
            let bagOID = BER.valueArray(bytes, node: fields[0])
            let bagValChildren = try BER.children(bytes, of: fields[1])
            guard let bagValueNode = bagValChildren.first else { continue }

            var attrsDER = [[UInt8]]()
            if fields.count >= 3, fields[2].tag == 0x31 {
                for attrNode in try BER.children(bytes, of: fields[2]) {
                    attrsDER.append(try BER.reencodeAsDER(bytes, node: attrNode))
                }
            }

            if bagOID == oidCertBag {
                guard bagValueNode.tag == 0x30 else {
                    throw PKCS12TranscodeError.invalidFormat("CertBag 内容不是 ASN.1 SEQUENCE")
                }
                let cbFields = try BER.children(bytes, of: bagValueNode)
                guard cbFields.count >= 2, cbFields[0].tag == 0x06, cbFields[1].tag == 0xA0 else {
                    throw PKCS12TranscodeError.invalidFormat("CertBag 缺少 certId 或 certValue")
                }
                let certTypeOID = BER.valueArray(bytes, node: cbFields[0])
                guard certTypeOID == oidX509Cert else { continue }
                guard let certOctet = try BER.children(bytes, of: cbFields[1]).first else { continue }
                let certDER = try BER.readOctetString(bytes, node: certOctet)
                if !certDER.isEmpty {
                    certs.append(ExtractedCertBag(certDER: certDER, attributesRawDER: attrsDER))
                }
            } else if bagOID == oidPKCS8ShroudedKeyBag {
                guard bagValueNode.tag == 0x30 else {
                    throw PKCS12TranscodeError.invalidFormat("PKCS8ShroudedKeyBag 不是 EncryptedPrivateKeyInfo SEQUENCE")
                }
                let epkiFields = try BER.children(bytes, of: bagValueNode)
                guard epkiFields.count >= 2, epkiFields[0].tag == 0x30 else {
                    throw PKCS12TranscodeError.invalidFormat("EncryptedPrivateKeyInfo 字段缺失")
                }
                let scheme = try parseEncryptionScheme(bytes, algIDNode: epkiFields[0])
                let ciphertext = try BER.readOctetString(bytes, node: epkiFields[1])
                var pkiDER = try decryptCiphertext(
                    ciphertext: ciphertext,
                    scheme: scheme,
                    password: password,
                    passwordUTF8: passwordUTF8
                )
                // Validate decrypted bytes begin with a DER SEQUENCE (PrivateKeyInfo).
                guard let firstNode = try? BER.read(pkiDER, at: 0), firstNode.tag == 0x30 else {
                    zeroize(&pkiDER)
                    throw PKCS12TranscodeError.wrongPassword
                }
                // Re-encode clean definite-length DER if needed.
                let cleanPKI = try BER.reencodeAsDER(pkiDER, node: firstNode)
                zeroize(&pkiDER)
                keys.append(ExtractedKeyBag(privateKeyInfoDER: cleanPKI, attributesRawDER: attrsDER))
            } else if bagOID == oidKeyBag {
                let pkiDER = try BER.reencodeAsDER(bytes, node: bagValueNode)
                keys.append(ExtractedKeyBag(privateKeyInfoDER: pkiDER, attributesRawDER: attrsDER))
            } else if bagOID == oidSafeContentsBag {
                var innerBytes = try BER.reencodeAsDER(bytes, node: bagValueNode)
                defer { zeroize(&innerBytes) }
                try collectSafeContents(
                    innerBytes,
                    password: password,
                    passwordUTF8: passwordUTF8,
                    certs: &certs,
                    keys: &keys,
                    depth: depth + 1
                )
            }
        }
    }

    // MARK: - Encryption Scheme Parsing & Decryption

    enum CipherKind {
        case aes128CBC
        case aes192CBC
        case aes256CBC
        case desEDE3CBC

        var keyLength: Int {
            switch self {
            case .aes128CBC: return 16
            case .aes192CBC: return 24
            case .aes256CBC: return 32
            case .desEDE3CBC: return 24
            }
        }

        var blockSize: Int {
            switch self {
            case .aes128CBC, .aes192CBC, .aes256CBC: return 16
            case .desEDE3CBC: return 8
            }
        }
    }

    private enum EncryptionScheme {
        case pbes2(prf: HashAlgorithm, salt: [UInt8], iterations: Int, keyLength: Int?, cipher: CipherKind, iv: [UInt8])
        case pkcs12PBE3DES3Key(salt: [UInt8], iterations: Int)
        case pkcs12PBE3DES2Key(salt: [UInt8], iterations: Int)
    }

    private static func parseEncryptionScheme(_ bytes: [UInt8], algIDNode: BER.Node) throws -> EncryptionScheme {
        let algFields = try BER.children(bytes, of: algIDNode)
        guard algFields.count >= 2, algFields[0].tag == 0x06 else {
            throw PKCS12TranscodeError.invalidFormat("加密算法标识符缺少 OID 或参数")
        }
        let algOID = BER.valueArray(bytes, node: algFields[0])

        if algOID == oidPBES2 {
            guard algFields[1].tag == 0x30 else {
                throw PKCS12TranscodeError.invalidFormat("PBES2 参数不是 ASN.1 SEQUENCE")
            }
            let pbes2Params = try BER.children(bytes, of: algFields[1])
            guard pbes2Params.count >= 2, pbes2Params[0].tag == 0x30, pbes2Params[1].tag == 0x30 else {
                throw PKCS12TranscodeError.invalidFormat("PBES2 缺少 keyDerivationFunc 或 encryptionScheme")
            }

            // Parse PBKDF2 keyDerivationFunc
            let kdfFields = try BER.children(bytes, of: pbes2Params[0])
            guard kdfFields.count >= 2, kdfFields[0].tag == 0x06, kdfFields[1].tag == 0x30 else {
                throw PKCS12TranscodeError.invalidFormat("PBES2 keyDerivationFunc 结构无效")
            }
            let kdfOID = BER.valueArray(bytes, node: kdfFields[0])
            guard kdfOID == oidPBKDF2 else {
                throw PKCS12TranscodeError.unsupportedAlgorithm("KDF \(formatOID(kdfOID))")
            }
            let pbkdf2Params = try BER.children(bytes, of: kdfFields[1])
            guard pbkdf2Params.count >= 2 else {
                throw PKCS12TranscodeError.invalidFormat("PBKDF2 参数缺少 salt 或 iterationCount")
            }
            let salt = try BER.readOctetString(bytes, node: pbkdf2Params[0])
            let iterations = try BER.readInt(bytes, node: pbkdf2Params[1])
            guard iterations >= 1, iterations <= maxIterations else {
                throw PKCS12TranscodeError.invalidFormat("PBKDF2 迭代次数无效（\(iterations)）")
            }

            var keyLen: Int?
            var prf: HashAlgorithm = .sha1 // RFC 8018 default PRF is hmacWithSHA1
            for extra in pbkdf2Params.dropFirst(2) {
                if extra.tag == 0x02 {
                    keyLen = try BER.readInt(bytes, node: extra)
                } else if extra.tag == 0x30 {
                    let prfFields = try BER.children(bytes, of: extra)
                    if let prfOIDNode = prfFields.first, prfOIDNode.tag == 0x06 {
                        let prfOID = BER.valueArray(bytes, node: prfOIDNode)
                        guard let parsedPRF = HashAlgorithm.fromHMACOID(prfOID) else {
                            throw PKCS12TranscodeError.unsupportedAlgorithm("PBKDF2 PRF \(formatOID(prfOID))")
                        }
                        prf = parsedPRF
                    }
                }
            }

            // Parse encryptionScheme
            let encFields = try BER.children(bytes, of: pbes2Params[1])
            guard encFields.count >= 2, encFields[0].tag == 0x06 else {
                throw PKCS12TranscodeError.invalidFormat("PBES2 encryptionScheme 缺少 OID 或 IV")
            }
            let encOID = BER.valueArray(bytes, node: encFields[0])
            let cipher: CipherKind
            if encOID == oidAES256CBC {
                cipher = .aes256CBC
            } else if encOID == oidAES128CBC {
                cipher = .aes128CBC
            } else if encOID == oidAES192CBC {
                cipher = .aes192CBC
            } else if encOID == oidDESEDE3CBC {
                cipher = .desEDE3CBC
            } else {
                throw PKCS12TranscodeError.unsupportedAlgorithm("PBES2 加密算法 \(formatOID(encOID))")
            }
            let iv = try BER.readOctetString(bytes, node: encFields[1])
            guard iv.count == cipher.blockSize else {
                throw PKCS12TranscodeError.invalidFormat("PBES2 初始向量 IV 长度不匹配（期望 \(cipher.blockSize)，实际 \(iv.count)）")
            }
            return .pbes2(prf: prf, salt: salt, iterations: iterations, keyLength: keyLen, cipher: cipher, iv: iv)
        }

        if algOID == oidPBEWithSHA1And3Key3DESCBC || algOID == oidPBEWithSHA1And2Key3DESCBC {
            guard algFields[1].tag == 0x30 else {
                throw PKCS12TranscodeError.invalidFormat("PKCS#12 PBE 参数不是 ASN.1 SEQUENCE")
            }
            let pbeFields = try BER.children(bytes, of: algFields[1])
            guard pbeFields.count >= 2 else {
                throw PKCS12TranscodeError.invalidFormat("PKCS#12 PBE 参数缺少 salt 或 iterations")
            }
            let salt = try BER.readOctetString(bytes, node: pbeFields[0])
            let iterations = try BER.readInt(bytes, node: pbeFields[1])
            guard iterations >= 1, iterations <= maxIterations else {
                throw PKCS12TranscodeError.invalidFormat("PKCS#12 PBE 迭代次数无效（\(iterations)）")
            }
            return algOID == oidPBEWithSHA1And3Key3DESCBC
                ? .pkcs12PBE3DES3Key(salt: salt, iterations: iterations)
                : .pkcs12PBE3DES2Key(salt: salt, iterations: iterations)
        }

        throw PKCS12TranscodeError.unsupportedAlgorithm("加密方案 \(formatOID(algOID))")
    }

    private static func decryptCiphertext(
        ciphertext: [UInt8],
        scheme: EncryptionScheme,
        password: String,
        passwordUTF8: [UInt8]
    ) throws -> [UInt8] {
        switch scheme {
        case .pbes2(let prf, let salt, let iterations, let explicitKeyLen, let cipher, let iv):
            let keyLen = explicitKeyLen ?? cipher.keyLength
            guard keyLen == cipher.keyLength else {
                throw PKCS12TranscodeError.invalidFormat("PBES2 密钥长度（\(keyLen)）与算法要求（\(cipher.keyLength)）不一致")
            }
            var key = pbkdf2(hash: prf, password: passwordUTF8, salt: salt, iterations: iterations, keyLength: keyLen)
            defer { zeroize(&key) }
            return try cbcDecrypt(cipher: cipher, key: key, iv: iv, ciphertext: ciphertext)

        case .pkcs12PBE3DES3Key(let salt, let iterations):
            return try decryptPKCS12PBE3DES(
                ciphertext: ciphertext,
                password: password,
                salt: salt,
                iterations: iterations,
                twoKey: false
            )

        case .pkcs12PBE3DES2Key(let salt, let iterations):
            return try decryptPKCS12PBE3DES(
                ciphertext: ciphertext,
                password: password,
                salt: salt,
                iterations: iterations,
                twoKey: true
            )
        }
    }

    private static func decryptPKCS12PBE3DES(
        ciphertext: [UInt8],
        password: String,
        salt: [UInt8],
        iterations: Int,
        twoKey: Bool
    ) throws -> [UInt8] {
        var candidates: [[UInt8]] = [encodeBMPPassword(password, emptyAsNullTerminator: true)]
        if password.isEmpty { candidates.append([]) }
        defer {
            for idx in candidates.indices { zeroize(&candidates[idx]) }
        }

        var lastError: Error = PKCS12TranscodeError.wrongPassword
        for bmpPw in candidates {
            var key = pkcs12KDF(hash: .sha1, id: 1, bmpPassword: bmpPw, salt: salt, iterations: iterations, outputLength: twoKey ? 16 : 24)
            defer { zeroize(&key) }
            if twoKey {
                key.append(contentsOf: key.prefix(8))
            }
            var iv = pkcs12KDF(hash: .sha1, id: 2, bmpPassword: bmpPw, salt: salt, iterations: iterations, outputLength: 8)
            defer { zeroize(&iv) }
            do {
                return try cbcDecrypt(cipher: .desEDE3CBC, key: key, iv: iv, ciphertext: ciphertext)
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    // MARK: - Legacy RFC 7292 PKCS#12 Encoder (3DES-CBC + SHA-1 MAC)

    private static func buildLegacyApplePKCS12(
        certs: [ExtractedCertBag],
        keys: [ExtractedKeyBag],
        password: String
    ) throws -> Data {
        var bmpPassword = encodeBMPPassword(password, emptyAsNullTerminator: true)
        defer { zeroize(&bmpPassword) }

        // 1. Build SafeContents #1: CertBags inside pkcs7-encryptedData (pbeWithSHA1And3-KeyTripleDES-CBC)
        var certBagsBytes = [UInt8]()
        for cert in certs {
            let certValue = AppleDER.sequence(
                AppleDER.oid(oidX509Cert) + AppleDER.tlv(0xA0, AppleDER.octetString(cert.certDER))
            )
            var bagBody = AppleDER.oid(oidCertBag) + AppleDER.tlv(0xA0, certValue)
            if !cert.attributesRawDER.isEmpty {
                bagBody += AppleDER.set(cert.attributesRawDER.flatMap { $0 })
            }
            certBagsBytes += AppleDER.sequence(bagBody)
        }
        var certSafeContents = AppleDER.sequence(certBagsBytes)
        defer { zeroize(&certSafeContents) }

        let certSalt = randomBytes(count: 8)
        let certEncrypted = try encryptPKCS12PBE3DES(
            plaintext: certSafeContents,
            bmpPassword: bmpPassword,
            salt: certSalt,
            iterations: outputIterations
        )
        let certPBEAlgID = AppleDER.sequence(
            AppleDER.oid(oidPBEWithSHA1And3Key3DESCBC)
                + AppleDER.sequence(AppleDER.octetString(certSalt) + AppleDER.integer(Int64(outputIterations)))
        )
        let certEncContentInfo = AppleDER.sequence(
            AppleDER.oid(oidPKCS7Data) + certPBEAlgID + AppleDER.tlv(0x80, certEncrypted)
        )
        let certEncryptedData = AppleDER.sequence(AppleDER.integer(0) + certEncContentInfo)
        let certsContentInfo = AppleDER.sequence(
            AppleDER.oid(oidPKCS7EncryptedData) + AppleDER.tlv(0xA0, certEncryptedData)
        )

        // 2. Build SafeContents #2: PKCS8ShroudedKeyBags inside pkcs7-data (pbeWithSHA1And3-KeyTripleDES-CBC)
        var keyBagsBytes = [UInt8]()
        for key in keys {
            let keySalt = randomBytes(count: 8)
            let encryptedKey = try encryptPKCS12PBE3DES(
                plaintext: key.privateKeyInfoDER,
                bmpPassword: bmpPassword,
                salt: keySalt,
                iterations: outputIterations
            )
            let keyPBEAlgID = AppleDER.sequence(
                AppleDER.oid(oidPBEWithSHA1And3Key3DESCBC)
                    + AppleDER.sequence(AppleDER.octetString(keySalt) + AppleDER.integer(Int64(outputIterations)))
            )
            let epki = AppleDER.sequence(keyPBEAlgID + AppleDER.octetString(encryptedKey))
            var bagBody = AppleDER.oid(oidPKCS8ShroudedKeyBag) + AppleDER.tlv(0xA0, epki)
            if !key.attributesRawDER.isEmpty {
                bagBody += AppleDER.set(key.attributesRawDER.flatMap { $0 })
            }
            keyBagsBytes += AppleDER.sequence(bagBody)
        }
        let keySafeContents = AppleDER.sequence(keyBagsBytes)
        let keysContentInfo = AppleDER.sequence(
            AppleDER.oid(oidPKCS7Data) + AppleDER.tlv(0xA0, AppleDER.octetString(keySafeContents))
        )

        // 3. AuthenticatedSafe + authSafe ContentInfo
        let authSafeBytes = AppleDER.sequence(certsContentInfo + keysContentInfo)
        let authSafeContentInfo = AppleDER.sequence(
            AppleDER.oid(oidPKCS7Data) + AppleDER.tlv(0xA0, AppleDER.octetString(authSafeBytes))
        )

        // 4. MacData (SHA-1, iter = 2048)
        let macSalt = randomBytes(count: 8)
        var macKey = pkcs12KDF(
            hash: .sha1,
            id: 3,
            bmpPassword: bmpPassword,
            salt: macSalt,
            iterations: outputIterations,
            outputLength: 20
        )
        defer { zeroize(&macKey) }
        let macDigest = hmac(hash: .sha1, key: macKey, message: authSafeBytes)
        let digestInfo = AppleDER.sequence(
            AppleDER.sequence(AppleDER.oid(oidSHA1) + AppleDER.null())
                + AppleDER.octetString(macDigest)
        )
        let macData = AppleDER.sequence(
            digestInfo + AppleDER.octetString(macSalt) + AppleDER.integer(Int64(outputIterations))
        )

        // 5. Final PFX (version 3)
        let pfx = AppleDER.sequence(AppleDER.integer(3) + authSafeContentInfo + macData)
        return Data(pfx)
    }

    private static func encryptPKCS12PBE3DES(
        plaintext: [UInt8],
        bmpPassword: [UInt8],
        salt: [UInt8],
        iterations: Int
    ) throws -> [UInt8] {
        var key = pkcs12KDF(hash: .sha1, id: 1, bmpPassword: bmpPassword, salt: salt, iterations: iterations, outputLength: 24)
        defer { zeroize(&key) }
        var iv = pkcs12KDF(hash: .sha1, id: 2, bmpPassword: bmpPassword, salt: salt, iterations: iterations, outputLength: 8)
        defer { zeroize(&iv) }
        return try cbcEncrypt(cipher: .desEDE3CBC, key: key, iv: iv, plaintext: plaintext)
    }

    // MARK: - Password Encoding & Constant-Time Compare

    private static func encodeBMPPassword(_ password: String, emptyAsNullTerminator: Bool) -> [UInt8] {
        if password.isEmpty {
            return emptyAsNullTerminator ? [0x00, 0x00] : []
        }
        var out = [UInt8]()
        out.reserveCapacity((password.utf16.count + 1) * 2)
        for unit in password.utf16 {
            out.append(UInt8((unit >> 8) & 0xFF))
            out.append(UInt8(unit & 0xFF))
        }
        out.append(0x00)
        out.append(0x00)
        return out
    }

    private static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    private static func formatOID(_ bytes: [UInt8]) -> String {
        guard !bytes.isEmpty else { return "" }
        let first = Int(bytes[0])
        let arc0 = min(2, first / 40)
        let arc1 = first - arc0 * 40
        var parts = [String(arc0), String(arc1)]
        var idx = 1
        while idx < bytes.count {
            var v: UInt64 = 0
            var more = true
            while idx < bytes.count && more {
                let b = bytes[idx]
                idx += 1
                v = (v << 7) | UInt64(b & 0x7F)
                more = (b & 0x80) != 0
            }
            parts.append(String(v))
        }
        return parts.joined(separator: ".")
    }

    // MARK: - BER / DER Parser (Supports Definite DER + Indefinite BER 0x80 ... 00 00)

    private enum BER {
        struct Node {
            let tag: UInt8
            let start: Int
            let valueStart: Int
            let valueEnd: Int
            let nextOffset: Int
            let indefinite: Bool

            var isConstructed: Bool { (tag & 0x20) != 0 }
        }

        static func read(_ bytes: [UInt8], at offset: Int, limit: Int? = nil, depth: Int = 0) throws -> Node {
            guard depth <= 48 else {
                throw PKCS12TranscodeError.invalidFormat("ASN.1 嵌套过深")
            }
            let maxEnd = limit ?? bytes.count
            guard offset >= 0, offset + 2 <= maxEnd else {
                throw PKCS12TranscodeError.invalidFormat("ASN.1 头部截断")
            }
            let tag = bytes[offset]
            let lenByte = bytes[offset + 1]
            if lenByte == 0x80 {
                guard (tag & 0x20) != 0 else {
                    throw PKCS12TranscodeError.invalidFormat("基础类型不支持不定长 BER 编码")
                }
                var cursor = offset + 2
                var safety = 0
                while cursor + 1 < maxEnd && safety < 16384 {
                    safety += 1
                    if bytes[cursor] == 0x00 && bytes[cursor + 1] == 0x00 {
                        return Node(
                            tag: tag,
                            start: offset,
                            valueStart: offset + 2,
                            valueEnd: cursor,
                            nextOffset: cursor + 2,
                            indefinite: true
                        )
                    }
                    let child = try read(bytes, at: cursor, limit: maxEnd, depth: depth + 1)
                    cursor = child.nextOffset
                }
                throw PKCS12TranscodeError.invalidFormat("不定长 BER 结构缺少结束符 00 00")
            }

            var cursor = offset + 2
            let length: Int
            if (lenByte & 0x80) == 0 {
                length = Int(lenByte)
            } else {
                let count = Int(lenByte & 0x7F)
                guard count >= 1, count <= 4, cursor + count <= maxEnd else {
                    throw PKCS12TranscodeError.invalidFormat("ASN.1 长度字节无效")
                }
                var acc = 0
                for i in 0..<count {
                    acc = (acc << 8) | Int(bytes[cursor + i])
                }
                cursor += count
                length = acc
            }
            guard length >= 0, cursor <= maxEnd - length else {
                throw PKCS12TranscodeError.invalidFormat("ASN.1 节点长度超出边界")
            }
            return Node(
                tag: tag,
                start: offset,
                valueStart: cursor,
                valueEnd: cursor + length,
                nextOffset: cursor + length,
                indefinite: false
            )
        }

        static func children(_ bytes: [UInt8], of node: Node) throws -> [Node] {
            var result = [Node]()
            var cursor = node.valueStart
            while cursor < node.valueEnd {
                guard result.count < 16384 else {
                    throw PKCS12TranscodeError.invalidFormat("ASN.1 子节点数量过多")
                }
                let child = try read(bytes, at: cursor, limit: node.valueEnd)
                result.append(child)
                cursor = child.nextOffset
            }
            return result
        }

        static func valueArray(_ bytes: [UInt8], node: Node) -> [UInt8] {
            Array(bytes[node.valueStart..<node.valueEnd])
        }

        static func readInt(_ bytes: [UInt8], node: Node) throws -> Int {
            guard node.tag == 0x02, node.valueStart < node.valueEnd, node.valueEnd - node.valueStart <= 8 else {
                throw PKCS12TranscodeError.invalidFormat("ASN.1 INTEGER 无效")
            }
            var acc: Int64 = (bytes[node.valueStart] & 0x80) != 0 ? -1 : 0
            for idx in node.valueStart..<node.valueEnd {
                acc = (acc << 8) | Int64(bytes[idx])
            }
            guard acc >= Int64(Int.min), acc <= Int64(Int.max) else {
                throw PKCS12TranscodeError.invalidFormat("ASN.1 INTEGER 超出范围")
            }
            return Int(acc)
        }

        static func readOctetString(_ bytes: [UInt8], node: Node, depth: Int = 0) throws -> [UInt8] {
            guard depth <= 16 else {
                throw PKCS12TranscodeError.invalidFormat("OCTET STRING 嵌套过深")
            }
            if node.tag == 0x04 {
                return Array(bytes[node.valueStart..<node.valueEnd])
            }
            if node.tag == 0x24 {
                var out = [UInt8]()
                for child in try children(bytes, of: node) {
                    out.append(contentsOf: try readOctetString(bytes, node: child, depth: depth + 1))
                }
                return out
            }
            throw PKCS12TranscodeError.invalidFormat("预期 OCTET STRING（实际标签 0x\(String(format: "%02X", node.tag))）")
        }

        static func readImplicitOctetString(
            _ bytes: [UInt8],
            node: Node,
            expectedPrimitiveTag: UInt8,
            expectedConstructedTag: UInt8
        ) throws -> [UInt8] {
            if node.tag == expectedPrimitiveTag {
                return Array(bytes[node.valueStart..<node.valueEnd])
            }
            if node.tag == expectedConstructedTag {
                var out = [UInt8]()
                for child in try children(bytes, of: node) {
                    out.append(contentsOf: try readOctetString(bytes, node: child))
                }
                return out
            }
            throw PKCS12TranscodeError.invalidFormat("预期隐式 OCTET STRING（实际标签 0x\(String(format: "%02X", node.tag))）")
        }

        /// Re-encodes any definite or indefinite BER node cleanly as definite-length DER.
        static func reencodeAsDER(_ bytes: [UInt8], node: Node, depth: Int = 0) throws -> [UInt8] {
            guard depth <= 48 else {
                throw PKCS12TranscodeError.invalidFormat("DER 重编码层级过深")
            }
            if !node.indefinite && !node.isConstructed {
                return Array(bytes[node.start..<node.nextOffset])
            }
            if !node.isConstructed {
                return AppleDER.tlv(node.tag, Array(bytes[node.valueStart..<node.valueEnd]))
            }
            if node.tag == 0x24 {
                let flat = try readOctetString(bytes, node: node)
                return AppleDER.octetString(flat)
            }
            var body = [UInt8]()
            for child in try children(bytes, of: node) {
                body.append(contentsOf: try reencodeAsDER(bytes, node: child, depth: depth + 1))
            }
            return AppleDER.tlv(node.tag, body)
        }
    }

    // MARK: - Hash, HMAC, PBKDF2 & PKCS12KDF

    enum HashAlgorithm: Sendable {
        case sha1
        case sha256
        case sha384
        case sha512

        var digestLength: Int {
            switch self {
            case .sha1: return 20
            case .sha256: return 32
            case .sha384: return 48
            case .sha512: return 64
            }
        }

        var blockLength: Int {
            switch self {
            case .sha1, .sha256: return 64
            case .sha384, .sha512: return 128
            }
        }

        static func fromDigestOID(_ oid: [UInt8]) -> HashAlgorithm? {
            if oid == PKCS12CompatTranscoder.oidSHA1 { return .sha1 }
            if oid == PKCS12CompatTranscoder.oidSHA256 { return .sha256 }
            if oid == PKCS12CompatTranscoder.oidSHA384 { return .sha384 }
            if oid == PKCS12CompatTranscoder.oidSHA512 { return .sha512 }
            return nil
        }

        static func fromHMACOID(_ oid: [UInt8]) -> HashAlgorithm? {
            if oid == PKCS12CompatTranscoder.oidHMACWithSHA1 { return .sha1 }
            if oid == PKCS12CompatTranscoder.oidHMACWithSHA256 { return .sha256 }
            if oid == PKCS12CompatTranscoder.oidHMACWithSHA384 { return .sha384 }
            if oid == PKCS12CompatTranscoder.oidHMACWithSHA512 { return .sha512 }
            return nil
        }
    }

    static func hash(_ alg: HashAlgorithm, _ data: [UInt8]) -> [UInt8] {
        #if canImport(CommonCrypto)
        var digest = [UInt8](repeating: 0, count: alg.digestLength)
        data.withUnsafeBytes { buf in
            let ptr = buf.baseAddress
            let len = CC_LONG(buf.count)
            switch alg {
            case .sha1: _ = CC_SHA1(ptr, len, &digest)
            case .sha256: _ = CC_SHA256(ptr, len, &digest)
            case .sha384: _ = CC_SHA384(ptr, len, &digest)
            case .sha512: _ = CC_SHA512(ptr, len, &digest)
            }
        }
        return digest
        #else
        switch alg {
        case .sha1:
            return Array(AppleCodeSigningDigest.sha1(Data(data)))
        case .sha256:
            return Array(AppleCodeSigningDigest.sha256(Data(data)))
        case .sha384:
            return PureSHA512Family.digest(data, is384: true)
        case .sha512:
            return PureSHA512Family.digest(data, is384: false)
        }
        #endif
    }

    static func hmac(hash alg: HashAlgorithm, key: [UInt8], message: [UInt8]) -> [UInt8] {
        #if canImport(CommonCrypto)
        let ccAlg: CCHmacAlgorithm
        switch alg {
        case .sha1: ccAlg = CCHmacAlgorithm(kCCHmacAlgSHA1)
        case .sha256: ccAlg = CCHmacAlgorithm(kCCHmacAlgSHA256)
        case .sha384: ccAlg = CCHmacAlgorithm(kCCHmacAlgSHA384)
        case .sha512: ccAlg = CCHmacAlgorithm(kCCHmacAlgSHA512)
        }
        var out = [UInt8](repeating: 0, count: alg.digestLength)
        key.withUnsafeBytes { kBuf in
            message.withUnsafeBytes { mBuf in
                CCHmac(ccAlg, kBuf.baseAddress, kBuf.count, mBuf.baseAddress, mBuf.count, &out)
            }
        }
        return out
        #else
        let blockLen = alg.blockLength
        var kPrime = key.count > blockLen ? hash(alg, key) : key
        defer { zeroize(&kPrime) }
        if kPrime.count < blockLen {
            kPrime.append(contentsOf: [UInt8](repeating: 0, count: blockLen - kPrime.count))
        }
        var oPad = [UInt8](repeating: 0x5C, count: blockLen)
        var iPad = [UInt8](repeating: 0x36, count: blockLen)
        defer {
            zeroize(&oPad)
            zeroize(&iPad)
        }
        for i in 0..<blockLen {
            oPad[i] ^= kPrime[i]
            iPad[i] ^= kPrime[i]
        }
        var innerInput = [UInt8]()
        innerInput.reserveCapacity(blockLen + message.count)
        innerInput.append(contentsOf: iPad)
        innerInput.append(contentsOf: message)
        var innerHash = hash(alg, innerInput)
        zeroize(&innerInput)
        defer { zeroize(&innerHash) }

        var outerInput = [UInt8]()
        outerInput.reserveCapacity(blockLen + innerHash.count)
        outerInput.append(contentsOf: oPad)
        outerInput.append(contentsOf: innerHash)
        let result = hash(alg, outerInput)
        zeroize(&outerInput)
        return result
        #endif
    }

    static func pbkdf2(
        hash alg: HashAlgorithm,
        password: [UInt8],
        salt: [UInt8],
        iterations: Int,
        keyLength: Int
    ) -> [UInt8] {
        #if canImport(CommonCrypto)
        let prf: CCPseudoRandomAlgorithm
        switch alg {
        case .sha1: prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1)
        case .sha256: prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256)
        case .sha384: prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA384)
        case .sha512: prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512)
        }
        var out = [UInt8](repeating: 0, count: keyLength)
        let status = password.withUnsafeBytes { pBuf in
            salt.withUnsafeBytes { sBuf in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    pBuf.baseAddress?.assumingMemoryBound(to: Int8.self),
                    pBuf.count,
                    sBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    sBuf.count,
                    prf,
                    UInt32(iterations),
                    &out,
                    keyLength
                )
            }
        }
        if status == kCCSuccess {
            return out
        }
        zeroize(&out)
        #endif

        let hLen = alg.digestLength
        let blockCount = (keyLength + hLen - 1) / hLen
        var derived = [UInt8]()
        derived.reserveCapacity(blockCount * hLen)

        for blockIndex in 1...blockCount {
            var saltPlusIndex = salt
            saltPlusIndex.append(UInt8((blockIndex >> 24) & 0xFF))
            saltPlusIndex.append(UInt8((blockIndex >> 16) & 0xFF))
            saltPlusIndex.append(UInt8((blockIndex >> 8) & 0xFF))
            saltPlusIndex.append(UInt8(blockIndex & 0xFF))

            var u = hmac(hash: alg, key: password, message: saltPlusIndex)
            var t = u
            for _ in 1..<iterations {
                u = hmac(hash: alg, key: password, message: u)
                for j in 0..<hLen {
                    t[j] ^= u[j]
                }
            }
            derived.append(contentsOf: t)
            zeroize(&u)
            zeroize(&t)
        }

        let result = Array(derived.prefix(keyLength))
        zeroize(&derived)
        return result
    }

    /// RFC 7292 Appendix B.2 PKCS#12 Key Derivation Function.
    static func pkcs12KDF(
        hash alg: HashAlgorithm,
        id: UInt8,
        bmpPassword: [UInt8],
        salt: [UInt8],
        iterations: Int,
        outputLength: Int
    ) -> [UInt8] {
        let u = alg.digestLength
        let v = alg.blockLength
        var d = [UInt8](repeating: id, count: v)
        defer { zeroize(&d) }

        func padToBlockMultiple(_ input: [UInt8]) -> [UInt8] {
            guard !input.isEmpty else { return [] }
            let targetLen = v * ((input.count + v - 1) / v)
            var out = [UInt8](repeating: 0, count: targetLen)
            for i in 0..<targetLen {
                out[i] = input[i % input.count]
            }
            return out
        }

        var s = padToBlockMultiple(salt)
        var p = padToBlockMultiple(bmpPassword)
        var iBuf = s + p
        zeroize(&s)
        zeroize(&p)
        defer { zeroize(&iBuf) }

        let c = (outputLength + u - 1) / u
        var derived = [UInt8]()
        derived.reserveCapacity(c * u)

        for round in 1...c {
            var input = d + iBuf
            var a = hash(alg, input)
            zeroize(&input)
            for _ in 1..<iterations {
                let next = hash(alg, a)
                zeroize(&a)
                a = next
            }
            derived.append(contentsOf: a)

            if round < c && !iBuf.isEmpty {
                var b = [UInt8](repeating: 0, count: v)
                for idx in 0..<v {
                    b[idx] = a[idx % a.count]
                }
                for blockStart in stride(from: 0, to: iBuf.count, by: v) {
                    var carry: UInt16 = 1
                    for j in stride(from: v - 1, through: 0, by: -1) {
                        let sum = UInt16(iBuf[blockStart + j]) + UInt16(b[j]) + carry
                        iBuf[blockStart + j] = UInt8(sum & 0xFF)
                        carry = sum >> 8
                    }
                }
                zeroize(&b)
            }
            zeroize(&a)
        }

        let result = Array(derived.prefix(outputLength))
        zeroize(&derived)
        return result
    }

    // MARK: - Symmetric CBC Encrypt / Decrypt (CommonCrypto on Apple, Pure-Swift Fallback Elsewhere)

    static func cbcDecrypt(
        cipher: CipherKind,
        key: [UInt8],
        iv: [UInt8],
        ciphertext: [UInt8]
    ) throws -> [UInt8] {
        let blockSize = cipher.blockSize
        guard !ciphertext.isEmpty, ciphertext.count % blockSize == 0 else {
            throw PKCS12TranscodeError.invalidFormat("密文长度不是分组大小（\(blockSize) 字节）的整数倍")
        }
        guard key.count == cipher.keyLength, iv.count == blockSize else {
            throw PKCS12TranscodeError.invalidFormat("密钥或 IV 长度无效")
        }

        #if canImport(CommonCrypto)
        let ccAlg: CCAlgorithm = (cipher == .desEDE3CBC) ? CCAlgorithm(kCCAlgorithm3DES) : CCAlgorithm(kCCAlgorithmAES)
        var out = [UInt8](repeating: 0, count: ciphertext.count + blockSize)
        var outMoved = 0
        let status = key.withUnsafeBytes { kBuf in
            iv.withUnsafeBytes { ivBuf in
                ciphertext.withUnsafeBytes { cBuf in
                    out.withUnsafeMutableBytes { oBuf in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            ccAlg,
                            CCOptions(kCCOptionPKCS7Padding),
                            kBuf.baseAddress, kBuf.count,
                            ivBuf.baseAddress,
                            cBuf.baseAddress, cBuf.count,
                            oBuf.baseAddress, oBuf.count,
                            &outMoved
                        )
                    }
                }
            }
        }
        if status == kCCDecodeError {
            zeroize(&out)
            throw PKCS12TranscodeError.wrongPassword
        }
        guard status == kCCSuccess else {
            zeroize(&out)
            throw PKCS12TranscodeError.invalidFormat("CommonCrypto 解密失败（状态码 \(status)）")
        }
        let result = Array(out.prefix(outMoved))
        zeroize(&out)
        return result
        #else
        var padded = [UInt8](repeating: 0, count: ciphertext.count)
        defer { zeroize(&padded) }
        var prevBlock = iv
        defer { zeroize(&prevBlock) }

        switch cipher {
        case .aes128CBC, .aes192CBC, .aes256CBC:
            var aes = PureAES(key: key)
            defer { aes.zeroize() }
            for offset in stride(from: 0, to: ciphertext.count, by: 16) {
                let block = Array(ciphertext[offset..<(offset + 16)])
                var dec = aes.decryptBlock(block)
                for i in 0..<16 {
                    padded[offset + i] = dec[i] ^ prevBlock[i]
                }
                zeroize(&dec)
                prevBlock = block
            }
        case .desEDE3CBC:
            var tdes = PureTripleDES(key24: key)
            defer { tdes.zeroize() }
            for offset in stride(from: 0, to: ciphertext.count, by: 8) {
                let block = Array(ciphertext[offset..<(offset + 8)])
                var dec = tdes.decryptBlock(block)
                for i in 0..<8 {
                    padded[offset + i] = dec[i] ^ prevBlock[i]
                }
                zeroize(&dec)
                prevBlock = block
            }
        }
        return try removePKCS7Padding(padded, blockSize: blockSize)
        #endif
    }

    static func cbcEncrypt(
        cipher: CipherKind,
        key: [UInt8],
        iv: [UInt8],
        plaintext: [UInt8]
    ) throws -> [UInt8] {
        let blockSize = cipher.blockSize
        guard key.count == cipher.keyLength, iv.count == blockSize else {
            throw PKCS12TranscodeError.invalidFormat("加密密钥或 IV 长度无效")
        }

        #if canImport(CommonCrypto)
        let ccAlg: CCAlgorithm = (cipher == .desEDE3CBC) ? CCAlgorithm(kCCAlgorithm3DES) : CCAlgorithm(kCCAlgorithmAES)
        var out = [UInt8](repeating: 0, count: plaintext.count + blockSize)
        var outMoved = 0
        let status = key.withUnsafeBytes { kBuf in
            iv.withUnsafeBytes { ivBuf in
                plaintext.withUnsafeBytes { pBuf in
                    out.withUnsafeMutableBytes { oBuf in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            ccAlg,
                            CCOptions(kCCOptionPKCS7Padding),
                            kBuf.baseAddress, kBuf.count,
                            ivBuf.baseAddress,
                            pBuf.baseAddress, pBuf.count,
                            oBuf.baseAddress, oBuf.count,
                            &outMoved
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            zeroize(&out)
            throw PKCS12TranscodeError.invalidFormat("CommonCrypto 加密失败（状态码 \(status)）")
        }
        return Array(out.prefix(outMoved))
        #else
        let padLen = blockSize - (plaintext.count % blockSize)
        var padded = plaintext + [UInt8](repeating: UInt8(padLen), count: padLen)
        defer { zeroize(&padded) }
        var out = [UInt8](repeating: 0, count: padded.count)
        var prevBlock = iv
        defer { zeroize(&prevBlock) }

        switch cipher {
        case .aes128CBC, .aes192CBC, .aes256CBC:
            var aes = PureAES(key: key)
            defer { aes.zeroize() }
            for offset in stride(from: 0, to: padded.count, by: 16) {
                var xored = [UInt8](repeating: 0, count: 16)
                for i in 0..<16 { xored[i] = padded[offset + i] ^ prevBlock[i] }
                let enc = aes.encryptBlock(xored)
                zeroize(&xored)
                for i in 0..<16 { out[offset + i] = enc[i] }
                prevBlock = enc
            }
        case .desEDE3CBC:
            var tdes = PureTripleDES(key24: key)
            defer { tdes.zeroize() }
            for offset in stride(from: 0, to: padded.count, by: 8) {
                var xored = [UInt8](repeating: 0, count: 8)
                for i in 0..<8 { xored[i] = padded[offset + i] ^ prevBlock[i] }
                let enc = tdes.encryptBlock(xored)
                zeroize(&xored)
                for i in 0..<8 { out[offset + i] = enc[i] }
                prevBlock = enc
            }
        }
        return out
        #endif
    }

    private static func removePKCS7Padding(_ data: [UInt8], blockSize: Int) throws -> [UInt8] {
        guard !data.isEmpty, data.count % blockSize == 0 else {
            throw PKCS12TranscodeError.wrongPassword
        }
        let padLen = Int(data[data.count - 1])
        guard padLen >= 1, padLen <= blockSize, padLen <= data.count else {
            throw PKCS12TranscodeError.wrongPassword
        }
        var bad: UInt8 = 0
        for i in (data.count - padLen)..<data.count {
            bad |= data[i] ^ UInt8(padLen)
        }
        guard bad == 0 else {
            throw PKCS12TranscodeError.wrongPassword
        }
        return Array(data[0..<(data.count - padLen)])
    }
}

#if !canImport(CommonCrypto)
// MARK: - Pure-Swift Standard RFC Crypto Fallbacks (Non-Apple Hosts & Cross-Platform Unit Tests)

private enum PureSHA512Family {
    private static let k: [UInt64] = [
        0x428a2f98d728ae22, 0x7137449123ef65cd, 0xb5c0fbcfec4d3b2f, 0xe9b5dba58189dbbc,
        0x3956c25bf348b538, 0x59f111f1b605d019, 0x923f82a4af194f9b, 0xab1c5ed5da6d8118,
        0xd807aa98a3030242, 0x12835b0145706fbe, 0x243185be4ee4b28c, 0x550c7dc3d5ffb4e2,
        0x72be5d74f27b896f, 0x80deb1fe3b1696b1, 0x9bdc06a725c71235, 0xc19bf174cf692694,
        0xe49b69c19ef14ad2, 0xefbe4786384f25e3, 0x0fc19dc68b8cd5b5, 0x240ca1cc77ac9c65,
        0x2de92c6f592b0275, 0x4a7484aa6ea6e483, 0x5cb0a9dcbd41fbd4, 0x76f988da831153b5,
        0x983e5152ee66dfab, 0xa831c66d2db43210, 0xb00327c898fb213f, 0xbf597fc7beef0ee4,
        0xc6e00bf33da88fc2, 0xd5a79147930aa725, 0x06ca6351e003826f, 0x142929670a0e6e70,
        0x27b70a8546d22ffc, 0x2e1b21385c26c926, 0x4d2c6dfc5ac42aed, 0x53380d139d95b3df,
        0x650a73548baf63de, 0x766a0abb3c77b2a8, 0x81c2c92e47edaee6, 0x92722c851482353b,
        0xa2bfe8a14cf10364, 0xa81a664bbc423001, 0xc24b8b70d0f89791, 0xc76c51a30654be30,
        0xd192e819d6ef5218, 0xd69906245565a910, 0xf40e35855771202a, 0x106aa07032bbd1b8,
        0x19a4c116b8d2d0c8, 0x1e376c085141ab53, 0x2748774cdf8eeb99, 0x34b0bcb5e19b48a8,
        0x391c0cb3c5c95a63, 0x4ed8aa4ae3418acb, 0x5b9cca4f7763e373, 0x682e6ff3d6b2b8a3,
        0x748f82ee5defb2fc, 0x78a5636f43172f60, 0x84c87814a1f0ab72, 0x8cc702081a6439ec,
        0x90befffa23631e28, 0xa4506cebde82bde9, 0xbef9a3f7b2c67915, 0xc67178f2e372532b,
        0xca273eceea26619c, 0xd186b8c721c0c207, 0xeada7dd6cde0eb1e, 0xf57d4f7fee6ed178,
        0x06f067aa72176fba, 0x0a637dc5a2c898a6, 0x113f9804bef90dae, 0x1b710b35131c471b,
        0x28db77f523047d84, 0x32caab7b40c72493, 0x3c9ebe0a15c9bebc, 0x431d67c49c100d4c,
        0x4cc5d4becb3e42b6, 0x597f299cfc657e2a, 0x5fcb6fab3ad6faec, 0x6c44198c4a475817,
    ]

    static func digest(_ input: [UInt8], is384: Bool) -> [UInt8] {
        var bytes = input
        let bitLen = UInt64(bytes.count) &* 8
        bytes.append(0x80)
        while bytes.count % 128 != 112 { bytes.append(0) }
        // 128-bit big-endian bit length (upper 64 bits zero for <= 2^61 byte messages)
        for _ in 0..<8 { bytes.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8(truncatingIfNeeded: bitLen >> shift))
        }

        var h: [UInt64] = is384
            ? [0xcbbb9d5dc1059ed8, 0x629a292a367cd507, 0x9159015a3070dd17, 0x152fecd8f70e5939,
               0x67332667ffc00b31, 0x8eb44a8768581511, 0xdb0c2e0d64f98fa7, 0x47b5481dbefa4fa4]
            : [0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
               0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179]

        @inline(__always) func ror(_ v: UInt64, _ n: UInt64) -> UInt64 { (v >> n) | (v << (64 - n)) }

        var w = [UInt64](repeating: 0, count: 80)
        for chunkStart in stride(from: 0, to: bytes.count, by: 128) {
            for i in 0..<16 {
                let b = chunkStart + i * 8
                w[i] = (UInt64(bytes[b]) << 56) | (UInt64(bytes[b + 1]) << 48)
                    | (UInt64(bytes[b + 2]) << 40) | (UInt64(bytes[b + 3]) << 32)
                    | (UInt64(bytes[b + 4]) << 24) | (UInt64(bytes[b + 5]) << 16)
                    | (UInt64(bytes[b + 6]) << 8) | UInt64(bytes[b + 7])
            }
            for i in 16..<80 {
                let s0 = ror(w[i - 15], 1) ^ ror(w[i - 15], 8) ^ (w[i - 15] >> 7)
                let s1 = ror(w[i - 2], 19) ^ ror(w[i - 2], 61) ^ (w[i - 2] >> 6)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
            for i in 0..<80 {
                let S1 = ror(e, 14) ^ ror(e, 18) ^ ror(e, 41)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = hh &+ S1 &+ ch &+ k[i] &+ w[i]
                let S0 = ror(a, 28) ^ ror(a, 34) ^ ror(a, 39)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = S0 &+ maj
                hh = g; g = f; f = e; e = d &+ temp1
                d = c; c = b; b = a; a = temp1 &+ temp2
            }
            h[0] &+= a; h[1] &+= b; h[2] &+= c; h[3] &+= d
            h[4] &+= e; h[5] &+= f; h[6] &+= g; h[7] &+= hh
        }

        let words = is384 ? 6 : 8
        var out = [UInt8]()
        out.reserveCapacity(words * 8)
        for i in 0..<words {
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8(truncatingIfNeeded: h[i] >> shift))
            }
        }
        return out
    }
}

/// FIPS 197 AES-128 / AES-192 / AES-256 block cipher (used on non-Apple hosts).
private struct PureAES {
    private static let sbox: [UInt8] = [
        0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76,
        0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0,
        0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15,
        0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75,
        0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84,
        0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf,
        0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8,
        0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2,
        0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73,
        0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb,
        0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79,
        0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08,
        0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a,
        0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e,
        0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf,
        0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16,
    ]

    private static let invSbox: [UInt8] = {
        var inv = [UInt8](repeating: 0, count: 256)
        for (i, v) in sbox.enumerated() { inv[Int(v)] = UInt8(i) }
        return inv
    }()

    private static let rcon: [UInt8] = [0x00, 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1B, 0x36]

    private let rounds: Int
    private var roundKeys: [UInt8]

    init(key: [UInt8]) {
        let nk = key.count / 4
        let nr = nk + 6
        self.rounds = nr
        var rk = [UInt8](repeating: 0, count: 16 * (nr + 1))
        for i in 0..<key.count { rk[i] = key[i] }
        var temp = [UInt8](repeating: 0, count: 4)
        var wordIdx = nk
        while wordIdx < 4 * (nr + 1) {
            let prev = (wordIdx - 1) * 4
            temp[0] = rk[prev]; temp[1] = rk[prev + 1]; temp[2] = rk[prev + 2]; temp[3] = rk[prev + 3]
            if wordIdx % nk == 0 {
                let t = temp[0]
                temp[0] = Self.sbox[Int(temp[1])] ^ Self.rcon[wordIdx / nk]
                temp[1] = Self.sbox[Int(temp[2])]
                temp[2] = Self.sbox[Int(temp[3])]
                temp[3] = Self.sbox[Int(t)]
            } else if nk > 6 && (wordIdx % nk) == 4 {
                for j in 0..<4 { temp[j] = Self.sbox[Int(temp[j])] }
            }
            let back = (wordIdx - nk) * 4
            let dst = wordIdx * 4
            for j in 0..<4 { rk[dst + j] = rk[back + j] ^ temp[j] }
            wordIdx += 1
        }
        self.roundKeys = rk
    }

    mutating func zeroize() {
        PKCS12CompatTranscoder.zeroize(&roundKeys)
    }

    @inline(__always) private static func xtime(_ x: UInt8) -> UInt8 {
        (x << 1) ^ ((x & 0x80) != 0 ? 0x1B : 0x00)
    }

    @inline(__always) private static func mul(_ a: UInt8, _ b: UInt8) -> UInt8 {
        var x = a
        var y = b
        var res: UInt8 = 0
        for _ in 0..<8 {
            if (y & 1) != 0 { res ^= x }
            x = xtime(x)
            y >>= 1
        }
        return res
    }

    func encryptBlock(_ input: [UInt8]) -> [UInt8] {
        var s = input
        for i in 0..<16 { s[i] ^= roundKeys[i] }
        for r in 1...rounds {
            // SubBytes
            for i in 0..<16 { s[i] = Self.sbox[Int(s[i])] }
            // ShiftRows
            var t = s[1]; s[1] = s[5]; s[5] = s[9]; s[9] = s[13]; s[13] = t
            t = s[2]; s[2] = s[10]; s[10] = t; t = s[6]; s[6] = s[14]; s[14] = t
            t = s[15]; s[15] = s[11]; s[11] = s[7]; s[7] = s[3]; s[3] = t
            // MixColumns (except last round)
            if r < rounds {
                for c in 0..<4 {
                    let i = c * 4
                    let a0 = s[i], a1 = s[i + 1], a2 = s[i + 2], a3 = s[i + 3]
                    let u = a0 ^ a1 ^ a2 ^ a3
                    s[i]     = a0 ^ u ^ Self.xtime(a0 ^ a1)
                    s[i + 1] = a1 ^ u ^ Self.xtime(a1 ^ a2)
                    s[i + 2] = a2 ^ u ^ Self.xtime(a2 ^ a3)
                    s[i + 3] = a3 ^ u ^ Self.xtime(a3 ^ a0)
                }
            }
            // AddRoundKey
            let off = r * 16
            for i in 0..<16 { s[i] ^= roundKeys[off + i] }
        }
        return s
    }

    func decryptBlock(_ input: [UInt8]) -> [UInt8] {
        var s = input
        let lastOff = rounds * 16
        for i in 0..<16 { s[i] ^= roundKeys[lastOff + i] }
        for r in stride(from: rounds - 1, through: 0, by: -1) {
            // InvShiftRows
            var t = s[13]; s[13] = s[9]; s[9] = s[5]; s[5] = s[1]; s[1] = t
            t = s[2]; s[2] = s[10]; s[10] = t; t = s[6]; s[6] = s[14]; s[14] = t
            t = s[3]; s[3] = s[7]; s[7] = s[11]; s[11] = s[15]; s[15] = t
            // InvSubBytes
            for i in 0..<16 { s[i] = Self.invSbox[Int(s[i])] }
            // AddRoundKey
            let off = r * 16
            for i in 0..<16 { s[i] ^= roundKeys[off + i] }
            // InvMixColumns (except round 0)
            if r > 0 {
                for c in 0..<4 {
                    let i = c * 4
                    let a0 = s[i], a1 = s[i + 1], a2 = s[i + 2], a3 = s[i + 3]
                    s[i]     = Self.mul(a0, 14) ^ Self.mul(a1, 11) ^ Self.mul(a2, 13) ^ Self.mul(a3, 9)
                    s[i + 1] = Self.mul(a0, 9)  ^ Self.mul(a1, 14) ^ Self.mul(a2, 11) ^ Self.mul(a3, 13)
                    s[i + 2] = Self.mul(a0, 13) ^ Self.mul(a1, 9)  ^ Self.mul(a2, 14) ^ Self.mul(a3, 11)
                    s[i + 3] = Self.mul(a0, 11) ^ Self.mul(a1, 13) ^ Self.mul(a2, 9)  ^ Self.mul(a3, 14)
                }
            }
        }
        return s
    }
}

/// FIPS 46-3 DES-EDE3 (3-Key Triple DES) block cipher (used on non-Apple hosts).
private struct PureTripleDES {
    private static let ip: [Int] = [
        58,50,42,34,26,18,10,2, 60,52,44,36,28,20,12,4, 62,54,46,38,30,22,14,6, 64,56,48,40,32,24,16,8,
        57,49,41,33,25,17,9,1,  59,51,43,35,27,19,11,3, 61,53,45,37,29,21,13,5, 63,55,47,39,31,23,15,7
    ]
    private static let fp: [Int] = [
        40,8,48,16,56,24,64,32, 39,7,47,15,55,23,63,31, 38,6,46,14,54,22,62,30, 37,5,45,13,53,21,61,29,
        36,4,44,12,52,20,60,28, 35,3,43,11,51,19,59,27, 34,2,42,10,50,18,58,26, 33,1,41,9,49,17,57,25
    ]
    private static let expandTable: [Int] = [
        32,1,2,3,4,5, 4,5,6,7,8,9, 8,9,10,11,12,13, 12,13,14,15,16,17,
        16,17,18,19,20,21, 20,21,22,23,24,25, 24,25,26,27,28,29, 28,29,30,31,32,1
    ]
    private static let pTable: [Int] = [
        16,7,20,21,29,12,28,17, 1,15,23,26,5,18,31,10,
        2,8,24,14,32,27,3,9, 19,13,30,6,22,11,4,25
    ]
    private static let pc1: [Int] = [
        57,49,41,33,25,17,9, 1,58,50,42,34,26,18, 10,2,59,51,43,35,27, 19,11,3,60,52,44,36,
        63,55,47,39,31,23,15, 7,62,54,46,38,30,22, 14,6,61,53,45,37,29, 21,13,5,28,20,12,4
    ]
    private static let pc2: [Int] = [
        14,17,11,24,1,5, 3,28,15,6,21,10, 23,19,12,4,26,8, 16,7,27,20,13,2,
        41,52,31,37,47,55, 30,40,51,45,33,48, 44,49,39,56,34,53, 46,42,50,36,29,32
    ]
    private static let shifts: [Int] = [1,1,2,2,2,2,2,2,1,2,2,2,2,2,2,1]
    private static let sboxes: [[UInt8]] = [
        [14,4,13,1,2,15,11,8,3,10,6,12,5,9,0,7, 0,15,7,4,14,2,13,1,10,6,12,11,9,5,3,8,
         4,1,14,8,13,6,2,11,15,12,9,7,3,10,5,0, 15,12,8,2,4,9,1,7,5,11,3,14,10,0,6,13],
        [15,1,8,14,6,11,3,4,9,7,2,13,12,0,5,10, 3,13,4,7,15,2,8,14,12,0,1,10,6,9,11,5,
         0,14,7,11,10,4,13,1,5,8,12,6,9,3,2,15, 13,8,10,1,3,15,4,2,11,6,7,12,0,5,14,9],
        [10,0,9,14,6,3,15,5,1,13,12,7,11,4,2,8, 13,7,0,9,3,4,6,10,2,8,5,14,12,11,15,1,
         13,6,4,9,8,15,3,0,11,1,2,12,5,10,14,7, 1,10,13,0,6,9,8,7,4,15,14,3,11,5,2,12],
        [7,13,14,3,0,6,9,10,1,2,8,5,11,12,4,15, 13,8,11,5,6,15,0,3,4,7,2,12,1,10,14,9,
         10,6,9,0,12,11,7,13,15,1,3,14,5,2,8,4, 3,15,0,6,10,1,13,8,9,4,5,11,12,7,2,14],
        [2,12,4,1,7,10,11,6,8,5,3,15,13,0,14,9, 14,11,2,12,4,7,13,1,5,0,15,10,3,9,8,6,
         4,2,1,11,10,13,7,8,15,9,12,5,6,3,0,14, 11,8,12,7,1,14,2,13,6,15,0,9,10,4,5,3],
        [12,1,10,15,9,2,6,8,0,13,3,4,14,7,5,11, 10,15,4,2,7,12,9,5,6,1,13,14,0,11,3,8,
         9,14,15,5,2,8,12,3,7,0,4,10,1,13,11,6, 4,3,2,12,9,5,15,10,11,14,1,7,6,0,8,13],
        [4,11,2,14,15,0,8,13,3,12,9,7,5,10,6,1, 13,0,11,7,4,9,1,10,14,3,5,12,2,15,8,6,
         1,4,11,13,12,3,7,14,10,15,6,8,0,5,9,2, 6,11,13,8,1,4,10,7,9,5,0,15,14,2,3,12],
        [13,2,8,4,6,15,11,1,10,9,3,14,5,0,12,7, 1,15,13,8,10,3,7,4,12,5,6,11,0,14,9,2,
         7,11,4,1,9,12,14,2,0,6,10,13,15,3,5,8, 2,1,14,7,4,10,8,13,15,12,9,0,3,5,6,11]
    ]

    private var k1: [UInt64]
    private var k2: [UInt64]
    private var k3: [UInt64]

    init(key24: [UInt8]) {
        self.k1 = Self.subkeys(Self.bytesToUInt64(Array(key24[0..<8])))
        self.k2 = Self.subkeys(Self.bytesToUInt64(Array(key24[8..<16])))
        self.k3 = Self.subkeys(Self.bytesToUInt64(Array(key24[16..<24])))
    }

    mutating func zeroize() {
        for i in k1.indices { k1[i] = 0 }
        for i in k2.indices { k2[i] = 0 }
        for i in k3.indices { k3[i] = 0 }
    }

    func encryptBlock(_ input: [UInt8]) -> [UInt8] {
        let b = Self.bytesToUInt64(input)
        let r1 = Self.des(b, subkeys: k1, decrypt: false)
        let r2 = Self.des(r1, subkeys: k2, decrypt: true)
        let r3 = Self.des(r2, subkeys: k3, decrypt: false)
        return Self.uint64ToBytes(r3)
    }

    func decryptBlock(_ input: [UInt8]) -> [UInt8] {
        let b = Self.bytesToUInt64(input)
        let r1 = Self.des(b, subkeys: k3, decrypt: true)
        let r2 = Self.des(r1, subkeys: k2, decrypt: false)
        let r3 = Self.des(r2, subkeys: k1, decrypt: true)
        return Self.uint64ToBytes(r3)
    }

    private static func permute(_ val: UInt64, table: [Int], inputBits: Int) -> UInt64 {
        var out: UInt64 = 0
        for pos in table {
            out = (out << 1) | ((val >> (inputBits - pos)) & 1)
        }
        return out
    }

    private static func subkeys(_ key: UInt64) -> [UInt64] {
        let key56 = permute(key, table: pc1, inputBits: 64)
        var c = UInt32((key56 >> 28) & 0x0FFFFFFF)
        var d = UInt32(key56 & 0x0FFFFFFF)
        var out = [UInt64]()
        out.reserveCapacity(16)
        for s in shifts {
            c = ((c << s) | (c >> (28 - s))) & 0x0FFFFFFF
            d = ((d << s) | (d >> (28 - s))) & 0x0FFFFFFF
            let cd = (UInt64(c) << 28) | UInt64(d)
            out.append(permute(cd, table: pc2, inputBits: 56))
        }
        return out
    }

    private static func feistel(_ r: UInt32, _ subkey: UInt64) -> UInt32 {
        let expanded = permute(UInt64(r), table: expandTable, inputBits: 32) ^ subkey
        var sOut: UInt32 = 0
        for box in 0..<8 {
            let chunk = Int((expanded >> (42 - box * 6)) & 0x3F)
            let row = ((chunk & 0x20) >> 4) | (chunk & 0x01)
            let col = (chunk >> 1) & 0x0F
            sOut = (sOut << 4) | UInt32(sboxes[box][row * 16 + col])
        }
        return UInt32(permute(UInt64(sOut), table: pTable, inputBits: 32))
    }

    private static func des(_ block: UInt64, subkeys: [UInt64], decrypt: Bool) -> UInt64 {
        let permuted = permute(block, table: ip, inputBits: 64)
        var l = UInt32((permuted >> 32) & 0xFFFFFFFF)
        var r = UInt32(permuted & 0xFFFFFFFF)
        for i in 0..<16 {
            let k = subkeys[decrypt ? (15 - i) : i]
            let nextR = l ^ feistel(r, k)
            l = r
            r = nextR
        }
        let preOutput = (UInt64(r) << 32) | UInt64(l)
        return permute(preOutput, table: fp, inputBits: 64)
    }

    private static func bytesToUInt64(_ bytes: [UInt8]) -> UInt64 {
        var out: UInt64 = 0
        for b in bytes { out = (out << 8) | UInt64(b) }
        return out
    }

    private static func uint64ToBytes(_ v: UInt64) -> [UInt8] {
        (0..<8).map { UInt8((v >> ((7 - $0) * 8)) & 0xFF) }
    }
}
#endif
