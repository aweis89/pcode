import AppKit
import SwiftUI

/// The colours Pcode's own controls and status marks take (Settings › Appearance › Colors),
/// each chosen for what it means. Light and dark windows each have their own choice. Separate from the Ghostty theme, which paints the canvas.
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
    private static var stored = standard
    private static var storedProse = ProseColor.defaultValue

    /// The palette in use, from `Typography.palette`. Read this from any thread.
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

    /// A colour that takes the palette of the views it is drawn in (see `pcodePalette()`).
    fileprivate static func live(_ role: Role) -> Color { Color(LiveRole(role: role)) }

    private struct LiveRole: ShapeStyle, Hashable {
        let role: Role

        func resolve(in environment: EnvironmentValues) -> Color.Resolved {
            let pair = (environment.pcodePalette ?? .current).pair(role)
            let rgb = ThemeRGB(hex: environment.colorScheme == .dark ? pair.dark : pair.light)
            return Color.Resolved(red: Float(rgb.red), green: Float(rgb.green), blue: Float(rgb.blue))
        }
    }

    // MARK: - Choices

    static let all = [
        violet, aurora, midnight, lagoon, velvet, ember, jade, cobalt, forest, rose, graphite, classic,
    ]

    static func named(_ id: String?) -> AppPalette? { all.first { $0.id == id } }

    /// `light` in light windows and `dark` in dark ones, as one palette, so each window resolves
    /// its own colours.
    static func paired(light: AppPalette, dark: AppPalette) -> AppPalette {
        guard light != dark else { return light }
        return AppPalette(
            "\(light.id)+\(dark.id)", "\(light.name) and \(dark.name)",
            "\(light.name) in light windows, \(dark.name) in dark windows.",
            paperHue: light.paperHue, ink: dark.ink,
            Dictionary(uniqueKeysWithValues: Role.allCases.map { role in
                (role, Pair(dark.pair(role).dark, light.pair(role).light))
            }))
    }

    static let defaultLight = ember
    static let defaultDark = violet
    /// Its accent also drives the AccentColor asset for native controls.
    static let standard = paired(light: defaultLight, dark: defaultDark)

    static let violet = AppPalette("violet", "Violet", "One violet for your messages, buttons and running work.", [
        .accent: Pair(0x998AF7, 0x6B54D9), .running: Pair(0x998AF7, 0x6B54D9),
        .runningTrail: Pair(0xBF5AF2, 0xAF52DE), .attention: Pair(0xF5A04A, 0xB45309),
        .success: Pair(0x5BCB7B, 0x1F7A3D), .error: Pair(0xFF7B7B, 0xC62F35),
        .link: Pair(0xB7ACFB, 0x5A43C8), .sideThread: Pair(0x998AF7, 0x6B54D9),
    ])
    static let aurora = AppPalette("aurora", "Aurora", "Violet for you, cyan for running work, orchid for side threads.", [
        .accent: Pair(0x998AF7, 0x6B54D9), .running: Pair(0x5BD6E1, 0x006D78),
        .runningTrail: Pair(0x5BD6E1, 0x006D78), .attention: Pair(0xF9BC61, 0x915000),
        .success: Pair(0x7BDA93, 0x186B37), .error: Pair(0xFF8388, 0xB42339),
        .link: Pair(0xC5BBFF, 0x5238B6), .sideThread: Pair(0xF2A7DF, 0x92317B),
    ])
    static let midnight = AppPalette(
        "midnight", "Midnight", "Lamplight gold on deep navy, or navy ink on cool paper, with blue for running work.",
        paperHue: 248, ink: Ink(hue: 264, richness: 2.4), [
            .accent: Pair(0xF2C46D, 0x1E4D8C), .running: Pair(0x7CC4FF, 0x0A7088),
            .runningTrail: Pair(0xF2C46D, 0x8A6000), .attention: Pair(0xF288CA, 0xA65300),
            .success: Pair(0x6FD6A0, 0x14744A), .error: Pair(0xFF6E72, 0xC4243A),
            .link: Pair(0x9CCBFF, 0x1A5AA8), .sideThread: Pair(0xC3A6FF, 0x7443C4),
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
        "velvet", "Velvet", "Orchid on dark plum, with periwinkle for running work.",
        ink: Ink(hue: 338, richness: 2.2), [
            .accent: Pair(0xE59BE8, 0x9A379F), .running: Pair(0x86BDFF, 0x1F5EB0),
            .runningTrail: Pair(0xE59BE8, 0x9A379F), .attention: Pair(0xF7CA57, 0x8F5A00),
            .success: Pair(0x86D69B, 0x24743D), .error: Pair(0xFF7C86, 0xC2273B),
            .link: Pair(0xF0BCF2, 0x87308C), .sideThread: Pair(0x67D6C5, 0x0B6E66),
        ])
    static let ember = AppPalette(
        "ember", "Ember", "Warm copper for you, gold for running work.",
        paperHue: 75, [
            .accent: Pair(0xF29A63, 0xB05012), .running: Pair(0xF2D055, 0x806600),
            .runningTrail: Pair(0xF29A63, 0xB05012), .attention: Pair(0xF288CA, 0x9B2682),
            .success: Pair(0x8ED08B, 0x267844), .error: Pair(0xFF686B, 0xC81E3E),
            .link: Pair(0xF8B68C, 0x9A420E), .sideThread: Pair(0xB8A0F8, 0x6B45C4),
        ])
    static let jade = AppPalette(
        "jade", "Jade", "Jade green on a near-neutral background, with blue for running work.",
        paperHue: 195, ink: Ink(hue: 195, richness: 0.45), [
            .accent: Pair(0x48D4B4, 0x007568), .running: Pair(0x7FB2FF, 0x1F5DC4),
            .runningTrail: Pair(0x48D4B4, 0x007568), .attention: Pair(0xF5BC4E, 0x945B00),
            .success: Pair(0xA6DC68, 0x4F6F06), .error: Pair(0xFF7A7A, 0xC42936),
            .link: Pair(0x7CE3CC, 0x00665A), .sideThread: Pair(0xBCA0FA, 0x6F46C4),
        ])
    static let cobalt = AppPalette(
        "cobalt", "Cobalt", "Bright blue for you and running work, with a violet trail.",
        paperHue: 252, ink: Ink(hue: 258, richness: 1.3), [
            .accent: Pair(0x6EA8FF, 0x235DD1), .running: Pair(0x6EA8FF, 0x235DD1),
            .runningTrail: Pair(0xB589FF, 0x8854E0), .attention: Pair(0xF7BA4F, 0x945B00),
            .success: Pair(0x68D489, 0x1E7840), .error: Pair(0xFF7A75, 0xC42B2D),
            .link: Pair(0x94C0FF, 0x1B52BF), .sideThread: Pair(0x5DD4E3, 0x006F7E),
        ])
    static let forest = AppPalette(
        "forest", "Forest", "Moss green for you, sky blue for running work.",
        paperHue: 95, ink: Ink(hue: 145, richness: 1.5), [
            .accent: Pair(0xB2D268, 0x516F08), .running: Pair(0x76BAFA, 0x1B63B5),
            .runningTrail: Pair(0xB2D268, 0x516F08), .attention: Pair(0xF5AB56, 0xA44E00),
            .success: Pair(0x4AD6AE, 0x007764), .error: Pair(0xF77A7C, 0xC42538),
            .link: Pair(0xC8E08C, 0x425E05), .sideThread: Pair(0xC2A4F5, 0x7646BD),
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
    static var pcodeSuccess: NSColor { AppPalette.current.color(.success) }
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
    static let defaultValue: AppPalette? = nil
}

extension EnvironmentValues {
    /// The palette these views draw in: the app's, or their session's under "Match model".
    /// Nil outside `pcodePalette()`, which means the app's.
    var pcodePalette: AppPalette? {
        get { self[PaletteKey.self] }
        set { self[PaletteKey.self] = newValue }
    }
}

extension Color {
    /// This colour as it draws in `palette`, for AppKit and drawing code. `NSColor(_: Color)`
    /// has no environment, so it would always take the app's palette.
    func resolved(isDark: Bool, palette: AppPalette?) -> NSColor {
        var environment = EnvironmentValues()
        environment.colorScheme = isDark ? .dark : .light
        environment.pcodePalette = palette
        let rgb = resolve(in: environment)
        return NSColor(
            srgbRed: CGFloat(rgb.red), green: CGFloat(rgb.green), blue: CGFloat(rgb.blue), alpha: CGFloat(rgb.opacity))
    }
}

extension View {
    /// Draws a hosted SwiftUI root in the current palette and follows a switch live.
    /// `pcodeGhostty(_:)` includes it; a root without either shows the default accent.
    func pcodePalette() -> some View { modifier(PaletteEnvironment()) }

    /// Draws one session's views in the palette that suits its model, when Settings says to.
    func pcodePalette(forModel model: String) -> some View { modifier(ModelPaletteEnvironment(model: model)) }

    /// Draws in `palette`: for a root hosted inside a session, which inherits no environment.
    func pcodePalette(_ palette: AppPalette) -> some View {
        environment(\.pcodePalette, palette)
            // Deprecated for styling one view, but the only way to set `Color.accentColor`. It
            // needs this palette's own colour: SwiftUI skips a value equal to the last one.
            // Not `.tint`, which also colours the labels of borderless buttons.
            .accentColor(Color(nsColor: palette.color(.accent)))
    }
}

private struct PaletteEnvironment: ViewModifier {
    @ObservedObject private var typography = Typography.shared

    func body(content: Content) -> some View {
        content.pcodePalette(typography.palette)
    }
}

private struct ModelPaletteEnvironment: ViewModifier {
    let model: String
    @ObservedObject private var typography = Typography.shared

    func body(content: Content) -> some View {
        content.pcodePalette(typography.palette(forModel: model))
    }
}
