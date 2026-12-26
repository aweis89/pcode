import Foundation

/// Which install of the app this is.
enum AppIdentity {
    static let productionBundleID = "com.pcode.terminal"

    /// A filename-safe tag for a non-production bundle ID (`com.pcode.terminal.dev`
    /// gives `dev`), or nil for the real app. Per-app sockets use it so a second
    /// install never takes over the real Pcode.app's.
    static func sanitizedBundleSuffix(_ bundleIdentifier: String?) -> String? {
        guard let raw = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              raw != productionBundleID
        else { return nil }
        let stripped = raw.hasPrefix(productionBundleID + ".")
            ? String(raw.dropFirst(productionBundleID.count + 1))
            : raw
        let safe = stripped.map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")) ? ch : "_"
        }
        let result = String(safe)
        return result.isEmpty ? nil : String(result.prefix(32))
    }
}
