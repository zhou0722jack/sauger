import Foundation
#if canImport(Security) && (os(iOS) || os(macOS))
import Security
#endif

/// Parsed public X.509 certificate metadata extracted strictly from public DER bytes.
/// Never contains private keys, passphrases, or raw PKCS#12 payloads.
struct X509CertificateSummary: Equatable, Sendable {
    let commonName: String
    let issuerName: String
    let organization: String?
    let organizationalUnit: String?
    let serialHex: String
    let sha256Fingerprint: String
    let notBefore: Date
    let notAfter: Date
    let hasDigitalSignatureUsage: Bool?
    let extendedKeyUsages: [String]
    /// Exact raw DER bytes of the TBSCertificate `issuer` SEQUENCE (for RFC 5652 IssuerAndSerialNumber).
    let rawIssuerDER: Data
    /// Exact raw DER TLV of the TBSCertificate `serialNumber` INTEGER.
    let rawSerialIntegerDER: Data
    /// Exact raw DER TLV of the TBSCertificate `subjectPublicKeyInfo` SEQUENCE.
    let subjectPublicKeyInfoDER: Data

    var hasCodeSigningEKU: Bool? {
        guard !extendedKeyUsages.isEmpty else { return nil }
        return extendedKeyUsages.contains("1.3.6.1.5.5.7.3.3") || extendedKeyUsages.contains("2.5.29.37.0")
    }

    var isAppleIssuer: Bool {
        let lower = issuerName.lowercased()
        return lower.contains("apple") || lower.contains("worldwide developer relations")
    }

    var extendedKeyUsageLabels: [String] {
        extendedKeyUsages.map { oid in
            switch oid {
            case "1.3.6.1.5.5.7.3.3": return "代码签名 (codeSigning)"
            case "1.3.6.1.5.5.7.3.1": return "服务端认证 (serverAuth)"
            case "1.3.6.1.5.5.7.3.2": return "客户端认证 (clientAuth)"
            case "1.3.6.1.5.5.7.3.4": return "邮件保护 (emailProtection)"
            case "2.5.29.37.0": return "任意扩展用途 (anyExtendedKeyUsage)"
            default: return oid
            }
        }
    }
}

/// Pure-Swift bounded ASN.1 / X.509 DER certificate reader.
/// Works identically on iOS, macOS, Linux, and Windows without private APIs.
enum X509CertificateInspector {
    private struct TLV {
        let tag: UInt8
        let valueStart: Int
        let valueEnd: Int
        let nextOffset: Int
    }

    static func parse(_ der: Data) throws -> X509CertificateSummary {
        guard !der.isEmpty, der.count <= 256 * 1024 else {
            throw Failure("证书 DER 数据为空或超出大小限制")
        }
        let bytes = Array(der)
        let root = try readTLV(bytes, at: 0, limit: bytes.count)
        guard root.tag == 0x30 else { throw Failure("证书格式无效（根节点不是 DER SEQUENCE）") }

        let tbs = try readTLV(bytes, at: root.valueStart, limit: root.valueEnd)
        guard tbs.tag == 0x30 else { throw Failure("证书格式无效（缺少 TBSCertificate）") }

        var cursor = tbs.valueStart
        let limit = tbs.valueEnd

        // Optional [0] EXPLICIT version
        var first = try readTLV(bytes, at: cursor, limit: limit)
        if first.tag == 0xA0 {
            cursor = first.nextOffset
            first = try readTLV(bytes, at: cursor, limit: limit)
        }

        // serialNumber (INTEGER)
        guard first.tag == 0x02 else { throw Failure("证书缺少序列号字段") }
        let rawSerialIntegerDER = Data(bytes[cursor..<first.nextOffset])
        let serialHex = bytes[first.valueStart..<first.valueEnd]
            .map { String(format: "%02X", $0) }
            .joined()
        cursor = first.nextOffset

        // signature AlgorithmIdentifier (SEQUENCE)
        let sigAlg = try readTLV(bytes, at: cursor, limit: limit)
        guard sigAlg.tag == 0x30 else { throw Failure("证书缺少签名算法字段") }
        cursor = sigAlg.nextOffset

        // issuer (Name)
        let issuerTLV = try readTLV(bytes, at: cursor, limit: limit)
        guard issuerTLV.tag == 0x30 else { throw Failure("证书缺少颁发者字段") }
        let rawIssuerDER = Data(bytes[cursor..<issuerTLV.nextOffset])
        let issuerAttrs = parseName(bytes, start: issuerTLV.valueStart, end: issuerTLV.valueEnd)
        cursor = issuerTLV.nextOffset

        // validity (SEQUENCE { notBefore, notAfter })
        let validityTLV = try readTLV(bytes, at: cursor, limit: limit)
        guard validityTLV.tag == 0x30 else { throw Failure("证书缺少有效期字段") }
        let notBeforeTLV = try readTLV(bytes, at: validityTLV.valueStart, limit: validityTLV.valueEnd)
        let notAfterTLV = try readTLV(bytes, at: notBeforeTLV.nextOffset, limit: validityTLV.valueEnd)
        let notBefore = try parseASN1Time(bytes, tlv: notBeforeTLV)
        let notAfter = try parseASN1Time(bytes, tlv: notAfterTLV)
        cursor = validityTLV.nextOffset

        // subject (Name)
        let subjectTLV = try readTLV(bytes, at: cursor, limit: limit)
        guard subjectTLV.tag == 0x30 else { throw Failure("证书缺少主体名称字段") }
        let subjectAttrs = parseName(bytes, start: subjectTLV.valueStart, end: subjectTLV.valueEnd)
        cursor = subjectTLV.nextOffset

        // subjectPublicKeyInfo (SEQUENCE)
        let spkiTLV = try readTLV(bytes, at: cursor, limit: limit)
        guard spkiTLV.tag == 0x30 else { throw Failure("证书缺少公钥信息字段") }
        let subjectPublicKeyInfoDER = Data(bytes[cursor..<spkiTLV.nextOffset])
        cursor = spkiTLV.nextOffset

        // Optional issuerUniqueID [1], subjectUniqueID [2], extensions [3]
        var digitalSignature: Bool?
        var ekuOIDs = [String]()
        var steps = 0
        while cursor < limit && steps < 16 {
            steps += 1
            let field = try readTLV(bytes, at: cursor, limit: limit)
            cursor = field.nextOffset
            if field.tag == 0xA3 {
                let parsed = parseExtensions(bytes, start: field.valueStart, end: field.valueEnd)
                digitalSignature = parsed.digitalSignature
                ekuOIDs = parsed.ekuOIDs
            }
        }

        let commonName = subjectAttrs["2.5.4.3"]
            ?? subjectAttrs["2.5.4.10"]
            ?? subjectAttrs["2.5.4.11"]
            ?? "未命名证书"
        let issuerName = issuerAttrs["2.5.4.3"]
            ?? issuerAttrs["2.5.4.10"]
            ?? "未知颁发者"

        return X509CertificateSummary(
            commonName: sanitizeDisplay(commonName),
            issuerName: sanitizeDisplay(issuerName),
            organization: subjectAttrs["2.5.4.10"].map(sanitizeDisplay),
            organizationalUnit: subjectAttrs["2.5.4.11"].map(sanitizeDisplay),
            serialHex: serialHex.isEmpty ? "00" : serialHex,
            sha256Fingerprint: NativeZip.digest(der),
            notBefore: notBefore,
            notAfter: notAfter,
            hasDigitalSignatureUsage: digitalSignature,
            extendedKeyUsages: ekuOIDs,
            rawIssuerDER: rawIssuerDER,
            rawSerialIntegerDER: rawSerialIntegerDER,
            subjectPublicKeyInfoDER: subjectPublicKeyInfoDER
        )
    }

    private static func readTLV(_ bytes: [UInt8], at offset: Int, limit: Int) throws -> TLV {
        guard offset >= 0, offset + 2 <= limit else {
            throw Failure("DER 结构截断")
        }
        let tag = bytes[offset]
        let lenByte = bytes[offset + 1]
        var cursor = offset + 2
        let length: Int
        if lenByte & 0x80 == 0 {
            length = Int(lenByte)
        } else {
            let count = Int(lenByte & 0x7F)
            guard count >= 1, count <= 4, cursor + count <= limit else {
                throw Failure("DER 长度字段无效")
            }
            var value = 0
            for i in 0..<count {
                value = (value << 8) | Int(bytes[cursor + i])
            }
            cursor += count
            length = value
        }
        guard length >= 0, cursor <= limit - length else {
            throw Failure("DER 字段超出边界")
        }
        return TLV(tag: tag, valueStart: cursor, valueEnd: cursor + length, nextOffset: cursor + length)
    }

