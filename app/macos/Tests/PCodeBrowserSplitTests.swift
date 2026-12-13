import Foundation
import Testing
@testable import Ghostty

@MainActor
struct PCodeBrowserSplitTests {
    private let a = UUID(), b = UUID(), c = UUID()

    private func active() -> PCodeBrowserSplit {
        let split = PCodeBrowserSplit()
        split.begin(primary: a, secondary: b)
        return split
    }

    @Test func beginFocusesTheNewTabAndRejectsTheSameTabTwice() {
        let split = PCodeBrowserSplit()
        split.begin(primary: a, secondary: a)
        #expect(!split.isActive)
        split.begin(primary: a, secondary: b)
        #expect(split.isActive)
        #expect(split.leadingID == a && split.trailingID == b)
        #expect(split.focused == .trailing && split.focusedID == b)
    }

    @Test func swapKeepsFocusOnTheSameTab() {
        let split = active()
        split.swap()
        #expect(split.leadingID == b && split.trailingID == a)
        #expect(split.focusedID == b)
        #expect(split.focused == .leading)
    }

    @Test func choosingTheOtherSidesTabSwapsInsteadOfDuplicating() {
        let split = active()
        split.show(a, on: .trailing)
        #expect(split.leadingID == b && split.trailingID == a)
        #expect(split.focused == .trailing)
        split.show(c, on: .leading)
        #expect(split.leadingID == c && split.trailingID == a)
        #expect(split.focused == .leading)
    }

    @Test func outsideActivationFocusesShownTabsAndReplacesTheFocusedSide() {
        let split = active()
        split.activated(a)
        #expect(split.focused == .leading)
        #expect(split.trailingID == b)
        split.activated(c)
        #expect(split.leadingID == c && split.trailingID == b)
        #expect(split.focusedID == c)
    }

    @Test func endKeepsTheFocusedTab() {
        let split = active()
        split.focus(.leading)
        #expect(split.end() == a)
        #expect(!split.isActive)
        #expect(split.leadingID == nil && split.trailingID == nil)
        // Inactive splits ignore everything until begun again.
        split.activated(c)
        split.show(c, on: .leading)
        split.swap()
        #expect(!split.isActive)
        #expect(split.end() == nil)
    }

    @Test func losingEitherSideEndsTheSplitWithTheSurvivor() {
        var split = active()
        #expect(split.reconcile { _ in true } == nil)
        #expect(split.isActive)

        #expect(split.reconcile { $0 != self.b } == a)
        #expect(!split.isActive)

        split = active()
        split.focus(.leading)
        #expect(split.reconcile { $0 != self.a } == b)
        #expect(!split.isActive)

        split = active()
        #expect(split.reconcile { _ in false } == nil)
        #expect(!split.isActive)
    }

    @Test func closingARealTabEndsTheSplit() {
        let store = PCodeInspectorBrowserStore(settings: PCodeBrowserProfileTrustTests.makeSettings())
        defer { store.teardown() }
        let first = store.activeTab
        let second = store.newTab()
        let split = PCodeBrowserSplit()
        split.begin(primary: first.id, secondary: second.id)
        let isLive: (UUID) -> Bool = { id in store.tabs.contains { $0.id == id && !$0.isClosed } }
        #expect(split.reconcile(isLive: isLive) == nil)
        store.closeTab(second.id)
        #expect(split.reconcile(isLive: isLive) == first.id)
        #expect(!split.isActive)
    }

    @Test func explicitTabMustBelongToTheStore() {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let store = PCodeInspectorBrowserStore(settings: settings)
        let other = PCodeInspectorBrowserStore(settings: settings)
        defer { store.teardown(); other.teardown() }
        let background = store.activeTab
        _ = store.newTab()
        #expect(PCodeInspectorBrowserView(store: store, tab: background).tab === background)
        #expect(PCodeInspectorBrowserView(store: store, tab: other.activeTab).tab == nil)
    }

    @Test func dividerKeepsBothPanesUsable() {
        let min = PCodeBrowserSplit.minimumPaneWidth
        #expect(PCodeBrowserSplit.clampedFraction(0.5, width: 1000) == 0.5)
        #expect(PCodeBrowserSplit.clampedFraction(0.05, width: 1000) == min / 1000)
        #expect(PCodeBrowserSplit.clampedFraction(0.99, width: 1000) == 1 - min / 1000)
        #expect(PCodeBrowserSplit.clampedFraction(0.1, width: min * 2 - 1) == PCodeBrowserSplit.defaultFraction)
        #expect(PCodeBrowserSplit.clampedFraction(.nan, width: 1000) == PCodeBrowserSplit.defaultFraction)
    }

