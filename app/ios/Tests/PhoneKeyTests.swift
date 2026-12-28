import CryptoKit
import Foundation
import Testing
@testable import PcodeMobile

/// `test_the_iphone_app_signs_the_same` in tests/test_mobile_access.py has the same values.
struct PhoneKeyTests {
    private static func key(_ byte: UInt8) throws -> Curve25519.Signing.PrivateKey {
        try .init(rawRepresentation: Data(repeating: byte, count: 32))
    }

    private static func nonce(_ byte: UInt8) -> String {
        Data(repeating: byte, count: 32).base64EncodedString()
    }

    private static let phoneSigned =
        "yKVa/N/TeoG0mGCFYbm/pt56RNTA35VcfsXnP6+tssUGMvWt9YjJXkHpWg1zTDVLvvvm87Dcs54JmGSrHIQIBA=="
    private static let macSigned =
        "hdr66g1f63x7ACmnHad/TSYjD0bvSKcflcLb28WbSQhtjpyTl3+IL/YhQ47WDt6Hei5VRT91fCDu4aSPw3r0Dg=="
    private static let checkSigned =
        "6My4mZcYwHXHrpoHxoET9ebVBrdDTRyYvI/ny9qtIqi+PghhJNH4mF/GpqXJ+p4yyuXBH2hQUb1xDlZqgAHQDQ=="

    @Test func bothSidesSignTheSame() throws {
        let mac = try Self.key(1).publicKey.rawRepresentation.base64EncodedString()
        let phone = PhoneKey(try Self.key(2))
        let answer = try #require(phone.answer(
            to: Self.nonce(3), of: mac, code: "secret", name: "iPhone", own: Self.nonce(4)))
        #expect(answer.message["code"] == "50a93b66603503c1b98a4656039ee5d0dcf9283c8217c709b5752c418caa1a17")
        #expect(PhoneKey.isSigned(answer.expected, Self.macSigned, by: mac))
        #expect(!PhoneKey.isSigned(answer.expected, Self.phoneSigned, by: mac))
        // CryptoKit signs differently each time, so its own signature is checked by the key.
        let parts = ["pcode mobile phone 1", mac, phone.publicKey, Self.nonce(3), Self.nonce(4)]
        let signed = Data(parts.joined(separator: "\n").utf8)
        #expect(PhoneKey.isSigned(signed, Self.phoneSigned, by: phone.publicKey))
        #expect(PhoneKey.isSigned(signed, answer.message["signature"] ?? "", by: phone.publicKey))
        let known = try #require(phone.answer(to: Self.nonce(3), of: mac, code: nil, name: "iPhone"))
        #expect(known.message["code"] == nil && known.message["nonce"] != Self.nonce(4))
    }

    @Test func aScannedCodeIsAComputer() throws {
        let mac = try Self.key(1).publicKey.rawRepresentation.base64EncodedString()
        let key = try #require(mac.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        let link = "pcode://connect?name=Aaron%27s%20Mac%2B&url=ws%3A%2F%2Fa.example.ts.net%3A8790"
        let server = try #require(URL(string: "\(link)&key=\(key)&code=a-_b").flatMap(Server.init(link:)))
        #expect(server.name == "Aaron's Mac+" && server.access == .key(computer: mac, code: "a-_b"))
        #expect(server.url.absoluteString == "ws://a.example.ts.net:8790")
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
        let answer = "Wrong or missing token. \(Self.checkSigned)\n"
        #expect(Machines.read(answer, to: "abc", access: .key(computer: mac, code: nil)) == .answered)
        #expect(Machines.read(answer, to: "abc", access: .key(computer: other, code: nil)) == .refused)
        #expect(Machines.read("<html>", to: "abc", access: .token("secret")) == .failed(NoAnswer.notPcode))
        // One connected before phones had keys.
        let proof = "523892e247254cf47848b5be211c0df1944fb4fbfec87c46524a723ba144cbd2"
        let old = "Wrong or missing token. \(proof)\n"
        #expect(Machines.read(old, to: "abc", access: .token("secret")) == .answered)
        #expect(Machines.read(old, to: "abc", access: .token("old")) == .refused)
    }

    @Test func whatLetsItInIsSavedAndATokenFromBeforeIsRead() {
        for access in [Access.token("a-_b"), .key(computer: "k", code: "c"), .key(computer: "k", code: nil)] {
            #expect(Access(saved: access.saved) == access)
        }
        #expect(Access(saved: "") == nil && Access(saved: "{") == nil)
    }

    @Test func thePhoneKeepsItsKey() throws {
        let keychain = Keychain(service: "test-\(UUID().uuidString)")
        defer { keychain.delete("phone-key") }
        let first = try #require(PhoneKey.load(from: keychain))
        #expect(PhoneKey.load(from: keychain)?.publicKey == first.publicKey)
    }
}