    private static func parseOID(_ bytes: [UInt8], start: Int, end: Int) -> String? {
        guard start < end, end - start <= 64 else { return nil }
        let first = Int(bytes[start])
        let firstArc = min(2, first / 40)
        let secondArc = first - firstArc * 40
        var parts = [String(firstArc), String(secondArc)]
        var idx = start + 1
        while idx < end {
            var value: UInt64 = 0
            var more = true
            var len = 0
            while idx < end && more {
                let b = bytes[idx]
                idx += 1
                len += 1
                guard len <= 8 else { return nil }
                value = (value << 7) | UInt64(b & 0x7F)
                more = (b & 0x80) != 0
            }
            guard !more else { return nil }
            parts.append(String(value))
        }
        return parts.joined(separator: ".")
    }

    private static func parseName(_ bytes: [UInt8], start: Int, end: Int) -> [String: String] {
        var result = [String: String]()
        var cursor = start
        var safety = 0
        while cursor < end && safety < 64 {
            safety += 1
            guard let rdn = try? readTLV(bytes, at: cursor, limit: end) else { break }
            cursor = rdn.nextOffset
            guard rdn.tag == 0x31 else { continue }
            var inner = rdn.valueStart
            while inner < rdn.valueEnd {
                guard let atv = try? readTLV(bytes, at: inner, limit: rdn.valueEnd) else { break }
                inner = atv.nextOffset
                guard atv.tag == 0x30,
                      let oidTLV = try? readTLV(bytes, at: atv.valueStart, limit: atv.valueEnd),
                      oidTLV.tag == 0x06,
                      let oid = parseOID(bytes, start: oidTLV.valueStart, end: oidTLV.valueEnd),
                      let valTLV = try? readTLV(bytes, at: oidTLV.nextOffset, limit: atv.valueEnd) else {
                    continue
                }
                if let text = decodeString(bytes, tlv: valTLV), !text.isEmpty, result[oid] == nil {
                    result[oid] = text
                }
            }
        }
        return result
    }

    private static func decodeString(_ bytes: [UInt8], tlv: TLV) -> String? {
        let slice = Data(bytes[tlv.valueStart..<tlv.valueEnd])
        switch tlv.tag {
        case 0x0C, 0x13, 0x16, 0x14, 0x1A:
            return String(data: slice, encoding: .utf8) ?? String(data: slice, encoding: .isoLatin1)
        case 0x1E:
            return String(data: slice, encoding: .utf16BigEndian)
        default:
            return String(data: slice, encoding: .utf8)
        }
    }

    private static func parseASN1Time(_ bytes: [UInt8], tlv: TLV) throws -> Date {
        guard let raw = String(bytes: bytes[tlv.valueStart..<tlv.valueEnd], encoding: .ascii),
              raw.hasSuffix("Z") else {
            throw Failure("证书有效期格式不受支持")
        }
        let body = String(raw.dropLast())
        let mainPart = body.split(separator: ".", maxSplits: 1).first.map(String.init) ?? body
        let year: Int
        let rest: String
        if tlv.tag == 0x17, mainPart.count == 12 {
            guard let yy = Int(mainPart.prefix(2)) else { throw Failure("证书 UTCTime 无效") }
            year = yy >= 50 ? 1900 + yy : 2000 + yy
            rest = String(mainPart.dropFirst(2))
        } else if tlv.tag == 0x18, mainPart.count == 14 {
            guard let yyyy = Int(mainPart.prefix(4)) else { throw Failure("证书 GeneralizedTime 无效") }
            year = yyyy
            rest = String(mainPart.dropFirst(4))
        } else {
            throw Failure("证书时间戳长度无效")
        }
        guard rest.count == 10,
              let month = Int(rest.prefix(2)),
              let day = Int(rest.dropFirst(2).prefix(2)),
              let hour = Int(rest.dropFirst(4).prefix(2)),
              let minute = Int(rest.dropFirst(6).prefix(2)),
              let second = Int(rest.dropFirst(8).prefix(2)) else {
            throw Failure("证书时间戳内容无效")
        }
        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = TimeZone(secondsFromGMT: 0)
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        guard let date = comps.date else { throw Failure("无法解析证书日期") }
        return date
    }

    private static func parseExtensions(_ bytes: [UInt8], start: Int, end: Int) -> (digitalSignature: Bool?, ekuOIDs: [String]) {
        guard let seq = try? readTLV(bytes, at: start, limit: end), seq.tag == 0x30 else {
            return (nil, [])
        }
        var digitalSignature: Bool?
        var ekuOIDs = [String]()
        var cursor = seq.valueStart
        var count = 0
        while cursor < seq.valueEnd && count < 64 {
            count += 1
            guard let ext = try? readTLV(bytes, at: cursor, limit: seq.valueEnd) else { break }
            cursor = ext.nextOffset
            guard ext.tag == 0x30,
                  let oidTLV = try? readTLV(bytes, at: ext.valueStart, limit: ext.valueEnd),
                  oidTLV.tag == 0x06,
                  let oid = parseOID(bytes, start: oidTLV.valueStart, end: oidTLV.valueEnd) else {
                continue
            }
            var valOffset = oidTLV.nextOffset
            guard let nextTLV = try? readTLV(bytes, at: valOffset, limit: ext.valueEnd) else { continue }
            let octetTLV: TLV
            if nextTLV.tag == 0x01 {
                valOffset = nextTLV.nextOffset
                guard let afterBool = try? readTLV(bytes, at: valOffset, limit: ext.valueEnd),
                      afterBool.tag == 0x04 else { continue }
                octetTLV = afterBool
            } else if nextTLV.tag == 0x04 {
                octetTLV = nextTLV
            } else {
                continue
            }

            if oid == "2.5.29.15" {
                // KeyUsage ::= BIT STRING { digitalSignature (0), ... }
                if let bitStr = try? readTLV(bytes, at: octetTLV.valueStart, limit: octetTLV.valueEnd),
                   bitStr.tag == 0x03,
                   bitStr.valueEnd - bitStr.valueStart >= 2 {
                    let firstBits = bytes[bitStr.valueStart + 1]
                    digitalSignature = (firstBits & 0x80) != 0
                }
            } else if oid == "2.5.29.37" {
                // ExtKeyUsageSyntax ::= SEQUENCE SIZE (1..MAX) OF KeyPurposeId
                if let ekuSeq = try? readTLV(bytes, at: octetTLV.valueStart, limit: octetTLV.valueEnd),
                   ekuSeq.tag == 0x30 {
                    var ekuPos = ekuSeq.valueStart
                    var ekuCount = 0
                    while ekuPos < ekuSeq.valueEnd && ekuCount < 32 {
                        ekuCount += 1
                        guard let item = try? readTLV(bytes, at: ekuPos, limit: ekuSeq.valueEnd) else { break }
                        ekuPos = item.nextOffset
                        if item.tag == 0x06, let itemOID = parseOID(bytes, start: item.valueStart, end: item.valueEnd) {
                            ekuOIDs.append(itemOID)
                        }
                    }
                }
            }
        }
        return (digitalSignature, ekuOIDs)
    }

    private static func sanitizeDisplay(_ text: String) -> String {
        let cleaned = text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
        return String(cleaned.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
    }
}

/// Non-sensitive metadata describing the app-managed signing certificate identity
/// stored in the device Keychain. Never contains private keys, passwords, or `.p12` bytes.
struct SigningCertificateRecord: Codable, Equatable, Sendable {
    let slotID: String
    let commonName: String
    let issuerName: String
    let organization: String?
    let organizationalUnit: String?
    let serialHex: String
    let sha256Fingerprint: String
    let notBefore: Date
    let notAfter: Date
    let keyAlgorithm: String
    let keySizeBits: Int
    let hasPrivateKey: Bool
    let hasDigitalSignatureUsage: Bool?
    let hasCodeSigningEKU: Bool?
    let extendedKeyUsages: [String]
    let isAppleIssuer: Bool
    let importedAt: Date
    let sourceFileName: String

