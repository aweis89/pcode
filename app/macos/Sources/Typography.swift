import AppKit
import Combine
import CoreText
import SwiftUI

/// Immutable snapshot of typography settings for AppKit layout, TextKit 2 rendering,
/// and height caches.
struct TypographySnapshot: Equatable, Sendable {
    let style: Typography.Style
    let size: Double
    let weight: Typography.Weight
    let codeFamilyAvailable: Bool
    /// Optional custom font family for prose (`nil` = Avenir; `systemProseFamily` = SF Pro).
    let proseFamily: String?
    /// Optional custom system font family for code/mono (`nil` = bundled JetBrains Mono).
    let codeFamily: String?
    /// Transcript prose measure, in average characters of the prose font per line.
    let proseWidth: Double

    init(
        style: Typography.Style,
        size: Double,
        weight: Typography.Weight,
        codeFamilyAvailable: Bool,
        proseFamily: String? = nil,
        codeFamily: String? = nil,
        proseWidth: Double = Typography.defaultProseWidth
    ) {
        self.style = style
        self.size = size
        self.weight = weight
        self.codeFamilyAvailable = codeFamilyAvailable
        self.proseFamily = Self.normalizedFamily(proseFamily)
        self.codeFamily = Self.normalizedFamily(codeFamily)
        self.proseWidth = Typography.clampProseWidth(proseWidth)
    }

    static func normalizedFamily(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
    }

    /// Effective monospace font family name, or `nil` if falling back to system monospaced.
    var resolvedCodeFamily: String? {
        if let codeFamily { return codeFamily }
        return codeFamilyAvailable ? Typography.defaultCodeFamily : nil
    }

    /// Effective prose font family name, or `nil` for the macOS system font (SF Pro).
    var resolvedProseFamily: String? {
        let family = proseFamily ?? Typography.defaultProseFamily
        return family == Typography.systemProseFamily ? nil : family
    }

    var inlineCodeScale: CGFloat {
        style == .sansAndMono ? 0.86 : 1.0
    }

    var codeBlockScale: CGFloat {
        style == .sansAndMono ? 0.92 : 0.95
    }

    /// Denser monospace scale for the inspector diff view so code diffs remain
    /// scannable in a narrow split pane while still scaling with ⌘+/⌘-.
    var diffCodeScale: CGFloat { 0.78 }

    /// AppKit monospace font sized for the inspector diff view.
    func diffCodeNSFont() -> NSFont {
        let pt = max(9.5, CGFloat(size) * diffCodeScale)
        return resolveCodeNSFont(pt: pt, weight: weight.nsFontWeight, italic: false)
    }

    /// Line-height ratio for body prose and code.
    static let bodyLineHeightRatio: CGFloat = 1.50
    /// Tighter ratio for headings so wrapped H1/H2 lines don't read as double-spaced.
    static let headingLineHeightRatio: CGFloat = 1.22

    /// Fixed line height for a given font scale so mixed sans + mono inline runs
    /// never shift baselines.
    func lineHeight(scale: CGFloat = 1, ratio: CGFloat = Self.bodyLineHeightRatio) -> CGFloat {
        ceil(CGFloat(size) * scale * ratio)
    }

    /// `font` with tabular (fixed-width) digits so list numbers and table columns align.
    static func monospacedDigits(_ font: NSFont) -> NSFont {
        withFeatures(font, [
            (kNumberSpacingType, kMonospacedNumbersSelector),
        ])
    }

    /// `font` with ligatures and contextual alternates off, so code such as `->`, `!=` or
    /// `==` in prose shows its literal characters (JetBrains Mono ligates via `calt`).
    static func withoutLigatures(_ font: NSFont) -> NSFont {
        withFeatures(font, [
            (kLigaturesType, kCommonLigaturesOffSelector),
            (kContextualAlternatesType, kContextualAlternatesOffSelector),
        ])
    }

    private static func withFeatures(_ font: NSFont, _ features: [(Int, Int)]) -> NSFont {
        // Merge with the descriptor's own settings rather than replacing them, so features
        // already on the font (stylistic sets, earlier calls here) survive.
        let existing = font.fontDescriptor.object(forKey: .featureSettings)
            as? [[NSFontDescriptor.FeatureKey: Int]] ?? []
        let added = Set(features.map(\.0))
        let settings = existing.filter { !added.contains($0[.typeIdentifier] ?? -1) }
            + features.map { [.typeIdentifier: $0.0, .selectorIdentifier: $0.1] }
        let desc = font.fontDescriptor.addingAttributes([.featureSettings: settings])
        return NSFont(descriptor: desc, size: font.pointSize) ?? font
    }

