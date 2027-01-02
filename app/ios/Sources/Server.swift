import Foundation
import Observation
import Security

/// A computer running `pcode mobile`.
struct Server: Equatable, Identifiable {
    private(set) var id: UUID
    let name: String
    /// Where it is, at least one: the direct ways first, then through a relay.
    private(set) var addresses: [URL]
    var access: Access

    var url: URL { addresses[0] }
    var hasRelay: Bool { addresses.contains(where: Self.isRelay) }

    /// As `phone_url` in `src/pcode/mobile_relay.py` makes one.
    static func isRelay(_ url: URL) -> Bool { url.path().hasPrefix("/phone/") }

    private static func address(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["ws", "wss"].contains(url.scheme), let host = url.host(), !host.isEmpty else { return nil }
        return url
    }

    /// The most direct ways that are kept: each that doesn't work takes a moment to find out.
    private static let maxDirect = 3

    /// Where the computer says it is, over a connection to `current`. Its relays are those it
    /// names. Direct ways that it doesn't name stay, as it can't know all of them.
    mutating func learn(_ texts: [String], over current: URL?) {
        let given = texts.compactMap(Self.address)
        guard !given.isEmpty else { return }
        let direct = ([current].compactMap { $0 } + given + addresses).filter { !Self.isRelay($0) }
        addresses = Array(Self.ordered(direct).prefix(Self.maxDirect)) + Self.ordered(given.filter(Self.isRelay))
    }

    private static func ordered(_ addresses: [URL]) -> [URL] {
        var seen = Set<URL>()
        let unique = addresses.filter { seen.insert($0).inserted }
        return unique.filter { !isRelay($0) } + unique.filter(isRelay)
    }

    /// By its key alone: another computer can have taken over an address.
    func isSameComputer(as other: Server) -> Bool { access.computer == other.access.computer }

    /// This one in the place of `other`, with what is kept here by its ID.
    func replacing(_ other: Server) -> Server {
        var replacement = self
        replacement.id = other.id
        return replacement
    }

    /// This one, also at the addresses of `other`.
    func merged(with other: Server) -> Server {
        var merged = self
        merged.addresses = Self.ordered(addresses + other.addresses)
        return merged
    }

    /// Initials for a display name, or the ends of a single word.
    var monogram: String {
        let words = name.split { $0.isWhitespace || $0 == "-" || $0 == "_" }
        if words.count > 1 {
            return (words[0].prefix(1) + words[words.count - 1].prefix(1)).uppercased()
        }
        return (name.prefix(1) + name.dropFirst().suffix(1)).uppercased()
    }

    /// Nil unless `address` is a WebSocket URL, and `others` where else it is. Without a name
    /// it goes by its host.
    init?(id: UUID = UUID(), name: String = "", address: String, others: [String] = [], access: Access) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = Self.address(address), let host = url.host() else { return nil }
        self.id = id
        self.name = name.isEmpty ? host : name
        addresses = Self.ordered([url] + others.compactMap(Self.address))
        self.access = access
    }
}