    var shortFingerprint: String {
        let upper = sha256Fingerprint.uppercased()
        guard upper.count >= 16 else { return upper }
        return "\(upper.prefix(8))…\(upper.suffix(8))"
    }

    var keySummary: String {
        keySizeBits > 0 ? "\(keyAlgorithm) · \(keySizeBits) 位" : keyAlgorithm
    }

    var purposeSummary: String {
        if hasCodeSigningEKU == true {
            return hasDigitalSignatureUsage == false ? "扩展用途含代码签名，但缺少数字签名标志" : "支持代码签名 (codeSigning)"
        }
        if hasCodeSigningEKU == false {
            return "不包含代码签名用途"
        }
        if hasDigitalSignatureUsage == true {
            return "含数字签名用途（未显式声明 codeSigning 扩展用途）"
        }
        return "未显式声明代码签名扩展用途"
    }

    func validityIssue(at now: Date) -> String? {
        if now < notBefore {
            return "证书尚未生效（生效时间：\(Self.formatDate(notBefore))）"
        }
        if now >= notAfter {
            return "证书已过期（到期时间：\(Self.formatDate(notAfter))）"
        }
        return nil
    }

    func daysRemaining(from now: Date) -> Int {
        Int(floor(notAfter.timeIntervalSince(now) / 86_400))
    }

    static func formatDate(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        return fmt.string(from: date)
    }
}

/// Clear distinction between Keychain import status and actual on-device native execution readiness.
enum SigningCertificateStatus: Equatable, Sendable {
    case notConfigured
    case importedReady(SigningCertificateRecord)
    case importedNeedsAttention(SigningCertificateRecord, reason: String)
    case unavailable(reason: String)

    var record: SigningCertificateRecord? {
        switch self {
        case .importedReady(let r), .importedNeedsAttention(let r, _): return r
        case .notConfigured, .unavailable: return nil
        }
    }

    var isIdentityReady: Bool {
        if case .importedReady = self { return true }
        return false
    }

    var badgeTitle: String {
        switch self {
        case .notConfigured: return "未导入"
        case .importedReady: return "本地已就绪"
        case .importedNeedsAttention(_, let reason):
            return reason.contains("过期") ? "已过期" : "需检查"
        case .unavailable: return "暂不可用"
        }
    }

    var shortSummary: String {
        switch self {
        case .notConfigured:
            return "未导入 P12 签名证书"
        case .importedReady(let record):
            return "已导入：\(record.commonName)（有效期至 \(SigningCertificateRecord.formatDate(record.notAfter))）"
        case .importedNeedsAttention(let record, let reason):
            return "\(record.commonName) · \(reason)"
        case .unavailable(let reason):
            return reason
        }
    }

    /// Always shown wherever signing status appears so Keychain development signing
    /// is cleanly decoupled from on-device native app launch.
    static let platformBoundaryNote =
        "已导入的 P12 证书保存在本机系统钥匙串（仅本设备解锁时可用，不导出私钥、不存明文密码），配合已核验的 .mobileprovision 描述文件可用于本机签发与独立验签 Sauger 自产开发 IPA；但这不等同于可在 iOS/iPadOS 纯本机离线直接安装或启动该原生 App。"
}

/// Marker protocol for opaque Sendable platform identity handles.
protocol SigningIdentityHandle: AnyObject, Sendable {}

/// Result returned by parsing a PKCS#12 payload before validation & Keychain persistence.
struct ParsedPKCS12Identity: Sendable {
    let certificateDER: Data
    let subjectSummaryFallback: String?
    let hasPrivateKey: Bool
    let keyAlgorithm: String
    let keySizeBits: Int
    /// Opaque platform handle (e.g. `SecIdentity` on Apple platforms, test token in unit tests).
    let handle: any SigningIdentityHandle
}

/// Supported cryptographic signature algorithms for Apple CMS CodeDirectory signing.
enum CodeSigningKeyAlgorithm: String, Codable, Equatable, Sendable {
    case rsaSHA256 = "rsa_sha256"
    case ecdsaSHA256 = "ecdsa_sha256"

    var signatureAlgorithmOID: [UInt8] {
        switch self {
        case .rsaSHA256:
            // 1.2.840.113549.1.1.11 (sha256WithRSAEncryption)
            return [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B]
        case .ecdsaSHA256:
            // 1.2.840.10045.4.3.2 (ecdsa-with-SHA256)
            return [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]
        }
    }

    var includesNullParameters: Bool {
        self == .rsaSHA256
    }

    var verificationAlgorithm: CMSVerificationAlgorithm {
        switch self {
        case .rsaSHA256: return .rsaSHA256
        case .ecdsaSHA256: return .ecdsaSHA256
        }
    }
}

/// Cryptographic algorithms supported exclusively during independent CMS signature verification.
/// Includes `rsaSHA1` strictly to verify Apple's own `.mobileprovision` CMS signatures (never used for signing).
enum CMSVerificationAlgorithm: String, Codable, Equatable, Sendable {
    case rsaSHA256 = "rsa_sha256"
    case ecdsaSHA256 = "ecdsa_sha256"
    case rsaSHA1 = "rsa_sha1"
}

/// https://www.apple.com/certificateauthority/AppleWWDRCAG3.cer
/// Public intermediate for offline development signing. Never a trust anchor.
enum AppleSigningIntermediates {
    static let g3SHA256 = "dcf21878c77f4198e4b4614f03d696d89c66c66008d4244e1b99161aac91601f"
    static let g3 = Data(base64Encoded: """
        MIIEUTCCAzmgAwIBAgIQfK9pCiW3Of57m0R6wXjF7jANBgkqhkiG9w0BAQsFADBiMQswCQYDVQQG
        EwJVUzETMBEGA1UEChMKQXBwbGUgSW5jLjEmMCQGA1UECxMdQXBwbGUgQ2VydGlmaWNhdGlvbiBB
        dXRob3JpdHkxFjAUBgNVBAMTDUFwcGxlIFJvb3QgQ0EwHhcNMjAwMjE5MTgxMzQ3WhcNMzAwMjIw
        MDAwMDAwWjB1MUQwQgYDVQQDDDtBcHBsZSBXb3JsZHdpZGUgRGV2ZWxvcGVyIFJlbGF0aW9ucyBD
        ZXJ0aWZpY2F0aW9uIEF1dGhvcml0eTELMAkGA1UECwwCRzMxEzARBgNVBAoMCkFwcGxlIEluYy4x
        CzAJBgNVBAYTAlVTMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA2PWJ/KhZC4fHTJEu
        LVaQ03gdpDDppUjvC0O/LYT7JF1FG+XrWTYSXFRknmxiLbTGl8rMPPbWBpH85QKmHGq0edVny6zp
        PwcR4YS8Rx1mjjmi6LRJ7TrS4RBgeo6TjMrA2gzAg9Dj+ZHWp4zIwXPirkbRYp2SqJBgN31ols2N
        4Pyb+ni743uvLRfdW/6AWSN1F7gSwe0b5TTO/iK1nkmw5VW/j4SiPKi6xYaVFuQAyZ8D0MyzOhZ7
        1gVcnetHrg21LYwOaU1A0EtMOwSejSGxrC5DVDDOwYqGlJhL32oNP/77HK6XF8J4CjDgXx9UO0m3
        JQAaN4LSVpelUkl8YDib7wIDAQABo4HvMIHsMBIGA1UdEwEB/wQIMAYBAf8CAQAwHwYDVR0jBBgw
        FoAUK9BpR5R2Cf70a40uQKb3R01/CF4wRAYIKwYBBQUHAQEEODA2MDQGCCsGAQUFBzABhihodHRw
        Oi8vb2NzcC5hcHBsZS5jb20vb2NzcDAzLWFwcGxlcm9vdGNhMC4GA1UdHwQnMCUwI6AhoB+GHWh0
        dHA6Ly9jcmwuYXBwbGUuY29tL3Jvb3QuY3JsMB0GA1UdDgQWBBQJ/sAVkPmvZAqSErkmKGMMl+yn
        sjAOBgNVHQ8BAf8EBAMCAQYwEAYKKoZIhvdjZAYCAQQCBQAwDQYJKoZIhvcNAQELBQADggEBAK1l
        E+j24IF3RAJHQr5fpTkg6mKp/cWQyXMT1Z6b0KoPjY3L7QHPbChAW8dVJEH4/M/BtSPp3Ozxb8qA
        HXfCxGFJJWevD8o5Ja3T43rMMygNDi6hV0Bz+uZcrgZRKe3jhQxPYdwyFot30ETKXXIDMUacrptA
        Gvr04NM++i+MZp+XxFRZ79JI9AeZSWBZGcfdlNHAwWx/eCHvDOs7bJmCS1JgOLU5gm3sUjFTvg+R
        TElJdI+mUcuER04ddSduvfnSXPN/wmwLCTbiZOTCNwMUGdXqapSqqdv+9poIZ4vvK7iqF0mDr8/L
        vOnP6pVxsLRFoszlh6oKw0E6eVzaUDSdlTs=
        """, options: .ignoreUnknownCharacters)

