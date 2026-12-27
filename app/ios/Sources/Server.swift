import Foundation
import Security

/// The Mac to connect to. The address is a preference; the token is in the keychain.
struct Server: Equatable {
    static let defaultAddress = "ws://127.0.0.1:8790"
    private static let addressKey = "serverAddress"

    let url: URL
    let token: String

    /// Nil unless `address` is a WebSocket URL and there is a token.
    init?(address: String, token: String) {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["ws", "wss"].contains(url.scheme), url.host() != nil, !token.isEmpty
        else { return nil }
        self.url = url
        self.token = token
    }

    static func saved() -> Server? {
        #if DEBUG
        // `make ios-run` and `make ios-device` pass these, so there is nothing to type.
        let environment = ProcessInfo.processInfo.environment
        if let token = environment["PCODE_MOBILE_TOKEN"] {
            let server = Server(address: environment["PCODE_MOBILE_URL"] ?? defaultAddress, token: token)
            #if !targetEnvironment(simulator)
            // A phone's app is next opened from its Home Screen, without them.
            _ = server?.save()
            #endif
            return server
        }
        #endif
        guard let address = UserDefaults.standard.string(forKey: addressKey),
              let token = Keychain.read() else { return nil }
        return Server(address: address, token: token)
    }

    func save() -> Bool {
        UserDefaults.standard.set(url.absoluteString, forKey: Self.addressKey)
        return Keychain.write(token)
    }

    static func forget() {
        UserDefaults.standard.removeObject(forKey: addressKey)
        Keychain.delete()
    }
}

private enum Keychain {
    private static var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.pcode.mobile.token"]
    }

    static func read() -> String? {
        var query = item
        query[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ token: String) -> Bool {
        delete()
        var query = item
        query[kSecValueData] = Data(token.utf8)
        // Not in backups, and not carried to another phone.
        query[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func delete() { SecItemDelete(item as CFDictionary) }
}
