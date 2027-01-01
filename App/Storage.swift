import Foundation
import Security
import UIKit

@MainActor
enum Vault {
    static let store = RelayVaultStore(keychain: AppleRelayKeychain {
        guard UIApplication.shared.isProtectedDataAvailable else { throw RelayVaultError.locked }
    }, defaults: .standard)

    static func read(_ endpoint: URL) throws -> String {
        try store.read(endpoint)
    }
}

private struct AppleRelayKeychain: RelayKeychain {
    let checkProtection: () throws -> Void

    private func query(sync: Bool, legacy: Bool = false) -> [String: Any] {
        var attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacy ? "Sauger.Relay" : "Sauger.Relay.Configuration.v1",
            kSecAttrSynchronizable as String: sync
        ]
        if !legacy { attributes[kSecAttrAccount as String] = sync ? "synced" : "device" }
        return attributes
    }

    private func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecInteractionNotAllowed, errSecInteractionRequired: throw RelayVaultError.locked
        case errSecMissingEntitlement, errSecNoAccessForItem, errSecAuthFailed: throw RelayVaultError.denied
        case errSecDecode: throw RelayVaultError.invalid
        default: throw RelayVaultError.unavailable
        }
    }

    private func data(_ match: [String: Any]) throws -> Data? {
        try checkProtection()
        var attributes = match
        attributes[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let value = result as? Data else { throw RelayVaultError.invalid }
        return value
    }

    func read(sync: Bool) throws -> Data? { try data(query(sync: sync)) }

    func write(_ data: Data, sync: Bool) throws {
        try checkProtection()
        let match = query(sync: sync)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: sync ? kSecAttrAccessibleWhenUnlocked : kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let status = SecItemUpdate(match as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            try check(SecItemAdd(match.merging(attributes) { _, new in new } as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    func legacyItems() throws -> [String: String] {
        try checkProtection()
        var attributes = query(sync: false, legacy: true)
        attributes[kSecMatchLimit as String] = kSecMatchLimitAll
        attributes[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return [:] }
        try check(status)
        guard let rows = result as? [[String: Any]] else { throw RelayVaultError.invalid }
        var values = [String: String]()
        for row in rows {
            guard let account = row[kSecAttrAccount as String] as? String,
                  (try? Connection.resolve(account).absoluteString) == account,
                  values[account] == nil else { throw RelayVaultError.invalid }
            var match = query(sync: false, legacy: true)
            match[kSecAttrAccount as String] = account
            guard let bytes = try data(match), let key = String(data: bytes, encoding: .utf8) else {
                throw RelayVaultError.unavailable
            }
            values[account] = key
        }
        return values
    }

    func removeLegacy(_ endpoint: String) throws {
        try checkProtection()
        var match = query(sync: false, legacy: true)
        match[kSecAttrAccount as String] = endpoint
        let code = SecItemDelete(match as CFDictionary)
        if code != errSecItemNotFound { try check(code) }
    }
}
