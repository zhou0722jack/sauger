import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Digests (SHA-256 & SHA-1 for Apple CodeResources Compatibility)

enum AppleCodeSigningDigest {
    static func sha256(_ data: Data) -> Data {
        #if canImport(CryptoKit)
        return Data(SHA256.hash(data: data))
        #else
        let hex = PureSHA256.hex(data)
        var out = Data(capacity: 32)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            if let byte = UInt8(hex[idx..<next], radix: 16) {
                out.append(byte)
            }
            idx = next
        }
        return out
        #endif
    }

    static func sha256Hex(_ data: Data) -> String {
        sha256(data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha1(_ data: Data) -> Data {
        #if canImport(CryptoKit)
        return Data(Insecure.SHA1.hash(data: data))
        #else
        return PureSHA1.digest(data)
        #endif
    }
}

#if !canImport(CryptoKit)
/// Standard RFC 3174 SHA-1 implementation used strictly on non-Apple test hosts
/// for Apple `_CodeSignature/CodeResources` v1/v2 `files` / `files2.hash` compatibility.
/// All cryptographic code signatures use SHA-256.
enum PureSHA1 {
    static func digest(_ data: Data) -> Data {
        var bytes = [UInt8](data)
        let bitLen = UInt64(bytes.count) * 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 { bytes.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8(truncatingIfNeeded: bitLen >> shift))
        }

        var h0: UInt32 = 0x67452301
        var h1: UInt32 = 0xEFCDAB89
        var h2: UInt32 = 0x98BADCFE
        var h3: UInt32 = 0x10325476
        var h4: UInt32 = 0xC3D2E1F0

        func rol(_ v: UInt32, _ n: UInt32) -> UInt32 { (v << n) | (v >> (32 - n)) }

        var w = [UInt32](repeating: 0, count: 80)
        for chunkStart in stride(from: 0, to: bytes.count, by: 64) {
            for i in 0..<16 {
                let b = chunkStart + i * 4
                w[i] = (UInt32(bytes[b]) << 24) | (UInt32(bytes[b + 1]) << 16)
                    | (UInt32(bytes[b + 2]) << 8) | UInt32(bytes[b + 3])
            }
            for i in 16..<80 {
                w[i] = rol(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1)
            }
            var a = h0, b = h1, c = h2, d = h3, e = h4
            for i in 0..<80 {
                let f: UInt32
                let k: UInt32
                switch i {
                case 0..<20: f = (b & c) | ((~b) & d); k = 0x5A827999
                case 20..<40: f = b ^ c ^ d; k = 0x6ED9EBA1
                case 40..<60: f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC
                default: f = b ^ c ^ d; k = 0xCA62C1D6
                }
                let temp = rol(a, 5) &+ f &+ e &+ k &+ w[i]
                e = d; d = c; c = rol(b, 30); b = a; a = temp
            }
            h0 = h0 &+ a; h1 = h1 &+ b; h2 = h2 &+ c; h3 = h3 &+ d; h4 = h4 &+ e
        }

        var out = Data(capacity: 20)
        for h in [h0, h1, h2, h3, h4] {
            var be = h.bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        }
        return out
    }
}
#endif

// MARK: - Low-Level DER Encoding / Decoding Primitives

enum AppleDER {
    static func length(_ count: Int) -> [UInt8] {
        if count < 0x80 { return [UInt8(count)] }
        if count < 0x100 { return [0x81, UInt8(count)] }
        if count < 0x10000 { return [0x82, UInt8((count >> 8) & 0xFF), UInt8(count & 0xFF)] }
        return [0x83, UInt8((count >> 16) & 0xFF), UInt8((count >> 8) & 0xFF), UInt8(count & 0xFF)]
    }

    static func tlv(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
        [tag] + length(body.count) + body
    }

    static func sequence(_ body: [UInt8]) -> [UInt8] { tlv(0x30, body) }
    static func set(_ body: [UInt8]) -> [UInt8] { tlv(0x31, body) }
    static func oid(_ bytes: [UInt8]) -> [UInt8] { tlv(0x06, bytes) }
    static func null() -> [UInt8] { [0x05, 0x00] }
    static func octetString(_ bytes: [UInt8]) -> [UInt8] { tlv(0x04, bytes) }
    static func utf8String(_ text: String) -> [UInt8] { tlv(0x0C, Array(text.utf8)) }
    static func boolean(_ value: Bool) -> [UInt8] { [0x01, 0x01, value ? 0xFF : 0x00] }

    static func integer(_ value: Int64) -> [UInt8] {
        if value == 0 { return [0x02, 0x01, 0x00] }
        var big = [UInt8]()
        var v = value
        let negative = value < 0
        while true {
            big.append(UInt8(truncatingIfNeeded: v))
            v >>= 8
            if !negative && v == 0 {
                if (big.last! & 0x80) != 0 { big.append(0x00) }
                break
            }
            if negative && v == -1 {
                if (big.last! & 0x80) == 0 { big.append(0xFF) }
                break
            }
        }
        return tlv(0x02, big.reversed())
    }

    static func utcTime(_ date: Date) -> [UInt8] {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyMMddHHmmss'Z'"
        return tlv(0x17, Array(fmt.string(from: date).utf8))
    }

    struct Node {
        let tag: UInt8
        let start: Int
        let valueStart: Int
        let valueEnd: Int
        let nextOffset: Int

        func rawBytes(in source: [UInt8]) -> Data {
            Data(source[start..<nextOffset])
        }

        func valueBytes(in source: [UInt8]) -> Data {
            Data(source[valueStart..<valueEnd])
        }
    }

    static func read(_ bytes: [UInt8], at offset: Int, limit: Int? = nil) throws -> Node {
        let maxEnd = limit ?? bytes.count
        guard offset >= 0, offset + 2 <= maxEnd else { throw Failure("ASN.1 DER 结构截断") }
        let tag = bytes[offset]
        let lenByte = bytes[offset + 1]
        var cursor = offset + 2
        let len: Int
        if lenByte & 0x80 == 0 {
            len = Int(lenByte)
        } else {
            let count = Int(lenByte & 0x7F)
            guard count >= 1, count <= 4, cursor + count <= maxEnd else { throw Failure("ASN.1 DER 长度无效") }
            var val = 0
            for i in 0..<count { val = (val << 8) | Int(bytes[cursor + i]) }
            cursor += count
            len = val
        }
        guard len >= 0, cursor <= maxEnd - len else { throw Failure("ASN.1 DER 节点超出边界") }
        return Node(tag: tag, start: offset, valueStart: cursor, valueEnd: cursor + len, nextOffset: cursor + len)
    }

    static func children(_ bytes: [UInt8], of node: Node, maxCount: Int = 512) throws -> [Node] {
        var result = [Node]()
        var cursor = node.valueStart
        while cursor < node.valueEnd {
            guard result.count < maxCount else { throw Failure("ASN.1 DER 子节点过多") }
            let child = try read(bytes, at: cursor, limit: node.valueEnd)
            result.append(child)
            cursor = child.nextOffset
        }
        return result
    }
}

// MARK: - Apple Restricted Entitlements Derivation & DER Encoding (0xFADE7172)

enum AppleEntitlementsCodec {
    /// Forbidden private / dangerous entitlements that Sauger NEVER emits into user bundles.
    private static let forbiddenPrefixes = [
        "com.apple.private.",
        "com.apple.system-task-ports",
        "com.apple.security.cs.disable-library-validation",
        "com.apple.security.cs.allow-unsigned-executable-memory"
    ]
    private static let forbiddenExact: Set<String> = [
        "task_for_pid-allow",
        "dynamic-codesigning",
        "run-unsigned-code",
        "platform-application",
        "com.apple.developer.kernel.extended-virtual-addressing"
    ]

    static func isForbiddenKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        if forbiddenExact.contains(lower) { return true }
        return forbiddenPrefixes.contains { lower.hasPrefix($0) }
    }

    /// Derives a strictly restricted, profile-authorized entitlements dictionary for a Sauger
    /// development app bundle. Never escalates beyond what the verified `.mobileprovision` grants.
    static func deriveRestrictedEntitlements(
        profile: ProvisioningProfileMetadata,
        rawProfileData: Data,
        effectiveBundleID: String,
        requestedEntitlements: [String]
    ) throws -> [String: Any] {
        guard let teamID = profile.primaryTeamID, !teamID.isEmpty else {
            throw Failure("描述文件缺少有效的 Team ID，无法生成受限授权。")
        }
        guard profile.matchesBundleID(effectiveBundleID) else {
            throw Failure("Bundle ID（\(effectiveBundleID)）不在描述文件授权范围内。")
        }
        let granted = try ProvisioningProfileParser.extractEntitlementsDictionary(from: rawProfileData)
        var derived = [String: Any]()
        derived["application-identifier"] = "\(teamID).\(effectiveBundleID)"
        derived["com.apple.developer.team-identifier"] = teamID
        derived["get-task-allow"] = (granted["get-task-allow"] as? Bool) ?? false

        if let keychainGroups = granted["keychain-access-groups"] as? [String],
           requestedEntitlements.contains("keychain-access-groups") {
            let expanded = keychainGroups.map { item -> String in
                if item == "\(teamID).*" { return "\(teamID).\(effectiveBundleID)" }
                return item
            }
            derived["keychain-access-groups"] = expanded
        }

        for req in requestedEntitlements {
            let key = req.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, derived[key] == nil else { continue }
            guard !isForbiddenKey(key) else {
                throw Failure("拒绝签发受限私有或提权授权：\(key)")
            }
            guard let grantedValue = granted[key] else {
                throw Failure("请求的授权「\(key)」未包含在所选描述文件的授权列表中。")
            }
            derived[key] = grantedValue
        }

        return derived
    }

    static func encodeXML(_ dict: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }

    /// Encodes a restricted entitlements dictionary into Apple's canonical DER format
    /// (`APPLICATION CONSTRUCTED 16` = `0x70`, version `INTEGER 1`, `CONTEXT CONSTRUCTED 16` = `0xB0`).
    static func encodeDER(_ dict: [String: Any]) throws -> Data {
        let body = try encodeDictBody(dict)
        let root = AppleDER.tlv(0x70, AppleDER.integer(1) + body)
        return Data(root)
    }

    static func decodeDER(_ data: Data) throws -> [String: Any] {
        let bytes = Array(data)
        let root = try AppleDER.read(bytes, at: 0)
        guard root.tag == 0x70, root.nextOffset == bytes.count else {
            throw Failure("DER Entitlements 根节点不是 Apple APPLICATION [16] (0x70)。")
        }
        let top = try AppleDER.children(bytes, of: root)
        guard top.count == 2, top[0].tag == 0x02, top[1].tag == 0xB0 else {
            throw Failure("DER Entitlements 顶层结构缺少版本号或字典节点。")
        }
        return try decodeDict(bytes, node: top[1])
    }

    private static func encodeDictBody(_ dict: [String: Any]) throws -> [UInt8] {
        var entries = [UInt8]()
        for key in dict.keys.sorted() {
            guard let val = dict[key] else { continue }
            let encodedVal = try encodeValue(val)
            entries += AppleDER.sequence(AppleDER.utf8String(key) + encodedVal)
        }
        return AppleDER.tlv(0xB0, entries)
    }

    private static func encodeValue(_ value: Any) throws -> [UInt8] {
        #if canImport(CoreFoundation)
        if let numVal = value as? NSNumber {
            if CFGetTypeID(numVal) == CFBooleanGetTypeID() {
                return AppleDER.boolean(numVal.boolValue)
            }
            return AppleDER.integer(numVal.int64Value)
        }
        #endif
        if let boolVal = value as? Bool {
            return AppleDER.boolean(boolVal)
        }
        if let strVal = value as? String {
            return AppleDER.utf8String(strVal)
        }
        if let intVal = value as? Int {
            return AppleDER.integer(Int64(intVal))
        }
        if let int64Val = value as? Int64 {
            return AppleDER.integer(int64Val)
        }
        if let numVal = value as? NSNumber {
            let typeChar = String(cString: numVal.objCType)
            if typeChar == "c" || typeChar == "B" {
                return AppleDER.boolean(numVal.boolValue)
            }
            return AppleDER.integer(numVal.int64Value)
        }
        if let arrVal = value as? [Any] {
            var body = [UInt8]()
            for item in arrVal { body += try encodeValue(item) }
            return AppleDER.sequence(body)
        }
        if let dictVal = value as? [String: Any] {
            return try encodeDictBody(dictVal)
        }
        throw Failure("DER Entitlements 不支持的属性值类型：\(type(of: value))")
    }

    private static func decodeDict(_ bytes: [UInt8], node: AppleDER.Node) throws -> [String: Any] {
        guard node.tag == 0xB0 else { throw Failure("DER Entitlements 字典标签无效") }
        var out = [String: Any]()
        for entry in try AppleDER.children(bytes, of: node) {
            guard entry.tag == 0x30 else { throw Failure("DER Entitlements 字典项不是 SEQUENCE") }
            let pair = try AppleDER.children(bytes, of: entry)
            guard pair.count == 2, pair[0].tag == 0x0C,
                  let key = String(data: pair[0].valueBytes(in: bytes), encoding: .utf8) else {
                throw Failure("DER Entitlements 字典键无效")
            }
            out[key] = try decodeValue(bytes, node: pair[1])
        }
        return out
    }

    private static func decodeValue(_ bytes: [UInt8], node: AppleDER.Node) throws -> Any {
        switch node.tag {
        case 0x01:
            guard node.valueEnd - node.valueStart == 1 else { throw Failure("DER Boolean 长度无效") }
            return bytes[node.valueStart] != 0
        case 0x02:
            var acc: Int64 = (bytes[node.valueStart] & 0x80) != 0 ? -1 : 0
            for idx in node.valueStart..<node.valueEnd {
                acc = (acc << 8) | Int64(bytes[idx])
            }
            return Int(acc)
        case 0x0C:
            guard let s = String(data: node.valueBytes(in: bytes), encoding: .utf8) else {
                throw Failure("DER UTF8String 解码失败")
            }
            return s
        case 0x30:
            return try AppleDER.children(bytes, of: node).map { try decodeValue(bytes, node: $0) }
        case 0xB0:
            return try decodeDict(bytes, node: node)
        default:
            throw Failure("未知的 DER Entitlements 标签 0x\(String(format: "%02X", node.tag))")
        }
    }

    /// Deep semantic comparison used by the independent verifier to ensure XML & DER entitlements match.
    static func areEqual(_ lhs: [String: Any], _ rhs: [String: Any]) -> Bool {
        guard Set(lhs.keys) == Set(rhs.keys) else { return false }
        for (k, lv) in lhs {
            guard let rv = rhs[k], valuesEqual(lv, rv) else { return false }
        }
        return true
    }

    private static func valuesEqual(_ a: Any, _ b: Any) -> Bool {
        if let ab = a as? Bool, let bb = b as? Bool { return ab == bb }
        if let aStr = a as? String, let bStr = b as? String { return aStr == bStr }
        if let ai = a as? Int, let bi = b as? Int { return ai == bi }
        if let aa = a as? [Any], let ba = b as? [Any] {
            guard aa.count == ba.count else { return false }
            return zip(aa, ba).allSatisfy(valuesEqual)
        }
        if let ad = a as? [String: Any], let bd = b as? [String: Any] {
            return areEqual(ad, bd)
        }
        return String(describing: a) == String(describing: b)
    }
}

// MARK: - Apple CodeSignature Binary Constants & Blob Builders

enum AppleCSMagic {
    static let embeddedSignature: UInt32 = 0xFADE0CC0
    static let codeDirectory: UInt32 = 0xFADE0C02
    static let requirements: UInt32 = 0xFADE0C01
    static let requirement: UInt32 = 0xFADE0C00
    static let entitlements: UInt32 = 0xFADE7171
    static let entitlementsDER: UInt32 = 0xFADE7172
    static let blobWrapper: UInt32 = 0xFADE0B01

    static let slotCodeDirectory: UInt32 = 0
    static let slotRequirements: UInt32 = 2
    static let slotEntitlements: UInt32 = 5
    static let slotEntitlementsDER: UInt32 = 7
    static let slotSignature: UInt32 = 0x10000

    static let codeDirectoryVersion: UInt32 = 0x20400
    static let hashTypeSHA256: UInt8 = 2
    static let pageSizeShift: UInt8 = 12 // 4096 bytes
    static let pageSize: Int = 4096
    static let flagAdHoc: UInt32 = 0x0002
    static let execSegMainBinary: UInt64 = 0x0001
}

