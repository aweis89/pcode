import SwiftUI

/// Compute from the unsplit conversation width, never the resized transcript. Changing
/// Peek targets or pinning the card must not feed a new width back into this decision.
struct PeekPlacement: Equatable {
    var trailingReserve: CGFloat = 0
    /// Set when Peek is a drawer out of the sidebar, nil when it is a centered card.
    var drawerWidth: CGFloat?
    /// How far the active conversation moves over to sit clear of the drawer. Zero when they
    /// don't both fit: moving it only part of the way is motion that still leaves it covered.
    var leadingReserve: CGFloat = 0
    /// Beside the drawer, over the conversation.
    var roomAfterDrawer: CGFloat = 0

    /// Peek's share of the room beside other panels: enough for a comfortable column of
    /// text, with the active conversation still plainly the main one.
    static let drawerShare: CGFloat = 0.4
    static let comfortableDrawerWidth: CGFloat = 480
    /// The conversation's panel left showing around the drawer, so it reads as a card lying in
    /// the panel rather than more of the sidebar, title bar and footer it would otherwise touch.
    static let drawerInset: CGFloat = 8

    /// The drawer is clear of the conversation, so both can be read and used at once.
    var isBeside: Bool { leadingReserve > 0 }

    /// Around the card.
    func insets(clearing: PeekClearing?, side: CGFloat) -> EdgeInsets {
        if drawerWidth != nil {
            return EdgeInsets(top: Self.drawerInset, leading: 0, bottom: Self.drawerInset, trailing: 0)
        }
        let vertical = PeekOverlay.cardVerticalInset
        return clearing?.insets
            ?? EdgeInsets(top: vertical, leading: side, bottom: vertical, trailing: side + trailingReserve)
    }

    /// - Parameter canCover: the drawer may lie over the conversation when it doesn't fit beside it.
    @MainActor static func sidebar(
        target: PeekTarget?, totalWidth: CGFloat, trailingReserve: CGFloat,
        canSplit: Bool, canCover: Bool, typography: TypographySnapshot
    ) -> Self {
        var placement = Self(trailingReserve: trailingReserve)
        guard canSplit, let target, target.taskTarget == nil else { return placement }
        // Protect wide code, tables, diffs and figures as well as prose from rewrapping or
        // shrinking on hover.
        let activeWidth = max(
            TranscriptDocumentView.maxBreakoutWidth(for: typography)
                + 2 * TranscriptDocumentView.horizontalPadding,
            NativeSessionPaneContent.cardWidth(for: typography)
                + 2 * NativeSessionPaneContent.horizontalPadding)
        let available = totalWidth - trailingReserve
        let free = floor(available - activeWidth)
        let gaps = drawerInset + ChromeStyle.panelChannelWidth
        if free >= PeekOverlay.minimumCardWidth + gaps {
            // The active conversation centers in what is left, which is never narrower than
            // `activeWidth`: its text slides over but keeps its line breaks.
            let share = floor((available - gaps) * drawerShare)
            let width = min(free - gaps, PeekOverlay.cardMaxWidth, max(comfortableDrawerWidth, share))
            placement.drawerWidth = width
            placement.leadingReserve = width + gaps
        } else if canCover {
            // Give up the strip of conversation left showing before the drawer's own text.
            let readable = max(0, min(available - 2 * drawerInset, PeekOverlay.minimumCardWidth))
            placement.drawerWidth = max(
                readable, min(comfortableDrawerWidth, available - drawerInset - PeekOverlay.cardSideInset))
        }
        placement.roomAfterDrawer = placement.drawerWidth.map { available - drawerInset - $0 } ?? 0
        return placement
    }
}

/// Captures the visual handoff when a peeked session is clicked/opened into the active scrollback.
struct PeekPromotion: Equatable {
    let token: UUID
    let paneID: UUID?
    let sessionID: String?
    let wasLiveCard: Bool
    /// Preserve the card's position even if the promoted session has a different Inspector.
    var placement = PeekPlacement()

    func matches(pane: SessionPane) -> Bool {
        if let paneID, paneID == pane.id { return true }
        if let sessionID, !sessionID.isEmpty, pane.sessionID == sessionID { return true }
        return false
    }
}
