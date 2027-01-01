import AppKit
import Combine
import GhosttyKit
import SwiftUI

/// The one look every popup in the app shares: the composer's pill popups, the
/// `/` and `@` completion menus, the usage card, the files dropdown and the
/// terminal popup layer.
///
/// - Surface: the terminal's background lifted a little (toward white in a dark
///   theme, toward black in a light one), a 12pt continuous radius, the split
///   divider as a hairline and one shadow.
/// - Rows: a 6pt highlight that means keyboard or pointer focus, and a checkmark
///   in the accent color that means "this is the current value".
/// - Type: `Typography`, scaled down for chrome, so popups follow the
///   user's typography setting.
///
/// Popups anchored to a control are presented with `.floatingCard(...)`, a
/// borderless child panel (see `FloatingCardController`). Overlays drawn
/// inside a pane (completion menus, the files dropdown) use `.pcodeCardSurface`.
enum FloatingCard {
    static let cornerRadius: CGFloat = 12
    static let rowRadius: CGFloat = 6
    /// Between a popup and the control or caret it grows out of.
    static let gap: CGFloat = 5
    /// Kept clear between a popup and the screen's edges.
    static let screenMargin: CGFloat = 6
    static let borderWidth: CGFloat = 1
    /// Padding inside a card with a header, and around a list's rows.
    static let padding: CGFloat = 10
    static let listPadding: CGFloat = 4
    static let rowHorizontalPadding: CGFloat = 8
    static let rowVerticalPadding: CGFloat = 5
    /// A child panel's transparent rim, so the card's shadow isn't cut off.
    static let shadowMargin: CGFloat = 24

    /// How far the surface is lifted from the terminal background.
    static let darkLift = 0.055
    static let lightLift = 0.015
    static let dockedDarkLift = 0.032
    static let dockedLightLift = 0.02

    /// The shared shadow recipe.
    struct Shadow: Equatable {
        let opacity: Double
        let radius: CGFloat
        let y: CGFloat
    }

    static func shadow(isLight: Bool, elevation: CardElevation) -> Shadow {
        switch elevation {
        case .floating: Shadow(opacity: isLight ? 0.14 : 0.36, radius: 16, y: 5)
        case .docked: Shadow(opacity: isLight ? 0.05 : 0.14, radius: 8, y: 2)
        case .modal: Shadow(opacity: isLight ? 0.22 : 0.45, radius: 18, y: 6)
        }
    }
}

/// How high a card sits: a popup, a panel resting in a margin (the docked usage
/// card), or a centered modal over a scrim.
enum CardElevation: Equatable {
    case floating
    case docked
    case modal
}

// MARK: - Colors

/// A card's colors, worked out from the terminal theme so contrast can be checked
/// before anything is drawn.
struct CardPalette: Equatable {
    let isLight: Bool
    let background: ThemeRGB
    let surface: ThemeRGB
    let dockedSurface: ThemeRGB
    let border: ThemeRGB
    let foreground: ThemeRGB
    /// Details, descriptions and hints: clearly quieter than `foreground`.
    let secondary: ThemeRGB
    /// Shortcut hints, counts and placeholders.
    let tertiary: ThemeRGB
    /// The checkmark on the current value, links and toggles.
    let accent: ThemeRGB
    /// The focused row's fill and its text.
    let selection: ThemeRGB
    let selectionText: ThemeRGB

    /// Text this faint on the surface falls back to something readable.
    static let minimumTextContrast = 4.5
    static let minimumSecondaryContrast = 3.0

    /// `systemAccent` is the Mac's accent colour (System Settings > Appearance), which
    /// marks the focused row and the current value as macOS menus do; pcode's own
    /// `selected` and `accent` styles still win where they are set.
    init(
        base: PickTheme.Base, border: ThemeRGB?, style: PickStyle? = nil,
        systemAccent: ThemeRGB? = nil
    ) {
        let background = base.background
        let isLight = background.luminance > 0.4
        self.isLight = isLight
        self.background = background
        let white = ThemeRGB(red: 1, green: 1, blue: 1)
        let black = ThemeRGB(red: 0, green: 0, blue: 0)
        let surface = isLight
            ? background.mixed(with: black, FloatingCard.lightLift)
            : background.mixed(with: white, FloatingCard.darkLift)
        self.surface = surface
        dockedSurface = isLight
            ? background.mixed(with: black, FloatingCard.dockedLightLift)
            : background.mixed(with: white, FloatingCard.dockedDarkLift)
        self.border = border ?? (isLight ? background.mixed(with: black, 0.12) : background.mixed(with: black, 0.4))

        let foreground = Self.readable(base.foreground, on: surface, minimum: Self.minimumTextContrast,
                                       isLight: isLight)
        self.foreground = foreground
        let dim = style?.dim.flatMap { $0.contrast(with: surface) >= Self.minimumSecondaryContrast ? $0 : nil }
        secondary = dim ?? Self.readable(foreground.mixed(with: surface, 0.36), on: surface,
                                         minimum: Self.minimumSecondaryContrast, isLight: isLight)
        tertiary = foreground.mixed(with: surface, 0.55)

        // pcode's own `selected` (completion menus), else the system accent, as every
        // other Mac menu shows its selection; without one (tests), the palette's cyan or
        // blue, as the terminal list does; else the foreground.
        let candidates = [
            style?.selected, systemAccent, base.palette[6], base.palette[4], base.palette[14], base.palette[12],
        ].compactMap { $0 }
        let accentSource = candidates.first { $0.contrast(with: surface) >= 1.6 } ?? foreground
        accent = Self.readable(style?.accent ?? accentSource, on: surface, minimum: Self.minimumSecondaryContrast,
                               isLight: isLight)
        let selection = surface.mixed(with: accentSource, isLight ? 0.16 : 0.24)
        self.selection = selection
        selectionText = Self.readable(foreground, on: selection, minimum: Self.minimumTextContrast, isLight: isLight)
    }

    /// `color` if it reads on `background`, else pushed toward black or white until it does.
    static func readable(_ color: ThemeRGB, on background: ThemeRGB, minimum: Double, isLight: Bool) -> ThemeRGB {
        guard color.contrast(with: background) < minimum else { return color }
        let target = isLight ? ThemeRGB(red: 0, green: 0, blue: 0) : ThemeRGB(red: 1, green: 1, blue: 1)
        var amount = 0.1
        var result = color
        while amount <= 1, result.contrast(with: background) < minimum {
            result = color.mixed(with: target, amount)
            amount += 0.1
        }
        return result
    }

    var colorScheme: ColorScheme { isLight ? .light : .dark }

    func fill(_ elevation: CardElevation) -> ThemeRGB {
        elevation == .docked ? dockedSurface : surface
    }