private extension Data {
    mutating func appendBE32(_ v: UInt32) {
        var be = v.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }
    mutating func appendBE64(_ v: UInt64) {
        var be = v.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }
    mutating func appendLE32(_ v: UInt32) {
        var le = v.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
    mutating func appendLE64(_ v: UInt64) {
        var le = v.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
    func readBE32(at offset: Int) -> UInt32 {
        withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }
    func readBE64(at offset: Int) -> UInt64 {
        withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }
    func readLE32(at offset: Int) -> UInt32 {
        withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }
    func readLE64(at offset: Int) -> UInt64 {
        withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }
    mutating func writeLE32(_ v: UInt32, at offset: Int) {
        var le = v.littleEndian
        Swift.withUnsafeBytes(of: &le) { buf in
            replaceSubrange(offset..<(offset + 4), with: buf)
        }
    }
    mutating func writeLE64(_ v: UInt64, at offset: Int) {
        var le = v.littleEndian
        Swift.withUnsafeBytes(of: &le) { buf in
            replaceSubrange(offset..<(offset + 8), with: buf)
        }
    }
}

/// Builds standard Apple Designated Requirement (`0xFADE0C01` wrapping `0xFADE0C00`)
/// binding the binary to its `CFBundleIdentifier` and signing certificate Team ID (`subject.OU`).
enum AppleCodeRequirementsBuilder {
    static func buildDesignatedRequirementBlob(
        identifier: String,
        teamID: String,
        appleGenericAnchor: Bool
    ) -> Data {
        func paddedData(_ raw: Data) -> Data {
            var d = Data()
            d.appendBE32(UInt32(raw.count))
            d.append(raw)
            let rem = raw.count % 4
            if rem != 0 { d.append(contentsOf: [UInt8](repeating: 0, count: 4 - rem)) }
            return d
        }
        func opIdent(_ id: String) -> Data {
            var d = Data()
            d.appendBE32(2) // opIdent
            d.append(paddedData(Data(id.utf8)))
            return d
        }
        func opCertFieldOU(_ ou: String) -> Data {
            var d = Data()
            d.appendBE32(11) // opCertField
            d.appendBE32(0)  // leaf certificate (slot 0)
            d.append(paddedData(Data("subject.OU".utf8)))
            d.appendBE32(1)  // matchEqual
            d.append(paddedData(Data(ou.utf8)))
            return d
        }
        func opAnd(_ lhs: Data, _ rhs: Data) -> Data {
            var d = Data()
            d.appendBE32(6) // opAnd
            d.append(lhs)
            d.append(rhs)
            return d
        }

        var expr = opAnd(opIdent(identifier), opCertFieldOU(teamID))
        if appleGenericAnchor {
            var anchor = Data()
            anchor.appendBE32(15) // opAppleGenericAnchor
            expr = opAnd(opIdent(identifier), opAnd(anchor, opCertFieldOU(teamID)))
        }

        var reqBlob = Data()
        reqBlob.appendBE32(AppleCSMagic.requirement)
        reqBlob.appendBE32(UInt32(12 + expr.count))
        reqBlob.appendBE32(1) // kSecExpressionKind
        reqBlob.append(expr)

        var reqSet = Data()
        reqSet.appendBE32(AppleCSMagic.requirements)
        reqSet.appendBE32(UInt32(20 + reqBlob.count))
        reqSet.appendBE32(1) // count = 1
        reqSet.appendBE32(3) // kSecDesignatedRequirementType
        reqSet.appendBE32(20) // offset of first requirement blob
        reqSet.append(reqBlob)
        return reqSet
    }

    static func designatedRequirementString(identifier: String, teamID: String, appleGenericAnchor: Bool) -> String {
        if appleGenericAnchor {
            return "identifier \"\(identifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""
        }
        return "identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(teamID)\""
    }
}

/// Builds and parses RFC 5652 CMS `SignedData` structures for Apple CodeDirectory signatures.
/// Signing is delegated exclusively to `SigningCertificateManager.ActiveSigningSession`
/// (which uses Keychain `SecKeyCreateSignature` on Apple platforms with zero key export).
enum AppleCodeSignatureCMS {
    private static let oidSignedData: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02]
    private static let oidData: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x01]
    private static let oidSHA256: [UInt8] = [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01]
    private static let oidContentType: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x03]
    private static let oidMessageDigest: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x04]
    private static let oidSigningTime: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x05]
    private static let oidAppleCDHashes: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x63, 0x64, 0x09, 0x01]
    private static let oidAppleCDHashes2: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x63, 0x64, 0x09, 0x02]

    struct ParsedCMSSignature {
        let certificatesDER: [Data]
        let leafCertificateDER: Data
        let issuerDER: Data
        let serialIntegerDER: Data
        let messageDigest: Data
        let cdHashesPlistEntries: [Data]
        let cdHashes2SHA256: Data?
        let derSignedAttrsSet: Data
        let algorithm: CodeSigningKeyAlgorithm
        let signatureBytes: Data
    }

    static func buildDetachedSignedData(
        codeDirectoryBytes: Data,
        session: SigningCertificateManager.ActiveSigningSession,
        signingTime: Date = Date()
    ) throws -> Data {
        let leafSummary = try X509CertificateInspector.parse(session.context.certificateDER)
        let cdHash = AppleCodeSigningDigest.sha256(codeDirectoryBytes)
        let cdHash20 = Data(cdHash.prefix(20))

        // Build canonical Apple cdhashes XML plist (20-byte truncated SHA-256 CDHash).
        let cdPlist = try PropertyListSerialization.data(
            fromPropertyList: ["cdhashes": [cdHash20]],
            format: .xml,
            options: 0
        )

        // Build the 5 RFC 5652 / Apple signed attributes.
        let attrContentType = AppleDER.sequence(
            AppleDER.oid(oidContentType) + AppleDER.set(AppleDER.oid(oidData))
        )
        let attrSigningTime = AppleDER.sequence(
            AppleDER.oid(oidSigningTime) + AppleDER.set(AppleDER.utcTime(signingTime))
        )
        let attrMessageDigest = AppleDER.sequence(
            AppleDER.oid(oidMessageDigest) + AppleDER.set(AppleDER.octetString(Array(cdHash)))
        )
        let attrCDHashes = AppleDER.sequence(
            AppleDER.oid(oidAppleCDHashes) + AppleDER.set(AppleDER.octetString(Array(cdPlist)))
        )
        let cdHash2Value = AppleDER.sequence(
            AppleDER.oid(oidSHA256) + AppleDER.octetString(Array(cdHash))
        )
        let attrCDHashes2 = AppleDER.sequence(
            AppleDER.oid(oidAppleCDHashes2) + AppleDER.set(cdHash2Value)
        )

        // X.690 / RFC 5652 §5.4: DER SET OF attributes MUST be sorted lexicographically by encoded octets.
        let sortedAttrs = [attrContentType, attrSigningTime, attrMessageDigest, attrCDHashes, attrCDHashes2]
            .sorted { $0.lexicographicallyPrecedes($1) }
        let attrsConcat = sortedAttrs.flatMap { $0 }

        // Signature input uses UNIVERSAL SET tag (0x31); encoded SignerInfo uses [0] IMPLICIT (0xA0).
        let derSignedAttrsSet = Data(AppleDER.set(attrsConcat))
        let signatureBytes = try session.signCodeDirectoryCMSAttributes(derSignedAttrsSet)
        guard !signatureBytes.isEmpty else {
            throw Failure("钥匙串签名器返回了空签名。")
        }

        let sha256AlgID = AppleDER.sequence(AppleDER.oid(oidSHA256) + AppleDER.null())
        let sigAlgBody = AppleDER.oid(session.context.algorithm.signatureAlgorithmOID)
            + (session.context.algorithm.includesNullParameters ? AppleDER.null() : [])
        let sigAlgID = AppleDER.sequence(sigAlgBody)

        let issuerAndSerial = AppleDER.sequence(
            Array(leafSummary.rawIssuerDER) + Array(leafSummary.rawSerialIntegerDER)
        )
        let signedAttrsImplicit = AppleDER.tlv(0xA0, attrsConcat)
        let signerInfo = AppleDER.sequence(
            AppleDER.integer(1)
                + issuerAndSerial
                + sha256AlgID
                + signedAttrsImplicit
                + sigAlgID
                + AppleDER.octetString(Array(signatureBytes))
        )

        var certsBytes = [UInt8]()
        let chain = session.context.certificateChainDER.isEmpty
            ? [session.context.certificateDER]
            : session.context.certificateChainDER
        for cert in chain { certsBytes.append(contentsOf: cert) }

        let encapContentInfo = AppleDER.sequence(AppleDER.oid(oidData))
        let signedData = AppleDER.sequence(
            AppleDER.integer(1)
                + AppleDER.set(sha256AlgID)
                + encapContentInfo
                + AppleDER.tlv(0xA0, certsBytes)
                + AppleDER.set(signerInfo)
        )
        let contentInfo = AppleDER.sequence(
            AppleDER.oid(oidSignedData) + AppleDER.tlv(0xA0, signedData)
        )
        return Data(contentInfo)
    }

    static func parseDetachedSignedData(_ cmsData: Data) throws -> ParsedCMSSignature {
        let bytes = Array(cmsData)
        let contentInfo = try AppleDER.read(bytes, at: 0)
        guard contentInfo.tag == 0x30 else { throw Failure("CMS ContentInfo 不是 DER SEQUENCE") }
        let ciChildren = try AppleDER.children(bytes, of: contentInfo)
        guard ciChildren.count >= 2, ciChildren[0].tag == 0x06,
              Array(bytes[ciChildren[0].valueStart..<ciChildren[0].valueEnd]) == oidSignedData,
              ciChildren[1].tag == 0xA0 else {
            throw Failure("CMS ContentInfo 缺少 SignedData")
        }
        let sdNode = try AppleDER.read(bytes, at: ciChildren[1].valueStart, limit: ciChildren[1].valueEnd)
        guard sdNode.tag == 0x30 else { throw Failure("CMS SignedData 不是 DER SEQUENCE") }
        let sdChildren = try AppleDER.children(bytes, of: sdNode)
        guard sdChildren.count >= 4 else { throw Failure("CMS SignedData 字段不完整") }

        var certs = [Data]()
        var signerInfosNode: AppleDER.Node?
        for child in sdChildren.dropFirst(3) {
            if child.tag == 0xA0 {
                for certNode in try AppleDER.children(bytes, of: child) {
                    certs.append(certNode.rawBytes(in: bytes))
                }
            } else if child.tag == 0x31 {
                signerInfosNode = child
            }
        }
        guard !certs.isEmpty, let siSet = signerInfosNode else {
            throw Failure("CMS SignedData 缺少证书链或 SignerInfos")
        }
        let signers = try AppleDER.children(bytes, of: siSet)
        guard let signer = signers.first, signer.tag == 0x30 else {
            throw Failure("CMS SignerInfos 为空")
        }
        let fields = try AppleDER.children(bytes, of: signer)
        guard fields.count >= 6 else { throw Failure("CMS SignerInfo 字段缺失") }

        // sid = IssuerAndSerialNumber (SEQUENCE { issuer, serialNumber })
        let sidFields = try AppleDER.children(bytes, of: fields[1])
        guard sidFields.count == 2 else { throw Failure("CMS SignerIdentifier 不是有效的 IssuerAndSerialNumber") }
        let issuerDER = sidFields[0].rawBytes(in: bytes)
        let serialDER = sidFields[1].rawBytes(in: bytes)

        // Match exact leaf certificate by IssuerAndSerialNumber.
        guard let leafCert = certs.first(where: { certDER in
            guard let summary = try? X509CertificateInspector.parse(certDER) else { return false }
            return summary.rawIssuerDER == issuerDER && summary.rawSerialIntegerDER == serialDER
        }) else {
            throw Failure("CMS 证书链中未找到与 SignerInfo 匹配的签名叶证书。")
        }

        // signedAttrs [0] IMPLICIT -> reconstruct canonical DER SET (0x31) for cryptographic verification.
        guard fields[3].tag == 0xA0 else { throw Failure("CMS SignerInfo 缺少 signedAttrs") }
        let signedAttrsRawInner = Array(bytes[fields[3].valueStart..<fields[3].valueEnd])
        let derSignedAttrsSet = Data(AppleDER.set(signedAttrsRawInner))

        var messageDigest: Data?
        var cdHashesEntries = [Data]()
        var cdHashes2SHA256: Data?
        for attr in try AppleDER.children(bytes, of: fields[3]) {
            let parts = try AppleDER.children(bytes, of: attr)
            guard parts.count == 2, parts[0].tag == 0x06, parts[1].tag == 0x31 else { continue }
            let oidBytes = Array(bytes[parts[0].valueStart..<parts[0].valueEnd])
            let vals = try AppleDER.children(bytes, of: parts[1])
            guard let firstVal = vals.first else { continue }
            if oidBytes == oidMessageDigest && firstVal.tag == 0x04 {
                messageDigest = firstVal.valueBytes(in: bytes)
            } else if oidBytes == oidAppleCDHashes && firstVal.tag == 0x04 {
                let plistData = firstVal.valueBytes(in: bytes)
                if let dict = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
                   let arr = dict["cdhashes"] as? [Data] {
                    cdHashesEntries = arr
                }
            } else if oidBytes == oidAppleCDHashes2 && firstVal.tag == 0x30 {
                let seqParts = try AppleDER.children(bytes, of: firstVal)
                if seqParts.count == 2 && seqParts[1].tag == 0x04 {
                    cdHashes2SHA256 = seqParts[1].valueBytes(in: bytes)
                }
            }
        }
        guard let digest = messageDigest else { throw Failure("CMS signedAttrs 缺少 messageDigest") }

        // signatureAlgorithm
        let algParts = try AppleDER.children(bytes, of: fields[4])
        guard let algOIDNode = algParts.first, algOIDNode.tag == 0x06 else {
            throw Failure("CMS signatureAlgorithm 无效")
        }
        let algOID = Array(bytes[algOIDNode.valueStart..<algOIDNode.valueEnd])
        let rsaEncryptionOID: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]
        let algorithm: CodeSigningKeyAlgorithm
        if algOID == CodeSigningKeyAlgorithm.rsaSHA256.signatureAlgorithmOID || algOID == rsaEncryptionOID {
            algorithm = .rsaSHA256
        } else if algOID == CodeSigningKeyAlgorithm.ecdsaSHA256.signatureAlgorithmOID {
            algorithm = .ecdsaSHA256
        } else {
            throw Failure("CMS 使用了不受支持的签名算法 OID")
        }

        guard fields[5].tag == 0x04 else { throw Failure("CMS signature 字段不是 OCTET STRING") }
        let sigBytes = fields[5].valueBytes(in: bytes)
        return ParsedCMSSignature(
            certificatesDER: certs,
            leafCertificateDER: leafCert,
            issuerDER: issuerDER,
            serialIntegerDER: serialDER,
            messageDigest: digest,
            cdHashesPlistEntries: cdHashesEntries,
            cdHashes2SHA256: cdHashes2SHA256,
            derSignedAttrsSet: derSignedAttrsSet,
            algorithm: algorithm,
            signatureBytes: sigBytes
        )
    }
}

// MARK: - Mach-O LC_CODE_SIGNATURE Writer & Reader

enum AppleMachOCodeSigner {
    struct MachOLayout {
        let fileType: UInt32
        let ncmds: UInt32
        let sizeofcmds: UInt32
        let minSectionOffset: Int
        let textFileOff: UInt64
        let textFileSize: UInt64
        let linkeditCmdOffset: Int
        let linkeditVMSize: UInt64
        let linkeditFileOff: UInt64
        let linkeditFileSize: UInt64
        let existingCodeSigOffset: Int?
        let existingCodeSigDataOff: Int?
        let existingCodeSigDataSize: Int?
    }

    struct SignedMachOResult {
        let signedData: Data
        let cdHashSHA256: Data
        let codeSignatureOffset: Int
        let codeSignatureSize: Int
        let cmsSignatureSize: Int
        let superBlobSize: Int
        let requirementString: String
    }

    static func inspectLayout(_ data: Data) throws -> MachOLayout {
        guard data.count >= 32,
              data.readLE32(at: 0) == 0xFEEDFACF,
              data.readLE32(at: 4) == 0x0100000C else {
            throw Failure("仅支持 64 位 arm64 Mach-O 二进制签名与验签。")
        }
        let fileType = data.readLE32(at: 12)
        let ncmds = data.readLE32(at: 16)
        let sizeofcmds = data.readLE32(at: 20)
        guard ncmds > 0, ncmds <= 4096, 32 + Int(sizeofcmds) <= data.count else {
            throw Failure("Mach-O 加载命令表损坏。")
        }

        var offset = 32
        let cmdsEnd = 32 + Int(sizeofcmds)
        var minSectionOff = Int.max
        var textFileOff: UInt64 = 0
        var textFileSize: UInt64 = 0
        var linkeditCmdOff = -1
        var linkeditVMSize: UInt64 = 0
        var linkeditFileOff: UInt64 = 0
        var linkeditFileSize: UInt64 = 0
        var codeSigOff: Int?
        var codeSigDataOff: Int?
        var codeSigDataSize: Int?

        for _ in 0..<ncmds {
            guard offset + 8 <= cmdsEnd else { throw Failure("Mach-O 加载命令越界") }
            let cmd = data.readLE32(at: offset)
            let cmdsize = Int(data.readLE32(at: offset + 4))
            guard cmdsize >= 8, cmdsize % 8 == 0, offset + cmdsize <= cmdsEnd else {
                throw Failure("Mach-O 加载命令大小无效")
            }
            if cmd == 0x19 && cmdsize >= 72 { // LC_SEGMENT_64
                let segNameBytes = data[(offset + 8)..<(offset + 24)].prefix { $0 != 0 }
                let segName = String(bytes: segNameBytes, encoding: .utf8) ?? ""
                let vmSize = data.readLE64(at: offset + 32)
                let fileOff = data.readLE64(at: offset + 40)
                let fileSize = data.readLE64(at: offset + 48)
                let nsects = Int(data.readLE32(at: offset + 64))
                if segName == "__TEXT" {
                    textFileOff = fileOff
                    textFileSize = fileSize
                } else if segName == "__LINKEDIT" {
                    linkeditCmdOff = offset
                    linkeditVMSize = vmSize
                    linkeditFileOff = fileOff
                    linkeditFileSize = fileSize
                }
                guard nsects <= (cmdsize - 72) / 80 else { throw Failure("Mach-O 段节表越界") }
                for idx in 0..<nsects {
                    let secBase = offset + 72 + idx * 80
                    let secOff = Int(data.readLE32(at: secBase + 48))
                    if secOff > 0 && secOff < minSectionOff {
                        minSectionOff = secOff
                    }
                }
            } else if cmd == 0x1D && cmdsize >= 16 { // LC_CODE_SIGNATURE
                codeSigOff = offset
                codeSigDataOff = Int(data.readLE32(at: offset + 8))
                codeSigDataSize = Int(data.readLE32(at: offset + 12))
            }
            offset += cmdsize
        }

        guard linkeditCmdOff >= 0 else {
            throw Failure("Mach-O 缺少 __LINKEDIT 段，无法附加 LC_CODE_SIGNATURE。")
        }
        return MachOLayout(
            fileType: fileType,
            ncmds: ncmds,
            sizeofcmds: sizeofcmds,
            minSectionOffset: minSectionOff == Int.max ? data.count : minSectionOff,
            textFileOff: textFileOff,
            textFileSize: textFileSize,
            linkeditCmdOffset: linkeditCmdOff,
            linkeditVMSize: linkeditVMSize,
            linkeditFileOff: linkeditFileOff,
            linkeditFileSize: linkeditFileSize,
            existingCodeSigOffset: codeSigOff,
            existingCodeSigDataOff: codeSigDataOff,
            existingCodeSigDataSize: codeSigDataSize
        )
    }