    /// AppKit prose/body font according to the selected style preset.
    func proseNSFont(
        scale: CGFloat = 1,
        weight overrideWeight: NSFont.Weight? = nil,
        italic: Bool = false
    ) -> NSFont {
        let resolvedWeight = overrideWeight ?? weight.nsFontWeight
        let pt = CGFloat(size) * scale
        switch style {
        case .sansAndMono:
            if let family = resolvedProseFamily,
               let custom = Self.resolveFamilyNSFont(
                   family: family, size: pt, weight: resolvedWeight, italic: italic)
            {
                return custom
            }
            let base = NSFont.systemFont(ofSize: pt, weight: resolvedWeight)
            guard italic else { return base }
            let desc = base.fontDescriptor.withSymbolicTraits(
                base.fontDescriptor.symbolicTraits.union(.italic))
            return NSFont(descriptor: desc, size: pt) ?? base
        case .mono:
            return codeNSFont(scale: scale, weight: resolvedWeight, italic: italic)
        }
    }

    /// AppKit monospace font (user-selected family or bundled JetBrains Mono, falling back to system monospaced).
    func codeNSFont(
        scale: CGFloat = 1,
        weight overrideWeight: NSFont.Weight? = nil,
        italic: Bool = false
    ) -> NSFont {
        let resolvedWeight = overrideWeight ?? weight.nsFontWeight
        let pt = CGFloat(size) * scale
        return resolveCodeNSFont(pt: pt, weight: resolvedWeight, italic: italic)
    }

    private static let codeFontCacheLock = NSLock()
    private static var codeFontCache: [String: NSFont] = [:]

    /// Code (blocks, diffs, tool output) always draws the characters in the file: a
    /// programming ligature turns `!=` into `≠` and `->` into an arrow, which is not what
    /// the file says. Cached because rows ask for it on every layout and estimate.
    private func resolveCodeNSFont(pt: CGFloat, weight: NSFont.Weight, italic: Bool) -> NSFont {
        let family = resolvedCodeFamily
        let key = "\(family ?? "")|\(pt)|\(weight.rawValue)|\(italic)"
        Self.codeFontCacheLock.lock()
        let cached = Self.codeFontCache[key]
        Self.codeFontCacheLock.unlock()
        if let cached { return cached }
        let font = Self.withoutLigatures(Self.resolveLigatedCodeNSFont(
            family: family, pt: pt, weight: weight, italic: italic))
        Self.codeFontCacheLock.lock()
        Self.codeFontCache[key] = font
        Self.codeFontCacheLock.unlock()
        return font
    }

    private static func resolveLigatedCodeNSFont(
        family: String?, pt: CGFloat, weight: NSFont.Weight, italic: Bool
    ) -> NSFont {
        if let family,
           let custom = resolveFamilyNSFont(family: family, size: pt, weight: weight, italic: italic)
        {
            return custom
        }
        let fallback = NSFont.monospacedSystemFont(ofSize: pt, weight: weight)
        guard italic else { return fallback }
        let desc = fallback.fontDescriptor.withSymbolicTraits(
            fallback.fontDescriptor.symbolicTraits.union(.italic))
        return NSFont(descriptor: desc, size: pt) ?? fallback
    }

    private struct FontMemberCandidate: Sendable {
        let postScript: String
        let weight: Int
        let isItalic: Bool
        let isCondensedOrExpanded: Bool
    }

    private static let familyMembersLock = NSLock()
    private static var familyMembersCache: [String: [FontMemberCandidate]] = [:]

    private static func cachedMembers(for family: String) -> [FontMemberCandidate] {
        familyMembersLock.lock()
        if let cached = familyMembersCache[family] {
            familyMembersLock.unlock()
            return cached
        }
        familyMembersLock.unlock()

        let italicMask = NSFontTraitMask.italicFontMask.rawValue
        let condensedOrExpandedMask =
            NSFontTraitMask.condensedFontMask.rawValue
            | NSFontTraitMask.expandedFontMask.rawValue
            | NSFontTraitMask.compressedFontMask.rawValue
            | NSFontTraitMask.narrowFontMask.rawValue

        let members = NSFontManager.shared.availableMembers(ofFontFamily: family) ?? []
        let parsed: [FontMemberCandidate] = members.compactMap { entry in
            guard entry.count >= 4,
                  let ps = entry[0] as? String,
                  let w = entry[2] as? Int,
                  let traits = entry[3] as? UInt
            else { return nil }
            return FontMemberCandidate(
                postScript: ps,
                weight: w,
                isItalic: (traits & italicMask) != 0,
                isCondensedOrExpanded: (traits & condensedOrExpandedMask) != 0)
        }

        familyMembersLock.lock()
        familyMembersCache[family] = parsed
        familyMembersLock.unlock()
        return parsed
    }

