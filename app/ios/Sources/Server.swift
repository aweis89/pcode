import Foundation
import Observation
import Security

/// A computer running `pcode mobile`.
struct Server: Equatable, Identifiable {
    static let defaultAddress = "ws://127.0.0.1:8790"

    let id: UUID
    let name: String
    let url: URL
    let token: String

    /// Nil unless `address` is a WebSocket URL and there is a token. Without a name it
    /// goes by its host.
    init?(id: UUID = UUID(), name: String = "", address: String, token: String) {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["ws", "wss"].contains(url.scheme), let host = url.host(), !token.isEmpty
        else { return nil }
        self.id = id
        self.name = name.isEmpty ? host : name
        self.url = url
        self.token = token
    }
}

/// The computers this phone knows, and the one it is connected to. Names and addresses
/// are preferences; tokens are in the keychain.
@MainActor @Observable
final class ServerStore {
    private struct Saved: Codable {
        let id: UUID
        let name: String
        let address: String
    }

    private static let serversKey = "servers"
    private static let selectedKey = "selectedServer"

    private(set) var servers: [Server] = []
    private(set) var selected: Server?
    private let defaults: UserDefaults
    private let tokens: Keychain

    init(defaults: UserDefaults = .standard, keychainService: String = "com.pcode.mobile.tokens") {
        self.defaults = defaults
        tokens = Keychain(service: keychainService)
        if let data = defaults.data(forKey: Self.serversKey),
           let saved = try? JSONDecoder().decode([Saved].self, from: data) {
            servers = saved.compactMap { item in
                tokens.read(item.id.uuidString).flatMap {
                    Server(id: item.id, name: item.name, address: item.address, token: $0)
                }
            }
        }
        let wanted = defaults.string(forKey: Self.selectedKey)
        selected = servers.first { $0.id.uuidString == wanted } ?? servers.first
    }

    /// The app's store, with what `make ios-run` and `make ios-device` pass in the
    /// environment, so there is nothing to type.
    static func launched() -> ServerStore {
        let store = ServerStore()
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if let token = environment["PCODE_MOBILE_TOKEN"],
           let server = Server(
               name: environment["PCODE_MOBILE_NAME"] ?? "",
               address: environment["PCODE_MOBILE_URL"] ?? Server.defaultAddress, token: token) {
            #if targetEnvironment(simulator)
            // Only for this launch: a test's server is gone by the next one.
            store.servers = [server]
            store.selected = server
            #else
            // A phone's app is next opened from its Home Screen, without them.
            _ = store.add(server)
            #endif
        }
        #endif
        return store
    }

    /// Save `server` and switch to it, in place of one with the same address. False when
    /// the keychain refused the token.
    func add(_ server: Server) -> Bool {
        guard tokens.write(server.token, for: server.id.uuidString) else { return false }
        if let index = servers.firstIndex(where: { $0.url == server.url }) {
            tokens.delete(servers[index].id.uuidString)
            servers[index] = server
        } else {
            servers.append(server)
        }
        selected = server
        save()
        return true
    }

    func select(_ id: UUID) {
        guard let server = servers.first(where: { $0.id == id }) else { return }
        selected = server
        save()
    }

    func remove(_ server: Server) {
        tokens.delete(server.id.uuidString)
        servers.removeAll { $0.id == server.id }
        if selected?.id == server.id { selected = servers.first }
        save()
    }

    private func save() {
        let saved = servers.map { Saved(id: $0.id, name: $0.name, address: $0.url.absoluteString) }
        defaults.set(try? JSONEncoder().encode(saved), forKey: Self.serversKey)
        defaults.set(selected?.id.uuidString, forKey: Self.selectedKey)
    }
}

private struct Keychain {
    let service: String

    private func item(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    func read(_ account: String) -> String? {
        var query = item(account)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func write(_ token: String, for account: String) -> Bool {
        delete(account)
        var query = item(account)
        query[kSecValueData] = Data(token.utf8)
        // Not in backups, and not carried to another phone.
        query[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    func delete(_ account: String) { SecItemDelete(item(account) as CFDictionary) }
}