    /// The split divider for anything floating; a fainter line for a resting panel.
    func borderColor(_ elevation: CardElevation) -> Color {
        elevation == .docked ? foreground.color.opacity(0.08) : border.color
    }

    /// Quiet fills inside a card: the search field, badges, separators.
    var field: Color { foreground.color.opacity(isLight ? 0.06 : 0.08) }
    var separator: Color { foreground.color.opacity(isLight ? 0.10 : 0.09) }

    /// From the app's Ghostty config, remembered until the config changes. `palette` is the
    /// session's, for a card inside one.
    static func of(_ config: Ghostty.Config, in palette: AppPalette? = nil) -> CardPalette {
        let palette = palette ?? .current
        let cached = cacheLock.withLock { cache?.config === config ? cache?.cards[palette.id] : nil }
        if let cached { return cached }
        // Resolve dynamic AppKit colours outside the lock.
        let base = PickTheme.Base(config)
        let card = CardPalette(
            base: base, border: ThemeRGB(config.splitDividerColor),
            systemAccent: systemAccent(isLight: base.background.luminance > 0.4, in: palette))
        cacheLock.withLock {
            if cache?.config !== config { cache = (config, [:]) }
            cache?.cards[palette.id] = card
        }
        return card
    }

    /// The palette's accent as it draws in a light or dark card, if it resolves to sRGB.
    static func systemAccent(isLight: Bool, in palette: AppPalette) -> ThemeRGB? {
        var resolved: ThemeRGB?
        NSAppearance(named: isLight ? .aqua : .darkAqua)?.performAsCurrentDrawingAppearance {
            if let rgb = palette.color(.accent).usingColorSpace(.sRGB) {
                resolved = ThemeRGB(
                    red: Double(rgb.redComponent), green: Double(rgb.greenComponent), blue: Double(rgb.blueComponent))
            }
        }
        return resolved
    }

    private static let cacheLock = NSLock()
    private static var cache: (config: Ghostty.Config, cards: [String: CardPalette])?
}

// MARK: - Type

/// A card's fonts: `Typography`'s prose and code fonts, scaled for chrome.
/// Made once per typography setting, never while a popup is laid out.
struct CardFonts: Equatable {
    enum Role {
        /// A header's title.
        case title
        /// A row's name, a field's text.
        case body
        /// A row's description, a note.
        case detail
        /// A shortcut hint, a badge, a section label.
        case caption
        /// Paths and ids.
        case mono
        case monoCaption
    }

    static let titleScale: CGFloat = 0.87
    static let bodyScale: CGFloat = 0.83
    static let detailScale: CGFloat = 0.74
    static let captionScale: CGFloat = 0.67

    let snapshot: TypographySnapshot
    /// One row of body text, for lists that size themselves before laying out.
    let bodyLineHeight: CGFloat
    let detailLineHeight: CGFloat
    /// The body font's width per character, near enough, for sizing a list to its text.
    let bodyAdvance: CGFloat
    let detailAdvance: CGFloat

    private let fonts: [Key: NSFont]

    private struct Key: Hashable {
        let role: Int
        let weight: CGFloat
    }

    init(typography snapshot: TypographySnapshot) {
        self.snapshot = snapshot
        var fonts: [Key: NSFont] = [:]
        let weights: [NSFont.Weight] = [.regular, .medium, .semibold]
        for (index, role) in Self.roles.enumerated() {
            for weight in weights {
                fonts[Key(role: index, weight: weight.rawValue)] = Self.make(role, weight: weight, snapshot: snapshot)
            }
        }
        self.fonts = fonts
        let body = fonts[Key(role: 1, weight: NSFont.Weight.regular.rawValue)]!
        let bodyMedium = fonts[Key(role: 1, weight: NSFont.Weight.medium.rawValue)]!
        let detail = fonts[Key(role: 2, weight: NSFont.Weight.regular.rawValue)]!
        let layout = NSLayoutManager()
        bodyLineHeight = ceil(layout.defaultLineHeight(for: body))
        detailLineHeight = ceil(layout.defaultLineHeight(for: detail))
        bodyAdvance = Self.advance(of: bodyMedium)
        detailAdvance = Self.advance(of: detail)
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.snapshot == rhs.snapshot }

    private static let roles: [Role] = [.title, .body, .detail, .caption, .mono, .monoCaption]

    private static func make(_ role: Role, weight: NSFont.Weight, snapshot: TypographySnapshot) -> NSFont {
        switch role {
        case .title: snapshot.proseNSFont(scale: titleScale, weight: weight == .regular ? .semibold : weight)
        case .body: snapshot.proseNSFont(scale: bodyScale, weight: weight)
        case .detail: snapshot.proseNSFont(scale: detailScale, weight: weight)
        case .caption: snapshot.proseNSFont(scale: captionScale, weight: weight)
        case .mono: snapshot.codeNSFont(scale: detailScale, weight: weight)
        case .monoCaption: snapshot.codeNSFont(scale: captionScale, weight: weight)
        }
    }

    /// Average character width across mixed-case text, digits, and path punctuation.
    private static func advance(of font: NSFont) -> CGFloat {
        let sample = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789/-_." as NSString
        return ceil(sample.size(withAttributes: [.font: font]).width) / CGFloat(sample.length)
    }

    func nsFont(_ role: Role, weight: Font.Weight = .regular) -> NSFont {
        let index = Self.roles.firstIndex(of: role) ?? 1
        let key = Key(role: index, weight: Self.nsWeight(weight).rawValue)
        return fonts[key] ?? fonts[Key(role: index, weight: NSFont.Weight.regular.rawValue)]!
    }

    func font(_ role: Role, weight: Font.Weight = .regular) -> Font {
        Font(nsFont(role, weight: weight) as CTFont)
    }

    private static func nsWeight(_ weight: Font.Weight) -> NSFont.Weight {
        switch weight {
        case .semibold, .bold, .heavy, .black: .semibold
        case .medium: .medium
        default: .regular
        }
    }

    /// For the typography setting now, made at most once per setting.
    static var current: CardFonts {
        forSnapshot(Typography.shared.snapshot)
    }

    /// For a specific typography snapshot, cached under a lock.
    static func forSnapshot(_ snapshot: TypographySnapshot) -> CardFonts {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached, cached.snapshot == snapshot { return cached }
        let fonts = CardFonts(typography: snapshot)
        cached = fonts
        return fonts
    }

    private static let cacheLock = NSLock()
    private static var cached: CardFonts?
}

/// A card's palette and fonts, handed to everything inside it.
struct CardStyle: Equatable {
    var palette: CardPalette
    var fonts: CardFonts

    /// The app's terminal theme and the current typography.
    static func current(_ config: Ghostty.Config, in palette: AppPalette? = nil) -> CardStyle {
        CardStyle(palette: .of(config, in: palette), fonts: .current)
    }

