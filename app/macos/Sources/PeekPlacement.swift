import Foundation

/// Compute from the unsplit conversation width, never the resized transcript. Changing
/// Peek targets or pinning the card must not feed a new width back into this decision.
struct PeekPlacement: Equatable {
    var trailingReserve: CGFloat = 0
    /// Set when Peek is a drawer out of the sidebar, nil when it is a centered card.
    var drawerWidth: CGFloat?
    /// How far the active conversation moves over. Less than the drawer takes up when the
    /// drawer has to cover part of it.
    var leadingReserve: CGFloat = 0
    /// The drawer leaves too little of the conversation's panel to give it an edge.
    var drawerFillsPanel = false

    /// Peek's share of the room beside other panels: enough for a comfortable column of
    /// text, with the active conversation still plainly the main one.
    static let drawerShare: CGFloat = 0.4
    static let comfortableDrawerWidth: CGFloat = 480

    /// The drawer is clear of the conversation, so both can be read and used at once.
    var isBeside: Bool {
        drawerWidth.map { leadingReserve >= $0 + ChromeStyle.panelChannelWidth } ?? false
    }

    /// - Parameters:
    ///   - canCover: the drawer may lie over the conversation when it doesn't fit beside it.
    ///   - canShiftWhenCovering: false keeps a covered conversation where it is, for content
    ///     that a new width would reflow (a shell's PTY).
    @MainActor static func sidebar(
        target: PeekTarget?, totalWidth: CGFloat, trailingReserve: CGFloat,
        canSplit: Bool, canCover: Bool, canShiftWhenCovering: Bool = true,
        typography: TypographySnapshot
    ) -> Self {
        var placement = Self(trailingReserve: trailingReserve)
        guard canSplit, let target, target.taskTarget == nil else { return placement }
        // Protect wide code, tables and diffs as well as prose from rewrapping on hover.
        let activeWidth = max(
            TranscriptDocumentView.readingMeasures(for: typography).wide
                + 2 * TranscriptDocumentView.horizontalPadding,
            NativeSessionPaneContent.cardWidth(for: typography)
                + 2 * NativeSessionPaneContent.horizontalPadding)
        let available = totalWidth - trailingReserve
        let free = floor(available - activeWidth)
        let channel = ChromeStyle.panelChannelWidth
        if free >= PeekOverlay.minimumCardWidth + channel {
            // The active conversation centers in what is left, which is never narrower than
            // `activeWidth`: its text slides over but keeps its line breaks.
            let share = floor((available - channel) * drawerShare)
            let width = min(free - channel, PeekOverlay.cardMaxWidth, max(comfortableDrawerWidth, share))
            placement.drawerWidth = width
            placement.leadingReserve = width + channel
        } else if canCover {
            // Give up the strip of conversation left showing before the drawer's own text.
            let readable = min(available, PeekOverlay.minimumCardWidth)
            placement.drawerWidth = max(
                readable, min(comfortableDrawerWidth, available - PeekOverlay.cardSideInset))
            // Move over as far as the line breaks allow, so the drawer covers less text.
            placement.leadingReserve = canShiftWhenCovering ? max(0, free) : 0
        }
        placement.drawerFillsPanel =
            available - (placement.drawerWidth ?? 0) < 2 * ChromeStyle.panelCornerRadius
        return placement
    }
}
