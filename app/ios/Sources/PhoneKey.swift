import CryptoKit
import Foundation

/// What lets this phone in on a computer.
enum Access: Equatable {
    /// The token all phones shared, from before each had a key. Swapped for one on the
    /// first connection to a pcode that takes keys.
    case token(String)
    /// The computer's public key, and the code that lets this phone in the first time.
    case key(computer: String, code: String?)

    private struct Paired: Codable {
        let computer: String
        let code: String?
    }

    /// As the keychain has it. A token was saved bare, and never begins like JSON.
    init?(saved: String) {
        if saved.hasPrefix("{") {
            guard let paired = try? JSONDecoder().decode(Paired.self, from: Data(saved.utf8)) else { return nil }
            self = .key(computer: paired.computer, code: paired.code)
        } else {
            guard !saved.isEmpty else { return nil }
            self = .token(saved)
        }
    }

    var saved: String {
        switch self {
        case .token(let token): return token
        case .key(let computer, let code):
            let data = try? JSONEncoder().encode(Paired(computer: computer, code: code))
            return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
    }
}

/// This phone's own key, which never leaves it. `src/pcode/mobile_access.py` has the
/// computer's side, and says what is sent.
struct PhoneKey {
    private static let account = "phone-key"

    private let key: Curve25519.Signing.PrivateKey

    init(_ key: Curve25519.Signing.PrivateKey = .init()) { self.key = key }

    /// The one in the keychain, made on first use. Nil when the keychain won't give or take
    /// it now: a new one would lock this phone out everywhere.
    static func load(from keychain: Keychain = Keychain()) -> PhoneKey? {
        switch keychain.read(account) {
        case .found(let saved):
            return Data(base64Encoded: saved)
                .flatMap { try? Curve25519.Signing.PrivateKey(rawRepresentation: $0) }.map(PhoneKey.init)
        case .missing:
            let new = PhoneKey()
            let saved = new.key.rawRepresentation.base64EncodedString()
            return keychain.write(saved, for: account) ? new : nil
        case .unreadable:
            return nil
        }
    }

    var publicKey: String { key.publicKey.rawRepresentation.base64EncodedString() }

    /// The answer to a computer's challenge.
    struct Answer {
        let message: [String: String]
        /// What the computer must have signed for this phone to believe it.
        let expected: Data
    }

    func answer(
        to nonce: String, of computer: String, code: String?, name: String, own: String = Self.nonce()
    ) -> Answer? {
        func statement(_ who: String) -> Data {
            Data(["pcode mobile \(who) 1", computer, publicKey, nonce, own].joined(separator: "\n").utf8)
        }
        let signed = statement("phone")
        guard let signature = try? key.signature(for: signed) else { return nil }
        var message = [
            "type": "auth", "key": publicKey, "nonce": own, "name": name,
            "signature": signature.base64EncodedString(),
        ]
        if let code { message["code"] = Self.proof(of: code, for: signed) }
        return Answer(message: message, expected: statement("mac"))
    }

    static func nonce() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
    }

    static func proof(of secret: String, for message: Data) -> String {
        HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: Data(secret.utf8)))
            .map { String(format: "%02x", $0) }.joined()
    }

    static func isSigned(_ message: Data, _ signature: String, by key: String) -> Bool {
        guard let signature = Data(base64Encoded: signature), let key = publicKey(key) else { return false }
        return key.isValidSignature(signature, for: message)
    }

    static func publicKey(_ text: String) -> Curve25519.Signing.PublicKey? {
        Data(base64Encoded: text).flatMap { try? Curve25519.Signing.PublicKey(rawRepresentation: $0) }
    }
}
