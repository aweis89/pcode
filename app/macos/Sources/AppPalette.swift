import AppKit
import SwiftUI

/// The colours Pcode's own controls and status marks take (Settings › Appearance › Colors),
/// each chosen for what it means. Separate from the Ghostty theme, which paints the canvas.
struct AppPalette: Equatable, Identifiable, Sendable {
    enum Role: CaseIterable, Sendable {
        /// What the user chooses or writes: prompts, selection, buttons.
        case accent
        /// The agent is working.
        case running
        /// The second colour of a two-tone working spinner.
        case runningTrail
        /// Something waits on the user.
        case attention
        case success
        case error
        case link
        /// Everything that belongs to a `/btw` side thread.
        case sideThread
    }

    /// One role's 0xRRGGBB colours, tuned for dark and light canvases.
    struct Pair: Equatable, Sendable {
        let dark: UInt32
        let light: UInt32

        init(_ dark: UInt32, _ light: UInt32) {
            self.dark = dark
            self.light = light
        }
    }

    /// A dark canvas hue (OKLab degrees), and how many times the usual trace of it to use.
    struct Ink: Equatable, Sendable {
        let hue, richness: Double
    }

    let id: String
    let name: String
    let detail: String
    /// The hue (OKLab degrees) of the light canvas, when the accent's own looks off as paper.
    let paperHue: Double?
    /// The dark canvases' own colour, for a palette whose background and accent are different
    /// hues. Nil takes a trace of the accent's.
    let ink: Ink?
    private let colors: [Role: Pair]

    private init(
        _ id: String, _ name: String, _ detail: String, paperHue: Double? = nil, ink: Ink? = nil,
        _ colors: [Role: Pair]
    ) {
        self.id = id
        self.name = name
        self.detail = detail
        self.paperHue = paperHue
        self.ink = ink
        self.colors = colors
    }

    func pair(_ role: Role) -> Pair { colors[role]! }

    /// Follows the appearance it draws in. The name carries the palette, so the same role in
    /// two palettes compares unequal and a cached theme notices the switch.
    func color(_ role: Role) -> NSColor {
        let pair = pair(role)
        return NSColor(name: "pcode.\(id).\(role)") { $0.isDark ? NSColor(hex: pair.dark) : NSColor(hex: pair.light) }
    }

    // MARK: - Current

    private static let lock = NSLock()
    private static var stored = violet
    private static var storedProse = ProseColor.defaultValue

    /// The palette in use. `Typography.palette` persists it; read this from any thread.
    static var current: AppPalette { lock.withLock { stored } }

    /// The agent's prose colour in use, persisted by `Typography.proseColor`.
    static var currentProse: ProseColor {
        get { lock.withLock { storedProse } }
        set { lock.withLock { storedProse = newValue } }
    }

    /// AppKit views holding resolved layer colours redraw on the system-colours notification.
    static func use(_ palette: AppPalette) {
        let changed = lock.withLock {
            defer { stored = palette }
            return stored != palette
        }
        if changed {
            NotificationCenter.default.post(name: NSColor.systemColorsDidChangeNotification, object: nil)
        }
    }

    /// A colour that looks up the current palette each time it resolves. SwiftUI resolves it
    /// again when the root's environment changes (see `pcodePalette()`).
    fileprivate static func live(_ role: Role) -> Color {
        Color(nsColor: NSColor(name: "pcode.live.\(role)") { appearance in
            let pair = current.pair(role)
            return NSColor(hex: appearance.isDark ? pair.dark : pair.light)
        })
    }

    // MARK: - Choices

    static let all = [
        violet, dusk, aurora, midnight, lagoon, velvet, ember, forest, rose, graphite, classic,
    ]

    static func named(_ id: String?) -> AppPalette { all.first { $0.id == id } ?? violet }