    static func cmsChain(leaf: Data, trustedPath: [Data]) throws -> [Data] {
        guard trustedPath.first == leaf, trustedPath.count >= 2,
              Set(trustedPath).count == trustedPath.count else {
            throw Failure("SecTrust 未返回从当前签名身份到可信根的完整路径。")
        }
        return Array(trustedPath.dropLast())
    }
}

/// Public, non-secret Keychain identity metadata prepared for Apple Mach-O bundle signing.
/// Never carries raw private key material or passphrases.
struct KeychainSigningContext: Sendable {
    let record: SigningCertificateRecord
    let certificateDER: Data
    /// Leaf certificate followed by any available intermediate CA certificates (e.g. Apple WWDR).
    let certificateChainDER: [Data]
    let algorithm: CodeSigningKeyAlgorithm
}

/// Strict low-level gate inside the Keychain backend ensuring `SecKeyCreateSignature`
/// can ONLY sign canonical DER `SET` authenticated attributes belonging to an Apple
/// Mach-O CodeDirectory CMS signature — physically blocking arbitrary data signing.
enum AppleCMSAttributeGuard {
    private static let requiredOIDs: [[UInt8]] = [
        [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x03], // contentType
        [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x04], // messageDigest
        [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x63, 0x64, 0x09, 0x01], // 1.2.840.113635.100.9.1 (appleCDHashes)
        [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x63, 0x64, 0x09, 0x02]  // 1.2.840.113635.100.9.2 (appleCDHashes2)
    ]

    static func validate(_ derSignedAttrsSet: Data) throws {
        let bytes = Array(derSignedAttrsSet)
        guard bytes.count >= 64, bytes.count <= 4096, bytes[0] == 0x31 else {
            throw Failure("拒绝签名：仅允许对标准 Apple CodeDirectory CMS 属性集合执行钥匙串签名，禁止任意数据签名。")
        }
        // Validate exact outer DER SET length covers the entire buffer (no trailing garbage).
        let (contentStart, contentLen) = try readDERLength(bytes, at: 1)
        guard contentStart + contentLen == bytes.count else {
            throw Failure("拒绝签名：CMS 属性集合 DER 长度不匹配。")
        }
        // Walk each top-level attribute SEQUENCE and verify all mandatory Apple CodeDirectory OIDs appear.
        var cursor = contentStart
        var foundCount = 0
        var matched = Set<Int>()
        while cursor < bytes.count {
            guard bytes[cursor] == 0x30 else {
                throw Failure("拒绝签名：CMS 属性项格式无效。")
            }
            let (seqStart, seqLen) = try readDERLength(bytes, at: cursor + 1)
            let seqEnd = seqStart + seqLen
            guard seqEnd <= bytes.count, seqStart < seqEnd else {
                throw Failure("拒绝签名：CMS 属性项越界。")
            }
            let slice = Array(bytes[seqStart..<seqEnd])
            for (idx, oid) in requiredOIDs.enumerated() {
                if slice.starts(with: oid) {
                    matched.insert(idx)
                }
            }
            foundCount += 1
            cursor = seqEnd
        }
        guard foundCount >= 4, foundCount <= 8, matched.count == requiredOIDs.count else {
            throw Failure("拒绝签名：缺少标准 Apple CodeDirectory 必需属性（contentType/messageDigest/cdhashes/cdhashes2），已阻止非代码签名调用。")
        }
    }

    private static func readDERLength(_ bytes: [UInt8], at offset: Int) throws -> (Int, Int) {
        guard offset < bytes.count else { throw Failure("DER 长度截断") }
        let first = bytes[offset]
        if first & 0x80 == 0 {
            return (offset + 1, Int(first))
        }
        let count = Int(first & 0x7F)
        guard count >= 1, count <= 3, offset + 1 + count <= bytes.count else {
            throw Failure("DER 长度字段无效")
        }
        var len = 0
        for i in 0..<count { len = (len << 8) | Int(bytes[offset + 1 + i]) }
        return (offset + 1 + count, len)
    }
}

/// Platform backend abstraction enabling real Apple Security / Keychain on iOS/macOS
/// and deterministic ephemeral test doubles on Windows/Linux without touching real credentials.
protocol SigningIdentityBackend: Sendable {
    func parsePKCS12(data: Data, password: String) throws -> ParsedPKCS12Identity
    func persistIdentity(_ parsed: ParsedPKCS12Identity, record: SigningCertificateRecord) throws -> Data
    func verifyStoredIdentity(persistentRef: Data, expectedFingerprint: String) throws -> Bool
    func deleteStoredIdentity(persistentRef: Data) throws
    func loadStoredMetadata() throws -> (record: SigningCertificateRecord, persistentRef: Data)?
    func saveStoredMetadata(record: SigningCertificateRecord, persistentRef: Data) throws
    func clearStoredMetadata() throws
    func loadSigningContext(persistentRef: Data, record: SigningCertificateRecord) throws -> KeychainSigningContext
    func signCodeDirectoryCMSAttributes(
        persistentRef: Data,
        expectedFingerprint: String,
        derSignedAttrsSet: Data,
        algorithm: CodeSigningKeyAlgorithm
    ) throws -> Data
    func verifyCodeDirectoryCMSSignature(
        certificateDER: Data,
        derSignedAttrsSet: Data,
        signature: Data,
        algorithm: CodeSigningKeyAlgorithm
    ) throws -> Bool
    func verifyCMSSignature(
        certificateDER: Data,
        message: Data,
        signature: Data,
        algorithm: CMSVerificationAlgorithm
    ) throws -> Bool
    func evaluateCertificateChainTrust(certificatesDER: [Data], now: Date) -> (evaluated: Bool, trusted: Bool, detail: String)
}

extension SigningIdentityBackend {
    func loadSigningContext(persistentRef: Data, record: SigningCertificateRecord) throws -> KeychainSigningContext {
        throw Failure("当前签名后端未启用本机钥匙串签发能力。")
    }

    func signCodeDirectoryCMSAttributes(
        persistentRef: Data,
        expectedFingerprint: String,
        derSignedAttrsSet: Data,
        algorithm: CodeSigningKeyAlgorithm
    ) throws -> Data {
        throw Failure("当前签名后端不支持本机钥匙串 CodeDirectory CMS 签名。")
    }

    func verifyCodeDirectoryCMSSignature(
        certificateDER: Data,
        derSignedAttrsSet: Data,
        signature: Data,
        algorithm: CodeSigningKeyAlgorithm
    ) throws -> Bool {
        throw Failure("当前平台后端不支持原生公钥验签，请在 iOS/macOS 或带加密测试后端的环境中验签。")
    }

    func verifyCMSSignature(
        certificateDER: Data,
        message: Data,
        signature: Data,
        algorithm: CMSVerificationAlgorithm
    ) throws -> Bool {
        switch algorithm {
        case .rsaSHA256:
            return try verifyCodeDirectoryCMSSignature(
                certificateDER: certificateDER,
                derSignedAttrsSet: message,
                signature: signature,
                algorithm: .rsaSHA256
            )
        case .ecdsaSHA256:
            return try verifyCodeDirectoryCMSSignature(
                certificateDER: certificateDER,
                derSignedAttrsSet: message,
                signature: signature,
                algorithm: .ecdsaSHA256
            )
        case .rsaSHA1:
            throw Failure("当前测试后端不支持 RSA-SHA1 描述文件验签。")
        }
    }

