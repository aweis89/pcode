import AppKit
import SwiftUI

/// Where a native composer sends. Every composer sits under a header that names its target
/// (the window's title, Peek's card, Conductor's panel), so only VoiceOver needs it repeated.
enum PCodeComposerDestination: Equatable {
    case session
    case peek(title: String)
    case conductor

    /// The previewed session's name.
    var detail: String? {
        guard case .peek(let title) = self else { return nil }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var accessibilityLabel: String {
        switch self {
        case .session: return "Message composer"
        case .peek: return "Message composer for \(detail ?? "the previewed session") in Peek"
        case .conductor: return "Conductor composer"
        }
    }
}

/// How strongly a composer card's border marks it as the one with the keyboard. The
/// active card gets a hairline in the accent (no glow: it read as a web focus ring); an
/// idle one a quiet but visible neutral edge; a non-interactive snapshot the faintest.
struct PCodeComposerFocusCue: Equatable {
    let borderOpacity: Double
    let borderWidth: CGFloat

    static func make(focused: Bool, interactive: Bool, isDark: Bool, increasedContrast: Bool) -> Self {
        guard interactive else {
            return Self(borderOpacity: increasedContrast ? 0.35 : (isDark ? 0.07 : 0.08), borderWidth: 1)
        }
        if focused {
            return Self(borderOpacity: increasedContrast ? 0.95 : (isDark ? 0.55 : 0.50), borderWidth: 1)
        }
        return Self(borderOpacity: increasedContrast ? 0.5 : (isDark ? 0.12 : 0.13), borderWidth: 1)
    }
}

/// The composer card's lift off the transcript, shared by the live card, the plan card
/// and the closed-session tray so they read as one surface.
struct PCodeComposerCardShadow: ViewModifier {
    let isDark: Bool

    func body(content: Content) -> some View {
        content.shadow(
            color: .black.opacity(isDark ? 0.22 : 0.07),
            radius: isDark ? 10 : 8,
            x: 0,
            y: isDark ? 3 : 2)
    }
}
