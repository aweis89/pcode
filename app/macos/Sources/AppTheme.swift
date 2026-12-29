import Foundation

/// Pcode supplies both terminal palettes, regardless of the standalone Ghostty theme.
enum AppTheme {
    enum Appearance: String, Sendable {
        case light
        case dark
    }

    enum WindowAppearance: String, Sendable {
        case system, light, dark
    }

    /// Ghostty decodes a double-quoted pair value as a Zig string literal, which keeps
    /// spaces and commas intact; control characters are dropped rather than escaped.
    static func quoted(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars where scalar.value >= 0x20 && scalar.value != 0x7F {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    struct UserConfig {
        var setsColors = false
    }

    /// The colours in a Ghostty config that Pcode's canvases replace.
    private static let colorKeys: Set<String> = [
        "background", "foreground", "palette", "cursor-color", "cursor-text",
        "selection-background", "selection-foreground", "bold-color",
    ]

    /// Look for explicit colors that would override the generated theme.
    private static func scanConfig(_ text: String, into config: inout UserConfig) -> [String] {
        var includes: [String] = []
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
            let value = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if colorKeys.contains(key) { config.setsColors = true }
            if key == "config-file", !value.isEmpty { includes.append(value) }
        }
        return includes
    }

    /// Ghostty's default config files, in load order.
    static func defaultConfigPaths(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory(),
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> [String] {
        let xdg = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (home as NSString).appendingPathComponent(".config")
        var paths = [
            (xdg as NSString).appendingPathComponent("ghostty/config"),
            (xdg as NSString).appendingPathComponent("ghostty/config.ghostty"),
        ]
        if let bundleIdentifier {
            let support = (home as NSString)
                .appendingPathComponent("Library/Application Support/\(bundleIdentifier)")
            paths.append((support as NSString).appendingPathComponent("config"))
            paths.append((support as NSString).appendingPathComponent("config.ghostty"))
        }
        return paths
    }

    /// The user's appearance settings from their Ghostty config files, following
    /// `config-file` includes (loaded after the file that names them, as Ghostty does).
    static func userConfig(
        paths: [String] = defaultConfigPaths(),
        arguments: [String] = [],
        read: (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) }
    ) -> UserConfig {
        var config = UserConfig()
        var queue: [String] = []
        var seen = Set<String>()
        func apply(_ text: String, relativeTo dir: String) {
            for include in scanConfig(text, into: &config) {
                var target = include.hasPrefix("?") ? String(include.dropFirst()) : include
                if target.count >= 2, target.hasPrefix("\""), target.hasSuffix("\"") {
                    target = String(target.dropFirst().dropLast())
                }
                target = (target as NSString).expandingTildeInPath
                if !target.hasPrefix("/") {
                    target = (dir as NSString).appendingPathComponent(target)
                }
                queue.append(target)
            }
        }
        func load(_ path: String) {
            guard seen.insert(path).inserted, let text = read(path) else { return }
            apply(text, relativeTo: (path as NSString).deletingLastPathComponent)
        }
        paths.forEach(load)
        for argument in arguments.prefix(while: { $0 != "-e" && $0 != "--" }) where argument.hasPrefix("--") {
            apply(String(argument.dropFirst(2)), relativeTo: FileManager.default.currentDirectoryPath)
        }
        while !queue.isEmpty, seen.count < 64 {
            load(queue.removeFirst())
        }
        return config
    }
}
