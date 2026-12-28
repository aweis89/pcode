import AppKit
import Foundation

/// Pcode's own themes: a background, text and terminal colours made to go with the current
/// `AppPalette`, in four tones. Written out as Ghostty theme files, so the terminal, the
/// transcript, code and the window chrome all take them the way they take any Ghostty theme.
struct AppCanvas: Equatable, Sendable {
    enum Tone: String, CaseIterable, Sendable {
        case light
        /// Dark turned inside out: a lighter session inside a darker sidebar and title bar.
        case softDark = "soft-dark"
        case dark
        /// Nearly black, for OLED screens and dark rooms.
        case hardDark = "hard-dark"

        var isLight: Bool { self == .light }

        /// The window frame (sidebar, title bar) is darker than the session, not lighter.
        var recessesFrame: Bool { self == .softDark }
    }

    let palette: AppPalette
    let tone: Tone

    private struct Levels {
        let background, backgroundChroma, foreground, foregroundChroma: Double
    }

    /// OKLab lightness and chroma: enough of the hue to belong to it, not enough to look coloured.
    private var levels: Levels {
        switch tone {
        case .light: Levels(background: 0.982, backgroundChroma: 0.011, foreground: 0.27, foregroundChroma: 0.03)
        // About as light as Dark's sidebar.
        case .softDark: Levels(background: 0.275, backgroundChroma: 0.015, foreground: 0.94, foregroundChroma: 0.012)
        case .dark: Levels(background: 0.225, backgroundChroma: 0.014, foreground: 0.92, foregroundChroma: 0.012)
        case .hardDark: Levels(background: 0.135, backgroundChroma: 0.009, foreground: 0.90, foregroundChroma: 0.010)
        }
    }

    var background: ThemeRGB {
        guard !tone.isLight, let ink = palette.ink else { return tinted(levels.background, levels.backgroundChroma) }
        return OKLab(l: levels.background, chroma: levels.backgroundChroma * ink.richness, hue: ink.hue).gamutMapped
    }
    var foreground: ThemeRGB { tinted(levels.foreground, levels.foregroundChroma) }

    private func tinted(_ lightness: Double, _ chroma: Double) -> ThemeRGB {
        let accent = OKLab(role(.accent))
        // A grey accent (Graphite) gets a grey canvas.
        let strength = min(1, accent.chroma / 0.08)
        let hue = (tone.isLight ? palette.paperHue : nil) ?? accent.hue
        return OKLab(l: lightness, chroma: chroma * strength, hue: hue).gamutMapped
    }

    private func role(_ role: AppPalette.Role) -> ThemeRGB {
        let pair = palette.pair(role)
        return ThemeRGB(hex: tone.isLight ? pair.light : pair.dark)
    }

    // MARK: - Ghostty theme

    /// The 16 terminal colours. Programs expect red, yellow or cyan by name, so the hues are
    /// fixed rather than taken from the palette's roles (Ember's "needs you" is pink).
    var ansi: [ThemeRGB] {
        func hue(_ degrees: Double, chroma: Double = 0.13, bright: Bool) -> ThemeRGB {
            let lightness = tone.isLight ? (bright ? 0.46 : 0.52) : (bright ? 0.83 : 0.75)
            return OKLab(l: lightness, chroma: chroma, hue: degrees)
                .fitted(on: background, minimumContrast: SyntaxPalette.minimumContrast)
        }
        func row(bright: Bool) -> [ThemeRGB] {
            [hue(25, bright: bright), hue(148, bright: bright), hue(tone.isLight ? 72 : 85, chroma: 0.11, bright: bright),
             hue(255, bright: bright), hue(325, bright: bright), hue(205, chroma: 0.10, bright: bright)]
        }
        let greys = tone.isLight ? [0.30, 0.50, 0.44, 0.58] : [0.36, 0.84, 0.60, 0.95]
        func grey(_ index: Int) -> ThemeRGB { tinted(greys[index], 0.012) }
        return [grey(0)] + row(bright: false) + [grey(1), grey(2)] + row(bright: true) + [grey(3)]
    }

    var ghosttyTheme: String {
        let selection = background.mixed(with: role(.accent), tone.isLight ? 0.22 : 0.32)
        let lines = ansi.enumerated().map { "palette = \($0)=\($1.hexString)" } + [
            "background = \(background.hexString)",
            "foreground = \(foreground.hexString)",
            "cursor-color = \(role(.accent).hexString)",
            "cursor-text = \(background.hexString)",
            "selection-background = \(selection.hexString)",
            "selection-foreground = \(foreground.hexString)",
        ]
        return lines.joined(separator: "\n") + "\n"
    }