    /// Resolves a named font family to the closest matching `NSFont` for `weight` and `italic`.
    /// Uses cached `availableMembers(ofFontFamily:)` so families missing intermediate weights (e.g. Medium)
    /// pick the nearest weight in the same family rather than silently falling back to Helvetica.
    static func resolveFamilyNSFont(
        family: String,
        size pt: CGFloat,
        weight: NSFont.Weight,
        italic: Bool
    ) -> NSFont? {
        if family == Typography.defaultCodeFamily,
           let postScript = jetBrainsPostScriptName(for: weight, italic: italic),
           let font = NSFont(name: postScript, size: pt)
        {
            return font
        }

        let candidates = cachedMembers(for: family)
        guard !candidates.isEmpty else { return nil }

        let targetAppKitWeight = appKitWeight(for: weight)

        // Prefer matching italic trait; if italic was requested and the family has no
        // italic faces, pick the best upright face and convert it to italic below.
        let matchingItalic = candidates.filter { $0.isItalic == italic }
        let pool = matchingItalic.isEmpty ? candidates.filter { !$0.isItalic } : matchingItalic
        let searchPool = pool.isEmpty ? candidates : pool

        let best = searchPool.min { lhs, rhs in
            if lhs.isCondensedOrExpanded != rhs.isCondensedOrExpanded {
                return !lhs.isCondensedOrExpanded
            }
            let ld = abs(lhs.weight - targetAppKitWeight)
            let rd = abs(rhs.weight - targetAppKitWeight)
            if ld != rd { return ld < rd }
            // Break ties toward slightly lighter/regular weight so Regular wins over Bold for Medium.
            return lhs.weight < rhs.weight
        }

        guard let best, let font = NSFont(name: best.postScript, size: pt) else { return nil }
        if italic && !best.isItalic {
            let converted = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            if converted.familyName == font.familyName {
                return converted
            }
        }
        return font
    }

    /// Maps `NSFont.Weight` onto `NSFontManager`'s 0...15 weight scale (5 = Regular, 6 = Medium, 8 = Semibold, 9 = Bold).
    static func appKitWeight(for weight: NSFont.Weight) -> Int {
        if weight.rawValue >= NSFont.Weight.heavy.rawValue { return 11 }
        if weight.rawValue >= NSFont.Weight.bold.rawValue { return 9 }
        if weight.rawValue >= NSFont.Weight.semibold.rawValue { return 8 }
        if weight.rawValue >= NSFont.Weight.medium.rawValue { return 6 }
        if weight.rawValue <= NSFont.Weight.light.rawValue { return 3 }
        return 5
    }

    /// Maps an `NSFont.Weight` + italic flag onto the exact bundled JetBrains Mono face.
    /// Bundled faces stop at ExtraBold, so `.heavy` / `.black` map cleanly to `ExtraBold`.
    static func jetBrainsPostScriptName(for weight: NSFont.Weight, italic: Bool) -> String? {
        let suffix: String
        if weight.rawValue >= NSFont.Weight.heavy.rawValue {
            suffix = italic ? "ExtraBoldItalic" : "ExtraBold"
        } else if weight.rawValue >= NSFont.Weight.bold.rawValue {
            suffix = italic ? "BoldItalic" : "Bold"
        } else if weight.rawValue >= NSFont.Weight.semibold.rawValue {
            suffix = italic ? "SemiBoldItalic" : "SemiBold"
        } else if weight.rawValue >= NSFont.Weight.medium.rawValue {
            suffix = italic ? "MediumItalic" : "Medium"
        } else {
            suffix = italic ? "Italic" : "Regular"
        }
        return "JetBrainsMono-\(suffix)"
    }
}

/// App-owned typography settings for Pcode's native views (Peek and AppKit transcript).
///
/// Independent of the user's Ghostty terminal config: ships with JetBrains Mono bundled
/// in `Contents/Resources/Fonts` (registered via `ATSApplicationFontsPath`) and persists
/// user preferences in `UserDefaults`.
final class Typography: ObservableObject {
    static let shared: Typography = {
        let typography = Typography()
        AppPalette.use(typography.palette)
        AppPalette.currentProse = typography.proseColor
        return typography
    }()

    /// Bundled default monospace font family.
    static let defaultCodeFamily = "JetBrains Mono"
    /// Default prose font family (ships with macOS; falls back to the system font if missing).
    static let defaultProseFamily = "Avenir"
    /// Stored `proseFamily` value that selects the macOS system font (SF Pro). It is not a
    /// real family name, so it doubles as the label shown in the font picker.
    static let systemProseFamily = "System (SF Pro)"
    static let defaultSize: Double = 16
    static let secondarySize: CGFloat = 13
    static let minSize: Double = 11
    static let maxSize: Double = 22
    /// Transcript prose measure in average characters per line, for every session in every
    /// window. A split's
    /// columns are narrower by their own width (`SessionSplit.comfortableCharacters`).
    static let defaultProseWidth: Double = 100
    static let minProseWidth: Double = 60
    static let maxProseWidth: Double = 200

    enum Style: String, CaseIterable, Identifiable, Sendable {
        /// Proportional sans (Avenir by default) for prose/UI, JetBrains Mono for code and tool calls.
        case sansAndMono = "sans_mono"
        /// JetBrains Mono everywhere for a unified, terminal-native feel.
        case mono = "mono"