    /// For a card presented outside a view that has the Ghostty app in its environment.
    static func app(in palette: AppPalette? = nil) -> CardStyle? {
        guard let config = (NSApp.delegate as? AppDelegate)?.ghostty.config else { return nil }
        return current(config, in: palette)
    }

    /// The app's, else plain dark colors (no app delegate: tests, previews).
    static var appOrDefault: CardStyle { appOrDefault(in: nil) }

    static func appOrDefault(in palette: AppPalette?) -> CardStyle {
        app(in: palette) ?? CardStyle(
            palette: CardPalette(
                base: PickTheme.Base(
                    background: ThemeRGB(red: 0.11, green: 0.11, blue: 0.12),
                    foreground: ThemeRGB(red: 0.9, green: 0.9, blue: 0.9)),
                border: nil),
            fonts: .current)
    }
}

private struct CardStyleKey: EnvironmentKey {
    static let defaultValue: CardStyle? = nil
}

extension EnvironmentValues {
    /// Set inside a card: rows and fonts take their colors and sizes from it. Nil
    /// elsewhere (a sheet showing the same list), where they keep the system's colors.
    var pcodeCardStyle: CardStyle? {
        get { self[CardStyleKey.self] }
        set { self[CardStyleKey.self] = newValue }
    }
}

private struct CardFontModifier: ViewModifier {
    let role: CardFonts.Role
    let weight: Font.Weight
    /// Outside a card: this font rather than the card's.
    var outside: Font?
    @Environment(\.pcodeCardStyle) private var style

    func body(content: Content) -> some View {
        if let outside, style == nil {
            content.font(outside)
        } else {
            content.font((style?.fonts ?? .current).font(role, weight: weight))
        }
    }
}

extension View {
    /// A card font for `role`: the typography setting's, not a fixed system size.
    func cardFont(_ role: CardFonts.Role, weight: Font.Weight = .regular) -> some View {
        modifier(CardFontModifier(role: role, weight: weight))
    }

    /// The card font for `role` inside a card, `outside` elsewhere: for views a
    /// popup shares with a pane (the plan list), which keep their own look there.
    func cardFont(_ role: CardFonts.Role, weight: Font.Weight = .regular, outside: Font) -> some View {
        modifier(CardFontModifier(role: role, weight: weight, outside: outside))
    }
}

// MARK: - Surface

private struct CardSurfaceModifier: ViewModifier {
    let style: CardStyle
    let elevation: CardElevation
    let flushTop: Bool

    func body(content: Content) -> some View {
        let palette = style.palette
        let radius = FloatingCard.cornerRadius
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: flushTop ? 0 : radius, bottomLeadingRadius: radius,
            bottomTrailingRadius: radius, topTrailingRadius: flushTop ? 0 : radius)
        let fill = palette.fill(elevation).color
        let shadow = FloatingCard.shadow(isLight: palette.isLight, elevation: elevation)
        content
            .environment(\.pcodeCardStyle, style)
            .font(style.fonts.font(.body))
            .foregroundStyle(palette.foreground.color, palette.secondary.color, palette.tertiary.color)
            .background(fill)
            .clipShape(shape)
            .overlay(
                shape
                    .strokeBorder(palette.borderColor(elevation), lineWidth: FloatingCard.borderWidth)
                    // Off the top edge, where what it hangs from clips it.
                    .padding(.top, flushTop ? -FloatingCard.borderWidth : 0)
                    .allowsHitTesting(false))
            .background(
                shape
                    .fill(fill)
                    .shadow(color: .black.opacity(shadow.opacity), radius: shadow.radius, x: 0, y: shadow.y))
            .environment(\.colorScheme, palette.colorScheme)
    }
}

extension View {
    /// The shared card: fill, radius, hairline, shadow, and the style its rows read.
    /// `flushTop` hangs it from the edge above: square there, with no hairline.
    func pcodeCardSurface(
        _ style: CardStyle, elevation: CardElevation = .floating, flushTop: Bool = false
    ) -> some View {
        modifier(CardSurfaceModifier(style: style, elevation: elevation, flushTop: flushTop))
    }
}

// MARK: - Rows and header

/// One row of a card's list. `highlighted` is keyboard or pointer focus (the 6pt
/// fill); `current` is the value in effect (the checkmark, when `showsCheck`).
struct CardRow<Content: View>: View {
    var highlighted: Bool
    var current = false
    /// Reserve the checkmark column: on when any row in the list can be current.
    var showsCheck = false
    var horizontalPadding = FloatingCard.rowHorizontalPadding
    var verticalPadding = FloatingCard.rowVerticalPadding
    /// Lets the highlight glide between rows of one list.
    var namespace: Namespace.ID?
    @ViewBuilder var content: () -> Content

    @Environment(\.pcodeCardStyle) private var style

