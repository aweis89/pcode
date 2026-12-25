import Foundation

/// Pcode.app-only colour theme choices, layered over the user's Ghostty config through
/// the managed override file (see `Typography.ghosttyOverrideConfigText`).
///
/// Ghostty's `theme` option only accepts a full `light:<L>,dark:<D>` pair (or one name for
/// both), and a `theme` line in the override replaces whatever the user's config set. So a
/// picker left at "Ghostty Config (default)" is filled in from the user's own `theme`,
/// parsed from their config files here; if their config has no theme for that side, it
/// points at an empty theme file, which keeps Ghostty's built-in colours.
enum AppTheme {
    enum Appearance: String, Sendable {
        case light
        case dark
    }

    enum WindowAppearance: String, Sendable {
        case system, light, dark
    }

    /// A light/dark theme pair, as Ghostty's `theme` option holds it.
    struct Pair: Equatable, Sendable {
        var light: String?
        var dark: String?

        subscript(_ appearance: Appearance) -> String? {
            appearance == .light ? light : dark
        }
    }

    static let featuredLight = [
        "Gruvbox Light", "GitHub Light Default", "Xcode Light",
        "Catppuccin Latte", "One Half Light", "Rose Pine Dawn",
    ]
    static let featuredDark = [
        "Everforest Dark Hard", "GitHub Dark Default", "GitHub Dark Dimmed",
        "Xcode Dark", "Catppuccin Mocha", "TokyoNight Night", "Nord",
    ]

    static func featured(for appearance: Appearance) -> [String] {
        appearance == .light ? featuredLight : featuredDark
    }

    // MARK: - Override text

    /// The override's `theme` line, or nil when neither picker is set (so the user's
    /// config applies untouched). `fallback` is the user's own theme pair; `noThemePath`
    /// is an empty theme file used when the user has no theme for a defaulted side.
    static func overrideLine(choice: Pair, fallback: Pair, noThemePath: String) -> String? {
        let light = normalized(choice.light)
        let dark = normalized(choice.dark)
        guard light != nil || dark != nil else { return nil }
        let resolvedLight = light ?? normalized(fallback.light) ?? noThemePath
        let resolvedDark = dark ?? normalized(fallback.dark) ?? noThemePath
        return "theme = light:\(quoted(resolvedLight)),dark:\(quoted(resolvedDark))"
    }

    static func normalized(_ name: String?) -> String? {
        guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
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

    // MARK: - User config

    /// Parses a Ghostty `theme` value the way `Config.Theme.parseCLI` does.
    static func parseThemeValue(_ raw: String) -> Pair? {
        var value = raw.trimmingCharacters(in: .whitespaces)
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
            value = String(value.dropFirst().dropLast())
        }
        guard !value.isEmpty else { return nil }
        guard value.contains(",") || value.contains(":") || value.contains("=") else {
            return Pair(light: value, dark: value)
        }
        var pair = Pair()
        for entry in splitOnCommas(value) {
            guard let colon = entry.firstIndex(of: ":") else { return nil }
            let key = entry[..<colon].trimmingCharacters(in: .whitespaces)
            let item = unquote(entry[entry.index(after: colon)...].trimmingCharacters(in: .whitespaces))
            switch key {
            case "light": pair.light = item
            case "dark": pair.dark = item
            default: return nil
            }
        }
        // Ghostty rejects a pair missing either side, leaving the theme unset.
        guard pair.light != nil, pair.dark != nil else { return nil }
        return pair
    }

    private static func splitOnCommas(_ value: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        for ch in value {
            if escaped {
                escaped = false
            } else if inQuotes && ch == "\\" {
                escaped = true
            } else if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "," && !inQuotes {
                parts.append(current)
                current = ""
                continue
            }
            current.append(ch)
        }
        parts.append(current)
        return parts
    }

