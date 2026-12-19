import AppKit
import Combine
import Foundation

/// Two live tabs side by side in the global Browser. The model holds only tab IDs, so the
/// tabs themselves stay owned by their stores (a split never moves or copies a tab), and a
/// tab that closes or disappears simply ends the split.
///
/// One side is focused at a time. The focused tab is also its store's active tab, so the
/// navigator, title bar, Fill and agent actions all keep meaning "the tab I'm using".
@MainActor
final class PCodeBrowserSplit: ObservableObject {
    enum Side: CaseIterable {
        case leading, trailing

        var other: Side { self == .leading ? .trailing : .leading }
    }

    /// Narrower than this and the toolbar's address field stops being usable.
    static let minimumPaneWidth: CGFloat = 320
    static let defaultFraction: CGFloat = 0.5

    @Published private(set) var leadingID: UUID?
    @Published private(set) var trailingID: UUID?
    @Published private(set) var focused: Side = .leading

    var isActive: Bool { leadingID != nil && trailingID != nil }

    var focusedID: UUID? { id(on: focused) }

    func id(on side: Side) -> UUID? {
        side == .leading ? leadingID : trailingID
    }

    func side(of id: UUID) -> Side? {
        if leadingID == id { return .leading }
        if trailingID == id { return .trailing }
        return nil
    }

    /// Opens `secondary` beside `primary` and focuses the new tab, like opening a split in an editor.
    func begin(primary: UUID, secondary: UUID) {
        guard primary != secondary else { return }
        leadingID = primary
        trailingID = secondary
        focused = .trailing
    }

    /// Replaces one side's tab. Choosing the tab already on the other side swaps them instead,
    /// so the same `WKWebView` is never asked to appear twice.
    func show(_ id: UUID, on side: Side) {
        guard isActive else { return }
        if self.id(on: side) == id {
            focused = side
            return
        }
        if self.id(on: side.other) == id {
            swap()
            focused = side
            return
        }
        set(id, on: side)
        focused = side
    }

    func swap() {
        guard isActive else { return }
        (leadingID, trailingID) = (trailingID, leadingID)
        focused = focused.other
    }

    func focus(_ side: Side) {
        guard isActive else { return }
        focused = side
    }

    /// The tab became its store's active tab from outside the split (navigator, switcher, agent).
    /// A tab already shown just takes focus; any other replaces the focused side.
    func activated(_ id: UUID) {
        guard isActive else { return }
        if let side = side(of: id) {
            focused = side
        } else {
            set(id, on: focused)
        }
    }

    /// Ends the split and returns the tab to keep on screen (the focused one).
    @discardableResult
    func end() -> UUID? {
        let kept = focusedID ?? leadingID ?? trailingID
        leadingID = nil
        trailingID = nil
        focused = .leading
        return kept
    }

    /// Drops tabs that no longer exist. Losing either side ends the split; the return value is
    /// the surviving tab to show alone, or nil if nothing changed (or nothing survived).
    @discardableResult
    func reconcile(isLive: (UUID) -> Bool) -> UUID? {
        guard isActive, let leadingID, let trailingID else { return nil }
        switch (isLive(leadingID), isLive(trailingID)) {
        case (true, true):
            return nil
        case (true, false):
            focused = .leading
            return end()
        case (false, true):
            focused = .trailing
            return end()
        case (false, false):
            end()
            return nil
        }
    }

    /// Clamps a divider position so both panes keep `minimumPaneWidth`. When the area is too
    /// narrow for that, the panes split it evenly rather than one collapsing.
    static func clampedFraction(_ fraction: CGFloat, width: CGFloat) -> CGFloat {
        guard fraction.isFinite else { return defaultFraction }
        guard width > minimumPaneWidth * 2 else { return defaultFraction }
        let lower = minimumPaneWidth / width
        return min(max(fraction, lower), 1 - lower)
    }

    private func set(_ id: UUID, on side: Side) {
        if side == .leading { leadingID = id } else { trailingID = id }
    }
}

/// Tracks which tabs and stores are currently mounted in the global Browser's split view,
/// keyed by the mounting view's owner ID so a stale `onDisappear` after pop-out/dock never
/// wipes a newer window's split state.
struct PCodeGlobalBrowserSplitState: Equatable {
    private(set) var ownerID: UUID?
    private(set) var tabIDs: Set<UUID> = []
    private(set) var storeIDs: Set<UUID> = []

    @MainActor
    mutating func update(
        tabIDs: Set<UUID>,
        owner: UUID,
        resolveStoreID: (UUID) -> UUID?
    ) {
        if tabIDs.isEmpty {
            clear(owner: owner)
            return
        }
        ownerID = owner
        self.tabIDs = tabIDs
        storeIDs = Set(tabIDs.compactMap(resolveStoreID))
    }