    static func signUnsignedMachO(
        _ unsignedData: Data,
        identifier: String,
        teamID: String,
        infoPlistData: Data?,
        codeResourcesData: Data?,
        entitlementsDict: [String: Any]?,
        session: SigningCertificateManager.ActiveSigningSession,
        signingTime: Date = Date()
    ) throws -> SignedMachOResult {
        let layout = try inspectLayout(unsignedData)
        guard layout.existingCodeSigOffset == nil else {
            throw Failure("输入二进制已包含 LC_CODE_SIGNATURE；仅允许对 Sauger 新构建的未签名 Mach-O 执行签名。")
        }
        let headerEnd = 32 + Int(layout.sizeofcmds)
        guard headerEnd + 16 <= layout.minSectionOffset else {
            throw Failure("Mach-O 头部空闲填充不足 16 字节，无法插入 LC_CODE_SIGNATURE。")
        }

        // Pad unsigned Mach-O to 16-byte alignment before LC_CODE_SIGNATURE dataoff.
        var body = unsignedData
        let padNeeded = (16 - (body.count % 16)) % 16
        if padNeeded > 0 { body.append(contentsOf: [UInt8](repeating: 0, count: padNeeded)) }
        let codeLimit = body.count
        let nCodeSlots = (codeLimit + AppleCSMagic.pageSize - 1) / AppleCSMagic.pageSize

        // Prepare embedded non-CD blobs first.
        let reqBlob = AppleCodeRequirementsBuilder.buildDesignatedRequirementBlob(
            identifier: identifier,
            teamID: teamID,
            appleGenericAnchor: session.context.record.isAppleIssuer
        )
        let reqString = AppleCodeRequirementsBuilder.designatedRequirementString(
            identifier: identifier,
            teamID: teamID,
            appleGenericAnchor: session.context.record.isAppleIssuer
        )

        var entXMLBlob: Data?
        var entDERBlob: Data?
        if let entitlementsDict {
            let xmlPayload = try AppleEntitlementsCodec.encodeXML(entitlementsDict)
            var b5 = Data()
            b5.appendBE32(AppleCSMagic.entitlements)
            b5.appendBE32(UInt32(8 + xmlPayload.count))
            b5.append(xmlPayload)
            entXMLBlob = b5

            let derPayload = try AppleEntitlementsCodec.encodeDER(entitlementsDict)
            var b7 = Data()
            b7.appendBE32(AppleCSMagic.entitlementsDER)
            b7.appendBE32(UInt32(8 + derPayload.count))
            b7.append(derPayload)
            entDERBlob = b7
        }

        let nSpecialSlots: Int = {
            if entDERBlob != nil { return 7 }
            if entXMLBlob != nil { return 5 }
            if codeResourcesData != nil { return 3 }
            return 2
        }()

        // Compute deterministic CodeDirectory size and generously reserve fixed LC_CODE_SIGNATURE space
        // (matching Apple codesign's own practice) before hashing page 0.
        let identBytes = Array(identifier.utf8) + [0]
        let teamBytes = Array(teamID.utf8) + [0]
        let cdHeaderLen = 88
        let cdLength = cdHeaderLen + identBytes.count + teamBytes.count + (nSpecialSlots + nCodeSlots) * 32
        let slotCount = 3 + (entXMLBlob != nil ? 1 : 0) + (entDERBlob != nil ? 1 : 0)
        let nonCMSBytes = 12 + slotCount * 8 + cdLength + reqBlob.count
            + (entXMLBlob?.count ?? 0) + (entDERBlob?.count ?? 0)
        let chainBytes = session.context.certificateChainDER.reduce(0) { $0 + $1.count }
        let estimatedCMSReserve = max(4096, chainBytes + 4096)
        let reservedSigSize = ((nonCMSBytes + estimatedCMSReserve + 15) / 16) * 16

        // Update Mach-O header, insert LC_CODE_SIGNATURE, and expand __LINKEDIT BEFORE page hashing!
        body.writeLE32(layout.ncmds + 1, at: 16)
        body.writeLE32(layout.sizeofcmds + 16, at: 20)
        var lcCodeSig = Data(capacity: 16)
        lcCodeSig.appendLE32(0x1D) // LC_CODE_SIGNATURE
        lcCodeSig.appendLE32(16)
        lcCodeSig.appendLE32(UInt32(codeLimit))
        lcCodeSig.appendLE32(UInt32(reservedSigSize))
        body.replaceSubrange(headerEnd..<(headerEnd + 16), with: lcCodeSig)

        let newFileEnd = UInt64(codeLimit + reservedSigSize)
        guard newFileEnd >= layout.linkeditFileOff else { throw Failure("__LINKEDIT 文件偏移异常") }
        let newLinkeditFileSize = newFileEnd - layout.linkeditFileOff
        let pageAlign: UInt64 = 0x4000
        let alignedVMSize = ((max(layout.linkeditVMSize, newLinkeditFileSize) + pageAlign - 1) / pageAlign) * pageAlign
        body.writeLE64(alignedVMSize, at: layout.linkeditCmdOffset + 32)
        body.writeLE64(newLinkeditFileSize, at: layout.linkeditCmdOffset + 48)

        // Build CodeDirectory v0x20400 over the final updated [0..<codeLimit) Mach-O image.
        let identOffset = UInt32(cdHeaderLen)
        let teamOffset = UInt32(cdHeaderLen + identBytes.count)
        let hashOffset = UInt32(cdHeaderLen + identBytes.count + teamBytes.count + nSpecialSlots * 32)
        let execSegFlags: UInt64 = (layout.fileType == 2) ? AppleCSMagic.execSegMainBinary : 0

        var cd = Data(capacity: cdLength)
        cd.appendBE32(AppleCSMagic.codeDirectory)
        cd.appendBE32(UInt32(cdLength))
        cd.appendBE32(AppleCSMagic.codeDirectoryVersion)
        cd.appendBE32(0) // flags = 0 (real developer signature, never CS_ADHOC)
        cd.appendBE32(hashOffset)
        cd.appendBE32(identOffset)
        cd.appendBE32(UInt32(nSpecialSlots))
        cd.appendBE32(UInt32(nCodeSlots))
        cd.appendBE32(UInt32(codeLimit))
        cd.append(32) // hashSize (SHA-256)
        cd.append(AppleCSMagic.hashTypeSHA256)
        cd.append(0)  // platform
        cd.append(AppleCSMagic.pageSizeShift)
        cd.appendBE32(0) // spare2
        cd.appendBE32(0) // scatterOffset
        cd.appendBE32(teamOffset)
        cd.appendBE32(0) // spare3
        cd.appendBE64(0) // codeLimit64
        cd.appendBE64(layout.textFileOff)
        cd.appendBE64(layout.textFileSize)
        cd.appendBE64(execSegFlags)
        assert(cd.count == 88)

        cd.append(contentsOf: identBytes)
        cd.append(contentsOf: teamBytes)

        // Special slots in descending order: -nSpecialSlots ... -1
        let zeroHash = Data(repeating: 0, count: 32)
        for slot in stride(from: nSpecialSlots, through: 1, by: -1) {
            switch slot {
            case 1: cd.append(infoPlistData.map(AppleCodeSigningDigest.sha256) ?? zeroHash)
            case 2: cd.append(AppleCodeSigningDigest.sha256(reqBlob))
            case 3: cd.append(codeResourcesData.map(AppleCodeSigningDigest.sha256) ?? zeroHash)
            case 5: cd.append(entXMLBlob.map(AppleCodeSigningDigest.sha256) ?? zeroHash)
            case 7: cd.append(entDERBlob.map(AppleCodeSigningDigest.sha256) ?? zeroHash)
            default: cd.append(zeroHash)
            }
        }

        // Code page hashes (4096-byte pages from 0 to codeLimit)
        var pageOffset = 0
        while pageOffset < codeLimit {
            let pageEnd = min(pageOffset + AppleCSMagic.pageSize, codeLimit)
            cd.append(AppleCodeSigningDigest.sha256(Data(body[pageOffset..<pageEnd])))
            pageOffset = pageEnd
        }
        guard cd.count == cdLength else { throw Failure("CodeDirectory 长度计算不一致") }

        // Sign CodeDirectory via Keychain-backed RFC 5652 CMS SignedData (zero private key export).
        let cmsPayload = try AppleCodeSignatureCMS.buildDetachedSignedData(
            codeDirectoryBytes: cd,
            session: session,
            signingTime: signingTime
        )
        var cmsWrapper = Data()
        cmsWrapper.appendBE32(AppleCSMagic.blobWrapper)
        cmsWrapper.appendBE32(UInt32(8 + cmsPayload.count))
        cmsWrapper.append(cmsPayload)

        // Assemble SuperBlob (0xFADE0CC0)
        var blobs: [(UInt32, Data)] = [
            (AppleCSMagic.slotCodeDirectory, cd),
            (AppleCSMagic.slotRequirements, reqBlob)
        ]
        if let entXMLBlob { blobs.append((AppleCSMagic.slotEntitlements, entXMLBlob)) }
        if let entDERBlob { blobs.append((AppleCSMagic.slotEntitlementsDER, entDERBlob)) }
        blobs.append((AppleCSMagic.slotSignature, cmsWrapper))

        let superHeaderSize = 12 + blobs.count * 8
        let superTotalLen = superHeaderSize + blobs.reduce(0) { $0 + $1.1.count }
        guard superTotalLen <= reservedSigSize else {
            throw Failure("生成的 CMS 签名超出预留 LC_CODE_SIGNATURE 空间。")
        }

        var superBlob = Data(capacity: reservedSigSize)
        superBlob.appendBE32(AppleCSMagic.embeddedSignature)
        superBlob.appendBE32(UInt32(superTotalLen))
        superBlob.appendBE32(UInt32(blobs.count))
        var blobCursor = superHeaderSize
        for (slot, blob) in blobs {
            superBlob.appendBE32(slot)
            superBlob.appendBE32(UInt32(blobCursor))
            blobCursor += blob.count
        }
        for (_, blob) in blobs {
            superBlob.append(blob)
        }
        if superBlob.count < reservedSigSize {
            superBlob.append(contentsOf: [UInt8](repeating: 0, count: reservedSigSize - superBlob.count))
        }

        body.append(superBlob)
        return SignedMachOResult(
            signedData: body,
            cdHashSHA256: AppleCodeSigningDigest.sha256(cd),
            codeSignatureOffset: codeLimit,
            codeSignatureSize: reservedSigSize,
            cmsSignatureSize: cmsPayload.count,
            superBlobSize: superTotalLen,
            requirementString: reqString
        )
    }

    /// Re-signs an already-signed or unsigned 64-bit arm64 Mach-O (`MH_EXECUTE`, `MH_DYLIB`,
    /// or `MH_BUNDLE`) by cleanly stripping any previous `LC_CODE_SIGNATURE` and writing a fresh
    /// Keychain-backed v0x20400 signature (never `CS_ADHOC`).
    /// For `MH_DYLIB` / `MH_BUNDLE` images, app entitlements are never embedded (`entitlementsDict`
    /// is forced to `nil` and `execSegFlags` is `0`).
    static func resignMachO(
        _ machOData: Data,
        identifier: String,
        teamID: String,
        infoPlistData: Data?,
        codeResourcesData: Data?,
        entitlementsDict: [String: Any]? = nil,
        session: SigningCertificateManager.ActiveSigningSession,
        signingTime: Date = Date()
    ) throws -> SignedMachOResult {
        let (unsignedData, _) = try GuestMachOPatcher.stripCodeSignature(machOData)
        let layout = try inspectLayout(unsignedData)
        guard layout.fileType == GuestMachOPatcher.mhExecute
                || layout.fileType == GuestMachOPatcher.mhDylib
                || layout.fileType == GuestMachOPatcher.mhBundle else {
            throw Failure("不支持重签该 Mach-O 文件类型（filetype=\(layout.fileType)）。")
        }
        let effectiveEntitlements = (layout.fileType == GuestMachOPatcher.mhExecute) ? entitlementsDict : nil
        return try signUnsignedMachO(
            unsignedData,
            identifier: identifier,
            teamID: teamID,
            infoPlistData: infoPlistData,
            codeResourcesData: codeResourcesData,
            entitlementsDict: effectiveEntitlements,
            session: session,
            signingTime: signingTime
        )
    }
}

// MARK: - Apple CodeResources v2 Plist Builder

enum AppleCodeResourcesBuilder {
    struct NestedSealedCode {
        let relativePath: String // e.g. "Frameworks/Kit.framework" or "Frameworks/libfoo.dylib"
        let cdHash20: Data
        let requirement: String
    }

    static func build(
        resourceFiles: [String: Data],
        nestedCode: [NestedSealedCode]
    ) throws -> Data {
        var files1 = [String: Any]()
        var files2 = [String: Any]()

        for path in resourceFiles.keys.sorted() {
            guard let data = resourceFiles[path] else { continue }
            let sha1 = AppleCodeSigningDigest.sha1(data)
            let sha256 = AppleCodeSigningDigest.sha256(data)
            files1[path] = sha1
            files2[path] = [
                "hash": sha1,
                "hash2": sha256
            ] as [String: Any]
        }

        for nested in nestedCode.sorted(by: { $0.relativePath < $1.relativePath }) {
            files2[nested.relativePath] = [
                "cdhash": nested.cdHash20,
                "requirement": nested.requirement
            ] as [String: Any]
        }

        let rules1: [String: Any] = [
            "^.*": true,
            "^.*\\.lproj/": ["optional": true, "weight": 1000.0] as [String: Any],
            "^.*\\.lproj/locversion.plist$": ["omit": true, "weight": 1100.0] as [String: Any],
            "^Base\\.lproj/": ["weight": 1010.0] as [String: Any],
            "^version\\.plist$": true
        ]
        let rules2: [String: Any] = [
            ".*\\.dSYM($|/)": ["weight": 11.0] as [String: Any],
            "^(.*/)?\\.DS_Store$": ["omit": true, "weight": 2000.0] as [String: Any],
            "^.*": true,
            "^.*\\.lproj/": ["optional": true, "weight": 1000.0] as [String: Any],
            "^.*\\.lproj/locversion.plist$": ["omit": true, "weight": 1100.0] as [String: Any],
            "^Base\\.lproj/": ["weight": 1010.0] as [String: Any],
            "^Info\\.plist$": ["omit": true, "weight": 20.0] as [String: Any],
            "^PkgInfo$": ["omit": true, "weight": 20.0] as [String: Any],
            "^embedded\\.mobileprovision$": ["weight": 20.0] as [String: Any],
            "^embedded\\.provisionprofile$": ["weight": 20.0] as [String: Any],
            "^version\\.plist$": ["weight": 20.0] as [String: Any]
        ]

        let root: [String: Any] = [
            "files": files1,
            "files2": files2,
            "rules": rules1,
            "rules2": rules2
        ]
        return try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
    }
}

// MARK: - ZIP32 Independent Reader (For Independent Post-Sign IPA Verification)

struct NativeZipEntry: Sendable {
    let path: String
    let data: Data
    let unixMode: UInt16
}

enum NativeZipReader {
    private static let crcTable: [UInt32] = (0..<256).map { index in
        var v = UInt32(index)
        for _ in 0..<8 { v = v & 1 == 1 ? (v >> 1) ^ 0xEDB88320 : v >> 1 }
        return v
    }

    private static func crc32(_ data: Data) -> UInt32 {
        ~data.reduce(UInt32.max) { ($0 >> 8) ^ crcTable[Int(UInt8(truncatingIfNeeded: $0) ^ $1)] }
    }

    static func readStoredEntries(from ipaURL: URL) throws -> [String: NativeZipEntry] {
        let data = try NativePackage.read(ipaURL, limit: 100 << 20)
        guard data.count >= 22 else { throw Failure("IPA 归档过小") }

        // Locate EOCD (0x06054B50)
        var eocdOffset = -1
        let minOff = max(0, data.count - 65557)
        for pos in stride(from: data.count - 22, through: minOff, by: -1) {
            if data.readLE32(at: pos) == 0x06054B50 {
                eocdOffset = pos
                break
            }
        }
        guard eocdOffset >= 0 else { throw Failure("IPA 缺少 ZIP 中央目录结束标记") }

        let totalEntries = Int(data.readLE32(at: eocdOffset + 10) & 0xFFFF)
        let cdSize = Int(data.readLE32(at: eocdOffset + 12))
        let cdOffset = Int(data.readLE32(at: eocdOffset + 16))
        guard totalEntries > 0, totalEntries <= 2048,
              cdOffset >= 0, cdSize >= 0, cdOffset + cdSize <= eocdOffset else {
            throw Failure("IPA 中央目录边界无效")
        }

        var entries = [String: NativeZipEntry]()
        var cursor = cdOffset
        for _ in 0..<totalEntries {
            guard cursor + 46 <= cdOffset + cdSize, data.readLE32(at: cursor) == 0x02014B50 else {
                throw Failure("IPA 中央目录条目头损坏")
            }
            let method = Int(data.readLE32(at: cursor + 10) & 0xFFFF)
            guard method == 0 else { throw Failure("独立验签仅支持标准 ZIP32 Store 条目") }
            let expectedCRC = data.readLE32(at: cursor + 16)
            let compSize = Int(data.readLE32(at: cursor + 20))
            let uncompSize = Int(data.readLE32(at: cursor + 24))
            guard compSize == uncompSize else { throw Failure("IPA Store 条目大小不一致") }
            let nameLen = Int(data.readLE32(at: cursor + 28) & 0xFFFF)
            let extraLen = Int(data.readLE32(at: cursor + 30) & 0xFFFF)
            let commentLen = Int(data.readLE32(at: cursor + 32) & 0xFFFF)
            let extAttr = data.readLE32(at: cursor + 38)
            let unixMode = UInt16((extAttr >> 16) & 0xFFFF)
            let localOff = Int(data.readLE32(at: cursor + 42))

            let nameStart = cursor + 46
            guard nameStart + nameLen <= cdOffset + cdSize,
                  let path = String(data: data[nameStart..<(nameStart + nameLen)], encoding: .utf8),
                  !path.isEmpty, !path.contains(".."), !path.hasPrefix("/") else {
                throw Failure("IPA 条目路径非法")
            }
            guard entries[path] == nil else { throw Failure("IPA 包含重复路径：\(path)") }

            guard localOff >= 0, localOff + 30 <= cdOffset,
                  data.readLE32(at: localOff) == 0x04034B50 else {
                throw Failure("IPA 本地文件头损坏：\(path)")
            }
            let localNameLen = Int(data.readLE32(at: localOff + 26) & 0xFFFF)
            let localExtraLen = Int(data.readLE32(at: localOff + 28) & 0xFFFF)
            let bodyStart = localOff + 30 + localNameLen + localExtraLen
            let bodyEnd = bodyStart + uncompSize
            guard bodyEnd <= cdOffset else { throw Failure("IPA 条目数据越界：\(path)") }
            let payload = Data(data[bodyStart..<bodyEnd])
            guard crc32(payload) == expectedCRC else {
                throw Failure("IPA 条目 CRC32 校验失败：\(path)")
            }
            entries[path] = NativeZipEntry(path: path, data: payload, unixMode: unixMode)
            cursor = nameStart + nameLen + extraLen + commentLen
        }
        return entries
    }
}

// MARK: - Signed Artifact Diff & Independent Verification Report Models

struct SignedBundleArtifactDiff: Codable, Equatable, Sendable {
    let unsignedMainMachOBytes: Int
    let signedMainMachOBytes: Int
    let machOByteDelta: Int
    let lcCodeSignatureOffset: Int
    let lcCodeSignatureSize: Int
    let cmsSignatureBytes: Int
    let embeddedProfileAdded: Bool
    let embeddedProfileBytes: Int
    let codeResourcesAdded: Bool
    let sealedResourceCount: Int
    let frameworksSigned: [String]
    let entitlementKeys: [String]
    let cdHashSHA256: String

    func toObject() -> Object {
        [
            "unsigned_main_macho_bytes": unsignedMainMachOBytes,
            "signed_main_macho_bytes": signedMainMachOBytes,
            "macho_byte_delta": machOByteDelta,
            "lc_code_signature_offset": lcCodeSignatureOffset,
            "lc_code_signature_size": lcCodeSignatureSize,
            "cms_signature_bytes": cmsSignatureBytes,
            "embedded_profile_added": embeddedProfileAdded,
            "embedded_profile_bytes": embeddedProfileBytes,
            "code_resources_added": codeResourcesAdded,
            "sealed_resource_count": sealedResourceCount,
            "frameworks_signed": frameworksSigned,
            "entitlement_keys": entitlementKeys,
            "cdhash_sha256": cdHashSHA256
        ]
    }
}

struct CodeSignatureVerificationCheck: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let passed: Bool
    let detail: String

    func toObject() -> Object {
        ["id": id, "title": title, "passed": passed, "detail": detail]
    }
}

