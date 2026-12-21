import AppKit
import SwiftUI

/// The terminal theme's colours that pcode's chrome paints with, as one value.
///
/// Views read these from the environment (`\.pcodeSurfaceColors`) rather than observing
/// `Ghostty.App`: each `Ghostty.Config` colour getter is a `ghostty_config_get` call, made
/// on every body evaluation, and an `@EnvironmentObject` view also redraws whenever the
/// app publishes anything else (readiness, the app handle). A value only changes the
/// views that read it, and only when the colours do.
struct PCodeSurfaceColors: Equatable {
    var background: Color
    var foreground: Color
    var divider: Color
    var backgroundOpacity: Double

    init(background: Color, foreground: Color, divider: Color, backgroundOpacity: Double = 1) {
        self.background = background
        self.foreground = foreground
        self.divider = divider
        self.backgroundOpacity = backgroundOpacity
    }

    init(_ config: Ghostty.Config) {
        self.init(
            background: config.backgroundColor,
            foreground: config.foregroundColor,
            divider: config.splitDividerColor,
            backgroundOpacity: config.backgroundOpacity)
    }

    /// Outside `pcodeGhostty(_:)` (tests, previews): system colours.
    static let fallback = PCodeSurfaceColors(
        background: Color(nsColor: .windowBackgroundColor),
        foreground: Color(nsColor: .labelColor),
        divider: Color(nsColor: .separatorColor))
}

private struct PCodeSurfaceColorsKey: EnvironmentKey {
    static let defaultValue = PCodeSurfaceColors.fallback
}

extension EnvironmentValues {
    var pcodeSurfaceColors: PCodeSurfaceColors {
        get { self[PCodeSurfaceColorsKey.self] }
        set { self[PCodeSurfaceColorsKey.self] = newValue }
    }
}

extension View {
    /// Hands a pcode view hierarchy the Ghostty app and its theme colours. Use this, not a
    /// bare `.environmentObject(ghostty)`, wherever pcode hosts a SwiftUI root. A root
    /// left without it doesn't crash: its views quietly paint `PCodeSurfaceColors.fallback`.
    func pcodeGhostty(_ ghostty: Ghostty.App) -> some View {
        modifier(PCodeGhosttyEnvironment(ghostty: ghostty))
    }
}

private struct PCodeGhosttyEnvironment: ViewModifier {
    @ObservedObject var ghostty: Ghostty.App

    func body(content: Content) -> some View {
        content
            .environment(\.pcodeSurfaceColors, PCodeSurfaceColors(ghostty.config))
            .environmentObject(ghostty)
    }
}
