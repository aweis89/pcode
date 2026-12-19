import CryptoKit
import Foundation
import LocalAuthentication
import Security

protocol PCodeGitHubHumanVault: Sendable {
    func save(_ token: String, account: String) async throws
    func unlock(account: String, reason: String) async throws -> String
    func remove(account: String) async throws
}

/// The ad-hoc desktop build has no application-identifier entitlement for the
/// data-protection Keychain. Store only a sealed envelope in the login Keychain.
/// Even a caller with access to that item must unlock the device-bound key.
actor PCodeGitHubHumanKeychain: PCodeGitHubHumanVault {
    private typealias Key = SecureEnclave.P256.KeyAgreement.PrivateKey
    private typealias Failure = PCodeGitHubHumanError
    private let service = "PCode.GitHubHumanReview.v1"

    private struct Envelope: Codable {
        let deviceKey: Data
        let encapsulatedKey: Data
        let ciphertext: Data
    }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func save(_ token: String, account: String) throws {
        guard #available(macOS 14, *), SecureEnclave.isAvailable,
              LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil),
              let acl = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .userPresence], nil
              ) else { throw Failure.unsupported }
        let data: Data
        do {
            let key = try Key(accessControl: acl)
            var sender = try HPKE.Sender(recipientKey: key.publicKey, ciphersuite: .P256_SHA256_AES_GCM_256,
                                         info: Data((service + account).utf8))
            let envelope = try Envelope(deviceKey: key.dataRepresentation, encapsulatedKey: sender.encapsulatedKey,
                                        ciphertext: sender.seal(Data(token.utf8)))
            data = try JSONEncoder().encode(envelope)
        } catch { throw Failure.unsupported }

        var item = query(account)
        let value = [kSecValueData as String: data]
        item[kSecValueData as String] = data
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query(account) as CFDictionary, value as CFDictionary)
        }
        guard status == errSecSuccess else { throw Failure.keychain }
    }

    func unlock(account: String, reason: String) async throws -> String {
        guard #available(macOS 14, *), SecureEnclave.isAvailable else { throw Failure.unsupported }
        var item = query(account)
        item[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else { throw Failure.keychain }

        // Do not cache the context, unlocked key or token between operations.
        let context = LAContext()
        defer { context.invalidate() }
        context.touchIDAuthenticationAllowableReuseDuration = 0
        context.localizedReason = reason
        do {
            guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else {
                throw Failure.authentication
            }
            let key = try Key(dataRepresentation: envelope.deviceKey, authenticationContext: context)
            var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: .P256_SHA256_AES_GCM_256,
                                               info: Data((service + account).utf8), encapsulatedKey: envelope.encapsulatedKey)
            return try String(decoding: recipient.open(envelope.ciphertext), as: UTF8.self)
        } catch { throw Failure.authentication }
    }

    func remove(account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain }
    }
}
