import Foundation
import Security

enum Vault {
    static func query(_ endpoint: URL) -> [String:Any] {
        [kSecClass as String:kSecClassGenericPassword,
         kSecAttrService as String:"Sauger.Relay",
         kSecAttrAccount as String:endpoint.absoluteString]
    }

    static func read(_ endpoint: URL) throws -> String {
        var attrs = query(endpoint)
        attrs[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attrs as CFDictionary,&result)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = result as? Data else {
            throw Failure("钥匙串读取失败 \(status)")
        }
        return String(decoding:data,as:UTF8.self)
    }

    static func save(_ key: String, for endpoint: URL) throws {
        let match = query(endpoint)
        let attrs: [String:Any] = [
            kSecValueData as String:Data(key.utf8),
            kSecAttrAccessible as String:kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(match as CFDictionary,attrs as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(match.merging(attrs) { _,new in new } as CFDictionary,nil)
        }
        guard status == errSecSuccess else { throw Failure("钥匙串保存失败 \(status)") }
    }

    static func remove(_ endpoint: URL) throws {
        let code = SecItemDelete(query(endpoint) as CFDictionary)
        guard code == errSecSuccess || code == errSecItemNotFound else { throw Failure("密钥删除失败") }
    }
}
