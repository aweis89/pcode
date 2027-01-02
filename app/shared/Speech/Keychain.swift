import Foundation
import Security

/// Secrets in the login or device keychain, one per account name under `service`.
struct Keychain {
    let service: String
    var copy: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching

    private func item(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    enum Value {
        case found(String)
        case missing
        /// It is there, but not now: the device is locked, say.
        case unreadable
    }

    func read(_ account: String) -> Value {
        var query = item(account)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        switch copy(query as CFDictionary, &result) {
        case errSecSuccess:
            return (result as? Data).map { .found(String(decoding: $0, as: UTF8.self)) } ?? .missing
        case errSecItemNotFound: return .missing
        default: return .unreadable
        }
    }

    func write(_ value: String, for account: String) -> Bool {
        let data = Data(value.utf8)
        // In place, so a failure doesn't lose the one before.
        let changed = SecItemUpdate(item(account) as CFDictionary, [kSecValueData: data] as CFDictionary)
        guard changed == errSecItemNotFound else { return changed == errSecSuccess }
        var query = item(account)
        query[kSecValueData] = data
        // Not in backups, and not carried to another device.
        query[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    func delete(_ account: String) { SecItemDelete(item(account) as CFDictionary) }
}