extension Server {
    /// What Pcode.app's QR code holds: `pcode://connect?name=…&url=…&key=…&code=…`,
    /// and `relay=…` when it can be reached through one too.
    init?(link: URL) {
        guard link.scheme == "pcode", link.host() == "connect",
              let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems
        else { return nil }
        func value(_ name: String) -> String {
            items.first { $0.name == name }?.value ?? ""
        }
        guard PhoneKey.publicKey(value("key")) != nil, !value("code").isEmpty else { return nil }
        self.init(
            name: value("name"), address: value("url"), others: [value("relay")],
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
        /// Nil from an app that knew one address of each.
        var others: [String]?
    }

    private static let serversKey = "servers"
    private static let selectedKey = "selectedServer"

    private(set) var servers: [Server] = []
    private(set) var selected: Server?

    /// Changes when the app has to connect anew: to another computer, or with a new code.
    struct Selection: Equatable {
        var id: UUID?
        var additions = 0
    }

    var selection: Selection { Selection(id: selected?.id, additions: additions) }
    private var additions = 0
    @ObservationIgnored var onRemove: (UUID) -> Void = { _ in }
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
                    id: item.id, name: item.name, address: item.address, others: item.others ?? [],
                    access: access) {
                    servers.append(server)
                } else {
                    // It lets nobody in, so it has to be added again.
                    keychain.delete(item.id.uuidString)
                }
            case .missing: break
            case .unreadable: unreadable.append(item)
            }
        }
        var wanted = defaults.string(forKey: Self.selectedKey)
        let before = servers.count
        // An app that knew one address of each had a computer twice that has two.
        for server in servers {
            guard let kept = servers.first(where: { $0.isSameComputer(as: server) }), kept.id != server.id
            else { continue }
            // The one with a direct address was there first, and has the computer's own name.
            let (first, second) = Self.isDirect(server) && !Self.isDirect(kept) ? (server, kept) : (kept, server)
            servers.removeAll { $0.id == second.id }
            servers = servers.map { $0.id == first.id ? first.merged(with: second) : $0 }
            if wanted == second.id.uuidString { wanted = first.id.uuidString }
            if selected?.id == second.id { selected = first }
            keychain.delete(second.id.uuidString)
        }
        if let id = selected?.id { selected = servers.first { $0.id == id } }
        defer { if servers.count < before { save() } }
        guard selected == nil else { return }
        selected = servers.first { $0.id.uuidString == wanted } ?? servers.first
    }

    private static func isDirect(_ server: Server) -> Bool { !Server.isRelay(server.url) }

    /// The app's store, with what `make ios-run` and `make ios-device` pass in the
    /// environment, so there is nothing to type.
    static func launched() -> ServerStore {
        let store = ServerStore()
        #if DEBUG || PCODE_LOCAL_INSTALL
        // Only local `simctl`/`devicectl` installs pass launch environment variables.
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

    /// The one that adding `server` replaces: the same computer, or else what was at its address.
    func replaced(by server: Server) -> Server? {
        servers.first { $0.isSameComputer(as: server) } ?? servers.first { $0.url == server.url }
    }

    /// Save `server` and switch to it, in place of the one it replaces. False when the
    /// keychain refused it.
    func add(_ server: Server) -> Bool {
        let old = replaced(by: server)
        // Messages that wait are for the computer with this ID.
        let server = old.map { $0.isSameComputer(as: server) ? server.replacing($0) : server } ?? server
        guard keychain.write(server.access.saved, for: server.id.uuidString) else { return false }
        if let old, let index = servers.firstIndex(where: { $0.id == old.id }) {
            if old.id != server.id { keychain.delete(old.id.uuidString) }
            servers[index] = server
        } else {
            servers.append(server)
        }
        for old in unreadable where old.address == server.url.absoluteString {
            keychain.delete(old.id.uuidString)
        }
        unreadable.removeAll { $0.address == server.url.absoluteString }
        selected = server
        additions += 1
        save()
        return true
    }

    /// Remember what lets this phone in from now on, for a computer that is still here.
    func update(_ server: Server) -> Bool {
        guard let index = servers.firstIndex(where: { $0.id == server.id }),
              keychain.write(server.access.saved, for: server.id.uuidString) else { return false }
        servers[index] = server
        if selected?.id == server.id { selected = server }
        save()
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
        onRemove(server.id)
    }

    private func save() {
        let saved = servers.map { server in
            Saved(
                id: server.id, name: server.name, address: server.url.absoluteString,
                others: server.addresses.dropFirst().map(\.absoluteString))
        } + unreadable
        defaults.set(try? JSONEncoder().encode(saved), forKey: Self.serversKey)
        // Else it is one of those that can't be read yet.
        guard selected != nil || unreadable.isEmpty else { return }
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