    var body: some View {
        HStack(spacing: 8) {
            if showsCheck {
                CardCheckmark()
                    .opacity(current ? 1 : 0)
                    .frame(width: 12, alignment: .center)
            }
            content()
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .foregroundStyle(textColor)
        .background {
            if highlighted {
                highlight
            }
        }
        .contentShape(Rectangle())
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    @ViewBuilder
    private var highlight: some View {
        let shape = RoundedRectangle(cornerRadius: FloatingCard.rowRadius, style: .continuous)
        if let namespace {
            shape.fill(highlightColor).matchedGeometryEffect(id: "pcode.card.highlight", in: namespace)
        } else {
            shape.fill(highlightColor)
        }
    }

    /// Outside a card (a sheet), the system accent's own tint, as a card's selection is.
    private var highlightColor: Color { style?.palette.selection.color ?? Color.accentColor.opacity(0.2) }
    private var textColor: AnyShapeStyle {
        if highlighted, let style { return AnyShapeStyle(style.palette.selectionText.color) }
        return AnyShapeStyle(.primary)
    }
}

/// Scrolling or refiltering under a stationary pointer must not override keyboard
/// selection. Keep raw motion out of SwiftUI state; only a new row needs a redraw.
final class CardPointer {
    private var location: CGPoint?

    func reset(to point: CGPoint) { location = point }

    func moved(to point: CGPoint) -> Bool {
        guard point != location else { return false }
        location = point
        return true
    }
}

/// VoiceOver for card lists whose keyboard stays in a text field (the `/` and `@`
/// menus, a picker's search line): moving the highlight doesn't move VoiceOver's
/// cursor, so the newly highlighted row is announced instead, as a combo box does.
enum CardAccessibility {
    /// A row as VoiceOver reads it: its name, then its description if it has one.
    static func label(_ title: String, _ detail: String) -> String {
        detail.isEmpty ? title : "\(title), \(detail)"
    }

    @MainActor
    static func announceHighlight(_ label: String) {
        guard !label.isEmpty, NSWorkspace.shared.isVoiceOverEnabled, let app = NSApp else { return }
        let element: Any = app.keyWindow ?? app
        NSAccessibility.post(
            element: element,
            notification: .announcementRequested,
            userInfo: [
                .announcement: label,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
    }
}

/// The mark on a list's current value, in the card's accent.
struct CardCheckmark: View {
    @Environment(\.pcodeCardStyle) private var style

    var body: some View {
        Image(systemName: "checkmark")
            .cardFont(.detail, weight: .semibold)
            .foregroundStyle(style?.palette.accent.color ?? Color.accentColor)
            .accessibilityHidden(true)
    }
}

/// A card's optional header: icon, title, then a shortcut hint and any trailing controls.
struct CardHeader<Trailing: View>: View {
    let icon: String
    var iconColor: Color?
    let title: String
    var shortcut: String?
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .cardFont(.body, weight: .semibold)
                .foregroundStyle(iconColor.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
            Text(title)
                .cardFont(.title)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if let shortcut {
                Text(shortcut)
                    .cardFont(.monoCaption, weight: .medium)
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel("Shortcut \(shortcut)")
            }
            trailing()
        }
        .padding(.horizontal, 4)
    }
}

extension CardHeader where Trailing == EmptyView {
    init(icon: String, iconColor: Color? = nil, title: String, shortcut: String? = nil) {
        self.init(icon: icon, iconColor: iconColor, title: title, shortcut: shortcut) { EmptyView() }
    }
}

/// The hairline between a card's sections.
struct CardDivider: View {
    var axis = Axis.horizontal
    @Environment(\.pcodeCardStyle) private var style

    var body: some View {
        Rectangle()
            .fill(style?.palette.separator ?? Color.primary.opacity(0.1))
            .frame(width: axis == .vertical ? 1 : nil, height: axis == .horizontal ? 1 : nil)
            .accessibilityHidden(true)
    }
}

/// A small capsule label inside a card (a count, a backend, a scope).
struct CardBadge: View {
    let text: String
    var tint: Color?

    @Environment(\.pcodeCardStyle) private var style

    var body: some View {
        Text(text)
            .cardFont(.caption, weight: .medium)
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule(style: .continuous).fill(tint?.opacity(0.14) ?? style?.palette.field
                ?? Color.primary.opacity(0.08)))
    }
}

// MARK: - Menu keys

private struct CardMenuKeyboard: ViewModifier {
    let count: Int
    @Binding var focused: Int?
    let start: Int?
    let onAccept: (Int) -> Void

    @FocusState private var hasFocus: Bool

    func body(content: Content) -> some View {
        content
            .focusable()
            .focusEffectDisabled()
            .focused($hasFocus)
            .onKeyPress(.upArrow) {
                move(-1)
                return .handled
            }
            .onKeyPress(.downArrow) {
                move(1)
                return .handled
            }
            .onKeyPress(.return) {
                guard let focused, focused >= 0, focused < count else { return .ignored }
                onAccept(focused)
                return .handled
            }
            .onChange(of: count) { _, newCount in
                if let current = focused, current >= newCount {
                    focused = newCount > 0 ? newCount - 1 : nil
                }
            }
            .onAppear { hasFocus = true }
    }

    private func move(_ step: Int) {
        guard count > 0 else { return }
        // The first arrow starts from the current value, else an end of the list.
        guard let focused else {
            self.focused = start ?? (step > 0 ? 0 : count - 1)
            return
        }
        self.focused = min(max(focused + step, 0), count - 1)
    }
}

extension View {
    /// Arrow keys move a card list's highlight and Return picks the highlighted row.
    /// Nothing is highlighted until the keyboard or pointer moves.
    func cardMenuKeyboard(
        count: Int, focused: Binding<Int?>, start: Int? = nil, onAccept: @escaping (Int) -> Void
    ) -> some View {
        modifier(CardMenuKeyboard(count: count, focused: focused, start: start, onAccept: onAccept))
    }
}

// MARK: - Placement

/// Where a popup goes beside the control it belongs to, in AppKit's y-up screen
/// coordinates: on its preferred side when there is room, else the other side,
/// and always inside `bounds`.
enum FloatingPlacement {
    enum Edge: Equatable {
        case above
        case below
        /// To the right with the tops level, as a submenu, or below when there is no room there.
        case trailing

        var opposite: Edge { self == .above ? .below : .above }
    }

    enum Alignment: Equatable {
        case leading
        case center
        case trailing
    }

    struct Result: Equatable {
        let frame: CGRect
        let edge: Edge
    }

    /// How a leading-aligned card wider than `width` takes the rest: to the left as far as
    /// `minX`, then to the right.
    struct LeftGrowth {
        let width: CGFloat
        let minX: CGFloat

        func minX(width cardWidth: CGFloat, anchor: CGRect) -> CGFloat {
            max(anchor.minX - max(0, cardWidth - width), min(anchor.minX, minX))
        }
    }

    static func place(
        size: CGSize, anchor: CGRect, preferred: Edge, alignment: Alignment,
        gap: CGFloat = FloatingCard.gap, bounds: CGRect, leftGrowth: LeftGrowth? = nil
    ) -> Result {
        if preferred == .trailing {
            let x = anchor.maxX + gap
            guard x + size.width <= bounds.maxX else {
                return place(
                    size: size, anchor: anchor, preferred: .below, alignment: alignment, gap: gap, bounds: bounds,
                    leftGrowth: leftGrowth)
            }
            let y = max(min(anchor.maxY, bounds.maxY) - size.height, bounds.minY)
            return Result(frame: CGRect(origin: CGPoint(x: x, y: y), size: size), edge: .trailing)
        }
        let roomAbove = bounds.maxY - anchor.maxY - gap
        let roomBelow = anchor.minY - gap - bounds.minY
        func room(_ edge: Edge) -> CGFloat { edge == .above ? roomAbove : roomBelow }
        let edge: Edge
        if size.height <= room(preferred) {
            edge = preferred
        } else if size.height <= room(preferred.opposite) {
            edge = preferred.opposite
        } else {
            edge = room(preferred) >= room(preferred.opposite) ? preferred : preferred.opposite
        }
        var y = edge == .above ? anchor.maxY + gap : anchor.minY - gap - size.height
        // Too tall for either side: kept on screen, over the anchor if it must be.
        y = min(max(y, bounds.minY), bounds.maxY - size.height)
        if size.height > bounds.height { y = bounds.maxY - size.height }

        var x: CGFloat = switch alignment {
        case .leading: leftGrowth?.minX(width: size.width, anchor: anchor) ?? anchor.minX
        case .center: anchor.midX - size.width / 2
        case .trailing: anchor.maxX - size.width
        }
        x = min(max(x, bounds.minX), bounds.maxX - size.width)
        if size.width > bounds.width { x = bounds.minX }
        return Result(frame: CGRect(origin: CGPoint(x: x, y: y), size: size), edge: edge)
    }

    /// How tall a card can be on `edge` without leaving `bounds` or covering its anchor.
    static func room(on edge: Edge, anchor: CGRect, gap: CGFloat = FloatingCard.gap, bounds: CGRect) -> CGFloat {
        switch edge {
        case .above: max(0, bounds.maxY - anchor.maxY - gap)
        case .below: max(0, anchor.minY - gap - bounds.minY)
        case .trailing: bounds.height
        }
    }

    /// The unit point of a card of `size` at `frame` nearest `anchor`, which the
    /// enter animation grows from.
    static func growthAnchor(frame: CGRect, anchor: CGRect, edge: Edge) -> UnitPoint {
        if edge == .trailing {
            let y = min(max(anchor.midY, frame.minY), frame.maxY)
            return UnitPoint(x: 0, y: frame.height > 0 ? (frame.maxY - y) / frame.height : 0.5)
        }
        let x = frame.width > 0 ? (min(max(anchor.midX, frame.minX), frame.maxX) - frame.minX) / frame.width : 0.5
        // SwiftUI's unit points are y-down: a card above its anchor grows from its bottom.
        return UnitPoint(x: x, y: edge == .above ? 1 : 0)
    }
}

// MARK: - Presentation

/// Options for `.floatingCard`.
struct FloatingCardOptions: Equatable {
    var edge: FloatingPlacement.Edge = .above
    var alignment: FloatingPlacement.Alignment = .leading
    /// The width of other controls right after this one, which the card opens past.
    var clearance: CGFloat = 0
    /// A leading-aligned card wider than this takes the rest of its width to the left, inside
    /// its window, leaving the room on its right for what opens there.
    var growsLeftPast: CGFloat?
    /// Opened by the pointer resting on its control: it leaves the keyboard where it is and
    /// closes once the pointer has left both. A click on the control pins it open.
    var hover = false
    /// Stays open while the window behind it changes what it shows. Typing goes to the
    /// window, and closes the card.
    var staysWhileWorking = false
}

extension View {
    /// Shows `card` on the shared surface beside this view while `isPresented`,
    /// as `.popover` would: a click outside or Esc closes it (setting
    /// `isPresented` false), a click on this view again toggles it, the keyboard
    /// goes to it while open and back to where it was when it closes.
    ///
    /// With `hover` the card only stays while the pointer is on it or this view, and
    /// `onPin` reports a click on this view, after which it behaves like any other card.
    func floatingCard<Card: View>(
        isPresented: Binding<Bool>,
        edge: FloatingPlacement.Edge = .above,
        alignment: FloatingPlacement.Alignment = .leading,
        clearance: CGFloat = 0,
        growsLeftPast: CGFloat? = nil,
        hover: Bool = false,
        onPin: (() -> Void)? = nil,
        @ViewBuilder card: @escaping () -> Card
    ) -> some View {
        modifier(FloatingCardModifier(
            isPresented: isPresented,
            options: FloatingCardOptions(
                edge: edge, alignment: alignment, clearance: clearance, growsLeftPast: growsLeftPast, hover: hover),
            onPin: onPin,
            card: card))
    }
}

private struct FloatingCardModifier<Card: View>: ViewModifier {
    @Binding var isPresented: Bool
    let options: FloatingCardOptions
    let onPin: (() -> Void)?
    let card: () -> Card

    @StateObject private var controller = FloatingCardController()
    @Environment(\.pcodeStripMeasuring) private var measuring

    func body(content: Content) -> some View {
        content.background {
            if !measuring {
                FloatingCardAnchor(
                    controller: controller,
                    isPresented: isPresented,
                    options: options,
                    dismiss: { isPresented = false },
                    onPin: onPin,
                    card: { AnyView(card()) })
            }
        }
    }
}

/// A zero-hit-test view behind the anchoring control: where the card hangs from,
/// and the hook that keeps the panel in step with SwiftUI's updates.
private struct FloatingCardAnchor: NSViewRepresentable {
    let controller: FloatingCardController
    let isPresented: Bool
    let options: FloatingCardOptions
    let dismiss: () -> Void
    let onPin: (() -> Void)?
    let card: () -> AnyView

    func makeNSView(context: Context) -> FloatingAnchorView {
        let view = FloatingAnchorView()
        view.controller = controller
        return view
    }

    func updateNSView(_ view: FloatingAnchorView, context: Context) {
        controller.anchor = view
        controller.options = options
        controller.palette = context.environment.pcodePalette
        controller.onDismiss = dismiss
        controller.onPin = onPin
        controller.update(content: isPresented ? card() : nil)
    }

    static func dismantleNSView(_ view: FloatingAnchorView, coordinator: ()) {
        view.controller?.close(animated: false, notify: false)
    }
}

final class FloatingAnchorView: NSView {
    weak var controller: FloatingCardController?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        controller?.anchorMoved()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        controller?.anchorMoved()
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        controller?.anchorMoved()
    }
}

private struct FloatingCardRoomKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    /// The height a floating card has between its control and the edge of its window, for
    /// content that takes as much as it needs. 0 outside a floating card.
    var floatingCardRoom: CGFloat {
        get { self[FloatingCardRoomKey.self] }
        set { self[FloatingCardRoomKey.self] = newValue }
    }
}

