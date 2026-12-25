import AppKit
import Foundation

/// Syntax highlighting colors fitted to the terminal theme.
///
/// Each token kind keeps a fixed hue identity (keywords pink, strings green,
/// functions blue, ...) from a curated seed, but the color itself is derived
/// from the actual code background and foreground: the seed takes a little of
/// the foreground's hue so it sits with the theme, then its lightness moves
/// away from the background (in OKLab, so hue and chroma hold steady) until it
/// meets a WCAG contrast floor. Derived palettes are cached per theme, since
/// views rebuild them on every configure.
struct SyntaxPalette: Equatable, Sendable {
    /// Contrast floor for comments, which are meant to recede.
    static let commentMinimumContrast = 3.0
    /// Contrast floor for every other derived token color.
    static let minimumContrast = 4.5

    let isDark: Bool
    let plain: NSColor
    let comment: NSColor
    let keyword: NSColor
    let string: NSColor
    let number: NSColor
    let type: NSColor
    let function: NSColor
    let property: NSColor
    let `operator`: NSColor
    let punctuation: NSColor
    let tag: NSColor
    let attribute: NSColor
    let builtin: NSColor
    let boolean: NSColor
    let constant: NSColor
    let variable: NSColor
    let regex: NSColor
    let inserted: NSColor
    let deleted: NSColor

    func color(for kind: SyntaxToken.Kind) -> NSColor {
        switch kind {
        case .plain: return plain
        case .comment: return comment
        case .keyword: return keyword
        case .string: return string
        case .number: return number
        case .type: return type
        case .function: return function
        case .property: return property
        case .operator: return `operator`
        case .punctuation: return punctuation
        case .tag: return tag
        case .attribute: return attribute
        case .builtin: return builtin
        case .boolean: return boolean
        case .constant: return constant
        case .variable: return variable
        case .regex: return regex
        case .inserted: return inserted
        case .deleted: return deleted
        }
    }

    /// The palette for code drawn in `foreground` on `background` (the surface
    /// the code actually sits on, e.g. `TranscriptTheme.codeBackground`).
    /// Plain text and variables stay exactly `foreground`.
    static func make(background: NSColor, foreground: NSColor) -> SyntaxPalette {
        let isDark = !background.isLightColor
        let bg = ThemeRGB(nsColor: background) ?? (isDark ? ThemeRGB(red: 0, green: 0, blue: 0) : ThemeRGB(red: 1, green: 1, blue: 1))
        let fg = ThemeRGB(nsColor: foreground) ?? (isDark ? ThemeRGB(red: 1, green: 1, blue: 1) : ThemeRGB(red: 0, green: 0, blue: 0))
        let key = CacheKey(background: bg, foreground: fg, isDark: isDark)
        if let cached = cache.palette(for: key) { return cached }
        let palette = derive(isDark: isDark, background: bg, foreground: fg, foregroundColor: foreground)
        cache.store(palette, for: key)
        return palette
    }

    // MARK: - Derivation

    /// How a token kind's color is derived from its seed.
    private struct Recipe {
        /// Seed in sRGB, from the original hand-tuned dark/light palettes.
        let dark: (Double, Double, Double)
        let light: (Double, Double, Double)
        /// Share of the foreground's hue (OKLab a/b) blended in.
        var tint: Double = 0.12
        var minimumContrast: Double = SyntaxPalette.minimumContrast
    }

