import AppKit
import QuartzCore
import SwiftUI

// Stand-ins for `GyroSpinner.RGB` and the app palette, so the gallery can compile
// the app's morph engine and spinners without the Ghostty tree.
// Keep `RGB` in step with `GyroSpinner.RGB` in `GyroSpinner.swift`.

extension NSColor {
    static var pcodeAccent: NSColor { .controlAccentColor }
    static var pcodeRunning: NSColor { .systemBlue }
}

/// The logos the gallery draws; the app's `ProviderIcon.swift` has the real one.
enum ProviderLogo: String {
    case anthropic, antigravity, google, grok, ollama, openai, openrouter, claude
    var assetName: String { rawValue }
}

/// Keep in step with `ComposerStatus.swift`.
enum ComposerStatus {
    static let startupPhase = "Starting"
}

enum GyroSpinner {
    struct RGB {
        let r: Double
        let g: Double
        let b: Double

        init(_ color: Color, isLight: Bool) {
            let appearance = NSAppearance(named: isLight ? .aqua : .darkAqua)
            var resolved: NSColor?
            if let appearance {
                appearance.performAsCurrentDrawingAppearance {
                    resolved = NSColor(color).usingColorSpace(.sRGB)
                }
            } else {
                resolved = NSColor(color).usingColorSpace(.sRGB)
            }
            if let srgb = resolved ?? NSColor.controlAccentColor.usingColorSpace(.sRGB) {
                self.r = Double(srgb.redComponent)
                self.g = Double(srgb.greenComponent)
                self.b = Double(srgb.blueComponent)
            } else {
                self.r = 0.35
                self.g = 0.65
                self.b = 0.95
            }
        }

        init(r: Double, g: Double, b: Double) {
            self.r = r
            self.g = g
            self.b = b
        }

        func mixed(with other: RGB, t: Double) -> RGB {
            RGB(
                r: r + (other.r - r) * t,
                g: g + (other.g - g) * t,
                b: b + (other.b - b) * t
            )
        }

        func lit(_ amount: Double, isLight: Bool) -> RGB {
            let target = isLight ? RGB(r: 0.08, g: 0.08, b: 0.12) : RGB(r: 1.0, g: 1.0, b: 1.0)
            let k = max(0.0, min(1.0, isLight ? amount * 0.45 : amount))
            return mixed(with: target, t: k)
        }

        func color(opacity: Double = 1.0) -> Color {
            Color(.sRGB, red: r, green: g, blue: b, opacity: opacity)
        }

        private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)!

        func cgColor(opacity: Double = 1.0) -> CGColor {
            CGColor(
                colorSpace: Self.srgbSpace,
                components: [CGFloat(r), CGFloat(g), CGFloat(b), CGFloat(max(0.0, min(1.0, opacity)))]
            ) ?? CGColor(gray: 0.5, alpha: CGFloat(opacity))
        }

        // The app caches these two; a gallery can afford to build them every time.
        func cachedCGColor(opacity: Double = 1.0) -> CGColor { cgColor(opacity: opacity) }

        func cachedFadeGradient(opacity: Double) -> CGGradient? {
            CGGradient(
                colorsSpace: Self.srgbSpace,
                colors: [cgColor(opacity: opacity), cgColor(opacity: 0)] as CFArray,
                locations: [0, 1])
        }
    }
}
