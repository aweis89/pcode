import AppKit
import SwiftUI

/// Shared visual tokens for Pcode's outer window chrome and inset rounded content panels.
///
/// The sidebar, window title bar, and inter-panel channels share one slightly-lifted
/// outer frame surface, while the main chat canvas and right Inspector pane sit inside it
/// as matching inset deeper-dark rounded panels separated by a clean channel.
enum PCodeChromeStyle {
    /// Corner radius for the inset main chat canvas and right Inspector panels.
    static let panelCornerRadius: CGFloat = 11

    /// Channel width separating side-by-side inset panels (e.g. chat canvas and Inspector).
    static let panelChannelWidth: CGFloat = 8

    /// Outer frame margin around inset panels on the trailing, bottom, and (when sidebar is
    /// hidden) leading edges.
    static let panelOuterInset: CGFloat = 8

    /// Unified outer frame color for the title bar, sidebar backdrop, and panel channels.
    ///
    /// Matches `PCodeSidebarView.sidebarBackground` so the sidebar, title bar, and panel
    /// gutters form one seamless surface across both dark and light Ghostty themes.
    static func frameNSColor(for base: NSColor) -> NSColor {
        let tint: NSColor = base.isLightColor ? .black : .white
        let fraction: CGFloat = base.isLightColor ? 0.035 : 0.06
        return base.blended(withFraction: fraction, of: tint) ?? base
    }

    static func frameBackground(for base: NSColor) -> Color {
        Color(nsColor: frameNSColor(for: base))
    }

    /// Subtle low-contrast hairline border framing each inset rounded panel.
    static func panelBorderColor(isDark: Bool) -> Color {
        isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.085)
    }

    /// Subtle accent indicator shown inside a panel channel only while hovered or dragged.
    static func activeResizeIndicatorColor() -> Color {
        Color.accentColor.opacity(0.6)
    }
}

/// Frames a workspace content pane (chat canvas, Inspector, Board, Global Browser, or launcher)
/// as an inset rounded panel on top of the unified outer chrome frame.
struct PCodeInsetPanelModifier: ViewModifier {
    let background: Color
    let isDark: Bool
    var cornerRadius: CGFloat = PCodeChromeStyle.panelCornerRadius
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
                    .strokeBorder(PCodeChromeStyle.panelBorderColor(isDark: isDark), lineWidth: 1)
                    .allowsHitTesting(false)
            )
    }
}

extension View {
    func pcodeInsetPanel(
        background: Color,
        isDark: Bool,
        cornerRadius: CGFloat = PCodeChromeStyle.panelCornerRadius,
        shadowOpacity: Double = 0
    ) -> some View {
        modifier(
            PCodeInsetPanelModifier(
                background: background,
                isDark: isDark,
                cornerRadius: cornerRadius,
                shadowOpacity: shadowOpacity
            )
        )
    }
}
