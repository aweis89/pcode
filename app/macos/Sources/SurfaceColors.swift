import AppKit
import SwiftUI

/// The terminal theme's colours that pcode's chrome paints with, as one value.
///
/// Views read these from the environment (`\.pcodeSurfaceColors`) rather than observing
/// `Ghostty.App`: each `Ghostty.Config` colour getter is a `ghostty_config_get` call, made
/// on every body evaluation, and an `@EnvironmentObject` view also redraws whenever the
/// app publishes anything else (readiness, the app handle). A value only changes the
/// views that read it, and only when the colours do.
struct SurfaceColors: Equatable {
    var background: Color
    var foreground: Color
    var divider: Color
    var backgroundOpacity: Double
    /// The window frame is darker than a dark session (`AppCanvas.Tone.recessesFrame`).
    var recessesFrame: Bool

    /// The sidebar, title bar and gutters around the panels: solid, no vibrancy behind it.
    var frame: Color {
        Color(nsColor: ChromeStyle.frameNSColor(for: NSColor(background), recessed: recessesFrame))
    }

    init(
        background: Color, foreground: Color, divider: Color, backgroundOpacity: Double = 1,
        recessesFrame: Bool = false
    ) {
        self.background = background
        self.foreground = foreground
        self.divider = divider
        self.backgroundOpacity = backgroundOpacity
        self.recessesFrame = recessesFrame
    }

    init(_ config: Ghostty.Config) {
        self.init(
            background: config.backgroundColor,
            foreground: config.foregroundColor,
            divider: config.splitDividerColor,
            backgroundOpacity: config.backgroundOpacity,
            recessesFrame: Typography.shared.canvases?.dark.tone.recessesFrame ?? false)
    }

    /// Outside `pcodeGhostty(_:)` (tests, previews): system colours.
    static let fallback = SurfaceColors(
        background: Color(nsColor: .windowBackgroundColor),
        foreground: Color(nsColor: .labelColor),
        divider: Color(nsColor: .separatorColor))
}

private struct SurfaceColorsKey: EnvironmentKey {
    static let defaultValue = SurfaceColors.fallback
}

extension EnvironmentValues {
    var pcodeSurfaceColors: SurfaceColors {
        get { self[SurfaceColorsKey.self] }
        set { self[SurfaceColorsKey.self] = newValue }
    }
}

extension View {
    /// Hands a pcode view hierarchy the Ghostty app and its theme colours. Use this, not a
    /// bare `.environmentObject(ghostty)`, wherever pcode hosts a SwiftUI root. A root
    /// left without it doesn't crash: its views quietly paint `SurfaceColors.fallback`.
    func pcodeGhostty(_ ghostty: Ghostty.App) -> some View {
        modifier(GhosttyEnvironment(ghostty: ghostty))
    }
}

private struct GhosttyEnvironment: ViewModifier {
    @ObservedObject var ghostty: Ghostty.App

    func body(content: Content) -> some View {
        content
            .environment(\.pcodeSurfaceColors, SurfaceColors(ghostty.config))
            .environmentObject(ghostty)
            .pcodePalette()
    }
}