        var id: String { rawValue }

        var label: String {
            switch self {
            case .sansAndMono: return "Sans + Mono"
            case .mono: return "Mono"
            }
        }
    }

    enum Weight: String, CaseIterable, Identifiable, Sendable {
        case regular
        case medium
        case semibold
        case bold

        var id: String { rawValue }

        var label: String {
            switch self {
            case .regular: return "Regular"
            case .medium: return "Medium"
            case .semibold: return "Semibold"
            case .bold: return "Bold"
            }
        }

        var fontWeight: Font.Weight {
            switch self {
            case .regular: return .regular
            case .medium: return .medium
            case .semibold: return .semibold
            case .bold: return .bold
            }
        }

        var nsFontWeight: NSFont.Weight {
            switch self {
            case .regular: return .regular
            case .medium: return .medium
            case .semibold: return .semibold
            case .bold: return .bold
            }
        }

        /// Emphasized weight for bold/strong spans and headings so they still stand out
        /// when the user picks a heavier base weight. Never semibold: Avenir has no such
        /// face, and its nearest one is Medium, which hardly differs from the text around it.
        var nsEmphasisWeight: NSFont.Weight {
            self == .bold ? .heavy : .bold
        }
    }

    private enum Keys {
        static let style = "PCodeTypographyStyle"
        static let size = "PCodeTypographySize"
        static let weight = "PCodeTypographyWeight"
        static let proseFamily = "PCodeTypographyProseFamily"
        static let codeFamily = "PCodeTypographyCodeFamily"
        static let proseWidth = "PCodeTypographyProseWidth"
        static let windowAppearance = "PCodeWindowAppearance"
        static let lightPalette = "PcodeLightPalette"
        static let darkPalette = "PcodeDarkPalette"
        /// Before each appearance had its own: one palette for both.
        static let sharedPalette = "PcodeColorPalette"
        static let matchesModel = "PcodePaletteMatchesModel"
        static let proseColor = "PcodeProseColor"
        static let darkCanvas = "PcodeDarkCanvas"
        /// Before Soft Dark, a Bool: whether the dark canvas was Hard Dark.
        static let hardDark = "PcodeHardDark"
    }

    private let defaults: UserDefaults
    private let codeFamilyAvailable: Bool

    @Published var style: Style {
        didSet {
            guard style != oldValue else { return }
            defaults.set(style.rawValue, forKey: Keys.style)
        }
    }

    @Published var size: Double {
        didSet {
            let clamped = Self.clampSize(size)
            if clamped != size {
                size = clamped
                return
            }
            guard size != oldValue else { return }
            defaults.set(size, forKey: Keys.size)
        }
    }

    @Published var weight: Weight {
        didSet {
            guard weight != oldValue else { return }
            defaults.set(weight.rawValue, forKey: Keys.weight)
        }
    }

    /// Optional custom font family for prose (`nil` = Avenir; `systemProseFamily` = SF Pro).
    @Published var proseFamily: String? {
        didSet {
            let normalized = TypographySnapshot.normalizedFamily(proseFamily)
            if normalized != proseFamily {
                proseFamily = normalized
                return
            }
            guard proseFamily != oldValue else { return }
            if let proseFamily {
                defaults.set(proseFamily, forKey: Keys.proseFamily)
            } else {
                defaults.removeObject(forKey: Keys.proseFamily)
            }
        }
    }

    /// Optional custom system font family for code/mono (`nil` = bundled JetBrains Mono).
    @Published var codeFamily: String? {
        didSet {
            let normalized = TypographySnapshot.normalizedFamily(codeFamily)
            if normalized != codeFamily {
                codeFamily = normalized
                return
            }
            guard codeFamily != oldValue else { return }
            if let codeFamily {
                defaults.set(codeFamily, forKey: Keys.codeFamily)
            } else {
                defaults.removeObject(forKey: Keys.codeFamily)
            }
        }
    }

    /// Transcript prose measure in average characters per line (see `defaultProseWidth`).
    @Published var proseWidth: Double {
        didSet {
            let clamped = Self.clampProseWidth(proseWidth)
            if clamped != proseWidth {
                proseWidth = clamped
                return
            }
            guard proseWidth != oldValue else { return }
            defaults.set(proseWidth, forKey: Keys.proseWidth)
        }
    }

    /// Nil follows macOS.
    @Published var windowAppearance: AppTheme.WindowAppearance? {
        didSet { persistTheme(windowAppearance?.rawValue, key: Keys.windowAppearance) }
    }

    /// The palette of light windows. Saved even when it is the default, which a value under
    /// `Keys.sharedPalette` would otherwise replace; the same goes for `darkPalette`.
    @Published var lightPalette: AppPalette {
        willSet { if self === Self.shared { AppPalette.use(.paired(light: newValue, dark: darkPalette)) } }
        didSet {
            guard lightPalette != oldValue else { return }
            defaults.set(lightPalette.id, forKey: Keys.lightPalette)
        }
    }