    func evaluateCertificateChainTrust(certificatesDER: [Data], now: Date) -> (evaluated: Bool, trusted: Bool, detail: String) {
        (false, false, "非 Apple 平台测试环境未连接系统根证书信任库（仅在 iOS/macOS 上执行 SecTrust 链校验）。")
    }
}

#if canImport(Security) && (os(iOS) || os(macOS))
private final class SecIdentityHandleBox: SigningIdentityHandle, @unchecked Sendable {
    let identity: SecIdentity
    let intermediateCertDERs: [Data]
    init(_ identity: SecIdentity, intermediateCertDERs: [Data] = []) {
        self.identity = identity
        self.intermediateCertDERs = intermediateCertDERs
    }
}

final class AppleSecuritySigningBackend: SigningIdentityBackend, @unchecked Sendable {
    private static let metadataService = "Sauger.SigningCertificate.v1"
    private static let metadataAccount = "active"
    private static let chainAccount = "active-public-chain"
    private static let identityLabelPrefix = "Sauger.SigningIdentity."

    private struct StoredEnvelope: Codable {
        let record: SigningCertificateRecord
        let persistentRef: Data
    }

    func parsePKCS12(data: Data, password: String) throws -> ParsedPKCS12Identity {
        let options: [String: Any] = [
            kSecImportExportPassphrase as String: password
        ]
        var rawItems: CFArray?
        var status = SecPKCS12Import(data as CFData, options as CFDictionary, &rawItems)
        if status == errSecDecode || status == errSecInvalidData {
            // Apple iOS SecPKCS12Import returns errSecDecode (-26275) on OpenSSL 3.x default
            // PKCS#12 archives (PBES2 + PBKDF2-HMAC-SHA256 + AES-256-CBC + SHA-256 MAC).
            // Transcode purely in memory to RFC 7292 legacy 3DES-CBC + SHA-1 MAC and retry.
            var ephemeralPassBytes = PKCS12CompatTranscoder.generateEphemeralPassphraseBytes()
            defer { PKCS12CompatTranscoder.zeroize(&ephemeralPassBytes) }
            let ephemeralPassword = String(decoding: ephemeralPassBytes, as: UTF8.self)
            var transcoded: Data
            do {
                transcoded = try PKCS12CompatTranscoder.transcodeToAppleCompatiblePKCS12(
                    data: data,
                    password: password,
                    outputPassword: ephemeralPassword
                )
            } catch let transcodeError as PKCS12TranscodeError {
                throw Failure(transcodeError.localizedDescription)
            }
            defer { PKCS12CompatTranscoder.zeroize(&transcoded) }
            let retryOptions: [String: Any] = [
                kSecImportExportPassphrase as String: ephemeralPassword
            ]
            rawItems = nil
            status = SecPKCS12Import(transcoded as CFData, retryOptions as CFDictionary, &rawItems)
        }
        if status == errSecAuthFailed {
            throw Failure("P12 密码错误，请核对后重试。")
        }
        if status == errSecDecode || status == errSecInvalidData {
            throw Failure("文件格式无效或已损坏，请选择有效的 .p12 或 .pfx 证书文件。")
        }
        guard status == errSecSuccess else {
            throw Failure("无法解析 P12 证书（Security 状态码 \(status)）。")
        }
        guard let items = rawItems as? [[String: Any]], !items.isEmpty else {
            throw Failure("该 P12 文件中未包含可用证书内容。")
        }
        guard let matched = items.first(where: { $0[kSecImportItemIdentity as String] != nil }),
              let rawIdentity = matched[kSecImportItemIdentity as String],
              CFGetTypeID(rawIdentity as CFTypeRef) == SecIdentityGetTypeID() else {
            throw Failure("该文件缺少与证书匹配的私钥，无法组成有效的签名身份。")
        }
        let identity = rawIdentity as! SecIdentity

        var certRef: SecCertificate?
        let certStatus = SecIdentityCopyCertificate(identity, &certRef)
        guard certStatus == errSecSuccess, let cert = certRef else {
            throw Failure("无法从 P12 身份读取证书数据（状态码 \(certStatus)）。")
        }

        var keyRef: SecKey?
        let keyStatus = SecIdentityCopyPrivateKey(identity, &keyRef)
        guard keyStatus == errSecSuccess, let privateKey = keyRef else {
            throw Failure("该证书缺少可访问的对应私钥，无法用于签名。")
        }

        let der = SecCertificateCopyData(cert) as Data
        let summary = SecCertificateCopySubjectSummary(cert) as String?
        let attrs = SecKeyCopyAttributes(privateKey) as? [String: Any]
        let keyTypeRaw = attrs?[kSecAttrKeyType as String] as? String
        let keyAlgorithm: String
        if keyTypeRaw == (kSecAttrKeyTypeRSA as String) {
            keyAlgorithm = "RSA"
        } else if keyTypeRaw == (kSecAttrKeyTypeECSECPrimeRandom as String) {
            keyAlgorithm = "EC"
        } else {
            keyAlgorithm = "非对称密钥"
        }
        let keySize = attrs?[kSecAttrKeySizeInBits as String] as? Int ?? 0

        var extraCerts = [Data]()
        if let rawChain = matched[kSecImportItemCertChain as String] as? [Any] {
            for item in rawChain.prefix(8) {
                guard CFGetTypeID(item as CFTypeRef) == SecCertificateGetTypeID() else { continue }
                let chainCert = item as! SecCertificate
                let chainDER = SecCertificateCopyData(chainCert) as Data
                if chainDER != der && !extraCerts.contains(chainDER) {
                    extraCerts.append(chainDER)
                }
            }
        }

        return ParsedPKCS12Identity(
            certificateDER: der,
            subjectSummaryFallback: summary,
            hasPrivateKey: true,
            keyAlgorithm: keyAlgorithm,
            keySizeBits: keySize,
            handle: SecIdentityHandleBox(identity, intermediateCertDERs: extraCerts)
        )
    }

    func persistIdentity(_ parsed: ParsedPKCS12Identity, record: SigningCertificateRecord) throws -> Data {
        guard let box = parsed.handle as? SecIdentityHandleBox else {
            throw Failure("内部签名身份引用无效")
        }
        let addQuery: [String: Any] = [
            kSecValueRef as String: box.identity,
            kSecAttrLabel as String: Self.identityLabelPrefix + record.slotID,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecReturnPersistentRef as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemAdd(addQuery as CFDictionary, &result)
        if status == errSecSuccess, let ref = result as? Data, !ref.isEmpty {
            savePublicChain(box.intermediateCertDERs)
            return ref
        }
        if status == errSecDuplicateItem {
            // Re-importing an identical certificate/key already in this app's Keychain:
            // locate the exact matching identity by public certificate fingerprint without deleting unrelated records.
            if let existing = try? findExistingPersistentRef(matchingFingerprint: record.sha256Fingerprint) {
                savePublicChain(box.intermediateCertDERs)
                return existing
            }
            throw Failure("钥匙串中已存在相同证书记录，但无法定位引用，请移除后重试。")
        }
        if status == errSecInteractionNotAllowed {
            throw Failure("设备当前已锁定，请在解锁状态下导入签名证书。")
        }
        throw Failure("无法将签名身份写入本机钥匙串（状态码 \(status)）。")
    }

    func verifyStoredIdentity(persistentRef: Data, expectedFingerprint: String) throws -> Bool {
        let query: [String: Any] = [
            kSecValuePersistentRef as String: persistentRef,
            kSecReturnRef as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecInteractionNotAllowed {
            throw Failure("设备当前已锁定，解锁后可读取本机签名证书状态。")
        }
        guard status == errSecSuccess,
              let raw = result,
              CFGetTypeID(raw) == SecIdentityGetTypeID() else {
            return false
        }
        let identity = raw as! SecIdentity
        var certRef: SecCertificate?
        var keyRef: SecKey?
        guard SecIdentityCopyCertificate(identity, &certRef) == errSecSuccess,
              let cert = certRef,
              SecIdentityCopyPrivateKey(identity, &keyRef) == errSecSuccess,
              keyRef != nil else {
            return false
        }
        let der = SecCertificateCopyData(cert) as Data
        return NativeZip.digest(der) == expectedFingerprint
    }

    func deleteStoredIdentity(persistentRef: Data) throws {
        let query: [String: Any] = [
            kSecValuePersistentRef as String: persistentRef
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Failure("从钥匙串移除签名身份失败（状态码 \(status)）。")
        }
    }

    func loadStoredMetadata() throws -> (record: SigningCertificateRecord, persistentRef: Data)? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.metadataService,
            kSecAttrAccount as String: Self.metadataAccount,
            kSecReturnData as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        if status == errSecInteractionNotAllowed {
            throw Failure("设备当前已锁定，解锁后可查看已保存的签名证书。")
        }
        guard status == errSecSuccess, let data = result as? Data else {
            throw Failure("读取证书记录失败（状态码 \(status)）。")
        }
        let envelope = try JSONDecoder().decode(StoredEnvelope.self, from: data)
        return (envelope.record, envelope.persistentRef)
    }

    func saveStoredMetadata(record: SigningCertificateRecord, persistentRef: Data) throws {
        let payload = try JSONEncoder().encode(StoredEnvelope(record: record, persistentRef: persistentRef))
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.metadataService,
            kSecAttrAccount as String: Self.metadataAccount
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: payload,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(match as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(match.merging(attrs) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw Failure("保存证书元数据失败（状态码 \(status)）。")
        }
    }

    func clearStoredMetadata() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.metadataService,
            kSecAttrAccount as String: Self.metadataAccount
        ]
        let status = SecItemDelete(query as CFDictionary)
        let chainQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.metadataService,
            kSecAttrAccount as String: Self.chainAccount
        ]
        _ = SecItemDelete(chainQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Failure("清除证书记录失败（状态码 \(status)）。")
        }
    }

