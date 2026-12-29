import CryptoKit
import Foundation
import Testing
@testable import PcodeMobile

/// `test_the_iphone_app_signs_the_same` in tests/test_mobile_access.py has the same values.
struct PhoneKeyTests {
    private static func key(_ byte: UInt8) throws -> Curve25519.Signing.PrivateKey {
        try .init(rawRepresentation: Data(repeating: byte, count: 32))
    }

    private static let session = Data(repeating: 3, count: 32)
    private static let phoneSigned =
        "1MJ2PQHMkd4LmN1FXSjmNt9W2DLxNqJmJTrxCv43DuCdPqVbs1obDFArIgnrS8YKZOj0IjcdUa4IaLTCBpk3AQ=="
    private static let macSigned =
        "WKHiGORmel9oqyrOQ9Ngsz2soZYzOAyH/owjkzKusfCaTu1yNBhGcJkGPx7I9+0Nsl/5X42p9hWH5AdBCAAJBw=="
    private static let checkSigned =
        "6My4mZcYwHXHrpoHxoET9ebVBrdDTRyYvI/ny9qtIqi+PghhJNH4mF/GpqXJ+p4yyuXBH2hQUb1xDlZqgAHQDQ=="

    @Test func bothSidesSignTheSame() throws {
        let mac = try Self.key(1).publicKey.rawRepresentation.base64EncodedString()
        let phone = PhoneKey(try Self.key(2))
        let scanned = Access(computer: mac, code: "secret")
        let message = try #require(phone.introduction(in: Self.session, to: scanned, name: "iPhone"))
        #expect(message["code"] == "bb74b735255750643c8429ad6349f3e00b60e0fcc975924d4e3325bbd02c97e1")
        let macSaid = PhoneKey.statement("mac", in: Self.session, mac)
        #expect(PhoneKey.isSigned(macSaid, Self.macSigned, by: mac))
        #expect(!PhoneKey.isSigned(macSaid, Self.phoneSigned, by: mac))
        // CryptoKit signs differently each time, so its own signature is checked by the key.
        let phoneSaid = PhoneKey.statement("phone", in: Self.session, mac, phone.publicKey)
        #expect(PhoneKey.isSigned(phoneSaid, Self.phoneSigned, by: phone.publicKey))
        #expect(PhoneKey.isSigned(phoneSaid, message["signature"] ?? "", by: phone.publicKey))
        let known = phone.introduction(in: Self.session, to: Access(computer: mac), name: "iPhone")
        #expect(known?.keys.sorted() == ["key", "name", "signature", "type"])
    }

    @Test func aScannedCodeIsAComputer() throws {
        let mac = try Self.key(1).publicKey.rawRepresentation.base64EncodedString()
        let key = try #require(mac.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        let link = "pcode://connect?name=Aaron%27s%20Mac%2B&url=ws%3A%2F%2Fa.example.ts.net%3A8790"
        let server = try #require(URL(string: "\(link)&key=\(key)&code=a-_b").flatMap(Server.init(link:)))
        #expect(server.name == "Aaron's Mac+" && server.access == Access(computer: mac, code: "a-_b"))
        #expect(server.url.absoluteString == "ws://a.example.ts.net:8790")
        let both = "\(link)&relay=wss%3A%2F%2Frelay.example.com%2Fphone%2Fk&key=\(key)&code=c"
        #expect(URL(string: both).flatMap(Server.init(link:))?.addresses.map(\.absoluteString)
            == ["ws://a.example.ts.net:8790", "wss://relay.example.com/phone/k"])
        for bad in [
            "\(link)&token=t", "\(link)&key=\(key)", "\(link)&key=AAAA&code=c",
            "pcode://other?url=ws%3A%2F%2Fa&key=\(key)&code=c",
            "pcode://connect?url=http%3A%2F%2Fa&key=\(key)&code=c",
        ] {
            let url = try #require(URL(string: bad))
            #expect(Server(link: url) == nil, "\(bad)")
        }
    }

    @Test func onlyTheComputerItKnowsIsAvailable() throws {
        let mac = try Self.key(1).publicKey.rawRepresentation.base64EncodedString()
        let other = try Self.key(2).publicKey.rawRepresentation.base64EncodedString()
        let answer = "This phone isn't connected to pcode here. \(Self.checkSigned)\n"
        #expect(Machines.read(answer, to: "abc", computer: mac) == .answered)
        #expect(Machines.read(answer, to: "abc", computer: other) == .refused)
        #expect(Machines.read("<html>", to: "abc", computer: mac) == .failed(NoAnswer.notPcode))
    }

    @Test func whatLetsItInIsSaved() {
        for access in [Access(computer: "k", code: "c"), Access(computer: "k")] {
            #expect(Access(saved: access.saved) == access)
        }
        #expect(Access(saved: "") == nil && Access(saved: "{") == nil)
    }

    /// The token phones once shared lets nobody in, so its computer is added again.
    @MainActor @Test func aComputerSavedWithATokenIsForgotten() throws {
        let suite = "test-\(UUID().uuidString)", keychain = Keychain(service: suite)
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = try #require(Server(address: "ws://home", access: Access(computer: "k")))
        #expect(ServerStore(defaults: defaults, keychain: keychain).add(server))
        #expect(keychain.write("a-_b", for: server.id.uuidString))
        #expect(ServerStore(defaults: defaults, keychain: keychain).servers.isEmpty)
        guard case .missing = keychain.read(server.id.uuidString) else { return #expect(Bool(false), "still there") }
    }

    @MainActor @Test func aLockedPhoneReadsItsComputersOnceItIsUnlocked() throws {
        let suite = "test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var isLocked = false
        let keychain = Keychain(service: suite) { isLocked ? errSecInteractionNotAllowed : SecItemCopyMatching($0, $1) }
        func open() -> ServerStore { ServerStore(defaults: defaults, keychain: keychain) }
        let home = try #require(Server(address: "ws://home", access: Access(computer: "h")))
        let work = try #require(Server(address: "ws://work", access: Access(computer: "w")))
        let first = open()
        #expect(first.add(home) && first.add(work))
        #expect(PhoneKey.load(from: keychain) != nil)

        isLocked = true
        #expect(PhoneKey.load(from: keychain) == nil)
        let store = open()
        store.readKeychain()
        #expect(store.servers.isEmpty && store.selected == nil)
        isLocked = false
        store.readKeychain()
        #expect(store.servers == [home, work] && store.selected == work)

        // Added again before it could be read, it is still one computer.
        isLocked = true
        let again = try #require(Server(address: "ws://home", access: Access(computer: "h", code: "c")))
        #expect(open().add(again))
        isLocked = false
        #expect(Set(open().servers.map(\.id)) == [again.id, work.id])
        for account in [again.id.uuidString, work.id.uuidString, "phone-key"] { keychain.delete(account) }
    }

    @Test func thePhoneKeepsItsKey() throws {
        let keychain = Keychain(service: "test-\(UUID().uuidString)")
        defer { keychain.delete("phone-key") }
        let first = try #require(PhoneKey.load(from: keychain))
        #expect(PhoneKey.load(from: keychain)?.publicKey == first.publicKey)
    }
}