    /// The palette of dark windows.
    @Published var darkPalette: AppPalette {
        willSet { if self === Self.shared { AppPalette.use(.paired(light: lightPalette, dark: newValue)) } }
        didSet {
            guard darkPalette != oldValue else { return }
            defaults.set(darkPalette.id, forKey: Keys.darkPalette)
        }
    }

    /// The colours of Pcode's own controls and status marks, in light and dark windows.
    var palette: AppPalette { .paired(light: lightPalette, dark: darkPalette) }

    /// Each session takes the palette that suits its model (`AppPalette.matching(model:)`).
    /// The canvas and everything outside a session keep `palette`.
    @Published var matchesModel: Bool {
        didSet { defaults.set(matchesModel, forKey: Keys.matchesModel) }
    }

    /// The colour of the agent's prose.
    @Published var proseColor: ProseColor {
        willSet { if self === Self.shared { AppPalette.currentProse = newValue } }
        didSet { persistTheme(proseColor == .defaultValue ? nil : proseColor.rawValue, key: Keys.proseColor) }
    }

    /// Which of Pcode's dark canvases dark windows take.
    @Published var darkCanvas: AppCanvas.Tone {
        didSet { defaults.set(darkCanvas.rawValue, forKey: Keys.darkCanvas) }
    }

    /// Set while the override file holds one side's colours and the window follows macOS:
    /// whether that side is dark. The file has to be written again when macOS switches.
    private(set) var overrideSystemIsDark: Bool?

    /// Whether the override file has the wrong side's colours for macOS now. Its observers
    /// also hear of appearances that didn't change, and reloading the config causes one.
    func overrideIsStale(systemIsDark: Bool) -> Bool {
        overrideSystemIsDark.map { $0 != systemIsDark } ?? false
    }

    private func persistTheme(_ value: String?, key: String) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    /// Emits after any setting the Ghostty override file carries changes, so the caller
    /// can reload Ghostty's config (which re-syncs and re-reads the override).
    var ghosttyOverridePublisher: AnyPublisher<Void, Never> {
        Publishers.CombineLatest4(
            $codeFamily.map(TypographySnapshot.normalizedFamily),
            $windowAppearance, $lightPalette.combineLatest($darkPalette), $darkCanvas)
            .map { [$0, $1?.rawValue, $2.0.id, $2.1.id, $3.rawValue] }
            .removeDuplicates()
            .dropFirst()
            // @Published emits in willSet; hop so didSet has run before the file is written.
            .debounce(for: .zero, scheduler: DispatchQueue.main)
            .map { _ in () }
            .eraseToAnyPublisher()
    }

    /// Current immutable snapshot for AppKit layout and rendering.
    var snapshot: TypographySnapshot {
        TypographySnapshot(
            style: style,
            size: size,
            weight: weight,
            codeFamilyAvailable: codeFamilyAvailable,
            proseFamily: proseFamily,
            codeFamily: codeFamily,
            proseWidth: proseWidth)
    }