/// What the panel's SwiftUI root shows.
final class FloatingCardModel: ObservableObject {
    @Published var content: AnyView?
    @Published var shown = false
    @Published var style: CardStyle?
    /// The palette of the view it hangs from: a session's own under "Match model".
    @Published var palette: AppPalette?
    @Published var edge: FloatingPlacement.Edge = .above
    @Published var growthAnchor: UnitPoint = .bottomLeading
    /// `EnvironmentValues.floatingCardRoom`.
    @Published var room: CGFloat = 0
    /// Bumped on every `show()`, so a fast close-and-reopen starts with fresh `@State`.
    @Published var presentationID = 0
    var onSize: ((CGSize) -> Void)?
}

private struct FloatingCardRoot: View {
    @ObservedObject var model: FloatingCardModel
    @ObservedObject private var typography = Typography.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let hidden = Motion.popoverHiddenState(upward: model.edge == .above, reduceMotion: reduceMotion)
        Group {
            if let content = model.content, let baseStyle = model.style {
                let style = CardStyle(
                    palette: baseStyle.palette,
                    fonts: CardFonts.forSnapshot(typography.snapshot))
                content
                    .id(model.presentationID)
                    .pcodeCardSurface(style)
                    .pcodePalette(model.palette ?? typography.palette)
                    .environment(\.floatingCardRoom, model.room)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { model.onSize?($0) }
            }
        }
        .opacity(model.shown ? 1 : hidden.opacity)
        .scaleEffect(model.shown ? 1 : hidden.scale, anchor: model.growthAnchor)
        .offset(y: model.shown ? 0 : hidden.yOffset)
        .padding(FloatingCard.shadowMargin)
        .fixedSize()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// A hover card's controls take the first click though its window is never key.
private final class FloatingCardHost: NSHostingView<FloatingCardRoot> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Presents one card in a `FloatingPanel` for a `.floatingCard` modifier.
///
/// A child panel rather than an overlay in the window: a pill sits deep in a pane
/// (and the browser's web view draws over any SwiftUI overlay), and the card must
/// never be clipped by a pane, take part in its layout, or lose the keyboard and
/// VoiceOver focus a popover window gets.
@MainActor
final class FloatingCardController: ObservableObject {
    /// At most one floating card stays open at a time, so opening another via shortcut
    /// or pill never leaves two cards stacked or corrupts focus restoration.
    private static weak var active: FloatingCardController?

