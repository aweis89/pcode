import Foundation
import LocalAuthentication
import Security

/// Touch ID unlock for the Bitwarden CLI, which has no biometric unlock of its own.
///
/// After one master-password unlock, the `bw` session key is saved in the login Keychain. The app
/// reads it back only after Touch ID succeeds, and drops it if the enrolled fingerprints changed.
///
/// Why the login Keychain and not a biometry-bound item: `SecAccessControl` with
/// `.biometryCurrentSet` needs the data-protection Keychain, which needs a keychain entitlement,
/// and Pcode.app is ad-hoc signed (`SecItemAdd` fails with -34018). The login-Keychain item's
/// default ACL trusts only the app that created it, so another process (including an agent's
/// shell running `security find-generic-password`) gets a macOS dialog asking for the login
/// keychain password instead of the key. Because an ad-hoc signature changes with every build,
/// Pcode's own first read after a rebuild shows that dialog too.
///
/// Limits: Touch ID here is enforced by this code, not by the Keychain. Code running as Pcode.app
/// itself (it isn't built with the hardened runtime, so DYLD injection is possible), or a
/// tampered `bw` binary the key is handed to, gets the key without a fingerprint.
///
/// It stores the session key, never the master password. With the CLI's `data.json` it reads the
/// vault on this Mac until `bw lock` / `bw logout`; it can't sign in to the account elsewhere.
enum PCodeBitwardenTouchID {
    static let keychainService = "com.pcode.bitwarden-unlock"
    private static let keychainAccount = "bw-session"

    /// What goes in the Keychain item: the session key plus the biometric enrollment it was
    /// saved under, so adding or removing a fingerprint invalidates it.
    struct Saved: Codable, Equatable {
        var session: String
        var domainState: Data?
    }

    static func encode(_ saved: Saved) -> Data? {
        try? JSONEncoder().encode(saved)
    }

    static func decode(_ data: Data) -> Saved? {
        guard let saved = try? JSONDecoder().decode(Saved.self, from: data), !saved.session.isEmpty else {
            return nil
        }
        return saved
    }

    /// Whether this Mac can do Touch ID right now (not, say, a closed laptop without a Touch ID keyboard).
    static var isAvailable: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    // MARK: Keychain

    private static func baseQuery(service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: keychainAccount,
        ]
    }

    /// Checks for a saved unlock by its attributes only, so it never shows a Keychain dialog.
    static func hasSaved(service: String = keychainService) -> Bool {
        var query = baseQuery(service: service)
        query[kSecReturnAttributes as String] = true
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUISkip
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func save(_ saved: Saved, service: String = keychainService) -> Bool {
        guard let data = encode(saved) else { return false }
        forget(service: service)
        var query = baseQuery(service: service)
        query[kSecValueData as String] = data
        query[kSecAttrLabel as String] = "Pcode Bitwarden unlock"
        query[kSecAttrDescription as String] = "Bitwarden CLI session key, read by Pcode after Touch ID"
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem {
            // The delete didn't take (e.g. a rebuilt app not yet trusted for the old item).
            let update = [kSecValueData as String: data] as CFDictionary
            return SecItemUpdate(baseQuery(service: service) as CFDictionary, update) == errSecSuccess
        }
        return status == errSecSuccess
    }

    static func read(service: String = keychainService) -> Saved? {
        var query = baseQuery(service: service)
        query[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else {
            return nil
        }
        return decode(data)
    }

    static func forget(service: String = keychainService) {
        SecItemDelete(baseQuery(service: service) as CFDictionary)
    }

    // MARK: Touch ID

    /// Asks for Touch ID, then returns the saved session key. Returns nil (and deletes the saved
    /// key when it is no longer valid) if Touch ID fails, is cancelled, or the enrollment changed.
    @MainActor
    static func unlockWithTouchID() async -> String? {
        guard hasSaved() else { return nil }
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else {
            return nil
        }
        context.localizedFallbackTitle = "Use Master Password"
        do {
            let ok = try await context.evaluatePolicy(
                .deviceOwnerAuthenticationWithBiometrics,
                localizedReason: "unlock Bitwarden to fill this sign-in form"
            )
            guard ok else { return nil }
        } catch {
            return nil
        }
        guard let saved = read() else { return nil }
        if let expected = saved.domainState, expected != enrollmentState(context) {
            forget()
            return nil
        }
        return saved.session
    }

    /// Saves `session` under the current fingerprint enrollment. No-op without Touch ID.
    @MainActor
    @discardableResult
    static func remember(session: String) -> Bool {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return false }
        return save(Saved(session: session, domainState: enrollmentState(context)))
    }

    /// Fingerprint-enrollment fingerprint; changes when a finger is added or removed.
    /// Valid after `canEvaluatePolicy` / `evaluatePolicy` on `context`.
    private static func enrollmentState(_ context: LAContext) -> Data? {
        if #available(macOS 15.0, *) {
            return context.domainState.biometry.stateHash
        }
        return context.evaluatedPolicyDomainState
    }
}
