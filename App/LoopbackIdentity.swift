import Foundation
import Security

/// Separate from imported signing credentials. The root key is transient and
/// never exported. Only the TLS leaf key, its certificate and public root persist.
struct LoopbackIdentity: Codable, Sendable {
    let name: String
    let root: Data
    let leaf: Data
    let expires: Date
    // Old CA private keys were deliberately discarded. A legacy IP-only
    // certificate cannot be reissued in place without creating a new root.
    let hostNames: [String]?
    var needsRenewal: Bool { hostNames != InstallHost.names || expires <= Date() }
    private static let label = "Sauger.LocalInstall.v1"
    private static let tag = Data(label.utf8)
    private static let lock = NSRecursiveLock()
    private static var metadata: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: label,
         kSecAttrAccount as String: "public-certificates"]
    }
    private static var certQuery: [String: Any] {
        [kSecClass as String: kSecClassCertificate, kSecAttrLabel as String: label]
    }
    private static var keyQuery: [String: Any] {
        [kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: tag,
         kSecAttrKeyClass as String: kSecAttrKeyClassPrivate]
    }

    static func load() throws -> Self? {
        lock.lock()
        defer { lock.unlock() }
        var query = metadata
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw Failure("无法读取本机 HTTPS 配置（OSStatus=\(status)）。")
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    static func remove() throws {
        lock.lock()
        defer { lock.unlock() }
        for query in [keyQuery, certQuery, metadata] {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw Failure("本机 HTTPS 配置未完全删除（OSStatus=\(status)）。")
            }
        }
    }

    static func create() throws -> Self {
        lock.lock()
        defer { lock.unlock() }
        if let existing = try load() { return existing }
        // Clean up any partial transaction after a crash, scoped to our own TLS tag.
        try remove()
        func key(permanent: Bool) throws -> SecKey {
            var attributes: [String: Any] = [
                kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                kSecAttrKeySizeInBits as String: 256
            ]
            if permanent {
                attributes[kSecPrivateKeyAttrs as String] = [
                    kSecAttrIsPermanent as String: true,
                    kSecAttrApplicationTag as String: tag,
                    kSecAttrLabel as String: label,
                    kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                ] as [String: Any]
            }
            guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil) else {
                throw Failure("无法生成本机 HTTPS 密钥。请检查钥匙串权限。")
            }
            return key
        }
        func publicBytes(_ key: SecKey) throws -> Data {
            guard let pub = SecKeyCopyPublicKey(key), let data = SecKeyCopyExternalRepresentation(pub, nil)
            else { throw Failure("无法获取 HTTPS 公钥。") }
            return data as Data
        }
        let now = Date()
        let name = "Sauger Local " + UUID().uuidString.prefix(8)
        do {
            let ca = try key(permanent: false)
            let server = try key(permanent: true)
            let certs = try LoopbackCertificate.issue(rootPublic: publicBytes(ca), serverPublic: publicBytes(server),
                                                       name: String(name), now: now) { body in
                guard let signature = SecKeyCreateSignature(ca, .ecdsaSignatureMessageX962SHA256, body as CFData, nil)
                else { throw Failure("本机 HTTPS 证书签发失败。") }
                return signature as Data
            }
            guard let leaf = SecCertificateCreateWithData(nil, certs.server as CFData),
                  SecCertificateCreateWithData(nil, certs.root as CFData) != nil else {
                throw Failure("系统无法解析生成的本机证书。")
            }
            let config = Self(name: String(name), root: certs.root, leaf: certs.server, expires: now.addingTimeInterval(30 * 86400),
                              hostNames: InstallHost.names)
            var certificate = certQuery
            certificate[kSecValueRef as String] = leaf
            var publicInfo = metadata
            publicInfo[kSecValueData as String] = try JSONEncoder().encode(config)
            publicInfo[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            for query in [certificate, publicInfo] {
                let status = SecItemAdd(query as CFDictionary, nil)
                guard status == errSecSuccess else { throw Failure("HTTPS 身份写入失败（OSStatus=\(status)）。") }
            }
            _ = try config.identity()
            return config
        } catch {
            try? remove()
            throw error
        }
    }

    func identity() throws -> SecIdentity {
        var query: [String: Any] = [kSecClass as String: kSecClassIdentity,
                                    kSecReturnRef as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
        query[kSecAttrLabel as String] = Self.label
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let identities = result as? [SecIdentity] {
            for identity in identities {
                var cert: SecCertificate?
                if SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert,
                   SecCertificateCopyData(cert) as Data == leaf { return identity }
            }
        }
        throw Failure("找不到本机 HTTPS 身份（OSStatus=\(status)）。请清理后重新设置。")
    }
}