    /// The default. Its accent is also the `AccentColor` asset, for controls AppKit draws itself.
    static let violet = AppPalette("violet", "Violet", "One violet for your messages, buttons and running work.", [
        .accent: Pair(0x998AF7, 0x6B54D9), .running: Pair(0x998AF7, 0x6B54D9),
        .runningTrail: Pair(0xBF5AF2, 0xAF52DE), .attention: Pair(0xF5A04A, 0xB45309),
        .success: Pair(0x5BCB7B, 0x1F7A3D), .error: Pair(0xFF7B7B, 0xC62F35),
        .link: Pair(0xB7ACFB, 0x5A43C8), .sideThread: Pair(0x998AF7, 0x6B54D9),
    ])
    static let dusk = AppPalette("dusk", "Dusk", "Violet for you, rose for running work, sky for side threads.", [
        .accent: Pair(0xA48BFA, 0x6D4FD8), .running: Pair(0xF58FC0, 0xB83280),
        .runningTrail: Pair(0xA48BFA, 0x6D4FD8), .attention: Pair(0xF9BC4D, 0x9A5B00),
        .success: Pair(0x4FD1A1, 0x0B7A55), .error: Pair(0xFF7A70, 0xC2362B),
        .link: Pair(0xC0AEFF, 0x5B3FC4), .sideThread: Pair(0x74C7F5, 0x0A6C9E),
    ])
    static let aurora = AppPalette("aurora", "Aurora", "Violet for you, cyan for running work, orchid for side threads.", [
        .accent: Pair(0x998AF7, 0x6B54D9), .running: Pair(0x5BD6E1, 0x006D78),
        .runningTrail: Pair(0x5BD6E1, 0x006D78), .attention: Pair(0xF9BC61, 0x915000),
        .success: Pair(0x7BDA93, 0x186B37), .error: Pair(0xFF8388, 0xB42339),
        .link: Pair(0xC5BBFF, 0x5238B6), .sideThread: Pair(0xF2A7DF, 0x92317B),
    ])
    static let midnight = AppPalette(
        "midnight", "Midnight", "Lamplight gold on deep navy, with sky blue for running work.",
        paperHue: 255, ink: Ink(hue: 264, richness: 2.4), [
            .accent: Pair(0xF2C46D, 0x8A5A00), .running: Pair(0x7CC4FF, 0x1666B0),
            .runningTrail: Pair(0xF2C46D, 0x8A5A00), .attention: Pair(0xFF9E6B, 0xB0480F),
            .success: Pair(0x6FD6A0, 0x14744A), .error: Pair(0xFF7F8C, 0xC22A3E),
            .link: Pair(0x9CCBFF, 0x1B5FAE), .sideThread: Pair(0xC3A6FF, 0x7443C4),
        ])
    static let lagoon = AppPalette(
        "lagoon", "Lagoon", "Seafoam on deep teal, with blue for running work and lilac for side threads.",
        ink: Ink(hue: 212, richness: 2.2), [
            .accent: Pair(0x5FD9C4, 0x006E67), .running: Pair(0x86BCFF, 0x1D62B5),
            .runningTrail: Pair(0x5FD9C4, 0x006E67), .attention: Pair(0xF7C35F, 0x8C5C00),
            .success: Pair(0x9BDB7A, 0x3F7214), .error: Pair(0xFF8583, 0xC0303A),
            .link: Pair(0x8CE6D8, 0x00655F), .sideThread: Pair(0xC9A9FF, 0x7A45C0),
        ])
    static let velvet = AppPalette(
        "velvet", "Velvet", "Orchid on dark plum, with peach for running work.",
        ink: Ink(hue: 338, richness: 2.2), [
            .accent: Pair(0xE59BE8, 0x9A379F), .running: Pair(0xFFB48F, 0xAD4A17),
            .runningTrail: Pair(0xE59BE8, 0x9A379F), .attention: Pair(0xF7D060, 0x7D5C00),
            .success: Pair(0x86D69B, 0x24743D), .error: Pair(0xFF828B, 0xC02B3C),
            .link: Pair(0xF0BCF2, 0x87308C), .sideThread: Pair(0x8FBFFF, 0x2A63B5),
        ])
    static let ember = AppPalette("ember", "Ember", "Warm copper for you, gold for running work.", paperHue: 75, [
        .accent: Pair(0xF0916B, 0xB4491F), .running: Pair(0xF2C55C, 0x8A6200),
        .runningTrail: Pair(0xF0916B, 0xB4491F), .attention: Pair(0xF587B5, 0xB02A6B),
        .success: Pair(0x93CF8A, 0x3A7536), .error: Pair(0xFF6B6B, 0xBE2830),
        .link: Pair(0xF7B094, 0xA03C15), .sideThread: Pair(0xBDA2F7, 0x7046C2),
    ])
    static let forest = AppPalette("forest", "Forest", "Soft green for you, teal for running work.", paperHue: 130, [
        .accent: Pair(0x86C893, 0x2C7A45), .running: Pair(0x5CCBC0, 0x0A716A),
        .runningTrail: Pair(0x86C893, 0x2C7A45), .attention: Pair(0xF0B45C, 0x935A00),
        .success: Pair(0xB9D66B, 0x5A6E0C), .error: Pair(0xF28482, 0xB93A3A),
        .link: Pair(0xA3D9AD, 0x21693A), .sideThread: Pair(0xC5A5F2, 0x7B45B8),
    ])
    static let rose = AppPalette("rose", "Rose", "Pink for you, lilac for running work.", [
        .accent: Pair(0xF285B4, 0xB92D70), .running: Pair(0xC39BFF, 0x7D45CC),
        .runningTrail: Pair(0xF285B4, 0xB92D70), .attention: Pair(0xF6B95F, 0x965700),
        .success: Pair(0x74D1A3, 0x13754A), .error: Pair(0xFF7466, 0xC2321F),
        .link: Pair(0xF9A8CA, 0xA32461), .sideThread: Pair(0x7DC0F7, 0x1569A8),
    ])
    static let graphite = AppPalette("graphite", "Graphite", "Neutral controls, so color only ever means status.", [
        .accent: Pair(0xAAB4C5, 0x566176), .running: Pair(0x76B5FA, 0x1D63B8),
        .runningTrail: Pair(0xAAB4C5, 0x566176), .attention: Pair(0xF7B057, 0x985700),
        .success: Pair(0x76CC8D, 0x25743F), .error: Pair(0xFF7F7F, 0xBD323A),
        .link: Pair(0xC3CBD8, 0x465064), .sideThread: Pair(0xB49DFA, 0x6D4CC9),
    ])
    static let classic = AppPalette("classic", "Classic Blue", "The original macOS blue, with violet side threads.", [
        .accent: Pair(0x3D9BFF, 0x0A66D8), .running: Pair(0x3D9BFF, 0x0A66D8),
        .runningTrail: Pair(0xBF5AF2, 0xAF52DE), .attention: Pair(0xFF9F2E, 0xB35300),
        .success: Pair(0x3FCF62, 0x1C7C36), .error: Pair(0xFF6961, 0xCC2D26),
        .link: Pair(0x7DBBFF, 0x0B5DC4), .sideThread: Pair(0x998AF7, 0x6B54D9),
    ])
}

