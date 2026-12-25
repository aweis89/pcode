import AppKit
import SwiftUI

/// The look shared by the cards on the right of a session: the `/btw` side chat and Conductor.
/// Their sizes and insets are `BtwSideChatLayout`'s.
enum SideCard {
    static let headerHeight: CGFloat = 40
    static let iconSize = CGSize(width: 22, height: 20)

    /// Where the header and bars start: the composer's leading edge, as in the main pane.
    static let contentInset = NativeSessionPaneContent.horizontalPadding

    static var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: ChromeStyle.panelCornerRadius, style: .continuous)
    }

    /// Docked, the same surface as the conversation and the Inspector. Floating, slightly
    /// lifted from the content it covers.
    static func surface(over base: NSColor, floats: Bool) -> NSColor {
        guard floats else { return base }
        let isLight = base.isLightColor
        return base.blended(withFraction: isLight ? 0.02 : 0.04, of: isLight ? .black : .white) ?? base
    }
}

/// A side card's surface, corners and outline, plus the shadow that lifts a floating one.
struct SideCardChrome: ViewModifier {
    let surface: Color
    let isDark: Bool
    let floats: Bool

    private var border: Color {
        guard floats else { return ChromeStyle.panelBorderColor(isDark: isDark) }
        return isDark ? .white.opacity(0.12) : .black.opacity(0.12)
    }

    func body(content: Content) -> some View {
        content
            .background(surface)
            .clipShape(SideCard.shape)
            .overlay(SideCard.shape.strokeBorder(border, lineWidth: 1).allowsHitTesting(false))
            .background(
                SideCard.shape
                    .fill(surface)
                    .shadow(
                        color: floats ? .black.opacity(isDark ? 0.44 : 0.22) : .clear,
                        radius: floats ? 22 : 0, x: floats ? -2 : 0, y: floats ? 8 : 0))
    }
}

struct SideCardHeaderFrame: ViewModifier {
    /// The last control is a bare icon, whose own margin counts toward the inset.
    var endsInIcon = true

    func body(content: Content) -> some View {
        content
            .padding(.leading, SideCard.contentInset)
            .padding(.trailing, SideCard.contentInset - (endsInIcon ? 5 : 0))
            .frame(height: SideCard.headerHeight)
    }
}

struct SideCardDivider: View {
    let isDark: Bool

    var body: some View {
        Rectangle()
            .fill(ChromeStyle.panelBorderColor(isDark: isDark))
            .frame(height: 1)
            .allowsHitTesting(false)
    }
}

/// A header icon with its hover highlight.
struct SideCardIcon: View {
    let systemImage: String
    let color: Color
    /// Colors an icon that has something to say; nil for the quiet default.
    var tint: Color?

    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    var body: some View {
        // Clicking can disable it under the pointer, so hover alone would leave it lit.
        let lit = hovered && isEnabled
        Image(systemName: systemImage)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(tint ?? color.opacity(lit ? 0.85 : 0.5))
            .frame(width: SideCard.iconSize.width, height: SideCard.iconSize.height)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(color.opacity(lit ? 0.09 : 0)))
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

struct SideCardIconButton: View {
    let systemImage: String
    let color: Color
    var tint: Color?
    let help: String
    /// What VoiceOver says, where it isn't the tooltip.
    var label: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            SideCardIcon(systemImage: systemImage, color: color, tint: tint)
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(label ?? help)
    }
}