    private static let recipes: [SyntaxToken.Kind: Recipe] = [
        .comment: Recipe(dark: (0.54, 0.60, 0.66), light: (0.42, 0.47, 0.52), tint: 0.45, minimumContrast: commentMinimumContrast),
        .keyword: Recipe(dark: (0.99, 0.48, 0.64), light: (0.69, 0.11, 0.46)),
        .string: Recipe(dark: (0.65, 0.85, 0.55), light: (0.14, 0.50, 0.24)),
        .number: Recipe(dark: (0.82, 0.72, 0.98), light: (0.36, 0.20, 0.72)),
        .type: Recipe(dark: (0.45, 0.82, 0.94), light: (0.08, 0.45, 0.58)),
        .function: Recipe(dark: (0.47, 0.72, 0.99), light: (0.11, 0.35, 0.78)),
        .property: Recipe(dark: (0.55, 0.84, 0.86), light: (0.14, 0.44, 0.50)),
        .operator: Recipe(dark: (0.78, 0.82, 0.88), light: (0.28, 0.32, 0.38), tint: 0.6),
        .tag: Recipe(dark: (0.99, 0.48, 0.64), light: (0.69, 0.11, 0.46)),
        .attribute: Recipe(dark: (0.96, 0.75, 0.48), light: (0.64, 0.36, 0.05)),
        .builtin: Recipe(dark: (0.78, 0.66, 0.98), light: (0.44, 0.22, 0.72)),
        .boolean: Recipe(dark: (0.96, 0.66, 0.44), light: (0.68, 0.32, 0.06)),
        .constant: Recipe(dark: (0.96, 0.66, 0.44), light: (0.68, 0.32, 0.06)),
        .regex: Recipe(dark: (0.95, 0.74, 0.46), light: (0.72, 0.28, 0.12)),
        .inserted: Recipe(dark: (0.52, 0.87, 0.56), light: (0.11, 0.50, 0.22)),
        .deleted: Recipe(dark: (0.98, 0.50, 0.50), light: (0.76, 0.14, 0.16)),
    ]

    private static func derive(
        isDark: Bool,
        background bg: ThemeRGB,
        foreground fg: ThemeRGB,
        foregroundColor: NSColor
    ) -> SyntaxPalette {
        let fgLab = OKLab(fg)
        func token(_ kind: SyntaxToken.Kind) -> NSColor {
            guard let recipe = recipes[kind] else { return foregroundColor }
            let seed = isDark ? recipe.dark : recipe.light
            var lab = OKLab(ThemeRGB(red: seed.0, green: seed.1, blue: seed.2))
            lab.a += (fgLab.a - lab.a) * recipe.tint
            lab.b += (fgLab.b - lab.b) * recipe.tint
            return lab.fitted(on: bg, minimumContrast: recipe.minimumContrast).nsColor
        }
        // Punctuation: the foreground pulled a quarter of the way to the background.
        let punctuation = fgLab.mixed(with: OKLab(bg), 0.25)
            .fitted(on: bg, minimumContrast: minimumContrast).nsColor
        return SyntaxPalette(
            isDark: isDark,
            plain: foregroundColor,
            comment: token(.comment),
            keyword: token(.keyword),
            string: token(.string),
            number: token(.number),
            type: token(.type),
            function: token(.function),
            property: token(.property),
            operator: token(.operator),
            punctuation: punctuation,
            tag: token(.tag),
            attribute: token(.attribute),
            builtin: token(.builtin),
            boolean: token(.boolean),
            constant: token(.constant),
            variable: foregroundColor,
            regex: token(.regex),
            inserted: token(.inserted),
            deleted: token(.deleted))
    }

    // MARK: - Cache

    private struct CacheKey: Hashable {
        let values: [Int]

        init(background: ThemeRGB, foreground: ThemeRGB, isDark: Bool) {
            // 1/4096 per channel: finer than 8-bit color, coarse enough to absorb float noise.
            values = [background.red, background.green, background.blue, foreground.red, foreground.green, foreground.blue]
                .map { Int(($0 * 4096).rounded()) } + [isDark ? 1 : 0]
        }
    }

    private final class Cache: @unchecked Sendable {
        private static let maxEntries = 32
        private let lock = NSLock()
        private var entries: [CacheKey: SyntaxPalette] = [:]

        func palette(for key: CacheKey) -> SyntaxPalette? {
            lock.lock()
            defer { lock.unlock() }
            return entries[key]
        }

        func store(_ palette: SyntaxPalette, for key: CacheKey) {
            lock.lock()
            defer { lock.unlock() }
            if entries.count >= Self.maxEntries { entries.removeAll() }
            entries[key] = palette
        }
    }

    private static let cache = Cache()
}

extension ThemeRGB {
    init?(nsColor: NSColor) {
        guard let rgb = nsColor.usingColorSpace(.sRGB) else { return nil }
        self.init(red: Double(rgb.redComponent), green: Double(rgb.greenComponent), blue: Double(rgb.blueComponent))
    }
}