    mutating func clear(owner: UUID? = nil) {
        if let owner, let current = ownerID, current != owner { return }
        ownerID = nil
        tabIDs = []
        storeIDs = []
    }

    /// True when the popped-out global Browser currently mounts `store` or any live tab in it
    /// (on either the focused or unfocused side of a split).
    @MainActor
    func isPoppedOutDisplaying(
        store: PCodeInspectorBrowserStore,
        isPoppedOut: Bool,
        displayedStore: PCodeInspectorBrowserStore
    ) -> Bool {
        guard isPoppedOut else { return false }
        if displayedStore === store { return true }
        if tabIDs.isEmpty {
            return storeIDs.contains(store.storeID)
        }
        return tabIDs.contains { id in
            store.tabs.contains { $0.id == id && !$0.isClosed }
        }
    }

    /// True when the popped-out global Browser currently mounts `tabID` (focused or unfocused).
    @MainActor
    func isPoppedOutDisplaying(
        tabID: UUID,
        isPoppedOut: Bool,
        displayedStore: PCodeInspectorBrowserStore
    ) -> Bool {
        guard isPoppedOut else { return false }
        if displayedStore.activeTabID == tabID { return true }
        return tabIDs.contains(tabID)
    }
}

/// Width constraints for the draggable Browser Assistant panel beside the global Browser.
enum PCodeBrowserAssistantLayout {
    static let defaultWidth: CGFloat = 340
    static let minimumWidth: CGFloat = 200
    static let maximumWidth: CGFloat = 560
    static let minimumBrowserWidth: CGFloat = 240
    static let dividerWidth = PCodeChromeStyle.panelChannelWidth
    static let storageKey = "browser.assistantWidth"

    /// Clamps the assistant width so both the browser and assistant stay usable at narrow
    /// window sizes without overflowing toolbars across panes.
    static func clampedWidth(_ proposed: CGFloat, totalWidth: CGFloat) -> CGFloat {
        let target = proposed.isFinite ? proposed : defaultWidth
        guard totalWidth.isFinite else {
            return min(max(target, minimumWidth), maximumWidth)
        }
        let available = totalWidth - dividerWidth
        guard available > 0 else { return 0 }
        let maxAllowed = min(maximumWidth, available - minimumBrowserWidth)
        if maxAllowed >= minimumWidth {
            return min(max(target, minimumWidth), maxAllowed).rounded()
        }
        let share = minimumWidth / (minimumWidth + minimumBrowserWidth)
        return min(available, max(0, (available * share).rounded()))
    }
}

/// Where a split tab lives right now. Tabs move between stores when connected to a session,
/// so this is resolved on every use, never cached.
struct PCodeBrowserSplitTab {
    let tab: PCodeBrowserTab
    let store: PCodeInspectorBrowserStore
}

@MainActor
extension PCodeWorkspace {
    /// Stores that can hold a tab shown in the global Browser. The registry indexes tabs
    /// asynchronously, so the global, displayed, and pane stores are checked directly as well:
    /// a tab created a moment ago must not look closed.
    private var browserSplitStores: [PCodeInspectorBrowserStore] {
        var stores = [globalBrowserStore, displayedBrowserStore]
        for pane in panes where !stores.contains(where: { $0 === pane.browserStore }) {
            stores.append(pane.browserStore)
        }
        for entry in browserRegistry.entries where !stores.contains(where: { $0 === entry.store }) {
            stores.append(entry.store)
        }
        return stores
    }

    func browserSplitTab(_ id: UUID?) -> PCodeBrowserSplitTab? {
        guard let id else { return nil }
        for store in browserSplitStores {
            guard otherBrowserOwner(of: store) == nil else { continue }
            if let space = browserRegistry.spaceID(for: store), space != activeSpaceID { continue }
            if let project = store.projectPath, !activeSpace.includesProject(project) { continue }
            if let tab = store.tabs.first(where: { $0.id == id }), !tab.isClosed {
                return PCodeBrowserSplitTab(tab: tab, store: store)
            }
        }
        return nil
    }

    /// Makes `id` the tab the global Browser is "on" without leaving the Browser.
    func focusBrowserSplitTab(_ id: UUID) {
        guard let located = browserSplitTab(id) else { return }
        browserRegistry.selectTab(id, in: located.store)
        let target = located.store === globalBrowserStore ? nil : located.store
        if browserFocusStore !== target { browserFocusStore = target }
    }

    /// A fresh tab for the split, using the same profile and folder rules as ⌘T.
    func newBrowserSplitTab(beside id: UUID) -> UUID {
        let source = browserSplitTab(id)?.store ?? displayedBrowserStore
        let tab = browserRegistry.newTab(in: globalBrowserStore, inheritingFrom: source)
        tab.requestAddressFocus()
        return tab.id
    }
}