struct CodeSignatureVerificationReport: Codable, Equatable, Sendable {
    let verified: Bool
    let bundleID: String
    let teamID: String
    let signingIdentity: String
    let keyAlgorithm: String
    let cdHashSHA256: String
    let frameworksVerified: [String]
    let entitlementKeys: [String]
    let chainTrustEvaluated: Bool
    let chainTrustedBySystem: Bool
    let chainTrustDetail: String
    let checks: [CodeSignatureVerificationCheck]
    let error: String?

    func toObject() -> Object {
        var obj: Object = [
            "verified": verified,
            "bundle_id": bundleID,
            "team_id": teamID,
            "signing_identity": signingIdentity,
            "key_algorithm": keyAlgorithm,
            "cdhash_sha256": cdHashSHA256,
            "frameworks_verified": frameworksVerified,
            "entitlement_keys": entitlementKeys,
            "chain_trust_evaluated": chainTrustEvaluated,
            "chain_trusted_by_system": chainTrustedBySystem,
            "chain_trust_detail": chainTrustDetail,
            "checks": checks.map { $0.toObject() }
        ]
        if let error, !error.isEmpty { obj["error"] = error }
        return obj
    }
}

// MARK: - Apple .mobileprovision CMS Cryptographic Authenticity Verifier

enum AppleProvisioningProfileCMSVerifier {
    private static let oidSignedData: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02]
    private static let oidData: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x01]
    private static let oidSHA1: [UInt8] = [0x2B, 0x0E, 0x03, 0x02, 0x1A]
    private static let oidSHA256: [UInt8] = [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01]
    private static let oidMessageDigest: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x04]
    private static let oidRSAEncryption: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]
    private static let oidSHA1WithRSA: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x05]
    private static let oidSHA256WithRSA: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B]
    private static let oidECDSAWithSHA256: [UInt8] = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]

    struct AuthenticityResult: Sendable {
        let signerCommonName: String
        let signerIsApple: Bool
        let algorithm: CMSVerificationAlgorithm
        let chainEvaluated: Bool
        let chainTrusted: Bool
        let chainDetail: String
    }

    private struct BERNode {
        let tag: UInt8
        let start: Int
        let valueStart: Int
        let valueEnd: Int
        let nextOffset: Int
        let indefinite: Bool

        func rawBytes(_ bytes: [UInt8]) -> Data { Data(bytes[start..<nextOffset]) }
        func valueBytes(_ bytes: [UInt8]) -> Data { Data(bytes[valueStart..<valueEnd]) }
    }

    /// Cryptographically verifies the embedded CMS SignedData signature of a `.mobileprovision`
    /// file against its extracted XML plist and signer certificate chain.
    static func verify(
        rawProfileData: Data,
        context: AppleCodeSignatureVerifier.VerifierContext,
        now: Date = Date()
    ) throws -> AuthenticityResult {
        let bytes = Array(rawProfileData)
        let contentInfo = try readBER(bytes, at: 0, limit: bytes.count)
        guard contentInfo.tag == 0x30 else { throw Failure("描述文件不是有效的 CMS ContentInfo。") }
        let ciParts = try childrenBER(bytes, of: contentInfo)
        guard ciParts.count >= 2, ciParts[0].tag == 0x06,
              Array(bytes[ciParts[0].valueStart..<ciParts[0].valueEnd]) == oidSignedData,
              ciParts[1].tag == 0xA0 else {
            throw Failure("描述文件缺少有效的 CMS SignedData 结构。")
        }
        let sdParts = try childrenBER(bytes, of: ciParts[1])
        guard let signedData = sdParts.first, signedData.tag == 0x30 else {
            throw Failure("描述文件 SignedData 节点损坏。")
        }
        let sdFields = try childrenBER(bytes, of: signedData)
        guard sdFields.count >= 4 else {
            throw Failure("描述文件缺少签名证书链或 SignerInfos，疑似未签名或被篡改的伪造描述文件。")
        }

        // encapContentInfo is field[2]
        let eciFields = try childrenBER(bytes, of: sdFields[2])
        guard eciFields.count >= 2, eciFields[0].tag == 0x06,
              Array(bytes[eciFields[0].valueStart..<eciFields[0].valueEnd]) == oidData,
              eciFields[1].tag == 0xA0 else {
            throw Failure("描述文件 encapContentInfo 无效。")
        }
        let eContent = try extractOctetContent(bytes, container: eciFields[1])
        guard !eContent.isEmpty else { throw Failure("描述文件内嵌 plist 为空。") }

        var certs = [Data]()
        var signerInfosNode: BERNode?
        for field in sdFields.dropFirst(3) {
            if field.tag == 0xA0 {
                for certNode in try childrenBER(bytes, of: field) where certNode.tag == 0x30 {
                    certs.append(certNode.rawBytes(bytes))
                }
            } else if field.tag == 0x31 {
                signerInfosNode = field
            }
        }
        guard !certs.isEmpty, let siSet = signerInfosNode else {
            throw Failure("描述文件缺少 CMS 签名证书或 SignerInfos，无法核验 Apple 描述文件真实性。")
        }
        let signers = try childrenBER(bytes, of: siSet)
        guard let signer = signers.first, signer.tag == 0x30 else {
            throw Failure("描述文件 SignerInfos 为空，拒绝未签名描述文件。")
        }
        let siFields = try childrenBER(bytes, of: signer)
        guard siFields.count >= 5 else { throw Failure("描述文件 SignerInfo 字段不完整。") }

        // Match signer leaf certificate via IssuerAndSerialNumber (SEQUENCE) or fallback first cert.
        var leafCert: Data?
        if siFields[1].tag == 0x30 {
            let sidParts = try childrenBER(bytes, of: siFields[1])
            if sidParts.count == 2 {
                let issuerDER = sidParts[0].rawBytes(bytes)
                let serialDER = sidParts[1].rawBytes(bytes)
                leafCert = certs.first { certDER in
                    guard let s = try? X509CertificateInspector.parse(certDER) else { return false }
                    return s.rawIssuerDER == issuerDER && s.rawSerialIntegerDER == serialDER
                }
            }
        }
        guard let matchedLeaf = leafCert else {
            throw Failure("描述文件 CMS 证书链中未找到与 SignerInfo 匹配的签名证书。")
        }
        let leafSummary = try X509CertificateInspector.parse(matchedLeaf)

        // digestAlgorithm
        let digParts = try childrenBER(bytes, of: siFields[2])
        guard let digOIDNode = digParts.first, digOIDNode.tag == 0x06 else {
            throw Failure("描述文件 CMS digestAlgorithm 无效。")
        }
        let digOID = Array(bytes[digOIDNode.valueStart..<digOIDNode.valueEnd])
        let contentDigest: Data
        let isSHA1Digest: Bool
        if digOID == oidSHA256 {
            contentDigest = AppleCodeSigningDigest.sha256(eContent)
            isSHA1Digest = false
        } else if digOID == oidSHA1 {
            contentDigest = AppleCodeSigningDigest.sha1(eContent)
            isSHA1Digest = true
        } else {
            throw Failure("描述文件 CMS 使用了不受支持的摘要算法。")
        }

        // Optional signedAttrs [0] IMPLICIT
        var cursorIdx = 3
        let messageToVerify: Data
        if siFields[cursorIdx].tag == 0xA0 {
            let signedAttrsNode = siFields[cursorIdx]
            let attrNodes = try childrenBER(bytes, of: signedAttrsNode)
            var foundDigest: Data?
            for attr in attrNodes {
                let parts = try childrenBER(bytes, of: attr)
                guard parts.count == 2, parts[0].tag == 0x06, parts[1].tag == 0x31 else { continue }
                let oid = Array(bytes[parts[0].valueStart..<parts[0].valueEnd])
                if oid == oidMessageDigest,
                   let firstVal = try childrenBER(bytes, of: parts[1]).first,
                   firstVal.tag == 0x04 {
                    foundDigest = firstVal.valueBytes(bytes)
                }
            }
            guard foundDigest == contentDigest else {
                throw Failure("描述文件 CMS messageDigest 与内嵌 XML Plist 哈希不匹配（描述文件疑似已被篡改）。")
            }
            let innerBytes = Array(bytes[signedAttrsNode.valueStart..<signedAttrsNode.valueEnd])
            messageToVerify = Data(AppleDER.set(innerBytes))
            cursorIdx += 1
        } else {
            messageToVerify = eContent
        }

        guard cursorIdx + 1 < siFields.count else {
            throw Failure("描述文件 CMS 缺少 signatureAlgorithm 或 signature 字段。")
        }
        let sigAlgParts = try childrenBER(bytes, of: siFields[cursorIdx])
        guard let sigAlgOIDNode = sigAlgParts.first, sigAlgOIDNode.tag == 0x06 else {
            throw Failure("描述文件 CMS signatureAlgorithm 无效。")
        }
        let sigAlgOID = Array(bytes[sigAlgOIDNode.valueStart..<sigAlgOIDNode.valueEnd])
        let verifyAlg: CMSVerificationAlgorithm
        if sigAlgOID == oidSHA256WithRSA || (sigAlgOID == oidRSAEncryption && !isSHA1Digest) {
            verifyAlg = .rsaSHA256
        } else if sigAlgOID == oidSHA1WithRSA || (sigAlgOID == oidRSAEncryption && isSHA1Digest) {
            verifyAlg = .rsaSHA1
        } else if sigAlgOID == oidECDSAWithSHA256 {
            verifyAlg = .ecdsaSHA256
        } else {
            throw Failure("描述文件 CMS 使用了不受支持的签名算法 OID。")
        }

        guard siFields[cursorIdx + 1].tag == 0x04 else {
            throw Failure("描述文件 CMS signature 字段不是 OCTET STRING。")
        }
        let sigBytes = siFields[cursorIdx + 1].valueBytes(bytes)

        let valid = try context.verifyCMSSignature(matchedLeaf, messageToVerify, sigBytes, verifyAlg)
        guard valid else {
            throw Failure("描述文件 CMS 密码学验签失败（内容与签名不匹配，已拒绝使用该描述文件）。")
        }

        // Order chain with matchedLeaf first for SecTrust evaluation.
        var orderedChain = [matchedLeaf]
        for c in certs where c != matchedLeaf { orderedChain.append(c) }
        let trust = context.evaluateTrust(orderedChain, now)
        if trust.evaluated && !trust.trusted {
            throw Failure("描述文件签名证书链未通过系统信任评估：\(trust.detail)")
        }

        let lowerCN = leafSummary.commonName.lowercased()
        let signerIsApple = leafSummary.isAppleIssuer || lowerCN.contains("apple") || lowerCN.contains("provisioning profile")
        return AuthenticityResult(
            signerCommonName: leafSummary.commonName,
            signerIsApple: signerIsApple,
            algorithm: verifyAlg,
            chainEvaluated: trust.evaluated,
            chainTrusted: trust.trusted,
            chainDetail: trust.detail
        )
    }

    private static func extractOctetContent(_ bytes: [UInt8], container: BERNode) throws -> Data {
        let inner = try readBER(bytes, at: container.valueStart, limit: container.valueEnd)
        if inner.tag == 0x04 {
            return inner.valueBytes(bytes)
        }
        if inner.tag == 0x24 {
            var out = Data()
            for chunk in try childrenBER(bytes, of: inner) {
                guard chunk.tag == 0x04 else { throw Failure("描述文件构造 OCTET STRING 包含非法子节点。") }
                out.append(chunk.valueBytes(bytes))
            }
            return out
        }
        throw Failure("描述文件 eContent 不是 OCTET STRING。")
    }

    private static func readBER(_ bytes: [UInt8], at offset: Int, limit: Int, depth: Int = 0) throws -> BERNode {
        guard depth <= 24, offset >= 0, offset + 2 <= limit else {
            throw Failure("描述文件 ASN.1 BER 结构截断或过深。")
        }
        let tag = bytes[offset]
        let lenByte = bytes[offset + 1]
        if lenByte == 0x80 {
            // Indefinite length: scan children until EOC (0x00 0x00)
            var cursor = offset + 2
            var safety = 0
            while cursor + 2 <= limit && safety < 4096 {
                safety += 1
                if bytes[cursor] == 0x00 && bytes[cursor + 1] == 0x00 {
                    return BERNode(tag: tag, start: offset, valueStart: offset + 2, valueEnd: cursor, nextOffset: cursor + 2, indefinite: true)
                }
                let child = try readBER(bytes, at: cursor, limit: limit, depth: depth + 1)
                cursor = child.nextOffset
            }
            throw Failure("描述文件 BER 不定长结构缺少结束标记。")
        }
        var cursor = offset + 2
        let len: Int
        if lenByte & 0x80 == 0 {
            len = Int(lenByte)
        } else {
            let count = Int(lenByte & 0x7F)
            guard count >= 1, count <= 4, cursor + count <= limit else {
                throw Failure("描述文件 BER 长度字节无效。")
            }
            var v = 0
            for i in 0..<count { v = (v << 8) | Int(bytes[cursor + i]) }
            cursor += count
            len = v
        }
        guard len >= 0, cursor <= limit - len else {
            throw Failure("描述文件 BER 长度超出边界。")
        }
        return BERNode(tag: tag, start: offset, valueStart: cursor, valueEnd: cursor + len, nextOffset: cursor + len, indefinite: false)
    }

    private static func childrenBER(_ bytes: [UInt8], of node: BERNode) throws -> [BERNode] {
        var out = [BERNode]()
        var cursor = node.valueStart
        while cursor < node.valueEnd {
            guard out.count < 4096 else { throw Failure("描述文件 BER 子节点过多。") }
            let child = try readBER(bytes, at: cursor, limit: node.valueEnd)
            out.append(child)
            cursor = child.nextOffset
        }
        return out
    }
}

// MARK: - Independent Cryptographic Code Signature Verifier

enum AppleCodeSignatureVerifier {
    typealias SignatureVerifyFn = @Sendable (Data, Data, Data, CodeSigningKeyAlgorithm) throws -> Bool
    typealias CMSVerifyFn = @Sendable (Data, Data, Data, CMSVerificationAlgorithm) throws -> Bool
    typealias TrustEvaluateFn = @Sendable ([Data], Date) -> (evaluated: Bool, trusted: Bool, detail: String)

    struct VerifierContext: Sendable {
        let verifySignature: SignatureVerifyFn
        let verifyCMSSignature: CMSVerifyFn
        let evaluateTrust: TrustEvaluateFn

        init(
            verifySignature: @escaping SignatureVerifyFn,
            verifyCMSSignature: CMSVerifyFn? = nil,
            evaluateTrust: @escaping TrustEvaluateFn
        ) {
            self.verifySignature = verifySignature
            self.verifyCMSSignature = verifyCMSSignature ?? { cert, msg, sig, alg in
                switch alg {
                case .rsaSHA256: return try verifySignature(cert, msg, sig, .rsaSHA256)
                case .ecdsaSHA256: return try verifySignature(cert, msg, sig, .ecdsaSHA256)
                case .rsaSHA1: throw Failure("当前验签上下文不支持 RSA-SHA1。")
                }
            }
            self.evaluateTrust = evaluateTrust
        }

        static func from(_ manager: SigningCertificateManager) -> VerifierContext {
            VerifierContext(
                verifySignature: { cert, attrs, sig, alg in
                    try manager.verifySignature(certificateDER: cert, derSignedAttrsSet: attrs, signature: sig, algorithm: alg)
                },
                verifyCMSSignature: { cert, msg, sig, alg in
                    try manager.verifyCMSSignature(certificateDER: cert, message: msg, signature: sig, algorithm: alg)
                },
                evaluateTrust: { certs, date in
                    manager.evaluateCertificateChainTrust(certs, now: date)
                }
            )
        }
    }

