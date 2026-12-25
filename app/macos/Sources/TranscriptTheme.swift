import AppKit
import Combine
import QuartzCore
import QuickLookUI
import SwiftUI

extension NSColor {
    /// Marks everything that belongs to a `/btw` side thread: the app's own violet, from the
    /// `AccentColor` asset. `controlAccentColor` is the same violet unless the user picked an
    /// accent in System Settings; this one stays violet either way.
    static let pcodeSideThread = NSColor(named: "AccentColor") ?? .controlAccentColor
}

extension Color {
    static let pcodeSideThread = Color(nsColor: .pcodeSideThread)
}

/// Visual palette for `TranscriptView`, derived from the terminal/app theme.
struct TranscriptTheme: Equatable {
    let isDark: Bool
    let background: NSColor
    let foreground: NSColor
    let secondaryForeground: NSColor
    private(set) var accent: NSColor
    let linkColor: NSColor
    let promptBackground: NSColor
    let codeBackground: NSColor
    let inlineCodeFill: NSColor
    let inlineCodeForeground: NSColor
    let toolBackground: NSColor
    /// Desaturated, secondary-weight tint for failed tool calls so retried tool errors
    /// stay legible on inspection without pulling attention away from prose.
    let toolFailureForeground: NSColor

    /// The same palette for a conversation marked by a color of its own (`/btw`).
    func withAccent(_ accent: NSColor) -> Self {
        var theme = self
        theme.accent = accent
        return theme
    }

    /// The wash behind a prompt in the transcript. A full-width band covers more, so it is fainter.
    func promptFill(_ style: PromptStyle, accent: NSColor? = nil) -> NSColor {
        let alpha: CGFloat = style == .band ? (isDark ? 0.11 : 0.075) : (isDark ? 0.16 : 0.08)
        return (accent ?? self.accent).withAlphaComponent(alpha)
    }

    static func make(background: NSColor, foreground: NSColor) -> TranscriptTheme {
        let isLight = background.isLightColor
        // Soften dark-mode body text slightly toward the canvas so prose reads as calm
        // off-white rather than harsh pure white; keep light-mode contrast crisp.
        let primaryForeground: NSColor = isLight
            ? foreground
            : (foreground.blended(withFraction: 0.12, of: background) ?? foreground.withAlphaComponent(0.90))
        let promptBg = background.blended(
            withFraction: isLight ? 0.06 : 0.11,
            of: isLight ? .black : .white) ?? .controlBackgroundColor
        let codeBg = background.blended(
            withFraction: isLight ? 0.06 : 0.28,
            of: .black) ?? .textBackgroundColor
        // Only just there: the font already says it is code, and an answer can have a dozen.
        let inlineFill = isLight
            ? NSColor(srgbRed: 0.22, green: 0.32, blue: 0.52, alpha: 0.05)
            : NSColor(srgbRed: 0.48, green: 0.60, blue: 0.84, alpha: 0.09)
        let inlineFg: NSColor = isLight
            ? primaryForeground
            : (primaryForeground.blended(
                withFraction: 0.20,
                of: NSColor(srgbRed: 0.72, green: 0.83, blue: 1.0, alpha: 1.0)) ?? primaryForeground)
        let toolBg = isLight ? NSColor.black.withAlphaComponent(0.04) : NSColor.white.withAlphaComponent(0.05)
        let linkColor: NSColor
        if isLight {
            linkColor = .controlAccentColor
        } else {
            var resolvedAccent: NSColor = .controlAccentColor
            var mixTarget: NSColor = .white
            NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
                if let rgb = NSColor.controlAccentColor.usingColorSpace(.sRGB) {
                    resolvedAccent = rgb
                }
                if let fgRGB = foreground.usingColorSpace(.sRGB) {
                    mixTarget = fgRGB
                }
            }
            linkColor = resolvedAccent.blended(withFraction: 0.28, of: mixTarget) ?? resolvedAccent
        }
        let toolFailureForeground: NSColor = {
            var resolvedRed = NSColor(srgbRed: 0.85, green: 0.25, blue: 0.22, alpha: 1)
            var resolvedFg: NSColor = isLight ? .black : .white
            NSAppearance(named: isLight ? .aqua : .darkAqua)?.performAsCurrentDrawingAppearance {
                if let rgb = NSColor.systemRed.usingColorSpace(.sRGB) {
                    resolvedRed = rgb
                }
                if let fgRGB = foreground.usingColorSpace(.sRGB) {
                    resolvedFg = fgRGB
                }
            }
            let blended = resolvedFg.blended(
                withFraction: isLight ? 0.32 : 0.36,
                of: resolvedRed) ?? resolvedFg
            return blended.withAlphaComponent(isLight ? 0.72 : 0.68)
        }()

        return TranscriptTheme(
            isDark: !isLight,
            background: background,
            foreground: primaryForeground,
            secondaryForeground: primaryForeground.withAlphaComponent(0.68),
            accent: .controlAccentColor,
            linkColor: linkColor,
            promptBackground: promptBg,
            codeBackground: codeBg,
            inlineCodeFill: inlineFill,
            inlineCodeForeground: inlineFg,
            toolBackground: toolBg,
            toolFailureForeground: toolFailureForeground)
    }
}
