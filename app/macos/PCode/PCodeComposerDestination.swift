import AppKit
import Combine
import SwiftUI

/// Where a native composer sends. Peek's composer sits over the main session's, so it names
/// its target on the card, where it stays visible while a draft fills it. The main session's
/// needs no label (its pane is the destination), and neither does Conductor's: it only ever
/// sits under the Conductor header, which already names it and its scope.
enum PCodeComposerDestination: Equatable {
    case session
    case peek(title: String)
    case conductor

    var showsTag: Bool {
        if case .peek = self { return true }
        return false
    }

    /// The tag's lead word.
    var name: String {
        switch self {
        case .session: return "Session"
        case .peek: return "Peek"
        case .conductor: return "Conductor"
        }
    }

    var icon: String {
        switch self {
        case .session: return "text.bubble"
        case .peek: return "eye"
        case .conductor: return PCodeConductor.systemImage
        }
    }

    /// What the tag shows after the name.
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

/// The destination line at the top of a Peek composer card.
struct PCodeComposerDestinationTag: View {
    let destination: PCodeComposerDestination
    let focused: Bool
    let accent: NSColor

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: destination.icon)
                .font(.system(size: 9.5, weight: .semibold))
            Text(destination.name)
                .font(.system(size: 10.5, weight: .semibold))
                .fixedSize(horizontal: true, vertical: false)
            if let detail = destination.detail {
                Text("·")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                Text(detail)
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .foregroundStyle(focused ? Color(nsColor: accent) : Color.secondary)
        .frame(height: 14)
        .help("Messages here go to \(destination.detail.map { "\(destination.name): \($0)" } ?? destination.name)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sending to \(destination.name)")
        .accessibilityValue(destination.detail ?? "")
    }
}