    static func verifySignedIPA(
        at ipaURL: URL,
        expectedBundleID: String? = nil,
        expectedTeamID: String? = nil,
        context: VerifierContext,
        now: Date = Date()
    ) -> CodeSignatureVerificationReport {
        var checks = [CodeSignatureVerificationCheck]()
        var bundleID = ""
        var teamID = ""
        var signingIdentity = ""
        var keyAlg = ""
        var cdHashHex = ""
        var verifiedFrameworks = [String]()
        var entitlementKeys = [String]()
        var chainEvaluated = false
        var chainTrusted = false
        var chainDetail = ""

        func fail(_ id: String, _ title: String, _ reason: String) -> CodeSignatureVerificationReport {
            checks.append(CodeSignatureVerificationCheck(id: id, title: title, passed: false, detail: reason))
            return CodeSignatureVerificationReport(
                verified: false,
                bundleID: bundleID,
                teamID: teamID,
                signingIdentity: signingIdentity,
                keyAlgorithm: keyAlg,
                cdHashSHA256: cdHashHex,
                frameworksVerified: verifiedFrameworks,
                entitlementKeys: entitlementKeys,
                chainTrustEvaluated: chainEvaluated,
                chainTrustedBySystem: chainTrusted,
                chainTrustDetail: chainDetail,
                checks: checks,
                error: reason
            )
        }

        do {
            // 1. Read back ZIP32 IPA and verify CRC32 of every entry.
            let entries = try NativeZipReader.readStoredEntries(from: ipaURL)
            checks.append(CodeSignatureVerificationCheck(
                id: "zip_integrity",
                title: "IPA ZIP32 结构与 CRC32 完整性",
                passed: true,
                detail: "成功回读 \(entries.count) 项归档条目并通过全部 CRC32 校验。"
            ))

            // Locate Payload/<App>.app/
            let appRoots = Set(entries.keys.compactMap { path -> String? in
                let parts = path.split(separator: "/")
                guard parts.count >= 3, parts[0] == "Payload", parts[1].hasSuffix(".app") else { return nil }
                return "Payload/\(parts[1])/"
            })
            guard appRoots.count == 1, let appRoot = appRoots.first else {
                return fail("app_root", "Payload/*.app 目录", "IPA 中缺少唯一有效的 Payload/<App>.app 目录。")
            }

            // 2. Info.plist
            guard let infoEntry = entries[appRoot + "Info.plist"],
                  let infoDict = try PropertyListSerialization.propertyList(from: infoEntry.data, format: nil) as? [String: Any],
                  let execName = infoDict["CFBundleExecutable"] as? String,
                  let plistBundleID = infoDict["CFBundleIdentifier"] as? String else {
                return fail("info_plist", "Info.plist 校验", "缺少或无法解析 Info.plist / CFBundleExecutable / CFBundleIdentifier。")
            }
            bundleID = plistBundleID
            if let expectedBundleID, expectedBundleID != plistBundleID {
                return fail("bundle_id", "Bundle ID 匹配", "Info.plist 的 CFBundleIdentifier（\(plistBundleID)）与预期（\(expectedBundleID)）不一致。")
            }

            // 3. embedded.mobileprovision
            guard let profileEntry = entries[appRoot + "embedded.mobileprovision"] else {
                return fail("profile", "嵌入描述文件", "IPA 缺少 Payload/<App>.app/embedded.mobileprovision。")
            }
            let profile = try ProvisioningProfileParser.parse(profileEntry.data, fileName: "embedded.mobileprovision", importedAt: now)
            if let expiryErr = profile.validityIssue(at: now) {
                return fail("profile_validity", "描述文件有效期", expiryErr)
            }
            guard let profTeam = profile.primaryTeamID, !profTeam.isEmpty else {
                return fail("profile_team", "描述文件 Team ID", "描述文件缺少 Team ID。")
            }
            teamID = profTeam
            if let expectedTeamID, expectedTeamID != profTeam {
                return fail("team_match", "Team ID 匹配", "描述文件 Team ID（\(profTeam)）与预期（\(expectedTeamID)）不匹配。")
            }
            guard profile.matchesBundleID(bundleID) else {
                return fail("profile_bundle", "描述文件 Bundle ID 匹配", "Bundle ID（\(bundleID)）不在描述文件 \(profile.applicationIdentifier ?? "") 授权范围内。")
            }
            let profileAuth = try AppleProvisioningProfileCMSVerifier.verify(
                rawProfileData: profileEntry.data,
                context: context,
                now: now
            )
            checks.append(CodeSignatureVerificationCheck(
                id: "profile_cms_authenticity",
                title: "描述文件 CMS 真实性与密码学验签",
                passed: true,
                detail: "CMS 签名验证通过 · 签发者=\(profileAuth.signerCommonName)（\(profileAuth.algorithm.rawValue)）· Apple签发标识=\(profileAuth.signerIsApple)。"
            ))
            checks.append(CodeSignatureVerificationCheck(
                id: "profile",
                title: "嵌入描述文件与绑定关系",
                passed: true,
                detail: "CMS 结构与签名均有效 · \(profile.name)（Team \(teamID) · \(profile.profileKind.displayTitle)）与 \(bundleID) 匹配。"
            ))

            // 4. Verify all nested frameworks & dylibs under Frameworks/
            let fwPrefix = appRoot + "Frameworks/"
            var nestedCDHashes = [String: Data]() // relative path from appRoot -> 20-byte cdhash
            let frameworkFolders = Set(entries.keys.compactMap { path -> String? in
                guard path.hasPrefix(fwPrefix) else { return nil }
                let rel = String(path.dropFirst(fwPrefix.count))
                let first = String(rel.split(separator: "/").first ?? "")
                return first.hasSuffix(".framework") ? first : nil
            }).sorted()

            for fwFolder in frameworkFolders {
                let fwName = String(fwFolder.dropLast(".framework".count))
                let fwRoot = fwPrefix + fwFolder + "/"
                guard let fwBin = entries[fwRoot + fwName],
                      let fwInfo = entries[fwRoot + "Info.plist"] else {
                    return fail("framework_\(fwName)", "嵌套框架完整性", "框架 \(fwFolder) 缺少二进制或 Info.plist。")
                }
                let fwInfoDict = try PropertyListSerialization.propertyList(from: fwInfo.data, format: nil) as? [String: Any]
                let fwIdent = (fwInfoDict?["CFBundleIdentifier"] as? String) ?? fwName
                let fwCodeRes = entries[fwRoot + "_CodeSignature/CodeResources"]?.data
                let fwCheck = try verifyMachOBinary(
                    fwBin.data,
                    expectedIdentifier: fwIdent,
                    expectedTeamID: teamID,
                    infoPlistData: fwInfo.data,
                    codeResourcesData: fwCodeRes,
                    expectMainExecutable: false,
                    profile: profile,
                    context: context
                )
                guard fwCheck.entitlementsXML == nil && fwCheck.entitlementsDER == nil else {
                    return fail("framework_ent_\(fwName)", "框架受限权限", "嵌套框架 \(fwFolder) 不应携带应用 Entitlements。")
                }
                nestedCDHashes["Frameworks/" + fwFolder] = Data(fwCheck.cdHashSHA256.prefix(20))
                verifiedFrameworks.append(fwFolder)
            }

            let standaloneDylibs = entries.keys.compactMap { path -> String? in
                guard path.hasPrefix(fwPrefix) else { return nil }
                let rel = String(path.dropFirst(fwPrefix.count))
                guard !rel.contains("/"), rel.hasSuffix(".dylib") else { return nil }
                return rel
            }.sorted()

            for dylib in standaloneDylibs {
                guard let dylibEntry = entries[fwPrefix + dylib] else { continue }
                let dylibCheck = try verifyMachOBinary(
                    dylibEntry.data,
                    expectedIdentifier: dylib,
                    expectedTeamID: teamID,
                    infoPlistData: nil,
                    codeResourcesData: nil,
                    expectMainExecutable: false,
                    profile: profile,
                    context: context
                )
                guard dylibCheck.entitlementsXML == nil && dylibCheck.entitlementsDER == nil else {
                    return fail("dylib_ent_\(dylib)", "动态库受限权限", "动态库 \(dylib) 不应携带应用 Entitlements。")
                }
                nestedCDHashes["Frameworks/" + dylib] = Data(dylibCheck.cdHashSHA256.prefix(20))
                verifiedFrameworks.append(dylib)
            }

            if !verifiedFrameworks.isEmpty {
                checks.append(CodeSignatureVerificationCheck(
                    id: "nested_frameworks",
                    title: "嵌套框架与动态库签名",
                    passed: true,
                    detail: "已独立验签 \(verifiedFrameworks.count) 个嵌套组件：\(verifiedFrameworks.joined(separator: "、"))。"
                ))
            }

            // 5. Verify _CodeSignature/CodeResources seals every resource file & nested component.
            guard let codeResEntry = entries[appRoot + "_CodeSignature/CodeResources"],
                  let codeResDict = try PropertyListSerialization.propertyList(from: codeResEntry.data, format: nil) as? [String: Any],
                  let files2 = codeResDict["files2"] as? [String: Any] else {
                return fail("code_resources", "CodeResources 校验", "缺少或无法解析 _CodeSignature/CodeResources。")
            }
            let files1 = codeResDict["files"] as? [String: Data] ?? [:]

            var verifiedResources = 0
            for (fullPath, entry) in entries {
                guard fullPath.hasPrefix(appRoot) else { continue }
                let rel = String(fullPath.dropFirst(appRoot.count))
                if rel == execName || rel == "Info.plist" || rel.hasPrefix("_CodeSignature/") || rel.hasPrefix("Frameworks/") {
                    continue
                }
                guard let f2 = files2[rel] as? [String: Any],
                      let expectedSHA1 = f2["hash"] as? Data,
                      let expectedSHA256 = f2["hash2"] as? Data else {
                    return fail("unsealed_resource", "资源密封完整性", "发现未受 CodeResources 密封的文件：\(rel)。")
                }
                let actualSHA1 = AppleCodeSigningDigest.sha1(entry.data)
                let actualSHA256 = AppleCodeSigningDigest.sha256(entry.data)
                guard actualSHA1 == expectedSHA1, actualSHA256 == expectedSHA256 else {
                    return fail("tampered_resource", "资源哈希完整性", "文件 \(rel) 内容与 CodeResources 哈希不匹配（疑似被篡改）。")
                }
                if let f1 = files1[rel], f1 != actualSHA1 {
                    return fail("tampered_resource_v1", "CodeResources v1 哈希", "文件 \(rel) 与 CodeResources files SHA-1 不一致。")
                }
                verifiedResources += 1
            }

            // Ensure no missing sealed resource or missing nested framework seal.
            for (sealedKey, rawMeta) in files2 {
                if let expectedNestedCD = nestedCDHashes[sealedKey] {
                    guard let meta = rawMeta as? [String: Any],
                          let recorded = meta["cdhash"] as? Data,
                          recorded == expectedNestedCD else {
                        return fail("nested_cdhash", "嵌套代码 CDHash 密封", "CodeResources 中 \(sealedKey) 的 cdhash 与实际签名不一致。")
                    }
                } else {
                    guard entries[appRoot + sealedKey] != nil else {
                        return fail("missing_sealed_file", "密封文件缺失", "CodeResources 声明的文件在包中缺失：\(sealedKey)。")
                    }
                }
            }
            for nestedPath in nestedCDHashes.keys {
                guard files2[nestedPath] != nil else {
                    return fail("unsealed_nested", "嵌套组件未密封", "嵌套组件 \(nestedPath) 未记录在 CodeResources files2 中。")
                }
            }
            checks.append(CodeSignatureVerificationCheck(
                id: "code_resources",
                title: "CodeResources 资源与嵌套代码密封",
                passed: true,
                detail: "已核验 \(verifiedResources) 项资源（含 embedded.mobileprovision）及 \(nestedCDHashes.count) 项嵌套代码 CDHash，无遗漏或篡改。"
            ))

            // 6. Independently verify main executable Mach-O LC_CODE_SIGNATURE, page hashes,
            //    special slots (-1/-2/-3/-5/-7), XML & DER entitlements, and CMS cryptographic signature!
            guard let mainEntry = entries[appRoot + execName] else {
                return fail("main_exec", "主可执行文件", "缺少主可执行文件 \(execName)。")
            }
            guard (mainEntry.unixMode & 0o111) != 0 else {
                return fail("exec_perm", "可执行权限", "主可执行文件 \(execName) 缺少 0755 可执行权限。")
            }
            let mainResult = try verifyMachOBinary(
                mainEntry.data,
                expectedIdentifier: bundleID,
                expectedTeamID: teamID,
                infoPlistData: infoEntry.data,
                codeResourcesData: codeResEntry.data,
                expectMainExecutable: true,
                profile: profile,
                context: context
            )
            cdHashHex = mainResult.cdHashSHA256.map { String(format: "%02x", $0) }.joined()
            signingIdentity = mainResult.leafSummary.commonName
            keyAlg = mainResult.algorithm.rawValue

            // 7. Verify XML & DER entitlements match each other and remain strictly within profile grants.
            guard let xmlEnt = mainResult.entitlementsXML, let derEnt = mainResult.entitlementsDER else {
                return fail("entitlements_missing", "XML 与 DER Entitlements", "主可执行文件缺少 XML (Slot 5) 或 DER (Slot 7) Entitlements。")
            }
            guard AppleEntitlementsCodec.areEqual(xmlEnt, derEnt) else {
                return fail("entitlements_mismatch", "XML 与 DER Entitlements 一致性", "XML Entitlements 与 DER Entitlements 语义不一致。")
            }
            guard xmlEnt["application-identifier"] as? String == "\(teamID).\(bundleID)",
                  xmlEnt["com.apple.developer.team-identifier"] as? String == teamID else {
                return fail("entitlements_app_id", "授权 App ID / Team ID", "Entitlements 中的 application-identifier 或 team-identifier 不匹配。")
            }
            let profileGranted = try ProvisioningProfileParser.extractEntitlementsDictionary(from: profileEntry.data)
            for key in xmlEnt.keys {
                if AppleEntitlementsCodec.isForbiddenKey(key) {
                    return fail("forbidden_entitlement", "受限权限校验", "检测到禁止签发的私有/提权 Entitlement：\(key)。")
                }
                guard profileGranted[key] != nil else {
                    return fail("ungranted_entitlement", "描述文件授权子集校验", "Entitlement「\(key)」超出描述文件授权范围。")
                }
                if key == "get-task-allow",
                   let actual = xmlEnt[key] as? Bool,
                   let allowed = profileGranted[key] as? Bool,
                   actual && !allowed {
                    return fail("get_task_allow_escalation", "调试授权越权", "描述文件未授予 get-task-allow=true，拒绝提权。")
                }
            }
            entitlementKeys = xmlEnt.keys.sorted()
            checks.append(CodeSignatureVerificationCheck(
                id: "entitlements",
                title: "受限权限（XML + DER 0xFADE7172）",
                passed: true,
                detail: "XML 与 DER 授权完全一致（\(entitlementKeys.count) 项），且严格为描述文件授权子集。"
            ))

            checks.append(CodeSignatureVerificationCheck(
                id: "macho_and_cms",
                title: "Mach-O 页哈希与 CMS 密码学验签",
                passed: true,
                detail: "全部 \(mainResult.codePagesVerified) 个 4KiB 代码页、特殊槽位及 RFC 5652 CMS（\(keyAlg)）密码学签名验证通过 · CDHash=\(cdHashHex.prefix(16))…"
            ))

            // 8. Evaluate platform certificate chain trust (SecTrust on iOS/macOS; honest disclosure on non-Apple test hosts)
            let trust = context.evaluateTrust(mainResult.certificatesDER, now)
            chainEvaluated = trust.evaluated
            chainTrusted = trust.trusted
            chainDetail = trust.detail
            if trust.evaluated && !trust.trusted {
                return fail("cert_chain_trust", "证书链信任评估", trust.detail)
            }
            checks.append(CodeSignatureVerificationCheck(
                id: "cert_chain_trust",
                title: "证书链信任评估",
                passed: true,
                detail: trust.detail
            ))

            return CodeSignatureVerificationReport(
                verified: true,
                bundleID: bundleID,
                teamID: teamID,
                signingIdentity: signingIdentity,
                keyAlgorithm: keyAlg,
                cdHashSHA256: cdHashHex,
                frameworksVerified: verifiedFrameworks,
                entitlementKeys: entitlementKeys,
                chainTrustEvaluated: chainEvaluated,
                chainTrustedBySystem: chainTrusted,
                chainTrustDetail: chainDetail,
                checks: checks,
                error: nil
            )
        } catch {
            return fail("verification_error", "独立代码签名验签", error.localizedDescription)
        }
    }

    struct StandaloneDylibVerification: Equatable, Sendable {
        let verified: Bool
        let identifier: String
        let teamID: String
        let cdHashSHA256: String
        let keyAlgorithm: String
        let codePagesVerified: Int
        let error: String?
    }

    /// Independently verifies a single signed arm64 `MH_DYLIB` / `MH_BUNDLE` binary
    /// (page hashes, Team ID, CodeRequirements, no ad-hoc flag, no app entitlements,
    /// RFC 5652 CMS cryptographic signature, and platform SecTrust evaluation).
    static func verifyStandaloneDylib(
        _ machOData: Data,
        expectedIdentifier: String,
        expectedTeamID: String,
        context: VerifierContext,
        now: Date = Date()
    ) -> StandaloneDylibVerification {
        do {
            let verified = try verifyMachOBinary(
                machOData,
                expectedIdentifier: expectedIdentifier,
                expectedTeamID: expectedTeamID,
                infoPlistData: nil,
                codeResourcesData: nil,
                expectMainExecutable: false,
                profile: nil,
                context: context
            )
            guard verified.entitlementsXML == nil && verified.entitlementsDER == nil else {
                return StandaloneDylibVerification(
                    verified: false,
                    identifier: expectedIdentifier,
                    teamID: expectedTeamID,
                    cdHashSHA256: "",
                    keyAlgorithm: verified.algorithm.rawValue,
                    codePagesVerified: verified.codePagesVerified,
                    error: "动态库不应包含应用 Entitlements。"
                )
            }
            let trust = context.evaluateTrust(verified.certificatesDER, now)
            if trust.evaluated && !trust.trusted {
                return StandaloneDylibVerification(
                    verified: false,
                    identifier: expectedIdentifier,
                    teamID: expectedTeamID,
                    cdHashSHA256: "",
                    keyAlgorithm: verified.algorithm.rawValue,
                    codePagesVerified: verified.codePagesVerified,
                    error: trust.detail
                )
            }
            let cdHex = verified.cdHashSHA256.map { String(format: "%02x", $0) }.joined()
            return StandaloneDylibVerification(
                verified: true,
                identifier: expectedIdentifier,
                teamID: expectedTeamID,
                cdHashSHA256: cdHex,
                keyAlgorithm: verified.algorithm.rawValue,
                codePagesVerified: verified.codePagesVerified,
                error: nil
            )
        } catch {
            return StandaloneDylibVerification(
                verified: false,
                identifier: expectedIdentifier,
                teamID: expectedTeamID,
                cdHashSHA256: "",
                keyAlgorithm: "",
                codePagesVerified: 0,
                error: error.localizedDescription
            )
        }
    }

    private struct VerifiedMachO {
        let cdHashSHA256: Data
        let codePagesVerified: Int
        let leafSummary: X509CertificateSummary
        let certificatesDER: [Data]
        let algorithm: CodeSigningKeyAlgorithm
        let entitlementsXML: [String: Any]?
        let entitlementsDER: [String: Any]?
    }

