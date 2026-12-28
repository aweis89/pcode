import Foundation

/// pcode's user preferences file, found as `pcode.preferences.config_dir` finds it.
enum Preferences {
    /// Posted on the main queue after `set` saves.
    static let didChange = Notification.Name("PcodePreferencesDidChange")

    static func url(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let dir = environment["PCODE_CONFIG_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: (dir as NSString).expandingTildeInPath).appendingPathComponent("preferences.json")
        }
        let base = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".config")
        return URL(fileURLWithPath: base).appendingPathComponent("pcode/preferences.json")
    }

    static func load(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: Any] {
        guard let data = try? Data(contentsOf: url(environment: environment)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    static func set(
        _ key: String,
        value: Any?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let target = url(environment: environment)
        let dir = target.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let lockPath = target.path + ".lock"
        let lockFD = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard lockFD >= 0 else { return }
        defer { close(lockFD) }
        guard flock(lockFD, LOCK_EX) == 0 else { return }
        defer { flock(lockFD, LOCK_UN) }

        var prefs: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: target.path) {
            // Abort if an existing file cannot be read or parsed so we never wipe user prefs.
            guard let existing = try? Data(contentsOf: target),
                  let parsed = try? JSONSerialization.jsonObject(with: existing) as? [String: Any]
            else { return }
            prefs = parsed
        }
        if let value {
            prefs[key] = value
        } else {
            prefs.removeValue(forKey: key)
        }
        guard let data = try? JSONSerialization.data(
            withJSONObject: prefs,
            options: [.prettyPrinted, .sortedKeys]
        ) else { return }
        var payload = data
        payload.append(0x0A)
        let tempURL = dir.appendingPathComponent(".preferences.\(UUID().uuidString).tmp")
        let tempFD = open(tempURL.path, O_CREAT | O_WRONLY | O_TRUNC, 0o600)
        guard tempFD >= 0 else { return }
        let written: Bool = payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var remaining = raw.count
            var offset = 0
            while remaining > 0 {
                let n = Darwin.write(tempFD, base.advanced(by: offset), remaining)
                if n <= 0 { return false }
                offset += n
                remaining -= n
            }
            return true
        }
        close(tempFD)
        if written {
            _ = rename(tempURL.path, target.path)
            DispatchQueue.main.async { NotificationCenter.default.post(name: didChange, object: nil) }
        } else {
            try? FileManager.default.removeItem(at: tempURL)
        }
    }
}
