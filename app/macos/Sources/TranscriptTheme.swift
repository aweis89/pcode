import AppKit
import Combine
import QuartzCore
import QuickLookUI
import SwiftUI

/// Visual palette for `TranscriptView`, derived from the terminal/app theme.
struct TranscriptTheme: Equatable {
    /// The palette the other colours came from; views take its status colours from here.
    let palette: AppPalette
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
    private var ownProse: NSColor?
    private var ownStrong: NSColor?

    /// The agent's prose. Derived themes (thinking, dimmed notes) set their own `foreground`,
    /// and their prose follows it.
    var prose: NSColor { ownProse ?? foreground }

    /// Bold spans and headings, a step past the prose so weight isn't all that sets them
    /// apart. Derived themes stay quiet: their bold follows their `foreground`.
    var strong: NSColor { ownStrong ?? foreground }

    /// The same palette for a conversation marked by a color of its own (`/btw`).
    func withAccent(_ accent: NSColor) -> Self {
        var theme = self
        theme.accent = accent
        return theme
    }

    /// The wash behind a prompt in the transcript. A full-width band covers more, so it is fainter.
    /// Resolves dynamic colors against `isDark` so light previews in dark windows (and vice versa)
    /// paint with the theme's own appearance instead of the host window's.
    func promptFill(_ style: PromptStyle, accent: NSColor? = nil) -> NSColor {
        let alpha: CGFloat = style == .band ? (isDark ? 0.11 : 0.075) : (isDark ? 0.16 : 0.08)
        let base = accent ?? self.accent
        var resolved = base
        NSAppearance(named: isDark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            resolved = base.usingColorSpace(.sRGB) ?? base
        }
        return resolved.withAlphaComponent(alpha)
    }

    /// An opaque control floating over the transcript.
    var floatingFill: NSColor {
        (isDark ? background.blended(withFraction: 0.18, of: .white) : background.blended(withFraction: 0.04, of: .black))
            ?? .windowBackgroundColor
    }

    var floatingBorder: NSColor { foreground.withAlphaComponent(isDark ? 0.18 : 0.14) }

    static func make(
        background: NSColor, foreground: NSColor, palette: AppPalette? = nil
    ) -> TranscriptTheme {
        let palette = palette ?? .current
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
        let accent = palette.color(.accent)
        var accentHere = accent
        NSAppearance(named: isLight ? .aqua : .darkAqua)?.performAsCurrentDrawingAppearance {
            accentHere = accent.usingColorSpace(.sRGB) ?? accent
        }
        let inlineFill = accentHere.withAlphaComponent(isLight ? 0.06 : 0.10)
        let inlineFg = isLight
            ? primaryForeground
            : ProseColor.tinted.color(foreground: primaryForeground, background: background, accent: accent)
        let toolBg = isLight ? NSColor.black.withAlphaComponent(0.04) : NSColor.white.withAlphaComponent(0.05)
        let toolFailureForeground: NSColor = {
            var resolvedRed = NSColor(srgbRed: 0.85, green: 0.25, blue: 0.22, alpha: 1)
            var resolvedFg: NSColor = isLight ? .black : .white
            NSAppearance(named: isLight ? .aqua : .darkAqua)?.performAsCurrentDrawingAppearance {
                if let rgb = palette.color(.error).usingColorSpace(.sRGB) {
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
            palette: palette,
            isDark: !isLight,
            background: background,
            foreground: primaryForeground,
            secondaryForeground: primaryForeground.withAlphaComponent(0.68),
            accent: accent,
            linkColor: palette.color(.link),
            promptBackground: promptBg,
            codeBackground: codeBg,
            inlineCodeFill: inlineFill,
            inlineCodeForeground: inlineFg,
            toolBackground: toolBg,
            toolFailureForeground: toolFailureForeground,
            ownProse: AppPalette.currentProse.color(
                foreground: primaryForeground, background: background, accent: accent),
            ownStrong: primaryForeground.blended(withFraction: 0.65, of: isLight ? .black : .white))
    }
}
