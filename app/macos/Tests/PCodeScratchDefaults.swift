import Foundation

/// A throwaway `UserDefaults` suite for one test that stays out of
/// `~/Library/Preferences`.
///
/// A plain `UserDefaults(suiteName: "x.<UUID>")` leaks even with
/// `removePersistentDomain(forName:)` in a `defer`: that empties the domain,
/// but cfprefsd still (re)writes an empty `~/Library/Preferences/x.<UUID>.plist`,
/// sometimes long after the test has deleted it, and `defaults domains` lists
/// every one of those. CFPreferences treats an absolute-path suite name as the
/// plist's own location, so these suites live under `$TMPDIR` instead, where a
/// late write by cfprefsd is harmless and the OS cleans up anyway.
///
///     let scratch = PCodeScratchDefaults("typography")
///     defer { scratch.remove() }
///     let defaults = scratch.defaults
final class PCodeScratchDefaults {
    static let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("pcode-tests-defaults", isDirectory: true)

    let suiteName: String
    let defaults: UserDefaults

    init(_ name: String) {
        try? FileManager.default.createDirectory(
            at: Self.directory, withIntermediateDirectories: true)
        suiteName = Self.directory
            .appendingPathComponent("\(name).\(UUID().uuidString)").path
        defaults = UserDefaults(suiteName: suiteName)!
    }

    func remove() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(atPath: suiteName + ".plist")
    }
}
