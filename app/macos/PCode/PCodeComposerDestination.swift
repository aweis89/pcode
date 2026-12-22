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

/// The plan card's lift off the transcript.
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