    /// Named for its contents' inputs, so a switch never edits a file a config points at.
    var fileName: String { "pcode-theme-\(palette.id)-\(tone.rawValue)" }
}

/// The colour of the agent's prose. Your own messages, headings and code keep the theme's text
/// colour, so the difference also separates the two voices.
enum ProseColor: String, CaseIterable, Identifiable, Sendable {
    /// The theme's text colour.
    case crisp
    /// A step softer, with a trace of the palette's hue.
    case soft
    /// Clearly in the palette's hue.
    case tinted

    static let defaultValue: ProseColor = .soft

    var id: String { rawValue }

    var label: String {
        switch self {
        case .crisp: "Crisp"
        case .soft: "Soft"
        case .tinted: "Tinted"
        }
    }

    /// Below this, long answers get tiring to read.
    static let minimumContrast = 7.0

    /// Works on any theme, Pcode's or Ghostty's: it starts from the text colour it is given.
    func color(foreground: NSColor, background: NSColor, accent: NSColor) -> NSColor {
        guard self != .crisp,
              let text = ThemeRGB(nsColor: foreground), let canvas = ThemeRGB(nsColor: background)
        else { return foreground }
        let isLight = background.isLightColor
        var accentRGB: ThemeRGB?
        NSAppearance(named: isLight ? .aqua : .darkAqua)?.performAsCurrentDrawingAppearance {
            accentRGB = ThemeRGB(nsColor: accent)
        }
        guard let accentRGB else { return foreground }
        let hue = OKLab(accentRGB)
        let strength = min(1, hue.chroma / 0.08)
        let step: (lightness: Double, chroma: Double) = switch self {
        case .tinted: isLight ? (0.13, 0.075) : (-0.03, 0.05)
        default: isLight ? (0.10, 0.022) : (-0.03, 0.022)
        }
        let prose = OKLab(
            l: OKLab(text).l + step.lightness, chroma: step.chroma * strength, hue: hue.hue)
        // A low-contrast Ghostty theme has no room to soften.
        let floor = min(Self.minimumContrast, text.contrast(with: canvas))
        return prose.fitted(on: canvas, minimumContrast: floor).nsColor
    }
}

extension Typography {
    /// The appearance choices Settings offers: a window appearance, with the dark canvases apart.
    enum CanvasMode: String, CaseIterable, Identifiable {
        case system, light, softDark, dark, hardDark

        init(_ tone: AppCanvas.Tone) {
            self = switch tone {
            case .light: .light
            case .softDark: .softDark
            case .dark: .dark
            case .hardDark: .hardDark
            }
        }

        /// The canvas this picks; nil for System, which has one for each side.
        var tone: AppCanvas.Tone? {
            switch self {
            case .system: nil
            case .light: .light
            case .softDark: .softDark
            case .dark: .dark
            case .hardDark: .hardDark
            }
        }

        var id: String { rawValue }

        var label: String {
            switch self {
            case .system: "System"
            case .light: "Light"
            case .softDark: "Soft Dark"
            case .dark: "Dark"
            case .hardDark: "Hard Dark"
            }
        }
    }

    /// The one appearance the setting keeps every window in; nil when light and dark both come up.
    var fixedAppearance: AppTheme.Appearance? {
        canvasMode?.tone.map { $0.isLight ? .light : .dark }
    }

    /// Soft and Hard Dark are Pcode's canvases; a Ghostty theme has only one dark side.
    var canvasModes: [CanvasMode] {
        usesGhosttyThemes ? [.system, .light, .dark] : CanvasMode.allCases
    }

    /// System keeps the last dark canvas picked for its dark side. Nil: Ghostty themes
    /// are in use and the user's Ghostty config decides.
    var canvasMode: CanvasMode? {
        get {
            switch windowAppearance ?? (usesGhosttyThemes ? nil : .system) {
            case .system: .system
            case .light: .light
            case .dark: usesGhosttyThemes ? .dark : CanvasMode(darkCanvas)
            case nil: nil
            }
        }
        set {
            switch newValue {
            case .system: windowAppearance = .system
            case .light: windowAppearance = .light
            case .softDark, .dark, .hardDark:
                if !usesGhosttyThemes, let tone = newValue?.tone { darkCanvas = tone }
                windowAppearance = .dark
            case nil: windowAppearance = nil
            }
        }
    }
}