    private static func verifyMachOBinary(
        _ data: Data,
        expectedIdentifier: String,
        expectedTeamID: String,
        infoPlistData: Data?,
        codeResourcesData: Data?,
        expectMainExecutable: Bool,
        profile: ProvisioningProfileMetadata?,
        context: VerifierContext
    ) throws -> VerifiedMachO {
        let layout = try AppleMachOCodeSigner.inspectLayout(data)
        if expectMainExecutable {
            guard layout.fileType == 2 else { throw Failure("主二进制不是 MH_EXECUTE") }
        } else {
            guard layout.fileType == 6 || layout.fileType == 8 else { throw Failure("嵌套二进制不是 MH_DYLIB") }
        }
        guard let sigOff = layout.existingCodeSigDataOff,
              let sigSize = layout.existingCodeSigDataSize,
              sigOff > 0, sigSize >= 32, sigOff + sigSize <= data.count else {
            throw Failure("Mach-O 缺少有效的 LC_CODE_SIGNATURE。")
        }
        guard UInt64(sigOff + sigSize) == layout.linkeditFileOff + layout.linkeditFileSize else {
            throw Failure("LC_CODE_SIGNATURE 范围与 __LINKEDIT 不一致。")
        }

        let sb = Data(data[sigOff..<(sigOff + sigSize)])
        guard sb.readBE32(at: 0) == AppleCSMagic.embeddedSignature else {
            throw Failure("SuperBlob 魔数无效（非 0xFADE0CC0）。")
        }
        let sbLen = Int(sb.readBE32(at: 4))
        let sbCount = Int(sb.readBE32(at: 8))
        guard sbLen <= sigSize, sbCount >= 2, sbCount <= 16, 12 + sbCount * 8 <= sbLen else {
            throw Failure("SuperBlob 头部长度或槽位数量无效。")
        }

        var slots = [UInt32: Data]()
        for i in 0..<sbCount {
            let slotType = sb.readBE32(at: 12 + i * 8)
            let slotOff = Int(sb.readBE32(at: 16 + i * 8))
            guard slotOff >= 12 + sbCount * 8, slotOff + 8 <= sbLen else {
                throw Failure("SuperBlob 槽位偏移越界。")
            }
            let blobLen = Int(sb.readBE32(at: slotOff + 4))
            guard blobLen >= 8, slotOff + blobLen <= sbLen else {
                throw Failure("SuperBlob 槽位数据长度越界。")
            }
            slots[slotType] = Data(sb[slotOff..<(slotOff + blobLen)])
        }

        guard let cd = slots[AppleCSMagic.slotCodeDirectory],
              cd.count >= 88,
              cd.readBE32(at: 0) == AppleCSMagic.codeDirectory else {
            throw Failure("缺少有效的 CodeDirectory 槽位。")
        }

        let version = cd.readBE32(at: 8)
        let flags = cd.readBE32(at: 12)
        guard version >= AppleCSMagic.codeDirectoryVersion else {
            throw Failure("CodeDirectory 版本过旧（需 >= 0x20400）。")
        }
        guard (flags & AppleCSMagic.flagAdHoc) == 0 else {
            throw Failure("检测到 ad-hoc 伪签名标记（CS_ADHOC），拒绝作为正式开发签名。")
        }

        let hashOffset = Int(cd.readBE32(at: 16))
        let identOffset = Int(cd.readBE32(at: 20))
        let nSpecialSlots = Int(cd.readBE32(at: 24))
        let nCodeSlots = Int(cd.readBE32(at: 28))
        let codeLimit = Int(cd.readBE32(at: 32))
        let hashSize = Int(cd[36])
        let hashType = cd[37]
        let pageShift = cd[39]
        let teamOffset = Int(cd.readBE32(at: 48))
        let execSegBase = cd.readBE64(at: 64)
        let execSegLimit = cd.readBE64(at: 72)
        let execSegFlags = cd.readBE64(at: 80)

        guard hashSize == 32, hashType == AppleCSMagic.hashTypeSHA256, pageShift == AppleCSMagic.pageSizeShift else {
            throw Failure("CodeDirectory 哈希算法或页大小不符合 iOS SHA-256 4KiB 标准。")
        }
        guard codeLimit == sigOff else {
            throw Failure("CodeDirectory codeLimit 与 LC_CODE_SIGNATURE 偏移不一致。")
        }
        guard execSegBase == layout.textFileOff, execSegLimit == layout.textFileSize else {
            throw Failure("CodeDirectory execSegBase/execSegLimit 与 __TEXT 段不一致。")
        }
        if expectMainExecutable {
            guard (execSegFlags & AppleCSMagic.execSegMainBinary) != 0 else {
                throw Failure("主可执行文件缺少 CS_EXECSEG_MAIN_BINARY 标志。")
            }
        } else {
            guard execSegFlags == 0 else {
                throw Failure("动态库不应设置 CS_EXECSEG_MAIN_BINARY 标志。")
            }
        }

        func readCString(at off: Int) throws -> String {
            guard off >= 88, off < cd.count else { throw Failure("CodeDirectory 字符串偏移越界") }
            let slice = cd[off...].prefix { $0 != 0 }
            guard let text = String(bytes: slice, encoding: .utf8), !text.isEmpty else {
                throw Failure("CodeDirectory 字符串无效")
            }
            return text
        }
        let ident = try readCString(at: identOffset)
        let team = try readCString(at: teamOffset)
        guard ident == expectedIdentifier else {
            throw Failure("CodeDirectory 标识（\(ident)）与预期（\(expectedIdentifier)）不一致。")
        }
        guard team == expectedTeamID else {
            throw Failure("CodeDirectory Team ID（\(team)）与预期（\(expectedTeamID)）不一致。")
        }

        // Verify special slots (-1 Info.plist, -2 Requirements, -3 CodeResources, -5 XML Ent, -7 DER Ent)
        guard hashOffset >= nSpecialSlots * 32, hashOffset + nCodeSlots * 32 <= cd.count else {
            throw Failure("CodeDirectory 哈希槽位越界。")
        }
        func specialSlotHash(_ slot: Int) -> Data? {
            guard slot >= 1, slot <= nSpecialSlots else { return nil }
            let start = hashOffset - slot * 32
            return Data(cd[start..<(start + 32)])
        }

        if let infoPlistData {
            guard specialSlotHash(1) == AppleCodeSigningDigest.sha256(infoPlistData) else {
                throw Failure("Info.plist 哈希与 CodeDirectory 特殊槽位 -1 不一致。")
            }
        }
        guard let reqBlob = slots[AppleCSMagic.slotRequirements],
              specialSlotHash(2) == AppleCodeSigningDigest.sha256(reqBlob) else {
            throw Failure("CodeRequirements 哈希与 CodeDirectory 特殊槽位 -2 不一致。")
        }
        if let codeResourcesData {
            guard specialSlotHash(3) == AppleCodeSigningDigest.sha256(codeResourcesData) else {
                throw Failure("CodeResources 哈希与 CodeDirectory 特殊槽位 -3 不一致。")
            }
        }

        var parsedXML: [String: Any]?
        if let entBlob = slots[AppleCSMagic.slotEntitlements] {
            guard entBlob.readBE32(at: 0) == AppleCSMagic.entitlements,
                  specialSlotHash(5) == AppleCodeSigningDigest.sha256(entBlob) else {
                throw Failure("XML Entitlements 槽位 -5 校验失败。")
            }
            let payload = Data(entBlob[8...])
            guard let dict = try PropertyListSerialization.propertyList(from: payload, format: nil) as? [String: Any] else {
                throw Failure("XML Entitlements 无法解析为字典。")
            }
            parsedXML = dict
        }

        var parsedDER: [String: Any]?
        if let derBlob = slots[AppleCSMagic.slotEntitlementsDER] {
            guard derBlob.readBE32(at: 0) == AppleCSMagic.entitlementsDER,
                  specialSlotHash(7) == AppleCodeSigningDigest.sha256(derBlob) else {
                throw Failure("DER Entitlements 槽位 -7 校验失败。")
            }
            parsedDER = try AppleEntitlementsCodec.decodeDER(Data(derBlob[8...]))
        }

        // Verify EVERY 4096-byte code page hash!
        let expectedPages = (codeLimit + AppleCSMagic.pageSize - 1) / AppleCSMagic.pageSize
        guard nCodeSlots == expectedPages else {
            throw Failure("CodeDirectory 页数（\(nCodeSlots)）与二进制大小（\(expectedPages) 页）不匹配。")
        }
        for page in 0..<nCodeSlots {
            let pStart = page * AppleCSMagic.pageSize
            let pEnd = min(pStart + AppleCSMagic.pageSize, codeLimit)
            let expectedHash = Data(cd[(hashOffset + page * 32)..<(hashOffset + (page + 1) * 32)])
            let actualHash = AppleCodeSigningDigest.sha256(Data(data[pStart..<pEnd]))
            guard actualHash == expectedHash else {
                throw Failure("Mach-O 第 \(page) 页代码哈希校验失败（二进制内容已被篡改）。")
            }
        }

        // Verify CMS SignedData (Slot 0x10000)
        guard let cmsWrapper = slots[AppleCSMagic.slotSignature],
              cmsWrapper.count > 16,
              cmsWrapper.readBE32(at: 0) == AppleCSMagic.blobWrapper else {
            throw Failure("缺少 CMS SignedData 槽位（0x10000）。")
        }
        let cmsData = Data(cmsWrapper[8...])
        let parsedCMS = try AppleCodeSignatureCMS.parseDetachedSignedData(cmsData)
        let cdHash = AppleCodeSigningDigest.sha256(cd)
        guard parsedCMS.messageDigest == cdHash else {
            throw Failure("CMS messageDigest 与实际 CodeDirectory SHA-256 不一致。")
        }
        guard parsedCMS.cdHashesPlistEntries.contains(Data(cdHash.prefix(20))) else {
            throw Failure("CMS appleCDHashes (1.2.840.113635.100.9.1) 未包含当前 CDHash。")
        }
        guard parsedCMS.cdHashes2SHA256 == cdHash else {
            throw Failure("CMS appleCDHashes2 (1.2.840.113635.100.9.2) 与当前 SHA-256 CDHash 不一致。")
        }

        let leafSummary = try X509CertificateInspector.parse(parsedCMS.leafCertificateDER)
        if let profile {
            guard profile.developerCertificateFingerprints.contains(where: {
                $0.caseInsensitiveCompare(leafSummary.sha256Fingerprint) == .orderedSame
            }) else {
                throw Failure("CMS 签名证书（\(leafSummary.commonName)）不在嵌入描述文件的 DeveloperCertificates 列表中。")
            }
        } else {
            let leafTeam = LiveProcessProbe.normalizeTeamID(leafSummary.organizationalUnit)
            let expectedNorm = LiveProcessProbe.normalizeTeamID(expectedTeamID)
            guard let leafTeam, let expectedNorm, leafTeam == expectedNorm else {
                throw Failure("CMS 签名证书 Team ID（\(leafSummary.organizationalUnit ?? "缺失")）与预期 Team ID（\(expectedTeamID)）不一致。")
            }
        }

        // Independent cryptographic RSA/ECDSA signature verification over DER SET(signedAttrs)!
        let sigValid = try context.verifySignature(
            parsedCMS.leafCertificateDER,
            parsedCMS.derSignedAttrsSet,
            parsedCMS.signatureBytes,
            parsedCMS.algorithm
        )
        guard sigValid else {
            throw Failure("CMS 密码学签名验证失败（公钥无法验签该 CodeDirectory 签名）。")
        }

        return VerifiedMachO(
            cdHashSHA256: cdHash,
            codePagesVerified: nCodeSlots,
            leafSummary: leafSummary,
            certificatesDER: parsedCMS.certificatesDER,
            algorithm: parsedCMS.algorithm,
            entitlementsXML: parsedXML,
            entitlementsDER: parsedDER
        )
    }

    /// Independently verifies an unpacked, dylib-patched, recursively re-signed Guest `.app`
    /// bundle on disk (main dylib page hashes, CMS signature, Team ID, CodeResources sealing,
    /// and every nested `.framework` / `.dylib`). Does not require a `.mobileprovision`.
    static func verifyResignedGuestBundle(
        at appBundleURL: URL,
        expectedTeamID: String? = nil,
        context: VerifierContext,
        now: Date = Date()
    ) -> CodeSignatureVerificationReport {
        var checks = [CodeSignatureVerificationCheck]()
        var bundleID = ""
        var teamID = ""
        var signingIdentity = ""
        var keyAlg = ""
        var cdHashHex = ""
        var verifiedFrameworks = [String]()
        var chainEvaluated = false
        var chainTrusted = false
        var chainDetail = ""

        func fail(_ id: String, _ title: String, _ reason: String) -> CodeSignatureVerificationReport {
            checks.append(CodeSignatureVerificationCheck(id: id, title: title, passed: false, detail: reason))
            return CodeSignatureVerificationReport(
                verified: false,
                bundleID: bundleID,
                teamID: teamID,
                signingIdentity: signingIdentity,
                keyAlgorithm: keyAlg,
                cdHashSHA256: cdHashHex,
                frameworksVerified: verifiedFrameworks,
                entitlementKeys: [],
                chainTrustEvaluated: chainEvaluated,
                chainTrustedBySystem: chainTrusted,
                chainTrustDetail: chainDetail,
                checks: checks,
                error: reason
            )
        }

        do {
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: appBundleURL.path, isDirectory: &isDir), isDir.boolValue else {
                return fail("bundle_dir", "Guest .app 目录", "找不到 Guest 应用目录：\(appBundleURL.lastPathComponent)。")
            }

            let infoURL = appBundleURL.appendingPathComponent("Info.plist")
            guard fm.fileExists(atPath: infoURL.path),
                  let infoData = try? Data(contentsOf: infoURL),
                  let infoDict = try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any],
                  let execName = infoDict["CFBundleExecutable"] as? String,
                  !execName.isEmpty, !execName.contains("/"), !execName.contains("\\"), !execName.contains(".."),
                  let plistBundleID = infoDict["CFBundleIdentifier"] as? String, !plistBundleID.isEmpty else {
                return fail("info_plist", "Guest Info.plist", "Guest 包缺少有效的 Info.plist / CFBundleExecutable / CFBundleIdentifier。")
            }
            bundleID = plistBundleID

            let mainExecURL = appBundleURL.appendingPathComponent(execName)
            guard fm.fileExists(atPath: mainExecURL.path) else {
                return fail("main_exec", "Guest 主二进制", "找不到 Guest 主二进制：\(execName)。")
            }
            #if !os(Windows)
            if let perms = (try? fm.attributesOfItem(atPath: mainExecURL.path)[.posixPermissions] as? NSNumber)?.uint16Value,
               (perms & 0o111) == 0 {
                return fail("exec_perm", "主二进制可执行权限", "Guest 主二进制 \(execName) 缺少 0755 可执行权限。")
            }
            #endif
            let mainData = try Data(contentsOf: mainExecURL)

            // Verify Guest Mach-O dylib patch invariants before full cryptographic verification.
            try verifyGuestDylibHeaderInvariants(mainData)
            checks.append(CodeSignatureVerificationCheck(
                id: "guest_dylib_patch",
                title: "Guest 主程序 Dylib 化补丁检查",
                passed: true,
                detail: "已确认主程序为 MH_DYLIB、清除 MH_PIE、置位 MH_NO_REEXPORTED_DYLIBS、含 LC_ID_DYLIB 且 __PAGEZERO 已收缩。"
            ))

            // Determine Team ID from expectedTeamID or main CodeDirectory.
            let resolvedTeamID: String
            if let expected = LiveProcessProbe.normalizeTeamID(expectedTeamID) {
                resolvedTeamID = expected
            } else {
                resolvedTeamID = try extractCodeDirectoryTeamID(from: mainData)
            }
            teamID = resolvedTeamID

            // Verify _CodeSignature/CodeResources exists.
            let codeResURL = appBundleURL.appendingPathComponent("_CodeSignature/CodeResources")
            guard fm.fileExists(atPath: codeResURL.path),
                  let codeResData = try? Data(contentsOf: codeResURL) else {
                return fail("code_resources", "Guest CodeResources", "缺少 _CodeSignature/CodeResources。")
            }

            // Recursively verify nested .framework and .dylib items under Frameworks/ and PlugIns/.
            let nestedCDHashes = try verifyNestedGuestComponents(
                in: appBundleURL,
                expectedTeamID: resolvedTeamID,
                context: context,
                verifiedList: &verifiedFrameworks
            )
            if !verifiedFrameworks.isEmpty {
                checks.append(CodeSignatureVerificationCheck(
                    id: "nested_frameworks",
                    title: "嵌套框架与动态库递归验签",
                    passed: true,
                    detail: "已独立验签 \(verifiedFrameworks.count) 项嵌套二进制：\(verifiedFrameworks.joined(separator: "、"))。"
                ))
            }

            // Verify root CodeResources seals every regular resource file and nested code CDHash.
            let verifiedResources = try verifyCodeResourcesDirectory(
                at: appBundleURL,
                codeResourcesData: codeResData,
                mainExecutableName: execName,
                nestedCDHashes: nestedCDHashes,
                skipTopLevelContainers: ["Frameworks", "PlugIns", "Watch"]
            )
            checks.append(CodeSignatureVerificationCheck(
                id: "code_resources",
                title: "Guest CodeResources 资源与嵌套代码密封",
                passed: true,
                detail: "已核验 \(verifiedResources) 项资源及 \(nestedCDHashes.count) 项嵌套代码 CDHash，无遗漏或篡改。"
            ))

            // Verify main Guest dylib Mach-O code pages, special slots (-1/-2/-3), and CMS signature.
            let mainResult = try verifyMachOBinary(
                mainData,
                expectedIdentifier: bundleID,
                expectedTeamID: resolvedTeamID,
                infoPlistData: infoData,
                codeResourcesData: codeResData,
                expectMainExecutable: false,
                profile: nil,
                context: context
            )
            guard mainResult.entitlementsXML == nil && mainResult.entitlementsDER == nil else {
                return fail("guest_entitlements", "Guest Dylib 权限边界", "Guest 主程序已转为 MH_DYLIB，不应携带应用 Entitlements。")
            }
            cdHashHex = mainResult.cdHashSHA256.map { String(format: "%02x", $0) }.joined()
            signingIdentity = mainResult.leafSummary.commonName
            keyAlg = mainResult.algorithm.rawValue
            checks.append(CodeSignatureVerificationCheck(
                id: "macho_and_cms",
                title: "Guest 主 Dylib 页哈希与 CMS 密码学验签",
                passed: true,
                detail: "全部 \(mainResult.codePagesVerified) 个 4KiB 代码页、特殊槽位及 RFC 5652 CMS（\(keyAlg)）密码学签名验证通过 · CDHash=\(cdHashHex.prefix(16))…"
            ))

            // Certificate chain trust evaluation.
            let trust = context.evaluateTrust(mainResult.certificatesDER, now)
            chainEvaluated = trust.evaluated
            chainTrusted = trust.trusted
            chainDetail = trust.detail
            if trust.evaluated && !trust.trusted {
                return fail("cert_chain_trust", "证书链信任评估", trust.detail)
            }
            checks.append(CodeSignatureVerificationCheck(
                id: "cert_chain_trust",
                title: "证书链信任评估",
                passed: true,
                detail: trust.detail
            ))

