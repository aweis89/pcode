import CryptoKit
import Foundation
import Testing
@testable import PcodeMobile

/// The values are those of `tests/test_mobile_channel.py`, which says where they are from.
struct SecureChannelTests {
    private struct Vector: Decodable {
        let prologue, first, second: String
        let hash: String?
        /// What each message holds, and how it is sent.
        let messages: [[String]]
    }

    private static func bytes(_ hex: String) -> Data {
        var rest = hex[...]
        var data = Data()
        while let byte = UInt8(rest.prefix(2), radix: 16), !rest.isEmpty {
            data.append(byte)
            rest = rest.dropFirst(2)
        }
        return data
    }

    @Test func itIsTheNoiseProtocol() throws {
        final class Here {}
        let file = try #require(Bundle(for: Here.self).url(forResource: "noise_vectors", withExtension: "json"))
        let vectors = try JSONDecoder().decode([Vector].self, from: Data(contentsOf: file))
        #expect(vectors.count == 2)
        for vector in vectors {
            let first = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.bytes(vector.first))
            let second = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.bytes(vector.second))
            let firstKey = first.publicKey.rawRepresentation, secondKey = second.publicKey.rawRepresentation
            let messages = vector.messages.map { $0.map(Self.bytes) }
            var phone = NoiseHandshake(prologue: Self.bytes(vector.prologue)), mac = phone

            phone.mixHash(firstKey)
            mac.mixHash(firstKey)
            #expect(try firstKey + phone.seal(messages[0][0]) == messages[0][1])
            #expect(try mac.open(Data(messages[0][1].dropFirst(32))) == messages[0][0])
            phone.mixHash(secondKey)
            mac.mixHash(secondKey)
            try phone.mixKey(first, secondKey)
            try mac.mixKey(second, firstKey)
            #expect(try secondKey + mac.seal(messages[1][0]) == messages[1][1])
            #expect(try phone.open(Data(messages[1][1].dropFirst(32))) == messages[1][0])
            #expect(phone.hash == mac.hash)
            if let hash = vector.hash { #expect(phone.hash == Self.bytes(hash)) }

            var (sending, receiving) = phone.split(), (hears, says) = mac.split()
            for (number, message) in messages.dropFirst(2).enumerated() {
                if number.isMultiple(of: 2) {
                    #expect(try sending.seal(message[0]) == message[1])
                    #expect(try hears.open(message[1]) == message[0])
                } else {
                    #expect(try says.seal(message[0]) == message[1])
                    #expect(try receiving.open(message[1]) == message[0])
                }
            }
        }
    }

    @Test func aMessageThatWasChangedRepeatedOrLeftOutIsNotOpened() throws {
        let key = SymmetricKey(size: .bits256)
        var writing = NoiseCipher(key: key)
        let first = try writing.seal(Data("one".utf8)), second = try writing.seal(Data("two".utf8))
        var reading = NoiseCipher(key: key)
        #expect(try reading.open(first) == Data("one".utf8))
        var repeated = reading
        #expect(throws: (any Error).self) { try repeated.open(first) }
        var changed = reading
        #expect(throws: (any Error).self) { try changed.open(Data([second[0] ^ 1]) + second.dropFirst()) }
        var skipped = NoiseCipher(key: key)
        #expect(throws: (any Error).self) { try skipped.open(second) }
        for short in [Data(), Data(count: 15)] {
            var reading = reading
            #expect(throws: (any Error).self) { try reading.open(short) }
        }
        #expect(try reading.open(second) == Data("two".utf8))
    }
}
