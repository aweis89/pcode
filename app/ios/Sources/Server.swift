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

extension Server {
    /// What Pcode.app's QR code holds: `pcode://connect?name=…&url=…&token=…`.
    init?(link: URL) {
        guard link.scheme == "pcode", link.host() == "connect",
              let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems
        else { return nil }
        func value(_ name: String) -> String {
            items.first { $0.name == name }?.value ?? ""
        }
        self.init(name: value("name"), address: value("url"), token: value("token"))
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
    /// Whether the sheet that adds a computer is open.
    var isAdding = false
    /// Whether the sheet that lists the computers is open.
    var isShowingComputers = false
    /// Computers whose token the keychain would not give now, kept for the next launch.
    private var unreadable: [Saved] = []
    private let defaults: UserDefaults
    private let tokens: Keychain

    init(defaults: UserDefaults = .standard, keychainService: String = "com.pcode.mobile.tokens") {
        self.defaults = defaults
        tokens = Keychain(service: keychainService)
        if let data = defaults.data(forKey: Self.serversKey),
           let saved = try? JSONDecoder().decode([Saved].self, from: data) {
            for item in saved {
                switch tokens.read(item.id.uuidString) {
                case .found(let token):
                    if let server = Server(
                        id: item.id, name: item.name, address: item.address, token: token) {
                        servers.append(server)
                    }
                case .missing: break
                case .unreadable: unreadable.append(item)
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
            + unreadable
        defaults.set(try? JSONEncoder().encode(saved), forKey: Self.serversKey)
        defaults.set(selected?.id.uuidString, forKey: Self.selectedKey)
    }
}

private struct Keychain {
    let service: String

    private func item(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    enum Token {
        case found(String)
        case missing
        /// It is there, but not now: the phone is locked, say.
        case unreadable
    }

    func read(_ account: String) -> Token {
        var query = item(account)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecSuccess:
            return (result as? Data).map { .found(String(decoding: $0, as: UTF8.self)) } ?? .missing
        case errSecItemNotFound: return .missing
        default: return .unreadable
        }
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