/// A color in Björn Ottosson's OKLab space, where lightness can move without
/// shifting perceived hue.
struct OKLab {
    var l: Double
    var a: Double
    var b: Double

    init(l: Double, a: Double, b: Double) {
        self.l = l
        self.a = a
        self.b = b
    }

    /// `hue` in degrees.
    init(l: Double, chroma: Double, hue: Double) {
        self.init(l: l, a: chroma * cos(hue * .pi / 180), b: chroma * sin(hue * .pi / 180))
    }

    var chroma: Double { hypot(a, b) }
    var hue: Double { atan2(b, a) * 180 / .pi }

    init(_ rgb: ThemeRGB) {
        func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let (r, g, bl) = (linear(rgb.red), linear(rgb.green), linear(rgb.blue))
        let lms = (
            cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * bl),
            cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * bl),
            cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * bl))
        l = 0.2104542553 * lms.0 + 0.7936177850 * lms.1 - 0.0040720468 * lms.2
        a = 1.9779984951 * lms.0 - 2.4285922050 * lms.1 + 0.4505937099 * lms.2
        b = 0.0259040371 * lms.0 + 0.7827717662 * lms.1 - 0.8086757660 * lms.2
    }

    /// Linear sRGB, possibly out of the 0...1 gamut.
    private var linearRGB: (Double, Double, Double) {
        let lp = l + 0.3963377774 * a + 0.2158037573 * b
        let mp = l - 0.1055613458 * a - 0.0638541728 * b
        let sp = l - 0.0894841775 * a - 1.2914855480 * b
        let (lc, mc, sc) = (lp * lp * lp, mp * mp * mp, sp * sp * sp)
        return (
            4.0767416621 * lc - 3.3077115913 * mc + 0.2309699292 * sc,
            -1.2684380046 * lc + 2.6097574011 * mc - 0.3413193965 * sc,
            -0.0041960863 * lc - 0.7034186147 * mc + 1.7076147010 * sc)
    }

    private var inGamut: Bool {
        let (r, g, b) = linearRGB
        let eps = 1e-4
        return r >= -eps && r <= 1 + eps && g >= -eps && g <= 1 + eps && b >= -eps && b <= 1 + eps
    }

    private var rgb: ThemeRGB {
        func encode(_ c: Double) -> Double {
            let c = min(1, max(0, c))
            return c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055
        }
        let (r, g, b) = linearRGB
        return ThemeRGB(red: encode(r), green: encode(g), blue: encode(b))
    }

    func mixed(with other: OKLab, _ amount: Double) -> OKLab {
        OKLab(l: l + (other.l - l) * amount, a: a + (other.a - a) * amount, b: b + (other.b - b) * amount)
    }

    /// In sRGB at this lightness and hue, with chroma reduced only as far as needed.
    var gamutMapped: ThemeRGB {
        if inGamut { return rgb }
        var (low, high) = (0.0, 1.0)
        for _ in 0..<16 {
            let mid = (low + high) / 2
            if OKLab(l: l, a: a * mid, b: b * mid).inGamut { low = mid } else { high = mid }
        }
        return OKLab(l: l, a: a * low, b: b * low).rgb
    }

    /// This hue at the lightness nearest its own that reaches `minimumContrast`
    /// on `background`: lightened on dark backgrounds, darkened on light ones.
    /// On a mid-tone background where neither way reaches it, the best found.
    func fitted(on background: ThemeRGB, minimumContrast: Double) -> ThemeRGB {
        let start = gamutMapped
        if start.contrast(with: background) >= minimumContrast { return start }
        // Above this luminance black text out-contrasts white.
        let preferLighter = background.luminance < 0.179
        var best = start
        for lighter in [preferLighter, !preferLighter] {
            var candidate = self
            let step = lighter ? 0.01 : -0.01
            while (lighter && candidate.l < 1) || (!lighter && candidate.l > 0) {
                candidate.l = min(1, max(0, candidate.l + step))
                let rgb = candidate.gamutMapped
                let contrast = rgb.contrast(with: background)
                if contrast >= minimumContrast { return rgb }
                if contrast > best.contrast(with: background) { best = rgb }
            }
        }
        return best
    }
}