    func loadSigningContext(persistentRef: Data, record: SigningCertificateRecord) throws -> KeychainSigningContext {
        let (identity, cert, privateKey) = try copyVerifiedIdentity(
            persistentRef: persistentRef,
            expectedFingerprint: record.sha256Fingerprint
        )
        _ = identity
        let leafDER = SecCertificateCopyData(cert) as Data
        let algorithm = try resolveSigningAlgorithm(for: privateKey)

        // An imported bag can include unrelated identities or a root. Include
        // only the actual path selected by system trust in the CMS.
        let cached = loadPublicChain()
        var candidates = [leafDER]
        for extra in cached + [AppleSigningIntermediates.g3].compactMap({ $0 })
            where !candidates.contains(extra) { candidates.append(extra) }
        let certs = candidates.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        var reference: SecTrust?
        let status = SecTrustCreateWithCertificates(certs as CFArray, SecPolicyCreateBasicX509(), &reference)
        guard status == errSecSuccess, let trust = reference else {
            throw Failure("签名链预检 · SecTrust 初始化失败 OSStatus=\(status)")
        }
        SecTrustSetNetworkFetchAllowed(trust, true)
        var error: CFError?
        guard SecTrustEvaluateWithError(trust, &error),
              let resolved = SecTrustCopyCertificateChain(trust) as? [SecCertificate] else {
            let depth = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.count ?? 0
            throw Failure("签名链预检 · SecTrust=\(error.map { CFErrorGetCode($0) } ?? 0)，链长 \(depth)，已尝试导入链、WWDR G3 与系统补链。请检查证书有效期、撤销状态、设备时间及网络，或重新导入含对应 Apple 中间证书的 P12。")
        }
        let chain = try AppleSigningIntermediates.cmsChain(
            leaf: leafDER, trustedPath: resolved.map { SecCertificateCopyData($0) as Data })
        let intermediates = Array(chain.dropFirst())
        if cached != intermediates { savePublicChain(intermediates) }

        return KeychainSigningContext(
            record: record,
            certificateDER: leafDER,
            certificateChainDER: chain,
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
        let (_, _, privateKey) = try copyVerifiedIdentity(
            persistentRef: persistentRef,
            expectedFingerprint: expectedFingerprint
        )
        let secAlg = Self.secKeyAlgorithm(for: algorithm)
        guard SecKeyIsAlgorithmSupported(privateKey, .sign, secAlg) else {
            throw Failure("当前钥匙串签名私钥不支持 \(algorithm.rawValue) 算法。")
        }
        var cfError: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(privateKey, secAlg, derSignedAttrsSet as CFData, &cfError) as Data? else {
            let reason = cfError?.takeRetainedValue().localizedDescription ?? "未知错误"
            throw Failure("系统钥匙串 SecKeyCreateSignature 签名失败：\(reason)")
        }
        return sig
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
        guard let cert = SecCertificateCreateWithData(nil, certificateDER as CFData),
              let publicKey = SecCertificateCopyKey(cert) else {
            throw Failure("无法从签名证书提取公钥进行独立验签。")
        }
        let secAlg: SecKeyAlgorithm
        switch algorithm {
        case .rsaSHA256: secAlg = .rsaSignatureMessagePKCS1v15SHA256
        case .ecdsaSHA256: secAlg = .ecdsaSignatureMessageX962SHA256
        case .rsaSHA1: secAlg = .rsaSignatureMessagePKCS1v15SHA1
        }
        guard SecKeyIsAlgorithmSupported(publicKey, .verify, secAlg) else {
            throw Failure("证书公钥不支持 \(algorithm.rawValue) 验签算法。")
        }
        var cfError: Unmanaged<CFError>?
        let valid = SecKeyVerifySignature(publicKey, secAlg, message as CFData, signature as CFData, &cfError)
        if !valid, let err = cfError?.takeRetainedValue() {
            _ = err
        }
        return valid
    }

    func evaluateCertificateChainTrust(certificatesDER: [Data], now: Date) -> (evaluated: Bool, trusted: Bool, detail: String) {
        let secCerts = certificatesDER.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        guard !secCerts.isEmpty, secCerts.count == certificatesDER.count else {
            return (true, false, "缺少可评估的 X.509 证书链。")
        }
        var trustRef: SecTrust?
        let status = SecTrustCreateWithCertificates(secCerts as CFArray, SecPolicyCreateBasicX509(), &trustRef)
        guard status == errSecSuccess, let trust = trustRef else {
            return (true, false, "无法初始化 SecTrust 信任评估（状态码 \(status)）。")
        }
        SecTrustSetVerifyDate(trust, now as CFDate)
        var cfError: CFError?
        let trusted = SecTrustEvaluateWithError(trust, &cfError)
        if trusted {
            return (true, true, "系统 SecTrust 证书链验证通过（信任锚有效）。")
        }
        let msg = (cfError as Error?)?.localizedDescription ?? "证书链未到达系统受信根证书"
        return (true, false, "系统 SecTrust 信任评估未通过（码 \(cfError.map { CFErrorGetCode($0) } ?? 0)，CMS 证书 \(certificatesDER.count)）：\(msg)")
    }

    private func copyVerifiedIdentity(
        persistentRef: Data,
        expectedFingerprint: String
    ) throws -> (SecIdentity, SecCertificate, SecKey) {
        let query: [String: Any] = [
            kSecValuePersistentRef as String: persistentRef,
            kSecReturnRef as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecInteractionNotAllowed {
            throw Failure("设备当前已锁定，请解锁后重试代码签名。")
        }
        guard status == errSecSuccess,
              let raw = result,
              CFGetTypeID(raw) == SecIdentityGetTypeID() else {
            throw Failure("无法从本机钥匙串加载已授权签名身份，请重新导入证书。")
        }
        let identity = raw as! SecIdentity
        var certRef: SecCertificate?
        var keyRef: SecKey?
        guard SecIdentityCopyCertificate(identity, &certRef) == errSecSuccess,
              let cert = certRef,
              SecIdentityCopyPrivateKey(identity, &keyRef) == errSecSuccess,
              let privateKey = keyRef else {
            throw Failure("钥匙串签名身份缺少证书或不可访问私钥。")
        }
        let der = SecCertificateCopyData(cert) as Data
        guard NativeZip.digest(der) == expectedFingerprint else {
            throw Failure("钥匙串签名证书指纹与预期不一致，已拒绝签名。")
        }
        return (identity, cert, privateKey)
    }

    private func resolveSigningAlgorithm(for privateKey: SecKey) throws -> CodeSigningKeyAlgorithm {
        let attrs = SecKeyCopyAttributes(privateKey) as? [String: Any]
        let keyTypeRaw = attrs?[kSecAttrKeyType as String] as? String
        if keyTypeRaw == (kSecAttrKeyTypeRSA as String) {
            return .rsaSHA256
        }
        if keyTypeRaw == (kSecAttrKeyTypeECSECPrimeRandom as String) {
            return .ecdsaSHA256
        }
        throw Failure("不支持的签名密钥类型（仅支持标准 RSA 与 ECDSA P-256/P-384 代码签名密钥）。")
    }

    private static func secKeyAlgorithm(for algorithm: CodeSigningKeyAlgorithm) -> SecKeyAlgorithm {
        switch algorithm {
        case .rsaSHA256: return .rsaSignatureMessagePKCS1v15SHA256
        case .ecdsaSHA256: return .ecdsaSignatureMessageX962SHA256
        }
    }

    private func savePublicChain(_ certs: [Data]) {
        guard let encoded = try? JSONEncoder().encode(certs) else { return }
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.metadataService,
            kSecAttrAccount as String: Self.chainAccount
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: encoded,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let status = SecItemUpdate(match as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            _ = SecItemAdd(match.merging(attrs) { _, new in new } as CFDictionary, nil)
        }
    }

    private func loadPublicChain() -> [Data] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.metadataService,
            kSecAttrAccount as String: Self.chainAccount,
            kSecReturnData as String: true
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let certs = try? JSONDecoder().decode([Data].self, from: data) else {
            return []
        }
        return certs
    }

    private func findExistingPersistentRef(matchingFingerprint fingerprint: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnRef as String: true,
            kSecReturnPersistentRef as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let rows = result as? [[String: Any]] else { return nil }
        for row in rows {
            guard let ref = row[kSecValuePersistentRef as String] as? Data,
                  let raw = row[kSecValueRef as String],
                  CFGetTypeID(raw as CFTypeRef) == SecIdentityGetTypeID() else { continue }
            let identity = raw as! SecIdentity
            var certRef: SecCertificate?
            guard SecIdentityCopyCertificate(identity, &certRef) == errSecSuccess,
                  let cert = certRef else { continue }
            let der = SecCertificateCopyData(cert) as Data
            if NativeZip.digest(der) == fingerprint {
                return ref
            }
        }
        return nil
    }
}
#else
/// Non-Apple platforms (Windows/Linux unit test hosts) do not ship Apple Security Keychain.
/// Tests inject a dedicated test double implementing `SigningIdentityBackend`.
final class UnsupportedSigningBackend: SigningIdentityBackend, @unchecked Sendable {
    func parsePKCS12(data: Data, password: String) throws -> ParsedPKCS12Identity {
        throw Failure("当前平台不支持 Apple Security SecPKCS12Import，请在 iOS/iPadOS 设备上导入 P12 证书。")
    }
    func persistIdentity(_ parsed: ParsedPKCS12Identity, record: SigningCertificateRecord) throws -> Data {
        throw Failure("当前平台不支持 iOS 钥匙串持久化。")
    }
    func verifyStoredIdentity(persistentRef: Data, expectedFingerprint: String) throws -> Bool { false }
    func deleteStoredIdentity(persistentRef: Data) throws {}
    func loadStoredMetadata() throws -> (record: SigningCertificateRecord, persistentRef: Data)? { nil }
    func saveStoredMetadata(record: SigningCertificateRecord, persistentRef: Data) throws {
        throw Failure("当前平台不支持 iOS 钥匙串持久化。")
    }
    func clearStoredMetadata() throws {}
}
#endif

/// Manages user-imported `.p12` / `.pfx` code-signing identities safely on device.
///
/// Security guarantees:
/// - Never persists plaintext passwords or copies of raw `.p12`/`.pfx` files.
/// - Stores identities in Keychain with `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`.
/// - Atomic replacement: failed or cancelled imports preserve any previously stored identity untouched.
/// - Manages ONLY the identity imported through this manager; never sweeps unrelated Keychain items.
/// - Never exposes private keys or passphrases to AI, terminal, workspace, or chat attachments.
/// - Importing a certificate NEVER automatically signs or launches any binary.
final class SigningCertificateManager: @unchecked Sendable {
    static let maxPKCS12Bytes = 4 * 1024 * 1024
    static let allowedExtensions: Set<String> = ["p12", "pfx"]