    /// Closes the active floating card if it belongs to `window` (or any window when nil).
    @discardableResult
    static func dismissActive(in window: NSWindow? = nil) -> Bool {
        guard let current = active, current.isOpen else { return false }
        if let window, current.panel?.parent !== window, current.anchor?.window !== window {
            return false
        }
        current.close(animated: true, notify: true)
        return true
    }

    /// Whether a card is open anywhere, which a hover card must not close.
    static var isAnyOpen: Bool { active?.isOpen == true }

    weak var anchor: NSView?
    var options = FloatingCardOptions()
    var palette: AppPalette? {
        didSet { if palette != oldValue, isOpen { refreshStyle() } }
    }
    var onDismiss: (() -> Void)?
    var onPin: (() -> Void)?

    private var panel: FloatingPanel?
    private var host: FloatingCardHost?
    /// Runs while a hover card is open.
    private var pointerTimer: Timer?
    private var pointerLeftAt: Date?
    /// Replaced in tests.
    var pointerLocation: () -> NSPoint = { NSEvent.mouseLocation }
    private let model = FloatingCardModel()
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []
    private var framePosters: [(NSView, Bool)] = []
    private var configCancellable: AnyCancellable?
    /// Bumped on every show and close, so a late exit or cancelled show becomes a no-op.
    private var generation = 0
    private var cardSize: CGSize = .zero
    /// The side chosen when the card opened, kept while it stays open.
    private var placedEdge: FloatingPlacement.Edge?
    private(set) var isOpen = false
    /// The open card without the transparent rim around it, in screen coordinates.
    var cardFrame: CGRect? {
        guard isOpen, let panel, panel.isVisible else { return nil }
        return panel.frame.insetBy(dx: FloatingCard.shadowMargin, dy: FloatingCard.shadowMargin)
    }
    /// Whether the SwiftUI owner currently wants this card shown.
    private var wantOpen = false
    /// Whether `show()` is waiting for SwiftUI's first non-zero geometry report.
    private var awaitingInitialSize = false
    /// The window the keyboard was in before the card took it.
    private weak var returnWindow: NSWindow?

    /// Exposed for unit tests.
    var panelForTesting: FloatingPanel? { panel }
    var presentationIDForTesting: Int { model.presentationID }

    deinit {
        let panel = panel, monitors = monitors, observers = observers, pointerTimer = pointerTimer
        let framePosters = framePosters, configCancellable = configCancellable
        let teardown = {
            configCancellable?.cancel()
            pointerTimer?.invalidate()
            monitors.forEach(NSEvent.removeMonitor)
            observers.forEach(NotificationCenter.default.removeObserver)
            for (view, posted) in framePosters { view.postsFrameChangedNotifications = posted }
            if let panel {
                panel.ignoresMouseEvents = true
                panel.parent?.removeChildWindow(panel)
                panel.orderOut(nil)
            }
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { teardown() }
        } else {
            DispatchQueue.main.async { teardown() }
        }
    }

    /// Whether a show is queued for after the current SwiftUI update.
    private var showPending = false

    /// From SwiftUI's update: show, refresh or close.
    func update(content: AnyView?) {
        if let content {
            wantOpen = true
            model.content = content
            refreshStyle()
            if isOpen {
                reposition(deferModelUpdates: true)
                // The owner pinned it itself (its button's action, as from VoiceOver).
                if pointerTimer != nil, !options.hover {
                    stopWatchingPointer()
                    DispatchQueue.main.async { [weak self] in
                        if let self, self.isOpen { self.panel?.makeKey() }
                    }
                }
                return
            }
            guard !showPending else { return }
            // Out of the update that asked for it (another hosting view's layout
            // mustn't run inside it), still before this frame is drawn.
            showPending = true
            generation += 1
            let expected = generation
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.showPending = false
                guard self.generation == expected, self.wantOpen, !self.isOpen, self.model.content != nil else { return }
                self.show()
            }
        } else {
            wantOpen = false
            showPending = false
            awaitingInitialSize = false
            if isOpen {
                close(animated: true, notify: false)
            } else if panel?.isVisible != true {
                generation += 1
                model.content = nil
            }
        }
    }

    func anchorMoved() {
        guard isOpen else { return }
        reposition(deferModelUpdates: true)
    }

    private func refreshStyle() {
        let style = CardStyle.appOrDefault(in: palette)
        if model.style != style { model.style = style }
        if model.palette != palette { model.palette = palette }
        panel?.appearance = NSAppearance(named: style.palette.isLight ? .aqua : .darkAqua)
    }

