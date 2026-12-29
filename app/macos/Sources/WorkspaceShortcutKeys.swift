import AppKit
import SwiftUI

/// Handles workspace-wide shortcuts via an AppKit `NSView.performKeyEquivalent(with:)`
/// responder rather than hidden SwiftUI `.keyboardShortcut` buttons.
///
/// macOS SwiftUI's hidden `Button.keyboardShortcut` ignores `.shift` in `performKeyEquivalent`
/// (causing unshifted `⌘F`/`⌘U`/`⌘B` to fire `⇧⌘F`/`⇧⌘U`/`⇧⌘B` and `⌘K` to collide with
/// `⇧⌘K`). Matching the incoming `NSEvent` directly against `Shortcut.matches(_:)` enforces
/// exact modifier flags and returns `false` without swallowing unmatched chords.
struct WorkspaceShortcutKeys: View {
    let onAction: (ShortcutAction) -> Void
    let boardEnabled: Bool
    let terminalOffered: Bool
    @ObservedObject var shortcuts: ShortcutStore

    init(
        workspace: Workspace,
        boardEnabled: Bool,
        terminalOffered: Bool,
        shortcuts: ShortcutStore = .shared
    ) {
        self.onAction = { action in MainActor.assumeIsolated { workspace.performShortcut(action) } }
        self.boardEnabled = boardEnabled
        self.terminalOffered = terminalOffered
        self.shortcuts = shortcuts
    }

    init(
        boardEnabled: Bool,
        terminalOffered: Bool,
        shortcuts: ShortcutStore,
        onAction: @escaping (ShortcutAction) -> Void
    ) {
        self.onAction = onAction
        self.boardEnabled = boardEnabled
        self.terminalOffered = terminalOffered
        self.shortcuts = shortcuts
    }

    /// Back/Forward, Next/Previous Unread, and Insert File are caught by
    /// the navigation monitor, their menu items, or the composer instead.
    static let actions: [ShortcutAction] = [
        .showSessions, .splitSessions,
        .toggleSpaceSplit, .focusLeftSpace, .focusRightSpace,
        .rotateSplits, .moveSplitLeft, .moveSplitRight, .zoomSplit,
        .commandPalette, .toggleShell, .openProject, .openInEditor, .findSession, .forkSession, .showForks, .sessionInfo, .reviewChanges,
        .toggleSidebarAutoHide, .toggleInspector, .inspectorFiles, .inspectorActivity, .inspectorApps, .toggleLiveBrowser, .conversationTree,
        .previousAgent, .nextAgent, .toggleConductor, .quickOpenFile,
        .expandInspector, .modelPicker, .effortUp, .effortDown, .toggleThinking, .togglePlan, .usage, .toggleUnread,
        .dictate,
    ]

    static func activeActions(boardEnabled: Bool, terminalOffered: Bool) -> [ShortcutAction] {
        var list = actions
        if terminalOffered {
            list.append(.showTerminal)
            list.append(.splitTerminal)
        }
        if boardEnabled {
            list.append(.showBoard)
            list.append(.splitBoard)
            list.append(.toggleBoard)
            list.append(.quickAddTask)
        }
        return list
    }

    var body: some View {
        WorkspaceShortcutKeyHandler(
            actions: Self.activeActions(boardEnabled: boardEnabled, terminalOffered: terminalOffered),
            shortcuts: shortcuts,
            onAction: onAction
        )
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct WorkspaceShortcutKeyHandler: NSViewRepresentable {
    let actions: [ShortcutAction]
    let shortcuts: ShortcutStore
    let onAction: (ShortcutAction) -> Void

    func makeNSView(context: Context) -> HandlerView {
        let view = HandlerView(frame: .zero)
        view.actions = actions
        view.shortcuts = shortcuts
        view.onAction = onAction
        return view
    }

    func updateNSView(_ nsView: HandlerView, context: Context) {
        nsView.actions = actions
        nsView.shortcuts = shortcuts
        nsView.onAction = onAction
    }

    final class HandlerView: NSView {
        var actions: [ShortcutAction] = []
        var shortcuts: ShortcutStore = .shared
        var onAction: ((ShortcutAction) -> Void)?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.type == .keyDown,
                  !isHiddenOrHasHiddenAncestor,
                  let window,
                  window.attachedSheet == nil
            else { return false }
            for action in actions {
                if let shortcut = shortcuts.shortcut(for: action), shortcut.matches(event) {
                    onAction?(action)
                    return true
                }
            }
            return false
        }
    }
}