    private static let lock = NSLock()
    private let backend: SigningIdentityBackend

    static func makeDefault() -> SigningCertificateManager {
        #if canImport(Security) && (os(iOS) || os(macOS))
        return SigningCertificateManager(backend: AppleSecuritySigningBackend())
        #else
        return SigningCertificateManager(backend: UnsupportedSigningBackend())
        #endif
    }

    init(backend: SigningIdentityBackend) {
        self.backend = backend
    }

    func inspect(now: Date = Date()) -> SigningCertificateStatus {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        do {
            guard let stored = try backend.loadStoredMetadata() else {
                return .notConfigured
            }
            let validRef = try backend.verifyStoredIdentity(
                persistentRef: stored.persistentRef,
                expectedFingerprint: stored.record.sha256Fingerprint
            )
            guard validRef else {
                return .importedNeedsAttention(
                    stored.record,
                    reason: "钥匙串中的签名身份或私钥已失效，请重新导入证书"
                )
            }
            if let validityError = stored.record.validityIssue(at: now) {
                return .importedNeedsAttention(stored.record, reason: validityError)
            }
            if stored.record.hasDigitalSignatureUsage == false {
                return .importedNeedsAttention(stored.record, reason: "证书缺少数字签名（digitalSignature）用途")
            }
            if stored.record.hasCodeSigningEKU == false {
                return .importedNeedsAttention(stored.record, reason: "证书扩展用途不包含代码签名（codeSigning）")
            }
            if stored.record.hasCodeSigningEKU == nil {
                return .importedNeedsAttention(
                    stored.record,
                    reason: "已导入，但证书未声明 codeSigning 扩展用途，可能无法用于标准 iOS 代码签名"
                )
            }
            return .importedReady(stored.record)
        } catch {
            return .unavailable(reason: error.localizedDescription)
        }
    }