    private func show() {
        guard wantOpen, model.content != nil else { return }
        guard let anchor, let parent = anchor.window else {
            // Not in a window yet (opened as its control appears): try once it is.
            let expected = generation
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == expected, self.wantOpen, !self.isOpen,
                      self.model.content != nil, self.anchor?.window != nil else { return }
                self.show()
            }
            return
        }
        if let previous = Self.active, previous !== self {
            previous.close(animated: false, notify: true)
        }
        let panel = self.panel ?? makePanel()
        generation += 1
        isOpen = true
        Self.active = self
        placedEdge = nil
        awaitingInitialSize = false
        if let key = NSApp.keyWindow, key !== panel, !(key is FloatingPanel), key.isVisible {
            returnWindow = key
        } else {
            returnWindow = parent
        }
        model.presentationID += 1
        model.shown = false
        model.room = room(from: placementRect(anchor, in: parent), in: parent)
        refreshStyle()
        panel.ignoresMouseEvents = false
        // A fresh root, so the hosting view takes the new content now and can be measured.
        host?.rootView = FloatingCardRoot(model: model)
        host?.layoutSubtreeIfNeeded()
        cardSize = measuredCardSize()
        if cardSize.width > 0, cardSize.height > 0 {
            present(panel: panel, parent: parent)
        } else {
            // Wait for SwiftUI's first geometry pass rather than flashing a 0x0 panel at (0, 0).
            awaitingInitialSize = true
            installMonitors(parent: parent)
        }
    }

    private func present(panel: FloatingPanel, parent: NSWindow) {
        awaitingInitialSize = false
        reposition()
        if panel.parent !== parent {
            panel.parent?.removeChildWindow(panel)
            parent.addChildWindow(panel, ordered: .above)
        }
        panel.orderFront(nil)
        if !options.hover { panel.makeKey() }
        panel.displayIfNeeded()
        let reduceMotion = Motion.appKitReduceMotion
        withAnimation(Motion.popover(isOpen: true, reduceMotion: reduceMotion)) {
            model.shown = true
        }
        installMonitors(parent: parent)
        if options.hover { watchPointer() }
    }

    /// Closes the card. `notify` reports it to the owner (a click outside, Esc),
    /// which sets its binding false; a close the owner asked for doesn't.
    func close(animated: Bool, notify: Bool) {
        wantOpen = false
        showPending = false
        awaitingInitialSize = false
        guard isOpen else {
            if !animated {
                generation += 1
                if Self.active === self { Self.active = nil }
                configCancellable?.cancel()
                configCancellable = nil
                removeMonitors()
                restoreKeyboard()
                if let panel {
                    panel.ignoresMouseEvents = true
                    panel.parent?.removeChildWindow(panel)
                    panel.orderOut(nil)
                }
                model.shown = false
                model.content = nil
            }
            return
        }
        isOpen = false
        generation += 1
        let current = generation
        if Self.active === self { Self.active = nil }
        configCancellable?.cancel()
        configCancellable = nil
        panel?.ignoresMouseEvents = true
        for case let peek as ChangedFilePanel in panel?.childWindows ?? [] { peek.hide(animated: animated) }
        removeMonitors()
        restoreKeyboard()
        if notify { onDismiss?() }
        guard let panel else {
            model.shown = false
            model.content = nil
            return
        }
        let finish = { [weak self] in
            guard let self, self.generation == current else { return }
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            // Let the card's views (a picker's whole file list) go.
            self.model.content = nil
        }
        guard animated else {
            model.shown = false
            finish()
            return
        }
        let reduceMotion = Motion.appKitReduceMotion
        withAnimation(Motion.popover(isOpen: false, reduceMotion: reduceMotion)) {
            model.shown = false
        }
        let duration = Motion.scaled(reduceMotion ? 0.08 : Motion.popoverExitDuration)
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { finish() }
    }

    private func makePanel() -> FloatingPanel {
        let panel = FloatingPanel()
        panel.controller = self
        let host = FloatingCardHost(rootView: FloatingCardRoot(model: model))
        // Measured, never resizing the panel itself: `reposition` sets its frame.
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
        model.onSize = { [weak self] size in
            guard let self, self.isOpen, size.width > 0, size.height > 0 else { return }
            if self.awaitingInitialSize, let panel = self.panel, let parent = self.anchor?.window {
                self.cardSize = size
                self.present(panel: panel, parent: parent)
                return
            }
            guard size != self.cardSize else { return }
            self.cardSize = size
            self.reposition(deferModelUpdates: true)
        }
        self.panel = panel
        self.host = host
        return panel
    }

    private func measuredCardSize() -> CGSize {
        guard let host else { return .zero }
        let margin = 2 * FloatingCard.shadowMargin
        let intrinsic = host.intrinsicContentSize
        let raw = intrinsic.width > margin && intrinsic.height > margin ? intrinsic : host.fittingSize
        return CGSize(width: max(0, raw.width - margin), height: max(0, raw.height - margin))
    }

    /// The control and what the card has to clear, on screen.
    private func placementRect(_ anchor: NSView, in window: NSWindow) -> CGRect {
        var rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        rect.size.width += options.clearance
        return rect
    }

    private func room(from anchorRect: CGRect, in window: NSWindow) -> CGFloat {
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
        return FloatingPlacement.room(
            on: placedEdge ?? options.edge, anchor: anchorRect,
            bounds: window.frame.intersection(screen)
                .insetBy(dx: FloatingCard.screenMargin, dy: FloatingCard.screenMargin))
    }

    private func reposition(deferModelUpdates: Bool = false) {
        guard let panel, let anchor, let window = anchor.window,
              cardSize.width > 0, cardSize.height > 0 else { return }
        let anchorRect = placementRect(anchor, in: window)
        let screen = window.screen ?? NSScreen.main
        let bounds = (screen?.visibleFrame ?? window.frame)
            .insetBy(dx: FloatingCard.screenMargin, dy: FloatingCard.screenMargin)
        let placed = FloatingPlacement.place(
            size: cardSize, anchor: anchorRect, preferred: placedEdge ?? options.edge,
            alignment: options.alignment, bounds: bounds,
            leftGrowth: options.growsLeftPast.map {
                .init(width: $0, minX: window.frame.minX + FloatingCard.screenMargin)
            })
        placedEdge = placed.edge
        let newRoom = room(from: anchorRect, in: window)
        let newGrowthAnchor = FloatingPlacement.growthAnchor(
            frame: placed.frame, anchor: anchorRect, edge: placed.edge)
        let applyModel = { [weak self] in
            guard let self else { return }
            if self.model.edge != placed.edge { self.model.edge = placed.edge }
            if self.model.growthAnchor != newGrowthAnchor { self.model.growthAnchor = newGrowthAnchor }
            if self.model.room != newRoom { self.model.room = newRoom }
        }
        if deferModelUpdates {
            if model.edge != placed.edge || model.growthAnchor != newGrowthAnchor || model.room != newRoom {
                DispatchQueue.main.async(execute: applyModel)
            }
        } else {
            applyModel()
        }
        let margin = FloatingCard.shadowMargin
        let frame = placed.frame.insetBy(dx: -margin, dy: -margin)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    private func installMonitors(parent: NSWindow) {
        removeMonitors()
        let mouse = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self] event in
            self?.mouseDown(event) ?? event
        }
        monitors = [mouse].compactMap { $0 }
        let center = NotificationCenter.default
        let reposition: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.reposition(deferModelUpdates: true) }
        }
        if let anchor {
            var views: [NSView] = []
            var current: NSView? = anchor.superview
            while let view = current {
                views.append(view)
                current = view.superview
            }
            framePosters = views.map { ($0, $0.postsFrameChangedNotifications) }
            for view in views {
                view.postsFrameChangedNotifications = true
                observers.append(center.addObserver(
                    forName: NSView.frameDidChangeNotification, object: view, queue: .main, using: reposition))
            }
        }
        observers.append(contentsOf: [
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.close(animated: false, notify: true) }
            },
            center.addObserver(forName: NSWindow.willCloseNotification, object: parent, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.close(animated: false, notify: true) }
            },
            center.addObserver(forName: NSWindow.didMiniaturizeNotification, object: parent, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.close(animated: false, notify: true) }
            },
            center.addObserver(forName: NSWindow.didResizeNotification, object: parent, queue: .main, using: reposition),
            center.addObserver(forName: NSWindow.didMoveNotification, object: parent, queue: .main, using: reposition),
            center.addObserver(forName: NSWindow.didChangeScreenNotification, object: parent, queue: .main, using: reposition),
        ])
        if let panel {
            observers.append(center.addObserver(
                forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
            ) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, self.isOpen, let panel = self.panel else { return }
                    guard !MenuTracking.shared.isMenuOpen else { return }
                    guard let key = NSApp.keyWindow, key !== panel,
                          !self.isOwned(key), key.level != .popUpMenu else { return }
                    self.close(animated: true, notify: true)
                }
            })
        }
        if let ghostty = (NSApp.delegate as? AppDelegate)?.ghostty {
            configCancellable = ghostty.$config
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.refreshStyle()
                }
        }
    }

    /// How long the pointer may be off a hover card before it closes, so cutting a corner
    /// on the way to it doesn't.
    private static let pointerGrace: TimeInterval = 0.3

    /// Polled, because the panel's transparent rim covers the control: neither window's
    /// tracking areas see the pointer cross from one to the other.
    private func watchPointer() {
        pointerLeftAt = nil
        stopWatchingPointer()
        let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pointerCheck(at: self.pointerLocation(), now: Date())
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pointerTimer = timer
    }

    private func stopWatchingPointer() {
        pointerTimer?.invalidate()
        pointerTimer = nil
    }

    /// Closes a hover card the pointer left. Not private so tests can move the pointer.
    func pointerCheck(at point: NSPoint, now: Date) {
        guard isOpen, options.hover, let panel, let anchor, let window = anchor.window else { return }
        // On a menu opened from the card.
        guard !MenuTracking.shared.isMenuOpen else {
            pointerLeftAt = nil
            return
        }
        let anchorRect = placementRect(anchor, in: window)
        let card = panel.frame.insetBy(dx: FloatingCard.shadowMargin, dy: FloatingCard.shadowMargin)
        // Grown by the gap between them, so there is no dead strip to cross.
        if [anchorRect, card].contains(where: {
            $0.insetBy(dx: -FloatingCard.gap, dy: -FloatingCard.gap).contains(point)
        }) {
            pointerLeftAt = nil
        } else if let left = pointerLeftAt {
            if now.timeIntervalSince(left) >= Self.pointerGrace { close(animated: true, notify: true) }
        } else {
            pointerLeftAt = now
        }
    }

    /// Turns a hover card into an ordinary one: it takes the keyboard and stays.
    private func pin() {
        options.hover = false
        stopWatchingPointer()
        panel?.makeKey()
        onPin?()
    }

    private func removeMonitors() {
        stopWatchingPointer()
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        for (view, posted) in framePosters { view.postsFrameChangedNotifications = posted }
        framePosters = []
    }

    /// Re-targets a mouse event that was caught by a panel's transparent shadow rim
    /// back onto `target` at the same screen location.
    static func retargetMouseEvent(_ event: NSEvent, to target: NSWindow, screenPoint: NSPoint) -> NSEvent? {
        let location = target.convertPoint(fromScreen: screenPoint)
        return NSEvent.mouseEvent(
            with: event.type,
            location: location,
            modifierFlags: event.modifierFlags,
            timestamp: event.timestamp,
            windowNumber: target.windowNumber,
            context: nil,
            eventNumber: event.eventNumber,
            clickCount: event.clickCount,
            pressure: event.pressure)
    }

    /// Exposed for unit tests.
    func handleMouseDown(_ event: NSEvent) -> NSEvent? { mouseDown(event) }

    /// A click outside closes the card. A click on its own control closes it and is
    /// eaten, so the control's toggle doesn't open it again. A click caught by the
    /// transparent shadow rim over a neighboring control closes the card and forwards
    /// the click to the parent window so switching pills takes one click.
    private func mouseDown(_ event: NSEvent) -> NSEvent? {
        guard isOpen, let panel else { return event }
        // An NSMenu opened from inside the card (e.g. MCP "..." menu or field context menu).
        if MenuTracking.shared.isMenuOpen || event.window?.level == .popUpMenu {
            return event
        }
        if event.window === panel {
            // The transparent rim around the card is outside it.
            let card = panel.contentView?.bounds.insetBy(
                dx: FloatingCard.shadowMargin, dy: FloatingCard.shadowMargin) ?? .zero
            if card.contains(event.locationInWindow) { return event }
            let screenPoint = panel.convertPoint(toScreen: event.locationInWindow)
            let parentWindow = panel.parent ?? anchor?.window
            if let anchor, let anchorWindow = anchor.window, !options.staysWhileWorking {
                let anchorScreen = anchorWindow.convertToScreen(anchor.convert(anchor.bounds, to: nil))
                if anchorScreen.contains(screenPoint) {
                    if options.hover {
                        pin()
                        return nil
                    }
                    close(animated: true, notify: true)
                    return nil
                }
            }
            close(animated: true, notify: true)
            if let parentWindow, parentWindow.frame.contains(screenPoint),
               let forwarded = Self.retargetMouseEvent(event, to: parentWindow, screenPoint: screenPoint)
            {
                NSApp.postEvent(forwarded, atStart: true)
            }
            return nil
        }
        // A sheet or child window the card opened is part of it.
        if let window = event.window, isOwned(window) { return event }
        // What is under the anchor of a card that stays may have changed: the click is for that.
        if let anchor, event.window === anchor.window, !options.staysWhileWorking,
           anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil))
        {
            if options.hover {
                pin()
                return nil
            }
            close(animated: true, notify: true)
            return nil
        }
        close(animated: true, notify: true)
        return event
    }

    private func isOwned(_ window: NSWindow) -> Bool {
        var current: NSWindow? = window
        while let next = current {
            if next === panel { return true }
            current = next.parent ?? next.sheetParent
        }
        return false
    }

    private func restoreKeyboard() {
        guard let panel, NSApp.keyWindow === panel else { return }
        if let target = returnWindow, target.isVisible, !(target is FloatingPanel) {
            target.makeKey()
        } else if let parent = panel.parent, parent.isVisible {
            parent.makeKey()
        }
    }
}
