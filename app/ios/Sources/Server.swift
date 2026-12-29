import Foundation
import Observation
import Security

/// A computer running `pcode mobile`.
struct Server: Equatable, Identifiable {
    let id: UUID
    let name: String
    let url: URL
    var access: Access

    /// Initials for a display name, or the ends of a single word.
    var monogram: String {
        let words = name.split { $0.isWhitespace || $0 == "-" || $0 == "_" }
        if words.count > 1 {
            return (words[0].prefix(1) + words[words.count - 1].prefix(1)).uppercased()
        }
        return (name.prefix(1) + name.dropFirst().suffix(1)).uppercased()
    }

    /// Nil unless `address` is a WebSocket URL. Without a name it goes by its host.
    init?(id: UUID = UUID(), name: String = "", address: String, access: Access) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["ws", "wss"].contains(url.scheme), let host = url.host(), !host.isEmpty
        else { return nil }
        self.id = id
        self.name = name.isEmpty ? host : name
        self.url = url
        self.access = access
    }
}

extension Server {
    /// What Pcode.app's QR code holds: `pcode://connect?name=…&url=…&key=…&code=…`.
    init?(link: URL) {
        guard link.scheme == "pcode", link.host() == "connect",
              let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems
        else { return nil }
        func value(_ name: String) -> String {
            items.first { $0.name == name }?.value ?? ""
        }
        guard PhoneKey.publicKey(value("key")) != nil, !value("code").isEmpty else { return nil }
        self.init(
            name: value("name"), address: value("url"),
            access: Access(computer: value("key"), code: value("code")))
    }
}

/// The computers this phone knows, and the one it is connected to. Names and addresses
/// are preferences; what lets it in is in the keychain.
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
    /// Computers whose access the keychain would not give yet.
    private var unreadable: [Saved] = []
    private let defaults: UserDefaults
    private let keychain: Keychain

    init(defaults: UserDefaults = .standard, keychain: Keychain = Keychain()) {
        self.defaults = defaults
        self.keychain = keychain
        if let data = defaults.data(forKey: Self.serversKey),
           let saved = try? JSONDecoder().decode([Saved].self, from: data) {
            unreadable = saved
            readKeychain()
        }
    }

    /// Read what the keychain would not give before. iOS can start the app while the phone
    /// is still locked.
    func readKeychain() {
        guard !unreadable.isEmpty else { return }
        let waiting = unreadable
        unreadable = []
        for item in waiting {
            switch keychain.read(item.id.uuidString) {
            case .found(let saved):
                if let access = Access(saved: saved), let server = Server(
                    id: item.id, name: item.name, address: item.address, access: access) {
                    servers.append(server)
                } else {
                    // It lets nobody in, so it has to be added again.
                    keychain.delete(item.id.uuidString)
                }
            case .missing: break
            case .unreadable: unreadable.append(item)
            }
        }
        guard selected == nil else { return }
        let wanted = defaults.string(forKey: Self.selectedKey)
        selected = servers.first { $0.id.uuidString == wanted } ?? servers.first
    }

    /// The app's store, with what `make ios-run` and `make ios-device` pass in the
    /// environment, so there is nothing to type.
    static func launched() -> ServerStore {
        let store = ServerStore()
        #if DEBUG
        if let link = ProcessInfo.processInfo.environment["PCODE_MOBILE_LINK"],
           let server = URL(string: link).flatMap(Server.init(link:)) {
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
    /// the keychain refused it.
    func add(_ server: Server) -> Bool {
        guard keychain.write(server.access.saved, for: server.id.uuidString) else { return false }
        if let index = servers.firstIndex(where: { $0.url == server.url }) {
            keychain.delete(servers[index].id.uuidString)
            servers[index] = server
        } else {
            servers.append(server)
        }
        for old in unreadable where old.address == server.url.absoluteString {
            keychain.delete(old.id.uuidString)
        }
        unreadable.removeAll { $0.address == server.url.absoluteString }
        selected = server
        save()
        return true
    }

    /// Remember what lets this phone in from now on, for a computer that is still here.
    func update(_ server: Server) -> Bool {
        guard let index = servers.firstIndex(where: { $0.id == server.id }),
              keychain.write(server.access.saved, for: server.id.uuidString) else { return false }
        servers[index] = server
        if selected?.id == server.id { selected = server }
        return true
    }

    func select(_ id: UUID) {
        guard let server = servers.first(where: { $0.id == id }) else { return }
        selected = server
        save()
    }

    func remove(_ server: Server) {
        keychain.delete(server.id.uuidString)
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

struct Keychain {
    var service = "com.pcode.mobile.tokens"
    var copy: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching

    private func item(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    enum Value {
        case found(String)
        case missing
        /// It is there, but not now: the phone is locked, say.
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
        // Not in backups, and not carried to another phone.
        query[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    func delete(_ account: String) { SecItemDelete(item(account) as CFDictionary) }
}