extension ThemeRGB {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255)
    }

    var hexString: String {
        String(format: "#%02x%02x%02x", Int((red * 255).rounded()), Int((green * 255).rounded()), Int((blue * 255).rounded()))
    }
}

private extension NSColor {
    convenience init(hex: UInt32) {
        let rgb = ThemeRGB(hex: hex)
        self.init(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
    }
}

// MARK: - Roles as colours

/// For AppKit. Read these when drawing or building a theme; a stored copy keeps its palette.
extension NSColor {
    static var pcodeAccent: NSColor { AppPalette.current.color(.accent) }
    static var pcodeRunning: NSColor { AppPalette.current.color(.running) }
    static var pcodeAttention: NSColor { AppPalette.current.color(.attention) }
    static var pcodeError: NSColor { AppPalette.current.color(.error) }
    static var pcodeLink: NSColor { AppPalette.current.color(.link) }
    static var pcodeSideThread: NSColor { AppPalette.current.color(.sideThread) }
    /// Symbols and text on a fill of the accent. Every dark-canvas accent is too bright for white.
    static let pcodeOnAccent = NSColor(name: "pcode.onAccent") {
        $0.isDark ? NSColor(hex: AppPalette.inkOnAccent) : .white
    }
}

/// For SwiftUI. `Color.accentColor` is the palette's accent too, under `pcodePalette()`.
extension ShapeStyle where Self == Color {
    static var pcodeRunning: Color { LiveColors.running }
    static var pcodeRunningTrail: Color { LiveColors.runningTrail }
    static var pcodeAttention: Color { LiveColors.attention }
    static var pcodeSuccess: Color { LiveColors.success }
    static var pcodeError: Color { LiveColors.error }
    static var pcodeSideThread: Color { LiveColors.sideThread }
    static var pcodeOnAccent: Color { LiveColors.onAccent }
}

private enum LiveColors {
    static let running = AppPalette.live(.running)
    static let runningTrail = AppPalette.live(.runningTrail)
    static let attention = AppPalette.live(.attention)
    static let success = AppPalette.live(.success)
    static let error = AppPalette.live(.error)
    static let sideThread = AppPalette.live(.sideThread)
    static let onAccent = Color(nsColor: .pcodeOnAccent)
}

extension AppPalette {
    static let inkOnAccent: UInt32 = 0x19172B
}

// MARK: - SwiftUI root

private struct PaletteKey: EnvironmentKey {
    static let defaultValue = ""
}

private extension EnvironmentValues {
    var pcodePaletteID: String {
        get { self[PaletteKey.self] }
        set { self[PaletteKey.self] = newValue }
    }
}

extension View {
    /// Draws a hosted SwiftUI root in the current palette and follows a switch live.
    /// `pcodeGhostty(_:)` includes it; a root without either shows the default accent.
    func pcodePalette() -> some View { modifier(PaletteEnvironment()) }
}

private struct PaletteEnvironment: ViewModifier {
    @ObservedObject private var typography = Typography.shared

    func body(content: Content) -> some View {
        content
            // Nothing reads it: any environment change makes SwiftUI resolve the live colours
            // again, including in views whose bodies don't run.
            .environment(\.pcodePaletteID, typography.palette.id)
            // Deprecated for styling one view, but the only way to set `Color.accentColor`. It
            // needs this palette's own colour: SwiftUI skips a value equal to the last one.
            // Not `.tint`, which also colours the labels of borderless buttons.
            .accentColor(Color(nsColor: typography.palette.color(.accent)))
    }
}
