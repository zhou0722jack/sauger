import Foundation

/// Fixed certificate templates for one ephemeral CA and one loopback server.
/// The signing closure is bound to the fresh CA key, never the app signing key.
enum LoopbackCertificate {
    typealias DER = AppleDER
    private static let signature = DER.sequence(DER.oid([0x2a,0x86,0x48,0xce,0x3d,4,3,2]))
    private static let algorithm = DER.sequence(
        DER.oid([0x2a,0x86,0x48,0xce,0x3d,2,1]) +
        DER.oid([0x2a,0x86,0x48,0xce,0x3d,3,1,7])
    )

    static func issue(rootPublic: Data, serverPublic: Data, name: String, now: Date,
                      sign: (Data) throws -> Data) throws -> (root: Data, server: Data) {
        guard rootPublic.count == 65, serverPublic.count == 65, rootPublic != serverPublic,
              rootPublic.first == 4, serverPublic.first == 4 else { throw Failure("本机公钥格式不符。") }
        func subject(_ text: String) -> [UInt8] {
            DER.sequence(DER.set(DER.sequence(DER.oid([0x55,4,3]) + DER.utf8String(text))))
        }
        func ext(_ id: UInt8, _ value: [UInt8], critical: Bool = false) -> [UInt8] {
            DER.sequence(DER.oid([0x55,0x1d,id]) + (critical ? DER.boolean(true) : []) + DER.octetString(value))
        }
        let rootName = subject(name)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        func date(_ seconds: TimeInterval) -> [UInt8] {
            DER.tlv(0x17, Array(formatter.string(from: now.addingTimeInterval(seconds)).utf8))
        }
        let issuerID = Array(UUID().uuidString.utf8.prefix(20))
        func make(_ key: Data, ca: Bool) throws -> Data {
            var tbs = DER.tlv(0xa0, DER.integer(2)) + DER.integer(Int64.random(in: 1...Int64.max))
            tbs += signature + rootName
            tbs += DER.sequence(date(-300) + date(ca ? 31 * 86400 : 30 * 86400))
            tbs += ca ? rootName : subject(InstallHost.names[0])
            tbs += DER.sequence(algorithm + DER.tlv(3, [0] + Array(key)))
            var extensions = ext(19, DER.sequence(ca ? DER.boolean(true) + DER.integer(0) : []), critical: true)
            extensions += ext(15, DER.tlv(3, ca ? [1, 0x06] : [7, 0x80]), critical: true)
            if ca {
                extensions += ext(14, DER.octetString(issuerID))
            } else {
                extensions += ext(35, DER.sequence(DER.tlv(0x80, issuerID)))
                let dns = InstallHost.names.flatMap { DER.tlv(0x82, Array($0.utf8)) }
                extensions += ext(17, DER.sequence(dns + DER.tlv(0x87, [127,0,0,1])))
                extensions += ext(37, DER.sequence(DER.oid([0x2b,6,1,5,5,7,3,1])))
            }
            tbs += DER.tlv(0xa3, DER.sequence(extensions))
            let body = DER.sequence(tbs)
            let signed = try sign(Data(body))
            return Data(DER.sequence(body + signature + DER.tlv(3, [0] + Array(signed))))
        }
        return try (make(rootPublic, ca: true), make(serverPublic, ca: false))
    }

    static func profile(root: Data, name: String) throws -> Data {
        let id = "local.sauger.https." + String(NativeZip.digest(root).prefix(24))
        let certificate: [String: Any] = [
            "PayloadType": "com.apple.security.root", "PayloadVersion": 1,
            "PayloadUUID": UUID().uuidString, "PayloadIdentifier": id + ".root",
            "PayloadDisplayName": name, "PayloadCertificateFileName": "SaugerLocal.cer", "PayloadContent": root
        ]
        let config: [String: Any] = [
            "PayloadType": "Configuration", "PayloadVersion": 1, "PayloadUUID": UUID().uuidString,
            "PayloadIdentifier": String(id), "PayloadDisplayName": name,
            "PayloadDescription": "仅包含本机临时 HTTPS 根证书。请核对 Sauger 内的 SHA-256 指纹，使用完毕后移除此描述文件。",
            "PayloadRemovalDisallowed": false, "PayloadContent": [certificate]
        ]
        return try PropertyListSerialization.data(fromPropertyList: config, format: .xml, options: 0)
    }
}
