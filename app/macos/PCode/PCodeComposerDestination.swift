import AppKit
import Combine
import SwiftUI

/// Where a native composer sends. The main session's composer needs no label (its pane is
/// the destination), but Peek's sits over the main session's and Conductor's beside it, so
/// those two name their target on the card, where it stays visible while a draft fills it.
enum PCodeComposerDestination: Equatable {
    case session
    case peek(title: String)
    case conductor

    var showsTag: Bool { self != .session }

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

    /// What the tag shows after the name, `scope` being Conductor's.
    func detail(scope: String? = nil) -> String? {
        switch self {
        case .session: return nil
        case .peek(let title):
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .conductor: return scope
        }
    }

    func spokenLabel(scope: String? = nil) -> String {
        switch self {
        case .session: return "Message composer"
        case .peek: return "Message composer for \(detail() ?? "the previewed session") in Peek"
        case .conductor: return "Conductor composer, \(scope ?? "All projects")"
        }
    }

    var accessibilityLabel: String { spokenLabel() }

    /// Conductor's scope as its header names it: a project only when scoped to one.
    static func conductorScopeLabel(isProjectScope: Bool, projectName: String?) -> String {
        guard isProjectScope else { return "All projects" }
        let name = projectName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "All projects" : name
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

/// The destination line at the top of a Peek or Conductor composer card.
struct PCodeComposerDestinationTag: View {
    let destination: PCodeComposerDestination
    var scope: String? = nil
    let focused: Bool
    let accent: NSColor

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: destination.icon)
                .font(.system(size: 9.5, weight: .semibold))
            Text(destination.name)
                .font(.system(size: 10.5, weight: .semibold))
                .fixedSize(horizontal: true, vertical: false)
            if let detail = destination.detail(scope: scope) {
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
        .help("Messages here go to \(destination.detail(scope: scope).map { "\(destination.name): \($0)" } ?? destination.name)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sending to \(destination.name)")
        .accessibilityValue(destination.detail(scope: scope) ?? "")
    }
}

/// Conductor's destination tag, which follows its scope. It refreshes after the workspace
/// settles rather than observing it, so this composer doesn't redraw on every change.
struct PCodeConductorComposerTag: View {
    let workspace: PCodeWorkspace?
    let focused: Bool
    let accent: NSColor
    @State private var scope = "All projects"

    var body: some View {
        PCodeComposerDestinationTag(
            destination: .conductor, scope: workspace == nil ? nil : scope, focused: focused, accent: accent)
            .onAppear(perform: refresh)
            .onReceive(changes) { _ in refresh() }
    }

    private var changes: AnyPublisher<Void, Never> {
        guard let workspace else { return Empty().eraseToAnyPublisher() }
        return workspace.objectWillChange
            .debounce(for: .milliseconds(250), scheduler: RunLoop.main)
            .map { _ in () }
            .eraseToAnyPublisher()
    }

    private func refresh() {
        guard let workspace else { return }
        let isProjectScope = workspace.conductorScope == .currentProject
        let label = PCodeComposerDestination.conductorScopeLabel(
            isProjectScope: isProjectScope,
            projectName: isProjectScope ? workspace.conductorFocusedProjectName : nil)
        if label != scope { scope = label }
    }
}