    @Test func poppedOutSplitDetectsUnfocusedSessionStoreAndTab() {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        let session = PCodeInspectorBrowserStore(projectPath: "/tmp/proj", settings: settings)
        let other = PCodeInspectorBrowserStore(projectPath: "/tmp/other", settings: settings)
        defer { global.teardown(); session.teardown(); other.teardown() }

        let globalTab = global.activeTab
        let sessionTab = session.activeTab
        let stores = [global, session, other]
        let resolveStoreID: (UUID) -> UUID? = { id in
            stores.first { store in store.tabs.contains { $0.id == id && !$0.isClosed } }?.storeID
        }

        let ownerA = UUID(), ownerB = UUID()
        var state = PCodeGlobalBrowserSplitState()
        state.update(tabIDs: [globalTab.id, sessionTab.id], owner: ownerA, resolveStoreID: resolveStoreID)
        #expect(state.tabIDs == [globalTab.id, sessionTab.id])
        #expect(state.storeIDs == [global.storeID, session.storeID])

        // Focused side is `global`; `session` is on the unfocused side and must still be treated as mounted.
        #expect(state.isPoppedOutDisplaying(store: global, isPoppedOut: true, displayedStore: global))
        #expect(state.isPoppedOutDisplaying(store: session, isPoppedOut: true, displayedStore: global))
        #expect(state.isPoppedOutDisplaying(tabID: sessionTab.id, isPoppedOut: true, displayedStore: global))
        #expect(!state.isPoppedOutDisplaying(store: other, isPoppedOut: true, displayedStore: global))
        #expect(!state.isPoppedOutDisplaying(store: session, isPoppedOut: false, displayedStore: global))

        // Transferring the unfocused split tab immediately protects the destination store and releases the source.
        #expect(session.transferTab(sessionTab.id, to: other) === sessionTab)
        #expect(!state.isPoppedOutDisplaying(store: session, isPoppedOut: true, displayedStore: global))
        #expect(state.isPoppedOutDisplaying(store: other, isPoppedOut: true, displayedStore: global))

        // A stale owner's clear must not wipe a newer window's split state.
        state.update(tabIDs: [globalTab.id, sessionTab.id], owner: ownerB, resolveStoreID: resolveStoreID)
        state.clear(owner: ownerA)
        #expect(state.tabIDs == [globalTab.id, sessionTab.id])
        state.clear(owner: ownerB)
        #expect(state.tabIDs.isEmpty && state.storeIDs.isEmpty)
        #expect(!state.isPoppedOutDisplaying(store: other, isPoppedOut: true, displayedStore: global))
    }

    @Test func assistantWidthKeepsBrowserAndAssistantUsableAcrossWindowWidths() {
        // Wide window respects default and user bounds.
        #expect(PCodeBrowserAssistantLayout.clampedWidth(340, totalWidth: 1000) == 340)
        #expect(PCodeBrowserAssistantLayout.clampedWidth(80, totalWidth: 1000) == PCodeBrowserAssistantLayout.minimumWidth)
        #expect(PCodeBrowserAssistantLayout.clampedWidth(900, totalWidth: 1000) == PCodeBrowserAssistantLayout.maximumWidth)
        #expect(PCodeBrowserAssistantLayout.clampedWidth(.nan, totalWidth: 1000) == PCodeBrowserAssistantLayout.defaultWidth)

        // Detached window minSize (680pt) minus 224pt sidebar + 1pt divider = 455pt content width.
        let narrowTotal: CGFloat = 455
        let narrowAssistant = PCodeBrowserAssistantLayout.clampedWidth(340, totalWidth: narrowTotal)
        let narrowBrowser = narrowTotal - PCodeBrowserAssistantLayout.dividerWidth - narrowAssistant
        #expect(narrowAssistant >= PCodeBrowserAssistantLayout.minimumWidth)
        #expect(narrowBrowser >= PCodeBrowserAssistantLayout.minimumBrowserWidth)

        // Ultra-narrow window splits proportionally so neither pane collapses.
        let tinyTotal: CGFloat = 360
        let tinyAssistant = PCodeBrowserAssistantLayout.clampedWidth(340, totalWidth: tinyTotal)
        let tinyBrowser = tinyTotal - PCodeBrowserAssistantLayout.dividerWidth - tinyAssistant
        #expect(tinyAssistant > 0)
        #expect(tinyBrowser > 0)
        #expect(tinyAssistant + tinyBrowser + PCodeBrowserAssistantLayout.dividerWidth == tinyTotal)

        #expect(PCodeBrowserAssistantLayout.clampedWidth(340, totalWidth: 0) == 0)
    }
}
