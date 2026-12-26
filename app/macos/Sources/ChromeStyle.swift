import AppKit
import SwiftUI

/// Shared visual tokens for Pcode's outer window chrome and inset rounded content panels.
///
/// The sidebar, window title bar, and inter-panel channels share one outer frame surface,
/// slightly lifted from the panels (or, in Soft Dark, sunk below them), while the main chat
/// canvas and right Inspector pane sit inside it as matching inset rounded panels separated
/// by a clean channel.
enum ChromeStyle {
    /// Corner radius for the inset main chat canvas and right Inspector panels.
    static let panelCornerRadius: CGFloat = 11

    /// Channel width separating side-by-side inset panels (e.g. chat canvas and Inspector).
    static let panelChannelWidth: CGFloat = 8

    /// Outer frame margin around inset panels on the trailing, bottom, and (when sidebar is
    /// hidden) leading edges.
    static let panelOuterInset: CGFloat = 8

    /// Unified outer frame color for the title bar, sidebar backdrop, and panel channels.
    ///
    /// Views read it as `SurfaceColors.frame`, so the sidebar, title bar, and panel gutters
    /// form one seamless surface across both dark and light Ghostty themes. `recessed` sinks
    /// a dark frame below the session (Soft Dark); a light one is already darker than it,
    /// and a nearly black one (the user's own Ghostty `background`) has no room to sink.
    static func frameNSColor(for base: NSColor, recessed: Bool = false) -> NSColor {
        let isLight = base.isLightColor
        let recessed = recessed && (base.usingColorSpace(.sRGB)?.brightnessComponent ?? 0) > 0.1
        let tint: NSColor = isLight || recessed ? .black : .white
        let fraction: CGFloat = isLight ? 0.035 : recessed ? 0.28 : 0.06
        return base.blended(withFraction: fraction, of: tint) ?? base
    }

    /// Peek's drawer, which lies on the session: always raised off it, whichever way the frame
    /// goes. A recessed frame already sets the drawer off, so it needs less lift there.
    static func peekDrawerNSColor(for base: NSColor, recessedFrame: Bool = false) -> NSColor {
        guard recessedFrame, !base.isLightColor else { return frameNSColor(for: base) }
        return base.blended(withFraction: 0.04, of: .white) ?? base
    }

    /// Subtle low-contrast hairline border framing each inset rounded panel.
    static func panelBorderColor(isDark: Bool) -> Color {
        isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.085)
    }

    /// Subtle accent indicator shown inside a panel channel only while hovered or dragged.
    static func activeResizeIndicatorColor() -> Color {
        Color.accentColor.opacity(0.6)
    }

    // MARK: - Title bar chrome metrics

    /// Shared height for all top-bar icon buttons, pills, and the address field.
    static let titleBarControlHeight: CGFloat = 26

    /// Shared width for single-icon top-bar buttons.
    static let titleBarIconWidth: CGFloat = 28

    /// Shared corner radius for top-bar hover highlights, active pills, and the address field.
    static let titleBarCornerRadius: CGFloat = 6

    /// Unified optical size and weight for top-bar SF Symbols.
    static let titleBarIconFont: Font = .system(size: 13, weight: .regular)

    /// Text in a labelled top-bar pill (profile, connection).
    static let titleBarPillFontSize: CGFloat = 11.5
    static let titleBarPillFont: Font = .system(size: titleBarPillFontSize, weight: .medium)

    /// The glyph beside a pill's text, sized to the text rather than to a bare icon button.
    static let titleBarPillIconFont: Font = .system(size: 10.5, weight: .semibold)

    /// Total horizontal footprint of a `TitleBarDivider` (1pt hairline + symmetric padding).
    static let titleBarDividerWidth: CGFloat = 13
}

/// The gutter stays clear until the pointer reaches the resize target.
struct ResizeGrip: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var orientation: Axis = .horizontal
    let hovered: Bool
    let dragging: Bool

    var body: some View {
        Capsule(style: .continuous)
            .fill(dragging ? ChromeStyle.activeResizeIndicatorColor() : Color.primary.opacity(0.28))
            .frame(width: orientation == .horizontal ? 3 : 36, height: orientation == .horizontal ? 36 : 3)
            .opacity(hovered || dragging ? 1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered || dragging)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// SwiftUI drag targets track hover here; AppKit handles supply it directly.
struct ResizeStrip: View {
    let dragging: Bool
    @State private var hovered = false

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .overlay { ResizeGrip(hovered: hovered, dragging: dragging) }
            .onHover { hovered = $0 }
            .backport.pointerStyle(.resizeLeftRight)
    }
}

/// Hairline separator dividing logical zones in the window title bar.
struct TitleBarDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.24))
            .frame(width: 1, height: 14)
            .padding(.horizontal, (ChromeStyle.titleBarDividerWidth - 1) / 2)
            .accessibilityHidden(true)
    }
}