    /// Post-mutation, coalesced snapshot publisher (so `reset()` emits once, not 5x before mutation).
    var snapshotPublisher: AnyPublisher<TypographySnapshot, Never> {
        let available = codeFamilyAvailable
        let base = Publishers.CombineLatest3($style, $size, $weight)
        let families = Publishers.CombineLatest3($proseFamily, $codeFamily, $proseWidth)
        return Publishers.CombineLatest(base, families)
            .map { base, families in
                TypographySnapshot(
                    style: base.0,
                    size: Self.clampSize(base.1),
                    weight: base.2,
                    codeFamilyAvailable: available,
                    proseFamily: families.0,
                    codeFamily: families.1,
                    proseWidth: families.2)
            }
            .removeDuplicates()
            .dropFirst()
            .debounce(for: .zero, scheduler: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    init(defaults: UserDefaults = .standard, codeFamilyAvailable: Bool? = nil) {
        self.defaults = defaults
        self.codeFamilyAvailable = codeFamilyAvailable
            ?? NSFontManager.shared.availableFontFamilies.contains(Self.defaultCodeFamily)

        if let raw = defaults.string(forKey: Keys.style), let parsed = Style(rawValue: raw) {
            self.style = parsed
        } else {
            self.style = .sansAndMono
        }

        let storedSize = defaults.double(forKey: Keys.size)
        self.size = storedSize > 0 ? Self.clampSize(storedSize) : Self.defaultSize

        if let raw = defaults.string(forKey: Keys.weight), let parsed = Weight(rawValue: raw) {
            self.weight = parsed
        } else {
            self.weight = .medium
        }

        self.proseFamily = TypographySnapshot.normalizedFamily(
            defaults.string(forKey: Keys.proseFamily))
        self.codeFamily = TypographySnapshot.normalizedFamily(
            defaults.string(forKey: Keys.codeFamily))
        let storedProseWidth = defaults.double(forKey: Keys.proseWidth)
        self.proseWidth = storedProseWidth > 0
            ? Self.clampProseWidth(storedProseWidth) : Self.defaultProseWidth
        self.windowAppearance = defaults.string(forKey: Keys.windowAppearance)
            .flatMap(AppTheme.WindowAppearance.init(rawValue:))
        let sharedPalette = AppPalette.named(defaults.string(forKey: Keys.sharedPalette))
        self.lightPalette = AppPalette.named(defaults.string(forKey: Keys.lightPalette))
            ?? sharedPalette ?? .defaultLight
        self.darkPalette = AppPalette.named(defaults.string(forKey: Keys.darkPalette))
            ?? sharedPalette ?? .defaultDark
        self.matchesModel = defaults.bool(forKey: Keys.matchesModel)
        self.proseColor = defaults.string(forKey: Keys.proseColor).flatMap(ProseColor.init) ?? .defaultValue
        let storedCanvas = defaults.string(forKey: Keys.darkCanvas).flatMap(AppCanvas.Tone.init(rawValue:))
        self.darkCanvas = storedCanvas.flatMap { $0.isLight ? nil : $0 }
            ?? (defaults.bool(forKey: Keys.hardDark) ? .hardDark : .dark)
    }

    static func clampSize(_ value: Double) -> Double {
        guard value.isFinite else {
            return value.isNaN ? defaultSize : (value > 0 ? maxSize : minSize)
        }
        return min(max(value.rounded(), minSize), maxSize)
    }

    static func clampProseWidth(_ value: Double) -> Double {
        guard value.isFinite else { return defaultProseWidth }
        return min(max(value.rounded(), minProseWidth), maxProseWidth)
    }

    func increaseSize() {
        size = Self.clampSize(size + 1)
    }

    func decreaseSize() {
        size = Self.clampSize(size - 1)
    }

    func resetSize() {
        size = Self.defaultSize
    }

    func reset() {
        style = .sansAndMono
        size = Self.defaultSize
        weight = .medium
        proseFamily = nil
        codeFamily = nil
        proseWidth = Self.defaultProseWidth
        windowAppearance = nil
        lightPalette = .defaultLight
        darkPalette = .defaultDark
        matchesModel = false
        proseColor = .defaultValue
        darkCanvas = .dark
    }

    /// Prose/body font according to the selected style preset.
    func proseFont(scale: CGFloat = 1, weight overrideWeight: Font.Weight? = nil) -> Font {
        let nsWeight = overrideWeight.map(Self.nsFontWeight(from:))
        return Font(snapshot.proseNSFont(scale: scale, weight: nsWeight) as CTFont)
    }

    /// Code/monospace font (user-selected family or bundled JetBrains Mono, falling back to system monospaced).
    func codeFont(scale: CGFloat = 1, weight overrideWeight: Font.Weight? = nil) -> Font {
        let nsWeight = overrideWeight.map(Self.nsFontWeight(from:))
        return Font(snapshot.codeNSFont(scale: scale, weight: nsWeight) as CTFont)
    }

    static func nsFontWeight(from weight: Font.Weight) -> NSFont.Weight {
        switch weight {
        case .ultraLight: return .ultraLight
        case .thin: return .thin
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .heavy: return .heavy
        case .black: return .black
        default: return .regular
        }
    }

    static func makeCodeFont(
        baseSize: CGFloat,
        scale: CGFloat = 1,
        weight: Font.Weight,
        familyAvailable: Bool,
        family: String? = nil
    ) -> Font {
        let snap = TypographySnapshot(
            style: .mono,
            size: Double(baseSize),
            weight: .regular,
            codeFamilyAvailable: familyAvailable,
            codeFamily: family)
        return Font(snap.codeNSFont(scale: scale, weight: nsFontWeight(from: weight)) as CTFont)
    }

    var isCodeFamilyAvailable: Bool { codeFamilyAvailable }

    /// Inline code scale: slightly smaller beside proportional sans, full size in all-mono.
    var inlineCodeScale: CGFloat {
        style == .sansAndMono ? 0.86 : 1.0
    }

    /// Code block scale: slightly tighter than body prose so long lines fit cleanly.
    var codeBlockScale: CGFloat {
        style == .sansAndMono ? 0.92 : 0.95
    }

    // MARK: - System font discovery

    struct DiscoveredFontFamilies: Equatable, Sendable {
        let all: [String]
        let monospace: [String]
    }

    /// Thread-safe, one-shot cache for system font discovery so Settings › Appearance scans once
    /// per launch and concurrent callers share the same in-flight scan.
    final class SystemFontCache: @unchecked Sendable {
        private let lock = NSLock()
        private var cachedValue: DiscoveredFontFamilies?
        private var inFlightTask: Task<DiscoveredFontFamilies, Never>?
        private var generation: UInt64 = 0

        var cached: DiscoveredFontFamilies? {
            lock.withLock { cachedValue }
        }

        func invalidate() {
            let previous: Task<DiscoveredFontFamilies, Never>? = lock.withLock {
                generation &+= 1
                cachedValue = nil
                let task = inFlightTask
                inFlightTask = nil
                return task
            }
            previous?.cancel()
        }

        func discover(
            scanner: () -> (all: [String], monospace: [String])
        ) -> DiscoveredFontFamilies {
            let capturedGeneration: UInt64
            if let existing = lock.withLock({ () -> DiscoveredFontFamilies? in
                cachedValue
            }) {
                return existing
            }
            capturedGeneration = lock.withLock { generation }
            let scanned = scanner()
            let result = DiscoveredFontFamilies(all: scanned.all, monospace: scanned.monospace)
            return lock.withLock {
                if let existing = cachedValue { return existing }
                if generation == capturedGeneration {
                    cachedValue = result
                }
                return result
            }
        }

        func load(
            scanner: @escaping @Sendable () -> (all: [String], monospace: [String])
        ) async -> DiscoveredFontFamilies {
            if let existing = cached {
                return existing
            }
            let task: Task<DiscoveredFontFamilies, Never> = lock.withLock {
                if let existing = inFlightTask { return existing }
                let capturedGeneration = generation
                let created = Task.detached(priority: .userInitiated) { [weak self] in
                    let scanned = scanner()
                    let result = DiscoveredFontFamilies(all: scanned.all, monospace: scanned.monospace)
                    guard let self else { return result }
                    return self.lock.withLock {
                        if self.generation != capturedGeneration {
                            return result
                        }
                        if let existing = self.cachedValue {
                            self.inFlightTask = nil
                            return existing
                        }
                        self.cachedValue = result
                        self.inFlightTask = nil
                        return result
                    }
                }
                inFlightTask = created
                return created
            }
            return await task.value
        }
    }

    private static let systemFontCache = SystemFontCache()

    /// Cached font families if already scanned, or `nil` before the first scan completes.
    static var cachedSystemFontFamilies: DiscoveredFontFamilies? {
        systemFontCache.cached
    }

    /// Clears the cached system font list (for tests or after font registration changes).
    static func invalidateSystemFontFamiliesCache() {
        systemFontCache.invalidate()
    }

    /// Discovers all user-facing font families and fixed-pitch (monospace) families in a single pass,
    /// caching the result so revisiting Settings › Appearance does not rescan system fonts.
    static func discoverSystemFontFamilies() -> (all: [String], monospace: [String]) {
        let result = systemFontCache.discover(scanner: scanSystemFontFamilies)
        return (all: result.all, monospace: result.monospace)
    }

    /// Returns cached system font families immediately if available, or scans once off the main
    /// thread and caches the result for all future callers.
    static func loadSystemFontFamilies() async -> DiscoveredFontFamilies {
        await systemFontCache.load(scanner: scanSystemFontFamilies)
    }

    private static func scanSystemFontFamilies() -> (all: [String], monospace: [String]) {
        let cfNames = (CTFontManagerCopyAvailableFontFamilyNames() as? [String]) ?? []
        let all = Array(Set(cfNames.filter { !$0.hasPrefix(".") }))
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let mono = all.filter { family in
            if family == defaultCodeFamily { return true }
            let attrs = [kCTFontFamilyNameAttribute: family] as CFDictionary
            let descriptor = CTFontDescriptorCreateWithAttributes(attrs)
            guard let matches = CTFontDescriptorCreateMatchingFontDescriptors(descriptor, nil) as? [CTFontDescriptor],
                  !matches.isEmpty
            else { return false }
            return matches.contains { match in
                guard let traits = CTFontDescriptorCopyAttribute(match, kCTFontTraitsAttribute) as? [CFString: Any],
                      let symbolic = (traits[kCTFontSymbolicTrait] as? NSNumber)?.uint32Value
                else { return false }
                return (symbolic & CTFontSymbolicTraits.traitMonoSpace.rawValue) != 0
            }
        }
        return (all: all, monospace: mono)
    }

    /// All installed user-facing font families (excluding hidden `.`-prefixed system fonts).
    static func availableSystemFontFamilies() -> [String] {
        discoverSystemFontFamilies().all
    }

    /// Installed fixed-pitch (monospace) font families suitable for code blocks, diffs, and terminals.
    static func availableMonospaceFontFamilies() -> [String] {
        discoverSystemFontFamilies().monospace
    }

    // MARK: - Ghostty terminal typography override

    /// Managed Ghostty config snippet loaded after user config so terminal
    /// surfaces (the shell split) matches Pcode's code font family and base size.
    static var ghosttyOverrideFilePath: String {
        PCode.statePath("ghostty-typography.conf")
    }

    /// Generates the Ghostty config snippet for the given monospace family and window appearance.
    static func ghosttyOverrideConfigText(
        codeFamily: String?,
        codeFamilyAvailable: Bool,
        appearance: AppTheme.WindowAppearance = .system
    ) -> String {
        let resolved = TypographySnapshot.normalizedFamily(codeFamily)
            ?? (codeFamilyAvailable ? defaultCodeFamily : nil)

        var lines: [String] = [
            "# Managed by Pcode.app typography settings.",
            "font-family = \"\"",
            "font-family-bold = \"\"",
            "font-family-italic = \"\"",
            "font-family-bold-italic = \"\"",
            "font-style = default",
            "font-style-bold = default",
            "font-style-italic = default",
            "font-style-bold-italic = default",
        ]
        if let resolved {
            let safe = sanitizeGhosttyConfigValue(resolved)
            if !safe.isEmpty {
                lines.append("font-family = \"\(safe)\"")
            }
        }
        lines.append("font-size = \(Int(defaultSize))")
        // Ghostty's split grab handle floats over row 0 of every surface; Pcode lays out its
        // own panes and has no Ghostty splits to rearrange.
        lines.append("drag-handle = never")
        lines.append("window-theme = \(appearance.rawValue)")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Ghostty's config `LineIterator` strips outer quotes verbatim without unescaping backslashes,
    /// so sanitize by dropping control chars and double quotes rather than inserting backslashes.
    private static func sanitizeGhosttyConfigValue(_ value: String) -> String {
        let filtered = value.unicodeScalars.filter {
            $0.value >= 0x20 && $0.value != 0x7F && $0 != "\""
        }
        return String(String.UnicodeScalarView(filtered))
    }

    /// Writes `ghosttyOverrideFilePath` atomically and returns the path if ready.
    @discardableResult
    func syncGhosttyOverrideFile(
        to path: String? = nil,
        userConfig: AppTheme.UserConfig = AppTheme.userConfig(arguments: CommandLine.arguments),
        systemIsDark: @autoclosure () -> Bool = NSApplication.shared.effectiveAppearance.isDark
    ) -> String? {
        let targetPath = path ?? Self.ghosttyOverrideFilePath
        let url = URL(fileURLWithPath: targetPath)
        let dir = url.deletingLastPathComponent()
        let appearance = windowAppearance ?? .system
        let light = AppCanvas(palette: lightPalette, tone: .light)
        let dark = AppCanvas(palette: darkPalette, tone: darkCanvas)
        func write(_ canvas: AppCanvas) throws -> String {
            let file = dir.appendingPathComponent(canvas.fileName)
            let text = canvas.ghosttyTheme
            if (try? String(contentsOf: file, encoding: .utf8)) != text {
                try text.write(to: file, atomically: true, encoding: .utf8)
            }
            return AppTheme.quoted(file.path)
        }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var content = Self.ghosttyOverrideConfigText(
                codeFamily: codeFamily, codeFamilyAvailable: codeFamilyAvailable, appearance: appearance)
            // Explicit colours in Ghostty config win over a theme, but not over later lines.
            var inlineColors = userConfig.setsColors
            if let lightPath = try? write(light), let darkPath = try? write(dark) {
                content += "theme = light:\(lightPath),dark:\(darkPath)\n"
            } else {
                // A failed theme file must not disable the rest of the terminal overrides.
                inlineColors = true
            }
            overrideSystemIsDark = inlineColors && appearance == .system ? systemIsDark() : nil
            if inlineColors {
                let isDark = overrideSystemIsDark ?? (appearance == .dark)
                content += (isDark ? dark : light).ghosttyTheme + "bold-color =\n"
            }
            if let existing = try? String(contentsOf: url, encoding: .utf8), existing == content {
                return targetPath
            }
            try content.write(to: url, atomically: true, encoding: .utf8)
            return targetPath
        } catch {
            return nil
        }
    }
}

/// Workspace-wide ⌘+ / ⌘= / ⌘- / ⌘0 font-size shortcut matcher.
enum FontSizeShortcut: Equatable, Sendable {
    case increase
    case decrease
    case reset

    static func match(charactersIgnoringModifiers: String?, modifierFlags: NSEvent.ModifierFlags) -> Self? {
        guard let chars = charactersIgnoringModifiers, !chars.isEmpty else { return nil }
        let mods = modifierFlags.intersection([.command, .shift, .option, .control])
        if (chars == "=" || chars == "+") && (mods == .command || mods == [.command, .shift]) {
            return .increase
        }
        if chars == "-" && mods == .command {
            return .decrease
        }
        if chars == "0" && mods == .command {
            return .reset
        }
        return nil
    }

    static func match(_ event: NSEvent) -> Self? {
        match(charactersIgnoringModifiers: event.charactersIgnoringModifiers, modifierFlags: event.modifierFlags)
    }
}
