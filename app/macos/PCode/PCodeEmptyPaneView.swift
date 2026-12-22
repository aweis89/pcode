import AppKit
import SwiftUI

/// The workspace that owns the pane a view sits in, for the few views inside a pane
/// that act on the window (the empty-pane block opening a recent session). Nil
/// outside the workspace's own detail pane, such as in a peek.
private struct PCodeWorkspaceKey: EnvironmentKey {
    static var defaultValue: PCodeWorkspace? { nil }
}

extension EnvironmentValues {
    var pcodeWorkspace: PCodeWorkspace? {
        get { self[PCodeWorkspaceKey.self] }
        set { self[PCodeWorkspaceKey.self] = newValue }
    }
}

/// The quiet block a blank pane (`PCodeBlankPane`) shows in its empty transcript:
/// where it is (project, branch, worktree), the project's recent sessions to jump
/// back into, and the composer's keys. It says nothing about the host, so it looks
/// the same before and after the host connects.
struct PCodeEmptyPaneView: View {
    @ObservedObject var workspace: PCodeWorkspace
    /// Redraw the hints that name a shortcut when the user rebinds it.
    @ObservedObject private var shortcuts = PCodeShortcutStore.shared
    let pane: PCodeSessionPane
    @ObservedObject var transcript: PCodeLiveTranscriptController
    let theme: PCodeTranscriptTheme
    @ObservedObject private var typography = PCodeTypography.shared
    @StateObject private var location: Location

    /// The column's widest; narrower panes get what they have.
    static let columnWidth: CGFloat = 440
    /// The composer's keys, as `PCodeComposerTextView.action(for:)` and the workspace's
    /// shortcuts bind them.
    static var keyHints: String {
        ["/ commands", "@ files", PCodeShortcutAction.modelPicker.chip("model"), "⇧↩ newline"]
            .compactMap { $0 }.joined(separator: "  ·  ")
    }

    init(
        workspace: PCodeWorkspace,
        pane: PCodeSessionPane,
        transcript: PCodeLiveTranscriptController,
        theme: PCodeTranscriptTheme
    ) {
        self.workspace = workspace
        self.pane = pane
        self.transcript = transcript
        self.theme = theme
        // Read once, when the block first appears: a couple of small file reads.
        _location = StateObject(wrappedValue: Location(directory: pane.directory))
    }

    /// Where the pane runs, read once from disk (no `git` process).
    final class Location: ObservableObject {
        let branch: String?

        init(directory: String) {
            branch = PCodeGitHead.branch(in: directory)
        }
    }

    var body: some View {
        // Yield to the host error / reopen card if host startup failed.
        if !transcript.connectionState.showsAction {
            let recents = PCodeBlankPane.recentSessions(
                workspace.resources.sessionHistory.history,
                project: workspace.projectPath(for: pane),
                openIDs: workspace.openSessionIDs)
            // Too short for all of it: the recent list goes first, then the whole block.
            ViewThatFits(in: .vertical) {
                column(recents: recents)
                if !recents.isEmpty {
                    column(recents: [])
                }
                Color.clear.frame(width: 0, height: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Pieces

    private var primary: Color {
        Color(nsColor: theme.foreground).opacity(theme.isDark ? 0.66 : 0.72)
    }

    private var muted: Color {
        Color(nsColor: theme.secondaryForeground).opacity(theme.isDark ? 0.78 : 0.85)
    }

    private var faint: Color {
        Color(nsColor: theme.secondaryForeground).opacity(theme.isDark ? 0.6 : 0.68)
    }

    private func column(recents: [PCodeSessionInfo]) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            identity
            if !recents.isEmpty {
                recentList(recents)
            }
            Text(Self.keyHints)
                .font(Font(typography.snapshot.proseNSFont(scale: 0.8)))
                .foregroundStyle(faint)
                .lineLimit(1)
                .truncationMode(.tail)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: Self.columnWidth, alignment: .leading)
        .padding(.horizontal, 28)
        .padding(.vertical, 16)
    }

    private var identity: some View {
        let detail = PCodeBlankPane.identityDetail(branch: location.branch, worktree: pane.worktreeName)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(workspace.projectName(for: pane))
                .font(Font(typography.snapshot.proseNSFont(scale: 1.15, weight: .semibold)))
                .foregroundStyle(primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            if let detail {
                Text(detail)
                    .font(Font(typography.snapshot.codeNSFont(scale: 0.82)))
                    .foregroundStyle(muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }

    private func recentList(_ recents: [PCodeSessionInfo]) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("Recent")
                .font(Font(typography.snapshot.proseNSFont(scale: 0.78, weight: .medium)))
                .foregroundStyle(faint)
                .padding(.horizontal, 8)
                .padding(.bottom, 4)
                .allowsHitTesting(false)
            ForEach(recents, id: \.id) { info in
                PCodeEmptyPaneRecentRow(
                    title: info.label,
                    age: PCodeTime.relative(info.updatedDate),
                    font: Font(typography.snapshot.proseNSFont(scale: 0.9)),
                    ageFont: Font(typography.snapshot.proseNSFont(scale: 0.78)),
                    titleColor: primary,
                    ageColor: faint,
                    hoverFill: Color(nsColor: theme.foreground).opacity(theme.isDark ? 0.07 : 0.06),
                    // As the session's sidebar row does (`recentSessionRow`, `hostedSessionRow`).
                    onOpen: { workspace.open(info) })
            }
        }
        // Rows' text lines up with the rest; their hover fill reaches past it.
        .padding(.horizontal, -8)
    }
}

/// One recent session in the empty-pane block: a full-width click target that
/// highlights on hover.
private struct PCodeEmptyPaneRecentRow: View {
    let title: String
    let age: String?
    let font: Font
    let ageFont: Font
    let titleColor: Color
    let ageColor: Color
    let hoverFill: Color
    let onOpen: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(title)
                    .font(font)
                    .foregroundStyle(titleColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                if let age {
                    Text(age)
                        .font(ageFont)
                        .monospacedDigit()
                        .foregroundStyle(ageColor)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(hovering ? hoverFill : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // A click opens the session; it must not pull the keyboard off the composer.
        .focusable(false)
        .backport.pointerStyle(.link)
        .onHover { hovering = $0 }
        .help(title)
    }
}
