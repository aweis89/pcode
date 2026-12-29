import CryptoKit
import Foundation

/// One direction of an encrypted channel. Messages are numbered, so one that was changed,
/// repeated or left out can't be opened.
struct NoiseCipher {
    private let key: SymmetricKey
    private var count: UInt64 = 0

    init(key: SymmetricKey) { self.key = key }

    private mutating func nonce() throws -> ChaChaPoly.Nonce {
        defer { count += 1 }
        return try ChaChaPoly.Nonce(data: Data(count: 4) + withUnsafeBytes(of: count.littleEndian) { Data($0) })
    }

    mutating func seal(_ message: Data, context: Data = Data()) throws -> Data {
        let box = try ChaChaPoly.seal(message, using: key, nonce: nonce(), authenticating: context)
        // A copy: the box's parts are slices, whose first index isn't 0.
        return Data(box.ciphertext) + box.tag
    }

    mutating func open(_ sealed: Data, context: Data = Data()) throws -> Data {
        let box = try ChaChaPoly.SealedBox(
            nonce: nonce(), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
        return try ChaChaPoly.open(box, using: key, authenticating: context)
    }
}

/// What both sides mix in step: the SymmetricState of the Noise Protocol, for
/// Noise_NN_25519_ChaChaPoly_SHA256. `src/pcode/mobile_channel.py` says how it is used.
struct NoiseHandshake {
    static let prologue = Data("pcode mobile 1".utf8)
    static let keyBytes = 32

    private(set) var hash: Data
    private var chain: Data
    private var cipher: NoiseCipher?

    init(prologue: Data = Self.prologue) {
        // The name is as long as a hash, so it stands for its own.
        hash = Data("Noise_NN_25519_ChaChaPoly_SHA256".utf8)
        chain = hash
        mixHash(prologue)
    }

    mutating func mixHash(_ data: Data) { hash = Data(SHA256.hash(data: hash + data)) }

    private func derive(_ secret: Data) -> (Data, Data) {
        func mac(_ message: Data, _ key: Data) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
        }
        let extracted = mac(secret, chain)
        let first = mac(Data([1]), extracted)
        return (first, mac(first + [2], extracted))
    }

    mutating func mixKey(_ own: Curve25519.KeyAgreement.PrivateKey, _ other: Data) throws {
        let secret = try own.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: other))
        let (next, key) = derive(secret.withUnsafeBytes { Data($0) })
        chain = next
        cipher = NoiseCipher(key: SymmetricKey(data: key))
    }

    mutating func seal(_ message: Data) throws -> Data {
        let sealed = try cipher?.seal(message, context: hash) ?? message
        mixHash(sealed)
        return sealed
    }

    mutating func open(_ sealed: Data) throws -> Data {
        let message = try cipher?.open(sealed, context: hash) ?? sealed
        mixHash(sealed)
        return message
    }

    /// For what the side that began sends, and for what the other does.
    func split() -> (NoiseCipher, NoiseCipher) {
        let (first, second) = derive(Data())
        return (NoiseCipher(key: SymmetricKey(data: first)), NoiseCipher(key: SymmetricKey(data: second)))
    }
}

/// A connection that only this phone and the computer can read, whoever passes it on.
@MainActor
final class SecureChannel {
    /// Why there is none, when trying again would end the same way.
    enum Refusal: Error {
        /// The computer this phone knows doesn't know this phone.
        case refused
        /// It is not that computer, or can't prove it.
        case stranger
        /// It is a pcode from before this was encrypted.
        case incompatible
    }

    private struct Step: Decodable {
        let type: String
        let signature: String?
    }

    private let socket: URLSessionWebSocketTask
    private var reading: NoiseCipher
    private var writing: NoiseCipher

    private init(over socket: URLSessionWebSocketTask, reading: NoiseCipher, writing: NoiseCipher) {
        (self.socket, self.reading, self.writing) = (socket, reading, writing)
    }

    /// Agree on keys over `socket`, and have each side prove who it is. Nothing about this
    /// phone is sent before the computer did.
    static func open(
        over socket: URLSessionWebSocketTask, as key: PhoneKey, to access: Access, name: String
    ) async throws -> SecureChannel {
        var shake = NoiseHandshake()
        let own = Curve25519.KeyAgreement.PrivateKey()
        shake.mixHash(own.publicKey.rawRepresentation)
        try await socket.send(.data(own.publicKey.rawRepresentation + shake.seal(Data())))
        guard case .data(let answer) = try await socket.receive() else { throw Refusal.incompatible }
        let channel: SecureChannel
        do {
            let other = Data(answer.prefix(NoiseHandshake.keyBytes))
            shake.mixHash(other)
            try shake.mixKey(own, other)
            guard try shake.open(Data(answer.dropFirst(NoiseHandshake.keyBytes))).isEmpty else {
                throw Refusal.stranger
            }
            let (writing, reading) = shake.split()
            channel = SecureChannel(over: socket, reading: reading, writing: writing)
        } catch {
            throw Refusal.stranger
        }

        let proof = try await channel.step()
        guard proof.type == "mac", let signature = proof.signature,
              PhoneKey.isSigned(PhoneKey.statement("mac", in: shake.hash, access.computer), signature, by: access.computer)
        else { throw Refusal.stranger }
        guard let introduction = key.introduction(in: shake.hash, to: access, name: name) else { throw Refusal.refused }
        channel.send(introduction)
        guard try await channel.step().type == "welcome" else { throw Refusal.refused }
        return channel
    }

    private func step() async throws -> Step {
        let message = try await opened()
        guard let step = try? JSONDecoder().decode(Step.self, from: message) else { throw Refusal.stranger }
        return step
    }

    /// The next message, unpacked. Only for once the computer proved who it is: a small one
    /// can unpack to more than this phone can hold.
    func receive() async throws -> Data { try Self.unpacked(await opened()) }

    /// A longer message comes as a zero byte, then raw deflate (`pack` in `mobile_channel.py`).
    nonisolated static func unpacked(_ message: Data) throws -> Data {
        guard message.first == 0 else { return message }
        return try (Data(message.dropFirst()) as NSData).decompressed(using: .zlib) as Data
    }

    private func opened() async throws -> Data {
        guard case .data(let sealed) = try await socket.receive() else { throw URLError(.badServerResponse) }
        return try reading.open(sealed)
    }

    /// In the order they are numbered: nothing may wait between the two.
    func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message),
              let sealed = try? writing.seal(data) else { return }
        // A failed send also ends `receive`, which reports it and reconnects.
        socket.send(.data(sealed)) { _ in }
    }
}
