import SwiftUI

/// Folds and opens `session.composerCollapsed` on the moves `PCodeComposerCompaction`
/// describes. Its own modifier so the pane's long chain stays type-checkable.
struct PCodeComposerCompactionTriggers: ViewModifier {
    @ObservedObject var session: PCodeComposerSession
    let enabled: Bool
    let focused: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: focused) { _, focused in
                // Focusing an idle composer is a move to write: open it out. While a turn
                // runs focus alone changes nothing, so the card doesn't twitch.
                if focused, !session.isBusy { session.composerCollapsed = false }
            }
            .onChange(of: session.isBusy) { _, busy in
                if busy, PCodeComposerCompaction.collapsesOnBusy(enabled: enabled, hasDraft: session.hasDraft) {
                    session.composerCollapsed = true
                }
            }
            .onChange(of: session.hasDraft) { _, draft in
                if draft {
                    session.composerCollapsed = false
                } else if PCodeComposerCompaction.collapsesOnDraftCleared(enabled: enabled, busy: session.isBusy) {
                    session.composerCollapsed = true
                }
            }
            .onChange(of: enabled) { _, enabled in
                if !enabled { session.composerCollapsed = false }
            }
    }
}

/// While a reply streams the composer folds to one line, giving the transcript the
/// toolbar's room. The text view stays mounted, so the first keystroke lands and the
/// card opens out again around it.
///
/// The card folds when a turn starts or a steering message is sent with nothing typed,
/// never on losing focus, so clicking around the transcript doesn't make it twitch. It
/// stays folded after the reply ends, and opens on the reader's own move instead (typing,
/// a click on the card, focusing it while idle, a shortcut that needs a toolbar card):
/// opening on its own at the end of a turn would push the answer up by the toolbar's
/// height while the reader is on it.
enum PCodeComposerCompaction {
    /// Settings > Editor > Compact composer while a reply streams.
    static let defaultsKey = "PCodeComposerCompactWhileResponding"
    static let defaultEnabled = true

    /// Whether the card draws as one line. A draft, a toolbar card (effort, access) or a
    /// non-interactive snapshot always shows the full card.
    static func isCompact(
        enabled: Bool, collapsed: Bool, interactive: Bool, hasDraft: Bool, toolbarCardOpen: Bool
    ) -> Bool {
        enabled && collapsed && interactive && !hasDraft && !toolbarCardOpen
    }

    /// `collapsed` after a turn starts (`busy` false → true) or the draft empties.
    static func collapsesOnBusy(enabled: Bool, hasDraft: Bool) -> Bool {
        enabled && !hasDraft
    }

    /// The draft emptied: a sent steering message folds the card again while the turn runs.
    static func collapsesOnDraftCleared(enabled: Bool, busy: Bool) -> Bool {
        enabled && busy
    }

    /// What the empty editor says while a turn runs: what Enter will do with the message,
    /// which the toolbar's send mode pill no longer spells out for the default mode.
    static func placeholder(busy: Bool, sendMode: String) -> String {
        guard busy else { return PCodeComposerEditorView.placeholder }
        switch sendMode {
        case "queue": return "Queue a message for after this reply…"
        case "interrupt": return "Interrupt with a new message…"
        default: return "Steer the reply…"
        }
    }

    /// The Send button's tooltip with a draft: what Enter does right now.
    static func sendHelp(busy: Bool, sendMode: String) -> String {
        guard busy else { return "Send (Enter)" }
        switch sendMode {
        case "queue": return "Queue for after this reply (Enter) · Ctrl+S changes the mode"
        case "interrupt": return "Interrupt and send (Enter) · Ctrl+S changes the mode"
        default: return "Steer the reply (Enter) · Ctrl+S changes the mode"
        }
    }
}