    /// Reads a user-selected `.p12`/`.pfx` file in memory (never copying the file into app storage)
    /// and imports it atomically. Caller is responsible for clearing temporary password state.
    func importPKCS12File(
        at url: URL,
        password: String,
        now: Date = Date()
    ) throws -> SigningCertificateRecord {
        try Task.checkCancellation()
        guard url.isFileURL else {
            throw Failure("仅支持从本机文件选择器导入 .p12 或 .pfx 文件。")
        }
        let ext = url.pathExtension.lowercased()
        guard Self.allowedExtensions.contains(ext) else {
            throw Failure("仅支持 .p12 或 .pfx 格式的证书文件。")
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size > 0, size <= Self.maxPKCS12Bytes else {
            throw Failure("证书文件为空、不是普通文件或超过 4 MiB 限制。")
        }
        let rawBytes = try Data(contentsOf: url)
        return try importPKCS12(data: rawBytes, password: password, fileName: url.lastPathComponent, now: now)
    }

    /// Validates and persists a PKCS#12 payload into Keychain atomically.
    /// Any error or cancellation leaves the previously stored identity intact.
    func importPKCS12(
        data: Data,
        password: String,
        fileName: String,
        now: Date = Date()
    ) throws -> SigningCertificateRecord {
        try Task.checkCancellation()
        guard !data.isEmpty, data.count <= Self.maxPKCS12Bytes else {
            throw Failure("证书数据为空或超过 4 MiB 限制。")
        }
        let cleanName = sanitizeFileName(fileName)
        let parsed = try backend.parsePKCS12(data: data, password: password)
        try Task.checkCancellation()

        guard parsed.hasPrivateKey else {
            throw Failure("该证书缺少匹配的私钥，无法组成有效的签名身份，原证书已保留。")
        }

        let summary = try X509CertificateInspector.parse(parsed.certificateDER)
        if now < summary.notBefore {
            throw Failure("证书尚未生效（生效时间：\(SigningCertificateRecord.formatDate(summary.notBefore))），未导入，原证书已保留。")
        }
        if now >= summary.notAfter {
            throw Failure("证书已于 \(SigningCertificateRecord.formatDate(summary.notAfter)) 过期，未导入，原证书已保留。")
        }
        if summary.hasDigitalSignatureUsage == false {
            throw Failure("证书密钥用途不包含数字签名（digitalSignature），不能用于代码签名，原证书已保留。")
        }
        if summary.hasCodeSigningEKU == false {
            let labels = summary.extendedKeyUsageLabels.joined(separator: "、")
            throw Failure("证书扩展用途为「\(labels)」，不包含代码签名（codeSigning），未导入，原证书已保留。")
        }

        let resolvedCN: String
        if summary.commonName == "未命名证书", let fallback = parsed.subjectSummaryFallback, !fallback.isEmpty {
            resolvedCN = String(fallback.prefix(160))
        } else {
            resolvedCN = summary.commonName
        }

        let record = SigningCertificateRecord(
            slotID: UUID().uuidString,
            commonName: resolvedCN,
            issuerName: summary.issuerName,
            organization: summary.organization,
            organizationalUnit: summary.organizationalUnit,
            serialHex: summary.serialHex,
            sha256Fingerprint: summary.sha256Fingerprint,
            notBefore: summary.notBefore,
            notAfter: summary.notAfter,
            keyAlgorithm: parsed.keyAlgorithm,
            keySizeBits: parsed.keySizeBits,
            hasPrivateKey: true,
            hasDigitalSignatureUsage: summary.hasDigitalSignatureUsage,
            hasCodeSigningEKU: summary.hasCodeSigningEKU,
            extendedKeyUsages: summary.extendedKeyUsages,
            isAppleIssuer: summary.isAppleIssuer,
            importedAt: now,
            sourceFileName: cleanName
        )

        try Task.checkCancellation()

        Self.lock.lock()
        defer { Self.lock.unlock() }

        let previous = try? backend.loadStoredMetadata()
        let newRef = try backend.persistIdentity(parsed, record: record)

        do {
            try Task.checkCancellation()
            guard try backend.verifyStoredIdentity(persistentRef: newRef, expectedFingerprint: record.sha256Fingerprint) else {
                throw Failure("写入钥匙串后未能验证新身份")
            }
            try backend.saveStoredMetadata(record: record, persistentRef: newRef)
        } catch {
            if previous?.persistentRef != newRef {
                try? backend.deleteStoredIdentity(persistentRef: newRef)
            }
            if let previous {
                try? backend.saveStoredMetadata(record: previous.record, persistentRef: previous.persistentRef)
            }
            throw error
        }

        // Only remove the previous identity AFTER the new one is committed and verified.
        if let previous, previous.persistentRef != newRef {
            try? backend.deleteStoredIdentity(persistentRef: previous.persistentRef)
        }

        return record
    }

    /// Strictly internal handle used ONLY by `AppleBundleCodeSigner` to sign validated
    /// Sauger-built Mach-O CodeDirectory CMS attribute sets without exporting private keys.
    struct ActiveSigningSession: Sendable {
        let context: KeychainSigningContext
        private let signFn: @Sendable (Data) throws -> Data
        private let verifyFn: @Sendable (Data, Data, Data, CMSVerificationAlgorithm) throws -> Bool
        private let trustFn: @Sendable ([Data], Date) -> (evaluated: Bool, trusted: Bool, detail: String)

        fileprivate init(
            context: KeychainSigningContext,
            signFn: @escaping @Sendable (Data) throws -> Data,
            verifyFn: @escaping @Sendable (Data, Data, Data, CMSVerificationAlgorithm) throws -> Bool,
            trustFn: @escaping @Sendable ([Data], Date) -> (evaluated: Bool, trusted: Bool, detail: String)
        ) {
            self.context = context
            self.signFn = signFn
            self.verifyFn = verifyFn
            self.trustFn = trustFn
        }

        func signCodeDirectoryCMSAttributes(_ derSignedAttrsSet: Data) throws -> Data {
            try AppleCMSAttributeGuard.validate(derSignedAttrsSet)
            return try signFn(derSignedAttrsSet)
        }

        func verifyCodeDirectoryCMSSignature(
            certificateDER: Data,
            derSignedAttrsSet: Data,
            signature: Data,
            algorithm: CodeSigningKeyAlgorithm
        ) throws -> Bool {
            try verifyFn(certificateDER, derSignedAttrsSet, signature, algorithm.verificationAlgorithm)
        }

        func verifyCMSSignature(
            certificateDER: Data,
            message: Data,
            signature: Data,
            algorithm: CMSVerificationAlgorithm
        ) throws -> Bool {
            try verifyFn(certificateDER, message, signature, algorithm)
        }

        func evaluateCertificateChainTrust(_ certs: [Data], now: Date) -> (evaluated: Bool, trusted: Bool, detail: String) {
            trustFn(certs, now)
        }
    }

    func signingTrustCheck(status: SigningCertificateStatus, now: Date = Date()) -> SigningPreflightCheck? {
        guard case .importedReady = status else { return nil }
        #if canImport(Security) && (os(iOS) || os(macOS))
        guard backend is AppleSecuritySigningBackend else { return nil }
        do {
            let session = try openActiveSigningSession(now: now)
            return SigningPreflightCheck(id: "signing_trust", title: "开发者证书链", passed: true,
                severity: .ok, detail: "SecTrust 通过，CMS 证书 \(session.context.certificateChainDER.count) 张（不含根）。")
        } catch {
            return SigningPreflightCheck(id: "signing_trust", title: "开发者证书链", passed: false,
                severity: .error, detail: error.localizedDescription)
        }
        #else
        return nil
        #endif
    }

    func openActiveSigningSession(now: Date = Date()) throws -> ActiveSigningSession {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard let stored = try backend.loadStoredMetadata() else {
            throw Failure("尚未在本机钥匙串导入签名证书（.p12 / .pfx）。")
        }
        if let validityError = stored.record.validityIssue(at: now) {
            throw Failure("本机签名证书不可用：\(validityError)")
        }
        guard stored.record.hasDigitalSignatureUsage != false,
              stored.record.hasCodeSigningEKU == true else {
            throw Failure("本机证书缺少 digitalSignature 或 codeSigning 用途，拒绝签名。")
        }
        let context = try backend.loadSigningContext(persistentRef: stored.persistentRef, record: stored.record)
        let backendRef = backend
        let persistentRef = stored.persistentRef
        let fingerprint = stored.record.sha256Fingerprint
        let algorithm = context.algorithm
        return ActiveSigningSession(
            context: context,
            signFn: { derSignedAttrs in
                try backendRef.signCodeDirectoryCMSAttributes(
                    persistentRef: persistentRef,
                    expectedFingerprint: fingerprint,
                    derSignedAttrsSet: derSignedAttrs,
                    algorithm: algorithm
                )
            },
            verifyFn: { certDER, message, sig, alg in
                try backendRef.verifyCMSSignature(
                    certificateDER: certDER,
                    message: message,
                    signature: sig,
                    algorithm: alg
                )
            },
            trustFn: { certs, date in
                backendRef.evaluateCertificateChainTrust(certificatesDER: certs, now: date)
            }
        )
    }

    func verifySignature(
        certificateDER: Data,
        derSignedAttrsSet: Data,
        signature: Data,
        algorithm: CodeSigningKeyAlgorithm
    ) throws -> Bool {
        try backend.verifyCodeDirectoryCMSSignature(
            certificateDER: certificateDER,
            derSignedAttrsSet: derSignedAttrsSet,
            signature: signature,
            algorithm: algorithm
        )
    }

    func verifyCMSSignature(
        certificateDER: Data,
        message: Data,
        signature: Data,
        algorithm: CMSVerificationAlgorithm
    ) throws -> Bool {
        try backend.verifyCMSSignature(
            certificateDER: certificateDER,
            message: message,
            signature: signature,
            algorithm: algorithm
        )
    }

    func evaluateCertificateChainTrust(_ certificatesDER: [Data], now: Date = Date()) -> (evaluated: Bool, trusted: Bool, detail: String) {
        backend.evaluateCertificateChainTrust(certificatesDER: certificatesDER, now: now)
    }

    func remove() throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let existing = try backend.loadStoredMetadata()
        if let existing {
            try backend.deleteStoredIdentity(persistentRef: existing.persistentRef)
        }
        try backend.clearStoredMetadata()
    }

    private func sanitizeFileName(_ raw: String) -> String {
        let base = (raw as NSString).lastPathComponent
        let cleaned = base.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? "" : String($0) }.joined()
        return cleaned.isEmpty ? "certificate.p12" : String(cleaned.prefix(120))
    }
}
