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
final class BrowserSplit: ObservableObject {
    enum Side: CaseIterable {
        case leading, trailing

        var other: Side { self == .leading ? .trailing : .leading }
    }

    /// Narrower than this and the toolbar's address field stops being usable.
    static let minimumPaneWidth: CGFloat = 320
    static let defaultFraction: CGFloat = 0.5

    /// The presentation keeps values, never a view, store or live mount owner.
    struct Snapshot: Equatable {
        let leading: UUID
        let trailing: UUID
        let focused: Side
        let fraction: Double
    }

    let owner = UUID()
    static let fractionKey = "browser.splitFraction"
    @Published var fraction = UserDefaults.standard.object(forKey: BrowserSplit.fractionKey) as? Double ?? 0.5

    var snapshot: Snapshot? {
        guard let leadingID, let trailingID, leadingID != trailingID else { return nil }
        return Snapshot(leading: leadingID, trailing: trailingID, focused: focused, fraction: fraction)
    }

    func restore(_ saved: Snapshot, isAvailable: (UUID) -> Bool) -> UUID? {
        guard saved.leading != saved.trailing, isAvailable(saved.leading), isAvailable(saved.trailing) else { return nil }
        begin(primary: saved.leading, secondary: saved.trailing)
        focus(saved.focused)
        fraction = saved.fraction
        return focusedID
    }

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
struct GlobalBrowserSplitState: Equatable {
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
        store: InspectorBrowserStore,
        isPoppedOut: Bool,
        displayedStore: InspectorBrowserStore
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
        displayedStore: InspectorBrowserStore
    ) -> Bool {
        guard isPoppedOut else { return false }
        if displayedStore.activeTabID == tabID { return true }
        return tabIDs.contains(tabID)
    }
}

/// Width constraints for the draggable Browser Assistant panel beside the global Browser.
enum BrowserAssistantLayout {
    static let defaultWidth: CGFloat = 340
    static let minimumWidth: CGFloat = 200
    static let maximumWidth: CGFloat = 560
    static let minimumBrowserWidth: CGFloat = 240
    static let dividerWidth = ChromeStyle.panelChannelWidth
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
struct BrowserSplitTab {
    let tab: BrowserTab
    let store: InspectorBrowserStore
}

@MainActor
extension WindowBrowser {
    /// The workspace's surfaces changed. Two pages side by side last until Browser leaves the
    /// layout; behind a maximized pane they are only out of sight.
    func layoutChanged(isOpen: Bool, wasShown: Bool, isShown: Bool) {
        if !isOpen {
            if presentation.split.isActive || !presentation.splitTabIDs.isEmpty { clearSplit() }
        } else if wasShown, !isShown {
            clearSplit(owner: presentation.split.owner)
        } else if !wasShown, isShown {
            reconcileSplit()
        }
    }

    /// Resolve live membership, not the asynchronous registry index (which also includes
    /// other Spaces and retired stores waiting for an agent action to finish).
    func splitTab(_ id: UUID?) -> BrowserSplitTab? {
        guard let id else { return nil }
        for store in [globalStore] + panes.map(\.browserStore) {
            guard let tab = store.tabs.first(where: { $0.id == id }), !tab.isClosed,
                  otherOwner(of: store) == nil else { continue }
            if let project = store.projectPath, !activeSpace.includesProject(project) { continue }
            return BrowserSplitTab(tab: tab, store: store)
        }
        return nil
    }

    /// Resolve against current stores before processing an activation: moving the focused
    /// tab also selects a replacement, which must not silently fill the vacated side.
    func reconcileSplit() {
        let split = presentation.split
        guard split.isActive else { return }
        if let survivor = split.reconcile(isLive: { splitTab($0) != nil }) {
            keepSplitTab(survivor)
        }
        syncSplit()
    }

    /// Reclaim keyboard focus after the surviving page remounts, unless the
    /// presentation or selection has already changed again.
    func keepSplitTab(_ id: UUID) {
        focusSplitTab(id)
        let owner = presentation.split.owner
        DispatchQueue.main.async { [weak self] in
            guard let self, self.presentation.split.owner == owner, !self.presentation.split.isActive,
                  self.displayedStore.activeTabID == id,
                  let webView = self.splitTab(id)?.tab.loadedWebView,
                  let window = webView.window else { return }
            window.makeFirstResponder(webView)
        }
    }

    /// Take one page out of the split, keeping its tab open and the other page on screen.
    func closeSplitPage(_ side: BrowserSplit.Side) {
        let split = presentation.split
        guard split.isActive else { return }
        split.focus(side.other)
        guard let kept = split.end() else { return }
        keepSplitTab(kept)
        clearSplit(owner: split.owner)
    }

    /// False when Browser shows a single page.
    func closeFocusedSplitPage() -> Bool {
        guard presentation.split.isActive else { return false }
        closeSplitPage(presentation.split.focused)
        return true
    }

    func syncSplit() {
        let split = presentation.split
        let ids: Set<UUID> = split.snapshot.map { [$0.leading, $0.trailing] } ?? []
        updateSplit(tabIDs: ids, owner: split.owner)
    }

    /// Makes `id` the tab the global Browser is "on" without leaving the Browser.
    func focusSplitTab(_ id: UUID) {
        guard let located = splitTab(id) else { return }
        registry.selectTab(id, in: located.store)
        let target = located.store === globalStore ? nil : located.store
        if presentation.focusStore !== target { presentation.focusStore = target }
    }

    /// Show a tab beside the one in use, and go to it. In a split it takes the other side.
    func showTabAlongside(_ id: UUID) {
        let split = presentation.split
        let current = displayedStore.activeTabID
        guard id != current, splitTab(id) != nil else { return showTab(id) }
        if split.isActive {
            split.show(id, on: split.focused.other)
        } else {
            split.begin(primary: current, secondary: id)
        }
        focusSplitTab(id)
        syncSplit()
        // Browser may be on screen with the other pane focused.
        open()
    }

    /// A fresh tab for the split, using the same profile and folder rules as ⌘T.
    func newSplitTab(beside id: UUID) -> UUID {
        let source = splitTab(id)?.store ?? displayedStore
        let tab = registry.newTab(in: globalStore, inheritingFrom: source)
        tab.requestAddressFocus()
        return tab.id
    }
}