    private static func unquote(_ value: String) -> String {
        guard value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") else { return value }
        var out = ""
        var escaped = false
        for ch in value.dropFirst().dropLast() {
            if escaped {
                out.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else {
                out.append(ch)
            }
        }
        return out
    }

    struct UserConfig {
        var theme = Pair()
        var windowTheme: String?
        var background: String?

        /// Ghostty changes auto to system for paired themes. Prefer their dark side
        /// unless the user chose a window appearance or a fixed palette.
        func windowOverride(choice: Pair, appearance: WindowAppearance?) -> WindowAppearance? {
            if let appearance { return appearance }
            guard windowTheme == nil, background == nil else { return nil }
            if choice == Pair(), theme.light != nil, theme.light == theme.dark { return nil }
            return .dark
        }

        /// The side Pcode's own canvases start on: the configured window theme, else the side of
        /// a fixed background (Ghostty paints it over any theme, so the text has to suit it).
        var defaultAppearance: WindowAppearance {
            switch windowTheme {
            case "light": .light
            case "system", "auto": .system
            case nil: background.flatMap(AppTheme.appearance(ofHex:)) == .light ? .light : .dark
            default: .dark
            }
        }
    }

    /// Apply settings in load order; an empty value resets the previous setting.
    private static func scanConfig(_ text: String, into config: inout UserConfig) -> [String] {
        var includes: [String] = []
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
            let value = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "theme": config.theme = parseThemeValue(value) ?? Pair()
            case "window-theme": config.windowTheme = normalized(unquote(value))
            case "background": config.background = normalized(unquote(value))
            case "config-file":
                if !value.isEmpty { includes.append(value) }
            default: break
            }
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

    // MARK: - Catalog

    /// Classifies a theme file by its `background` colour's relative luminance.
    static func appearance(ofThemeText text: String) -> Appearance? {
        var background: String?
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let eq = trimmed.firstIndex(of: "="),
                  trimmed[..<eq].trimmingCharacters(in: .whitespaces) == "background"
            else { continue }
            background = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        }
        return background.flatMap(appearance(ofHex:))
    }

    static func appearance(ofHex hex: String) -> Appearance? {
        // Y 0.18 is mid-grey (L* ≈ 50).
        relativeLuminance(hex: hex).map { $0 >= 0.18 ? .light : .dark }
    }

    static func relativeLuminance(hex: String) -> Double? {
        var digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        if digits.count == 3 { digits = digits.map { "\($0)\($0)" }.joined() }
        guard digits.count == 6, let rgb = UInt32(digits, radix: 16) else { return nil }
        func channel(_ shift: UInt32) -> Double {
            let c = Double((rgb >> shift) & 0xFF) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }

    /// Picker contents for one appearance: featured names present in the bundle (in
    /// featured order), then every other theme of that appearance (or unclassified),
    /// sorted, with case-insensitive duplicates of anything already listed removed.
    static func pickerOptions(
        for appearance: Appearance,
        themes: [String: Appearance?]
    ) -> (featured: [String], others: [String]) {
        let featured = featured(for: appearance).filter { themes[$0] != nil }
        var seen = Set(featured.map { $0.lowercased() })
        var others: [String] = []
        let sorted = themes.keys.sorted {
            let order = $0.localizedCaseInsensitiveCompare($1)
            return order == .orderedSame ? $0 < $1 : order == .orderedAscending
        }
        for name in sorted {
            let kind = themes[name] ?? nil
            guard kind == nil || kind == appearance,
                  seen.insert(name.lowercased()).inserted
            else { continue }
            others.append(name)
        }
        return (featured, others)
    }

    static var bundledThemesDirectory: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("ghostty/themes", isDirectory: true)
    }

    /// Theme names in `directory`, each classified light/dark (nil if unclassifiable).
    static func loadThemes(in directory: URL?) -> [String: Appearance?] {
        guard let directory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return [:] }
        var themes: [String: Appearance?] = [:]
        for name in names where !name.hasPrefix(".") {
            let text = try? String(
                contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
            themes[name] = text.flatMap(appearance(ofThemeText:))
        }
        return themes
    }

    /// Bundled themes, read once (907 small files) on first use.
    static let bundledThemes: [String: Appearance?] = loadThemes(in: bundledThemesDirectory)
}