            return CodeSignatureVerificationReport(
                verified: true,
                bundleID: bundleID,
                teamID: teamID,
                signingIdentity: signingIdentity,
                keyAlgorithm: keyAlg,
                cdHashSHA256: cdHashHex,
                frameworksVerified: verifiedFrameworks,
                entitlementKeys: [],
                chainTrustEvaluated: chainEvaluated,
                chainTrustedBySystem: chainTrusted,
                chainTrustDetail: chainDetail,
                checks: checks,
                error: nil
            )
        } catch {
            return fail("guest_verification_error", "Guest 独立代码签名验签", error.localizedDescription)
        }
    }

    private static func verifyGuestDylibHeaderInvariants(_ data: Data) throws {
        let layout = try AppleMachOCodeSigner.inspectLayout(data)
        guard layout.fileType == GuestMachOPatcher.mhDylib else {
            throw Failure("Guest 主程序尚未转为 MH_DYLIB（filetype=\(layout.fileType)）。")
        }
        let flags = data.readLE32(at: 24)
        guard (flags & GuestMachOPatcher.mhFlagPIE) == 0 else {
            throw Failure("Guest 主程序仍残留 MH_PIE 标志。")
        }
        guard (flags & GuestMachOPatcher.mhFlagNoReexportedDylibs) != 0 else {
            throw Failure("Guest 主程序缺少 MH_NO_REEXPORTED_DYLIBS 标志。")
        }
        var offset = 32
        let cmdsEnd = 32 + Int(layout.sizeofcmds)
        var hasIdDylib = false
        for _ in 0..<layout.ncmds {
            let cmd = data.readLE32(at: offset)
            let cmdsize = Int(data.readLE32(at: offset + 4))
            if cmd == GuestMachOPatcher.lcIdDylib {
                hasIdDylib = true
            } else if cmd == GuestMachOPatcher.lcSegment64 && cmdsize >= 72 {
                let segNameBytes = data[(offset + 8)..<(offset + 24)].prefix { $0 != 0 }
                if String(bytes: segNameBytes, encoding: .utf8) == "__PAGEZERO" {
                    let vmaddr = data.readLE64(at: offset + 24)
                    let vmsize = data.readLE64(at: offset + 32)
                    guard vmaddr == GuestMachOPatcher.shrunkPagezeroVMAddr,
                          vmsize == GuestMachOPatcher.shrunkPagezeroVMSize else {
                        throw Failure("Guest 主程序 __PAGEZERO 未收缩至安全范围（0xFFFFC000 / 0x4000）。")
                    }
                }
            }
            offset += cmdsize
        }
        guard offset == cmdsEnd, hasIdDylib else {
            throw Failure("Guest 主程序缺少 LC_ID_DYLIB 加载命令。")
        }
    }

    private static func extractCodeDirectoryTeamID(from data: Data) throws -> String {
        let layout = try AppleMachOCodeSigner.inspectLayout(data)
        guard let sigOff = layout.existingCodeSigDataOff,
              let sigSize = layout.existingCodeSigDataSize,
              sigOff > 0, sigSize >= 32, sigOff + sigSize <= data.count else {
            throw Failure("Guest 二进制缺少 LC_CODE_SIGNATURE。")
        }
        let sb = Data(data[sigOff..<(sigOff + sigSize)])
        guard sb.readBE32(at: 0) == AppleCSMagic.embeddedSignature else {
            throw Failure("Guest SuperBlob 魔数无效。")
        }
        let sbLen = Int(sb.readBE32(at: 4))
        let sbCount = Int(sb.readBE32(at: 8))
        guard sbLen <= sigSize, sbCount >= 1, sbCount <= 16, 12 + sbCount * 8 <= sbLen else {
            throw Failure("Guest SuperBlob 结构无效。")
        }
        for i in 0..<sbCount {
            if sb.readBE32(at: 12 + i * 8) == AppleCSMagic.slotCodeDirectory {
                let off = Int(sb.readBE32(at: 16 + i * 8))
                guard off + 88 <= sbLen else { break }
                let cdLen = Int(sb.readBE32(at: off + 4))
                guard cdLen >= 88, off + cdLen <= sbLen else { break }
                let cd = Data(sb[off..<(off + cdLen)])
                let teamOff = Int(cd.readBE32(at: 48))
                guard teamOff >= 88, teamOff < cd.count else { break }
                let slice = cd[teamOff...].prefix { $0 != 0 }
                if let text = String(bytes: slice, encoding: .utf8), !text.isEmpty {
                    return text
                }
            }
        }
        throw Failure("无法从 Guest CodeDirectory 读取 Team ID。")
    }

    private static func verifyNestedGuestComponents(
        in containerURL: URL,
        expectedTeamID: String,
        context: VerifierContext,
        verifiedList: inout [String]
    ) throws -> [String: Data] {
        let fm = FileManager.default
        var nestedCDHashes = [String: Data]()
        for subdirName in ["Frameworks", "PlugIns"] {
            let subdirURL = containerURL.appendingPathComponent(subdirName, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: subdirURL.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let items = try fm.contentsOfDirectory(atPath: subdirURL.path).sorted()
            for item in items {
                guard !item.hasPrefix(".") else { continue }
                let itemURL = subdirURL.appendingPathComponent(item)
                let relPath = "\(subdirName)/\(item)"
                if item.hasSuffix(".appex") || item.hasSuffix(".app") {
                    continue
                }
                if item.hasSuffix(".framework") {
                    var fwIsDir: ObjCBool = false
                    guard fm.fileExists(atPath: itemURL.path, isDirectory: &fwIsDir), fwIsDir.boolValue else { continue }
                    let fwCDHash20 = try verifyResignedFramework(
                        at: itemURL,
                        relativeLabel: relPath,
                        expectedTeamID: expectedTeamID,
                        context: context,
                        verifiedList: &verifiedList
                    )
                    nestedCDHashes[relPath] = fwCDHash20
                } else if item.hasSuffix(".dylib") {
                    let dylibData = try Data(contentsOf: itemURL)
                    let dylibCheck = try verifyMachOBinary(
                        dylibData,
                        expectedIdentifier: item,
                        expectedTeamID: expectedTeamID,
                        infoPlistData: nil,
                        codeResourcesData: nil,
                        expectMainExecutable: false,
                        profile: nil,
                        context: context
                    )
                    guard dylibCheck.entitlementsXML == nil && dylibCheck.entitlementsDER == nil else {
                        throw Failure("嵌套动态库 \(relPath) 不应携带应用 Entitlements。")
                    }
                    nestedCDHashes[relPath] = Data(dylibCheck.cdHashSHA256.prefix(20))
                    verifiedList.append(relPath)
                }
            }
        }
        return nestedCDHashes
    }

    private static func verifyResignedFramework(
        at fwURL: URL,
        relativeLabel: String,
        expectedTeamID: String,
        context: VerifierContext,
        verifiedList: inout [String]
    ) throws -> Data {
        let fm = FileManager.default
        let fwFolderName = fwURL.lastPathComponent
        let defaultName = String(fwFolderName.dropLast(".framework".count))

        let infoURL = fwURL.appendingPathComponent("Info.plist")
        let fwInfoData: Data? = fm.fileExists(atPath: infoURL.path) ? try Data(contentsOf: infoURL) : nil
        let fwInfoDict: [String: Any]? = try fwInfoData.flatMap {
            try PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        }
        let execName = (fwInfoDict?["CFBundleExecutable"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? defaultName
        let fwIdent = (fwInfoDict?["CFBundleIdentifier"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? execName

        // Verify nested Frameworks/ inside this framework first (inside-out).
        let subNested = try verifyNestedGuestComponents(
            in: fwURL,
            expectedTeamID: expectedTeamID,
            context: context,
            verifiedList: &verifiedList
        )

        let codeResURL = fwURL.appendingPathComponent("_CodeSignature/CodeResources")
        let fwCodeResData: Data? = fm.fileExists(atPath: codeResURL.path) ? try Data(contentsOf: codeResURL) : nil
        let fwResources = try AppleGuestBundleResigner.collectRegularResourceFiles(
            in: fwURL,
            mainExecutableName: execName,
            skipTopLevelContainers: ["Frameworks", "PlugIns", "Watch"]
        )
        if !fwResources.isEmpty || !subNested.isEmpty {
            guard let fwCodeResData else {
                throw Failure("嵌套框架 \(relativeLabel) 缺少 _CodeSignature/CodeResources。")
            }
            _ = try verifyCodeResourcesDirectory(
                at: fwURL,
                codeResourcesData: fwCodeResData,
                mainExecutableName: execName,
                nestedCDHashes: subNested,
                skipTopLevelContainers: ["Frameworks", "PlugIns", "Watch"]
            )
        } else if let fwCodeResData {
            _ = try verifyCodeResourcesDirectory(
                at: fwURL,
                codeResourcesData: fwCodeResData,
                mainExecutableName: execName,
                nestedCDHashes: subNested,
                skipTopLevelContainers: ["Frameworks", "PlugIns", "Watch"]
            )
        }

        let fwBinURL = fwURL.appendingPathComponent(execName)
        guard fm.fileExists(atPath: fwBinURL.path) else {
            throw Failure("嵌套框架 \(relativeLabel) 缺少主二进制 \(execName)。")
        }
        let fwBinData = try Data(contentsOf: fwBinURL)
        let fwCheck = try verifyMachOBinary(
            fwBinData,
            expectedIdentifier: fwIdent,
            expectedTeamID: expectedTeamID,
            infoPlistData: fwInfoData,
            codeResourcesData: fwCodeResData,
            expectMainExecutable: false,
            profile: nil,
            context: context
        )
        guard fwCheck.entitlementsXML == nil && fwCheck.entitlementsDER == nil else {
            throw Failure("嵌套框架 \(relativeLabel) 不应携带应用 Entitlements。")
        }
        verifiedList.append(relativeLabel)
        return Data(fwCheck.cdHashSHA256.prefix(20))
    }

    private static func verifyCodeResourcesDirectory(
        at bundleURL: URL,
        codeResourcesData: Data,
        mainExecutableName: String,
        nestedCDHashes: [String: Data],
        skipTopLevelContainers: Set<String>
    ) throws -> Int {
        guard let codeResDict = try PropertyListSerialization.propertyList(from: codeResourcesData, format: nil) as? [String: Any],
              let files2 = codeResDict["files2"] as? [String: Any] else {
            throw Failure("无法解析 _CodeSignature/CodeResources。")
        }
        let files1 = codeResDict["files"] as? [String: Data] ?? [:]

        let actualResources = try AppleGuestBundleResigner.collectRegularResourceFiles(
            in: bundleURL,
            mainExecutableName: mainExecutableName,
            skipTopLevelContainers: skipTopLevelContainers
        )

        var verifiedCount = 0
        for (rel, data) in actualResources {
            guard let f2 = files2[rel] as? [String: Any],
                  let expectedSHA1 = f2["hash"] as? Data,
                  let expectedSHA256 = f2["hash2"] as? Data else {
                throw Failure("发现未受 CodeResources 密封的资源文件：\(rel)。")
            }
            let actualSHA1 = AppleCodeSigningDigest.sha1(data)
            let actualSHA256 = AppleCodeSigningDigest.sha256(data)
            guard actualSHA1 == expectedSHA1, actualSHA256 == expectedSHA256 else {
                throw Failure("资源文件 \(rel) 哈希与 CodeResources 不一致（疑似已被篡改）。")
            }
            if let f1 = files1[rel], f1 != actualSHA1 {
                throw Failure("资源文件 \(rel) 与 CodeResources files SHA-1 不一致。")
            }
            verifiedCount += 1
        }

        for (sealedKey, rawMeta) in files2 {
            if let expectedNestedCD = nestedCDHashes[sealedKey] {
                guard let meta = rawMeta as? [String: Any],
                      let recorded = meta["cdhash"] as? Data,
                      recorded == expectedNestedCD else {
                    throw Failure("CodeResources 中 \(sealedKey) 的 cdhash 与实际签名不一致。")
                }
            } else {
                guard actualResources[sealedKey] != nil else {
                    throw Failure("CodeResources 声明的资源文件缺失：\(sealedKey)。")
                }
            }
        }
        for nestedPath in nestedCDHashes.keys {
            guard files2[nestedPath] != nil else {
                throw Failure("嵌套组件 \(nestedPath) 未记录在 CodeResources 中。")
            }
        }
        return verifiedCount
    }
}

// MARK: - Kernel Library Validation Verifier (F_ADDFILESIGS_RETURN + F_CHECK_LV)

struct GuestKernelLVResult: Codable, Equatable, Sendable {
    let evaluated: Bool
    let passed: Bool
    let detail: String
    let errnoValue: Int32?
}

enum AppleGuestKernelVerifier {
    /// On iOS and macOS, attaches the Mach-O's embedded code signature to the vnode via
    /// `F_ADDFILESIGS_RETURN` and runs `F_CHECK_LV` to verify kernel Library Validation
    /// allows mapping this binary into the calling process.
    /// On non-Apple platforms (Windows/Linux), honestly returns `evaluated: false`.
    static func verifyLibraryValidation(at executableURL: URL) -> GuestKernelLVResult {
        #if os(iOS) || os(macOS)
        do {
            let data = try Data(contentsOf: executableURL, options: .mappedIfSafe)
            let layout = try AppleMachOCodeSigner.inspectLayout(data)
            guard let sigOff = layout.existingCodeSigDataOff,
                  let sigSize = layout.existingCodeSigDataSize,
                  sigOff > 0, sigSize > 0 else {
                return GuestKernelLVResult(
                    evaluated: true,
                    passed: false,
                    detail: "内核 F_CHECK_LV 检查失败：二进制缺少有效 LC_CODE_SIGNATURE。",
                    errnoValue: nil
                )
            }

            let fd = open(executableURL.path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else {
                let err = errno
                return GuestKernelLVResult(
                    evaluated: true,
                    passed: false,
                    detail: "内核 F_CHECK_LV 无法打开二进制（errno=\(err)）。",
                    errnoValue: err
                )
            }
            defer { close(fd) }

            var siginfo = fsignatures_t()
            siginfo.fs_file_start = 0
            siginfo.fs_blob_start = UnsafeMutableRawPointer(bitPattern: sigOff)
            siginfo.fs_blob_size = sigSize
            let addRet = fcntl(fd, F_ADDFILESIGS_RETURN, &siginfo)
            if addRet != 0 {
                let err = errno
                let msg = String(cString: strerror(err))
                return GuestKernelLVResult(
                    evaluated: true,
                    passed: false,
                    detail: "F_ADDFILESIGS_RETURN 未通过（errno=\(err)：\(msg)）。",
                    errnoValue: err
                )
            }

            var errorBuffer = [CChar](repeating: 0, count: 1024)
            let lvRet: Int32 = errorBuffer.withUnsafeMutableBytes { rawBuf in
                var checkInfo = fchecklv_t()
                checkInfo.lv_file_start = 0
                checkInfo.lv_error_message_size = rawBuf.count
                checkInfo.lv_error_message = rawBuf.baseAddress
                return fcntl(fd, F_CHECK_LV, &checkInfo)
            }
            if lvRet == 0 {
                return GuestKernelLVResult(
                    evaluated: true,
                    passed: true,
                    detail: "内核 F_ADDFILESIGS_RETURN 与 F_CHECK_LV 验证通过，允许本进程 dlopen 加载。",
                    errnoValue: nil
                )
            }
            let err = errno
            let kernelMsg = String(cString: errorBuffer)
            let sysMsg = String(cString: strerror(err))
            let combined = kernelMsg.isEmpty ? sysMsg : kernelMsg
            return GuestKernelLVResult(
                evaluated: true,
                passed: false,
                detail: "内核 F_CHECK_LV 拒绝加载（errno=\(err)：\(combined)）。",
                errnoValue: err
            )
        } catch {
            return GuestKernelLVResult(
                evaluated: true,
                passed: false,
                detail: "内核 F_CHECK_LV 准备失败：\(error.localizedDescription)",
                errnoValue: nil
            )
        }
        #else
        return GuestKernelLVResult(
            evaluated: false,
            passed: false,
            detail: "非 Apple 平台未评估内核 F_CHECK_LV（仅在 iOS / macOS 真机运行）。",
            errnoValue: nil
        )
        #endif
    }
}

// MARK: - On-Device Guest Bundle Recursive Dylib Patcher & Keychain Resigner

struct GuestBundleResignOutcome: Sendable {
    let bundleID: String
    let executableName: String
    let teamID: String
    let cdHashSHA256: String
    let mainPatchReport: GuestMachOPatchReport
    let nestedBinariesSigned: [String]
    let skippedItems: [String]
    let verification: CodeSignatureVerificationReport
    let kernelLV: GuestKernelLVResult
}

enum AppleGuestBundleResigner {
    /// Performs inside-out recursive Mach-O patching and Keychain-backed re-signing on an
    /// unpacked Guest `.app` directory (e.g. `Runtime/Bundle/<App>.app`).
    /// Does NOT require a per-Guest `.mobileprovision`: iOS `F_CHECK_LV` checks certificate trust,
    /// Team ID equality with the host process, and valid CodeDirectory/CMS signatures.
    static func resignGuestAppBundle(
        at appBundleURL: URL,
        session: SigningCertificateManager.ActiveSigningSession,
        expectedHostTeamID: String?,
        signingTime: Date = Date()
    ) throws -> GuestBundleResignOutcome {
        let fm = FileManager.default
        guard let certTeamID = LiveProcessProbe.normalizeTeamID(session.context.record.organizationalUnit),
              !certTeamID.isEmpty else {
            throw Failure("本机钥匙串 P12 证书缺少 Team ID（OU 字段），无法为 Guest 容器执行重签。")
        }
        if let hostTeam = LiveProcessProbe.normalizeTeamID(expectedHostTeamID) {
            guard certTeamID == hostTeam else {
                throw Failure("Team ID 不匹配：宿主 Team ID（\(hostTeam)）与本机 P12 证书 Team ID（\(certTeamID)）不一致，已阻断容器重签（真机 F_CHECK_LV 要求两者一致）。")
            }
        }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: appBundleURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw Failure("找不到待重签的 Guest .app 目录。")
        }

        let infoURL = appBundleURL.appendingPathComponent("Info.plist")
        let infoData = try Data(contentsOf: infoURL)
        guard let infoDict = try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any],
              let execName = infoDict["CFBundleExecutable"] as? String,
              !execName.isEmpty, !execName.contains("/"), !execName.contains("\\"), !execName.contains(".."),
              let bundleID = infoDict["CFBundleIdentifier"] as? String, !bundleID.isEmpty else {
            throw Failure("Guest Info.plist 缺少有效的 CFBundleExecutable 或 CFBundleIdentifier。")
        }

        let mainExecURL = appBundleURL.appendingPathComponent(execName)
        guard fm.fileExists(atPath: mainExecURL.path) else {
            throw Failure("Guest 目录缺少主程序：\(execName)。")
        }

        var signedNestedNames = [String]()
        var skippedItems = [String]()

        // 1. Recursively patch & re-sign nested .framework and .dylib components inside-out.
        let nestedSealed = try IPAStage.run("嵌套重签") {
            try resignNestedComponents(
                in: appBundleURL,
                teamID: certTeamID,
                session: session,
                signingTime: signingTime,
                signedList: &signedNestedNames,
                skippedList: &skippedItems
            )
        }
        // 2. Collect all regular resource files (excluding _CodeSignature/, Info.plist, main binary, Frameworks/, PlugIns/, Watch/).
        let resources = try collectRegularResourceFiles(
            in: appBundleURL,
            mainExecutableName: execName,
            skipTopLevelContainers: ["Frameworks", "PlugIns", "Watch"]
        )
        let codeResourcesData = try AppleCodeResourcesBuilder.build(
            resourceFiles: resources,
            nestedCode: nestedSealed
        )

        let codeSigDir = appBundleURL.appendingPathComponent("_CodeSignature", isDirectory: true)
        if fm.fileExists(atPath: codeSigDir.path) {
            try fm.removeItem(at: codeSigDir)
        }
        try fm.createDirectory(at: codeSigDir, withIntermediateDirectories: true)
        try codeResourcesData.write(to: codeSigDir.appendingPathComponent("CodeResources"), options: .atomic)

        // 3. Patch main executable to MH_DYLIB and re-sign via Keychain (no app entitlements).
        let rawMainData = try Data(contentsOf: mainExecURL)
        let (patchedMainData, patchReport) = try IPAStage.run("转换") {
            try GuestMachOPatcher.patchExecutableToDylib(
                rawMainData,
                installName: "@rpath/\(execName)"
            )
        }
        let signedMain = try IPAStage.run("重签") {
            try AppleMachOCodeSigner.resignMachO(
                patchedMainData,
                identifier: bundleID,
                teamID: certTeamID,
                infoPlistData: infoData,
                codeResourcesData: codeResourcesData,
                entitlementsDict: nil,
                session: session,
                signingTime: signingTime
            )
        }
        try signedMain.signedData.write(to: mainExecURL, options: .atomic)
        #if !os(Windows)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mainExecURL.path)
        #endif

        // 4. Mandatory independent cryptographic verification (fail-closed!).
        let verifyCtx = AppleCodeSignatureVerifier.VerifierContext(
            verifySignature: { cert, attrs, sig, alg in
                try session.verifyCodeDirectoryCMSSignature(
                    certificateDER: cert,
                    derSignedAttrsSet: attrs,
                    signature: sig,
                    algorithm: alg
                )
            },
            verifyCMSSignature: { cert, msg, sig, alg in
                try session.verifyCMSSignature(
                    certificateDER: cert,
                    message: msg,
                    signature: sig,
                    algorithm: alg
                )
            },
            evaluateTrust: { certs, date in
                session.evaluateCertificateChainTrust(certs, now: date)
            }
        )
        let verification = AppleCodeSignatureVerifier.verifyResignedGuestBundle(
            at: appBundleURL,
            expectedTeamID: certTeamID,
            context: verifyCtx,
            now: signingTime
        )
        guard verification.verified else {
            throw Failure("Guest 容器重签后独立验签未通过：\(verification.error ?? "未知验签错误")")
        }

        // 5. Kernel F_CHECK_LV check (evaluated on iOS/macOS; honest non-evaluated result on Windows/Linux).
        let kernelLV = AppleGuestKernelVerifier.verifyLibraryValidation(at: mainExecURL)

        return GuestBundleResignOutcome(
            bundleID: bundleID,
            executableName: execName,
            teamID: certTeamID,
            cdHashSHA256: verification.cdHashSHA256,
            mainPatchReport: patchReport,
            nestedBinariesSigned: signedNestedNames,
            skippedItems: skippedItems,
            verification: verification,
            kernelLV: kernelLV
        )
    }

    private static func resignNestedComponents(
        in containerURL: URL,
        teamID: String,
        session: SigningCertificateManager.ActiveSigningSession,
        signingTime: Date,
        signedList: inout [String],
        skippedList: inout [String]
    ) throws -> [AppleCodeResourcesBuilder.NestedSealedCode] {
        let fm = FileManager.default
        var sealed = [AppleCodeResourcesBuilder.NestedSealedCode]()

        // Explicitly record Watch/ bundles as skipped (not loadable via dlopen).
        let watchURL = containerURL.appendingPathComponent("Watch", isDirectory: true)
        var watchIsDir: ObjCBool = false
        if fm.fileExists(atPath: watchURL.path, isDirectory: &watchIsDir), watchIsDir.boolValue {
            for item in (try? fm.contentsOfDirectory(atPath: watchURL.path).sorted()) ?? [] where !item.hasPrefix(".") {
                skippedList.append("Watch/\(item)")
            }
        }

        for subdirName in ["Frameworks", "PlugIns"] {
            let subdirURL = containerURL.appendingPathComponent(subdirName, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: subdirURL.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let items = try fm.contentsOfDirectory(atPath: subdirURL.path).sorted()
            for item in items {
                try Task.checkCancellation()
                guard !item.hasPrefix(".") else { continue }
                let itemURL = subdirURL.appendingPathComponent(item)
                let relPath = "\(subdirName)/\(item)"

                if item.hasSuffix(".appex") || item.hasSuffix(".app") {
                    skippedList.append(relPath)
                    continue
                }

                if item.hasSuffix(".framework") {
                    var fwIsDir: ObjCBool = false
                    guard fm.fileExists(atPath: itemURL.path, isDirectory: &fwIsDir), fwIsDir.boolValue else {
                        skippedList.append(relPath)
                        continue
                    }
                    let nestedCode = try resignFramework(
                        at: itemURL,
                        relativePath: relPath,
                        teamID: teamID,
                        session: session,
                        signingTime: signingTime,
                        signedList: &signedList,
                        skippedList: &skippedList
                    )
                    sealed.append(nestedCode)
                } else if item.hasSuffix(".dylib") {
                    let rawData = try Data(contentsOf: itemURL)
                    let (prepped, _) = try GuestMachOPatcher.prepareNestedLibrary(rawData)
                    let signed = try AppleMachOCodeSigner.resignMachO(
                        prepped,
                        identifier: item,
                        teamID: teamID,
                        infoPlistData: nil,
                        codeResourcesData: nil,
                        entitlementsDict: nil,
                        session: session,
                        signingTime: signingTime
                    )
                    try signed.signedData.write(to: itemURL, options: .atomic)
                    #if !os(Windows)
                    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: itemURL.path)
                    #endif
                    sealed.append(AppleCodeResourcesBuilder.NestedSealedCode(
                        relativePath: relPath,
                        cdHash20: Data(signed.cdHashSHA256.prefix(20)),
                        requirement: signed.requirementString
                    ))
                    signedList.append(relPath)
                }
            }
        }
        return sealed
    }

    private static func resignFramework(
        at fwURL: URL,
        relativePath: String,
        teamID: String,
        session: SigningCertificateManager.ActiveSigningSession,
        signingTime: Date,
        signedList: inout [String],
        skippedList: inout [String]
    ) throws -> AppleCodeResourcesBuilder.NestedSealedCode {
        let fm = FileManager.default
        let fwFolderName = fwURL.lastPathComponent
        let defaultName = String(fwFolderName.dropLast(".framework".count))

        let infoURL = fwURL.appendingPathComponent("Info.plist")
        let fwInfoData: Data? = fm.fileExists(atPath: infoURL.path) ? try Data(contentsOf: infoURL) : nil
        let fwInfoDict: [String: Any]? = try fwInfoData.flatMap {
            try PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        }
        let execName = (fwInfoDict?["CFBundleExecutable"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? defaultName
        let fwIdent = (fwInfoDict?["CFBundleIdentifier"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? execName

        // Inside-out: sign any frameworks/dylibs nested inside this framework first.
        let subNested = try resignNestedComponents(
            in: fwURL,
            teamID: teamID,
            session: session,
            signingTime: signingTime,
            signedList: &signedList,
            skippedList: &skippedList
        )

        let fwResources = try collectRegularResourceFiles(
            in: fwURL,
            mainExecutableName: execName,
            skipTopLevelContainers: ["Frameworks", "PlugIns", "Watch"]
        )
        let fwCodeSigDir = fwURL.appendingPathComponent("_CodeSignature", isDirectory: true)
        if fm.fileExists(atPath: fwCodeSigDir.path) {
            try fm.removeItem(at: fwCodeSigDir)
        }

        let fwCodeResData: Data?
        if !fwResources.isEmpty || !subNested.isEmpty {
            let built = try AppleCodeResourcesBuilder.build(resourceFiles: fwResources, nestedCode: subNested)
            try fm.createDirectory(at: fwCodeSigDir, withIntermediateDirectories: true)
            try built.write(to: fwCodeSigDir.appendingPathComponent("CodeResources"), options: .atomic)
            fwCodeResData = built
        } else {
            fwCodeResData = nil
        }

        let fwBinURL = fwURL.appendingPathComponent(execName)
        guard fm.fileExists(atPath: fwBinURL.path) else {
            throw Failure("嵌套框架 \(relativePath) 缺少主二进制 \(execName)。")
        }
        let rawBin = try Data(contentsOf: fwBinURL)
        let (prepped, _) = try GuestMachOPatcher.prepareNestedLibrary(rawBin)
        let signed = try AppleMachOCodeSigner.resignMachO(
            prepped,
            identifier: fwIdent,
            teamID: teamID,
            infoPlistData: fwInfoData,
            codeResourcesData: fwCodeResData,
            entitlementsDict: nil,
            session: session,
            signingTime: signingTime
        )
        try signed.signedData.write(to: fwBinURL, options: .atomic)
        #if !os(Windows)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fwBinURL.path)
        #endif

        signedList.append(relativePath)
        return AppleCodeResourcesBuilder.NestedSealedCode(
            relativePath: relativePath,
            cdHash20: Data(signed.cdHashSHA256.prefix(20)),
            requirement: signed.requirementString
        )
    }

    static func collectRegularResourceFiles(
        in bundleURL: URL,
        mainExecutableName: String,
        skipTopLevelContainers: Set<String>
    ) throws -> [String: Data] {
        let fm = FileManager.default
        let rootResolved = bundleURL.resolvingSymlinksInPath()
        let rootComponents = rootResolved.pathComponents
        var resources = [String: Data]()

        func walk(_ dirURL: URL, relPrefix: String) throws {
            let entries = try fm.contentsOfDirectory(atPath: dirURL.path).sorted()
            for name in entries {
                if name == ".DS_Store" || name.hasPrefix("._") { continue }
                let rel = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"
                if relPrefix.isEmpty {
                    if name == "_CodeSignature" || name == "Info.plist" || name == mainExecutableName {
                        continue
                    }
                    if skipTopLevelContainers.contains(name) {
                        continue
                    }
                }
                let childURL = dirURL.appendingPathComponent(name)
                let attrs = try fm.attributesOfItem(atPath: childURL.path)
                let fileType = attrs[.type] as? FileAttributeType
                if fileType == .typeSymbolicLink {
                    throw Failure("Guest 容器内不允许存在符号链接：\(rel)")
                }
                let resolved = childURL.resolvingSymlinksInPath()
                guard resolved.pathComponents.starts(with: rootComponents) else {
                    throw Failure("检测到超出 Guest 容器边界的路径：\(rel)")
                }
                if fileType == .typeDirectory {
                    try walk(childURL, relPrefix: rel)
                } else if fileType == .typeRegular {
                    resources[rel] = try Data(contentsOf: childURL)
                }
            }
        }

        try walk(bundleURL, relPrefix: "")
        return resources
    }
}

// MARK: - Complete On-Device Sauger Development Bundle Signer

struct SignedIPAExportOutcome: Sendable {
    let ipaURL: URL
    let verification: CodeSignatureVerificationReport
    let diff: SignedBundleArtifactDiff
}

enum AppleBundleCodeSigner {
    struct Request: Sendable {
        let profile: ProvisioningProfileMetadata
        let rawProfileData: Data
        let bundleIdentifier: String
        let requestedEntitlements: [String]
        let session: SigningCertificateManager.ActiveSigningSession
        let signingTime: Date

        init(
            profile: ProvisioningProfileMetadata,
            rawProfileData: Data,
            bundleIdentifier: String,
            requestedEntitlements: [String],
            session: SigningCertificateManager.ActiveSigningSession,
            signingTime: Date = Date()
        ) {
            self.profile = profile
            self.rawProfileData = rawProfileData
            self.bundleIdentifier = bundleIdentifier
            self.requestedEntitlements = requestedEntitlements
            self.session = session
            self.signingTime = signingTime
        }
    }

    /// Assembles, signs inside-out (nested frameworks/dylibs -> CodeResources -> main executable),
    /// writes the signed `.ipa` into `directory`, and runs mandatory independent cryptographic
    /// verification BEFORE returning. Fail-closed: deletes output on any signing or verify failure.
    static func exportAndVerifySignedIPA(
        package: NativePackage,
        binary: URL?,
        directory: URL,
        request: Request,
        log: (String) -> Void
    ) throws -> SignedIPAExportOutcome {
        guard let teamID = request.profile.primaryTeamID, !teamID.isEmpty else {
            throw Failure("描述文件缺少 Team ID，无法执行开发签名。")
        }
        guard request.profile.matchesCertificate(request.session.context.record) else {
            throw Failure("钥匙串签名证书不在所选描述文件的 DeveloperCertificates 列表中，已拒绝签名。")
        }
        guard request.profile.matchesTeam(request.session.context.record) else {
            throw Failure("钥匙串签名证书团队与描述文件 Team ID 不匹配，已拒绝签名。")
        }

        // Verify provisioning profile CMS cryptographic authenticity BEFORE signing!
        let preSignVerifyCtx = AppleCodeSignatureVerifier.VerifierContext(
            verifySignature: { cert, attrs, sig, alg in
                try request.session.verifyCodeDirectoryCMSSignature(
                    certificateDER: cert,
                    derSignedAttrsSet: attrs,
                    signature: sig,
                    algorithm: alg
                )
            },
            verifyCMSSignature: { cert, msg, sig, alg in
                try request.session.verifyCMSSignature(
                    certificateDER: cert,
                    message: msg,
                    signature: sig,
                    algorithm: alg
                )
            },
            evaluateTrust: { certs, date in
                request.session.evaluateCertificateChainTrust(certs, now: date)
            }
        )
        let profileAuth = try AppleProvisioningProfileCMSVerifier.verify(
            rawProfileData: request.rawProfileData,
            context: preSignVerifyCtx,
            now: request.signingTime
        )
        log("描述文件真实性核验通过 · 签发者=\(profileAuth.signerCommonName)（\(profileAuth.algorithm.rawValue)）")

        // Collect all validated unsigned bundle contents via NativePackage.
        let staged = try package.collectBundleContents(
            binary: binary,
            bundleIdentifierOverride: request.bundleIdentifier
        )

        // Derive strictly restricted entitlements from the verified profile.
        let entitlements = try AppleEntitlementsCodec.deriveRestrictedEntitlements(
            profile: request.profile,
            rawProfileData: request.rawProfileData,
            effectiveBundleID: staged.bundleIdentifier,
            requestedEntitlements: request.requestedEntitlements
        )
        log("签名准备 · BundleID=\(staged.bundleIdentifier) · Team=\(teamID) · 证书=\(request.session.context.record.commonName)（\(request.session.context.algorithm.rawValue)）")

        let destination = directory.appendingPathComponent(staged.executableName + "-signed.ipa")
        let root = "Payload/\(staged.executableName).app/"

        do {
            var zip = try NativeZip(destination)
            var nestedSealed = [AppleCodeResourcesBuilder.NestedSealedCode]()
            var signedFrameworks = [String]()

            // 1. Sign nested frameworks & standalone dylibs first (inside-out, NO app entitlements).
            for fw in staged.frameworks {
                try NativeBuild.checkCancellation()
                let fwCodeRes: Data? = fw.resources.isEmpty
                    ? nil
                    : try AppleCodeResourcesBuilder.build(resourceFiles: fw.resources, nestedCode: [])
                let signedFW = try AppleMachOCodeSigner.signUnsignedMachO(
                    fw.binaryData,
                    identifier: fw.bundleIdentifier,
                    teamID: teamID,
                    infoPlistData: fw.infoPlistData,
                    codeResourcesData: fwCodeRes,
                    entitlementsDict: nil,
                    session: request.session,
                    signingTime: request.signingTime
                )
                let fwPrefix = root + "Frameworks/" + fw.folderName + "/"
                try zip.add(fwPrefix + "Info.plist", fw.infoPlistData)
                try zip.add(fwPrefix + fw.executableName, signedFW.signedData, executable: true)
                for resPath in fw.resources.keys.sorted() {
                    if let resData = fw.resources[resPath] {
                        try zip.add(fwPrefix + resPath, resData)
                    }
                }
                if let fwCodeRes {
                    try zip.add(fwPrefix + "_CodeSignature/CodeResources", fwCodeRes)
                }
                nestedSealed.append(AppleCodeResourcesBuilder.NestedSealedCode(
                    relativePath: "Frameworks/" + fw.folderName,
                    cdHash20: Data(signedFW.cdHashSHA256.prefix(20)),
                    requirement: signedFW.requirementString
                ))
                signedFrameworks.append(fw.folderName)
                log("嵌套框架签名 · Frameworks/\(fw.folderName) · CDHash=\(signedFW.cdHashSHA256.prefix(8).map { String(format: "%02x", $0) }.joined())…")
            }

            for dylib in staged.dylibs {
                try NativeBuild.checkCancellation()
                let signedDylib = try AppleMachOCodeSigner.signUnsignedMachO(
                    dylib.binaryData,
                    identifier: dylib.fileName,
                    teamID: teamID,
                    infoPlistData: nil,
                    codeResourcesData: nil,
                    entitlementsDict: nil,
                    session: request.session,
                    signingTime: request.signingTime
                )
                try zip.add(root + "Frameworks/" + dylib.fileName, signedDylib.signedData, executable: true)
                nestedSealed.append(AppleCodeResourcesBuilder.NestedSealedCode(
                    relativePath: "Frameworks/" + dylib.fileName,
                    cdHash20: Data(signedDylib.cdHashSHA256.prefix(20)),
                    requirement: signedDylib.requirementString
                ))
                signedFrameworks.append(dylib.fileName)
                log("嵌套动态库签名 · Frameworks/\(dylib.fileName)")
            }

            // 2. Build app _CodeSignature/CodeResources sealing all resources + embedded.mobileprovision + nested code.
            var sealedResources = staged.resources
            sealedResources["embedded.mobileprovision"] = request.rawProfileData
            let codeResourcesData = try AppleCodeResourcesBuilder.build(
                resourceFiles: sealedResources,
                nestedCode: nestedSealed
            )

            // 3. Sign main executable Mach-O with restricted XML + DER Entitlements & Keychain CMS SignedData.
            let signedMain = try AppleMachOCodeSigner.signUnsignedMachO(
                staged.mainBinaryData,
                identifier: staged.bundleIdentifier,
                teamID: teamID,
                infoPlistData: staged.infoPlistData,
                codeResourcesData: codeResourcesData,
                entitlementsDict: entitlements,
                session: request.session,
                signingTime: request.signingTime
            )
            log("主程序签名 · \(staged.executableName) · LC_CODE_SIGNATURE off=\(signedMain.codeSignatureOffset) size=\(signedMain.codeSignatureSize) · CMS=\(signedMain.cmsSignatureSize)B")

            // 4. Write sealed app bundle entries into ZIP32 IPA.
            try zip.add(root + "Info.plist", staged.infoPlistData)
            try zip.add(root + staged.executableName, signedMain.signedData, executable: true)
            try zip.add(root + "embedded.mobileprovision", request.rawProfileData)
            try zip.add(root + "_CodeSignature/CodeResources", codeResourcesData)
            for resPath in staged.resources.keys.sorted() {
                if let resData = staged.resources[resPath] {
                    try zip.add(root + resPath, resData)
                }
            }
            let entryCount = try zip.finish()
            log("已签名 IPA 打包 · \(entryCount) 项 · 开始独立验签…")

            // 5. Mandatory independent post-sign cryptographic verification (fail-closed!).
            let verification = AppleCodeSignatureVerifier.verifySignedIPA(
                at: destination,
                expectedBundleID: staged.bundleIdentifier,
                expectedTeamID: teamID,
                context: preSignVerifyCtx,
                now: request.signingTime
            )
            guard verification.verified else {
                throw Failure("独立验签未通过（已丢弃产物）：\(verification.error ?? "未知验签错误")")
            }
            log("独立验签通过 · CDHash=\(verification.cdHashSHA256) · 校验项 \(verification.checks.count) 项全部通过")

            let diff = SignedBundleArtifactDiff(
                unsignedMainMachOBytes: staged.mainBinaryData.count,
                signedMainMachOBytes: signedMain.signedData.count,
                machOByteDelta: signedMain.signedData.count - staged.mainBinaryData.count,
                lcCodeSignatureOffset: signedMain.codeSignatureOffset,
                lcCodeSignatureSize: signedMain.codeSignatureSize,
                cmsSignatureBytes: signedMain.cmsSignatureSize,
                embeddedProfileAdded: true,
                embeddedProfileBytes: request.rawProfileData.count,
                codeResourcesAdded: true,
                sealedResourceCount: sealedResources.count,
                frameworksSigned: signedFrameworks,
                entitlementKeys: entitlements.keys.sorted(),
                cdHashSHA256: verification.cdHashSHA256
            )
            return SignedIPAExportOutcome(ipaURL: destination, verification: verification, diff: diff)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }
}