/// Unified hover, press, and active-tint button style for top-bar controls.
struct TitleBarButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    var active: Bool = false
    /// Accent foreground without an active background pill (e.g., unread badge or running state).
    var accented: Bool = false
    var tint: Color = .accentColor
    var cornerRadius: CGFloat = ChromeStyle.titleBarCornerRadius

    func makeBody(configuration: Configuration) -> some View {
        let highlight = enabled && (hovering || configuration.isPressed)
        let foreground: Color = (active || accented)
            ? tint
            : (highlight ? Color.primary : Color.secondary)
        return configuration.label
            .foregroundStyle(foreground)
            .background {
                ZStack {
                    if active { tint.opacity(0.16) }
                    if highlight { Color.primary.opacity(configuration.isPressed ? 0.14 : 0.08) }
                }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
            .opacity(enabled ? 1 : 0.38)
            .onHover { hovering = $0 }
            .onDisappear { hovering = false }
    }
}

/// Matching hover/active chrome for `Menu` controls (borderless ones ignore `ButtonStyle` and
/// strip SwiftUI backgrounds/hover placed inside their `label:`). Apply this modifier OUTSIDE `Menu`
/// while keeping the hit-target `.frame(...)` inside `label:` so the entire highlighted box is clickable.
struct TitleBarMenuChrome: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    var active: Bool = false
    var accented: Bool = false
    /// Dim bare icon menus to match `.secondary` buttons at rest; disable for labeled pills.
    var dimAtRest: Bool = true
    var tint: Color = .accentColor
    var baseFill: Color = .clear
    var cornerRadius: CGFloat = ChromeStyle.titleBarCornerRadius

    func body(content: Content) -> some View {
        let highlight = enabled && hovering
        let contentOpacity: Double = !enabled
            ? 0.38
            : ((!dimAtRest || active || accented || highlight) ? 1 : 0.58)
        content
            .opacity(contentOpacity)
            .background {
                ZStack {
                    baseFill
                    if active { tint.opacity(0.16) }
                    if highlight { Color.primary.opacity(0.08) }
                }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .onDisappear { hovering = false }
    }
}

/// Compact hover-tinted button style for accessories nestled inside the address field pill.
struct AddressAccessoryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let highlight = enabled && (hovering || configuration.isPressed)
        return configuration.label
            .foregroundStyle(highlight ? Color.primary : Color.secondary.opacity(0.85))
            .background {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(highlight ? (configuration.isPressed ? 0.16 : 0.1) : 0))
            }
            .opacity(enabled ? 1 : 0.35)
            .onHover { hovering = $0 }
            .onDisappear { hovering = false }
    }
}

extension View {
    /// For a `Menu` whose label holds text. A borderless menu draws that text itself (13pt,
    /// primary) and ignores the label's `.font`, `.foregroundStyle` and frame, then stretches
    /// to any `maxWidth`. As a plain button the label renders as written and hugs its content.
    func pcodeTitleBarLabelMenuStyle() -> some View {
        menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
    }

    func pcodeTitleBarMenuChrome(
        active: Bool = false,
        accented: Bool = false,
        dimAtRest: Bool = true,
        tint: Color = .accentColor,
        baseFill: Color = .clear,
        cornerRadius: CGFloat = ChromeStyle.titleBarCornerRadius
    ) -> some View {
        modifier(
            TitleBarMenuChrome(
                active: active,
                accented: accented,
                dimAtRest: dimAtRest,
                tint: tint,
                baseFill: baseFill,
                cornerRadius: cornerRadius
            )
        )
    }
}

/// Frames a workspace content pane (chat canvas, Inspector, Board, Global Browser, or launcher)
/// as an inset rounded panel on top of the unified outer chrome frame.
struct InsetPanelModifier: ViewModifier {
    let background: Color
    let isDark: Bool
    var cornerRadius: CGFloat = ChromeStyle.panelCornerRadius
    var shadowOpacity: Double = 0

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(
                shape
                    .fill(background)
                    .shadow(
                        color: shadowOpacity > 0 ? Color.black.opacity(shadowOpacity) : .clear,
                        radius: shadowOpacity > 0 ? 14 : 0,
                        x: shadowOpacity > 0 ? -4 : 0,
                        y: 0
                    )
            )
            .clipShape(shape)
            .overlay(
                shape
                    .strokeBorder(ChromeStyle.panelBorderColor(isDark: isDark), lineWidth: 1)
                    .allowsHitTesting(false)
            )
    }
}

extension View {
    func pcodeInsetPanel(
        background: Color,
        isDark: Bool,
        cornerRadius: CGFloat = ChromeStyle.panelCornerRadius,
        shadowOpacity: Double = 0
    ) -> some View {
        modifier(
            InsetPanelModifier(
                background: background,
                isDark: isDark,
                cornerRadius: cornerRadius,
                shadowOpacity: shadowOpacity
            )
        )
    }
}

/// One small button of a pane's header: maximize or close.
struct PaneControlButton: View {
    static let width: CGFloat = 22
    let symbol: String
    let label: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .frame(width: Self.width, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(TitleBarButtonStyle())
        .help(help)
        .accessibilityLabel(label)
    }
}
