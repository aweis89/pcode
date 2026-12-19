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

    @Test func spacePresentationsRetainIndependentSplitsButNeverPersistLiveIDs() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let cache = PCodeSpacePresentations(defaults: defaults)
        let first = UUID(), second = UUID()
        let original = active()
        original.focus(.leading)
        original.fraction = 0.61
        var state = PCodeSpacePresentation()
        state.browserSplit = original.snapshot
        cache[first] = state
        original.end()
        original.begin(primary: b, secondary: c)
        original.fraction = 0.39
        state.browserSplit = original.snapshot
        cache[second] = state

        let reopened = PCodeBrowserSplit()
        let saved = try #require(cache[first]?.browserSplit)
        #expect(reopened.restore(saved, isAvailable: { _ in true }) == a)
        #expect(reopened.owner != original.owner)
        #expect(reopened.leadingID == a && reopened.trailingID == b)
        #expect(reopened.focused == .leading && reopened.fraction == 0.61)
        #expect(cache[second]?.browserSplit == original.snapshot)
        #expect(PCodeSpacePresentations(defaults: defaults)[first]?.browserSplit == nil)
    }

    @Test func unavailableSideInvalidatesBothRestorationAndLiveSplit() throws {
        let registry = PCodeBrowserRegistry(file: nil, settings: PCodeBrowserProfileTrustTests.makeSettings())
        defer { registry.stop() }
        let store = registry.globalStore(for: registry.activeSpaceID)
        registry.sync(global: store, sessions: [])
        let left = store.newTab(), right = store.newTab()
        let split = PCodeBrowserSplit()
        split.begin(primary: left.id, secondary: right.id)
        let saved = try #require(split.snapshot)
        let destination = registry.addSpace(name: "Destination")
        registry.move([right.id], toSpace: destination.id)
        let available: (UUID) -> Bool = { id in store.tabs.contains { $0.id == id && !$0.isClosed } }
        #expect(split.reconcile(isLive: available) == left.id)
        #expect(!split.isActive)
        #expect(split.restore(saved, isAvailable: available) == nil)
        #expect(!split.isActive)
        // An overlapping presentation already owns the other side.
        #expect(split.restore(saved, isAvailable: { $0 != left.id }) == nil)
        #expect(!split.isActive)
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

    @Test func splittingSessionWithUnloadedGlobalTabDoesNotHydrateUnrelatedGlobalActiveTab() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        let session = PCodeInspectorBrowserStore(projectPath: "/tmp/proj", settings: settings)
        defer { global.teardown(); session.teardown() }

        let tabA = global.newTab()
        let tabB = global.newTab()
        tabA.openDeferred(try #require(URL(string: "https://example.org/tab-a")))
        tabB.openDeferred(try #require(URL(string: "https://example.org/tab-b")))
        global.selectTab(tabA.id)
        let sessionTab = session.newTab()
        sessionTab.currentURLString = "https://example.org/session"

        var browserFocusStore: PCodeInspectorBrowserStore? = session
        var splitState = PCodeGlobalBrowserSplitState()
        let stores = [global, session]
        let resolveStoreID: (UUID) -> UUID? = { id in
            stores.first { store in store.tabs.contains { $0.id == id && !$0.isClosed } }?.storeID
        }
        let isGlobalVisible: () -> Bool = {
            browserFocusStore == nil || browserFocusStore === global || splitState.storeIDs.contains(global.storeID)
        }

        var contentBlockerPrepared = 0
        let registry = PCodeBrowserRegistry(
            file: nil,
            isGlobalBrowserVisible: isGlobalVisible,
            globalBrowserSplitTabIDs: { splitState.tabIDs }
        )
        registry.prepareContentBlocker = { contentBlockerPrepared += 1 }
        registry.sync(global: global, sessions: [(UUID(), { "Session" }, session)])
        defer { registry.stop() }

        #expect(!isGlobalVisible())
        #expect(global.activeTabID == tabA.id)
        #expect(!tabA.hasWebView && tabA.isUnloaded)
        #expect(!tabB.hasWebView && tabB.isUnloaded)
        #expect(contentBlockerPrepared == 0)

        // 1. Guard in `globalBrowserVisibilityDidChange()`: even if split state updates before
        //    `global.activeTabID` switches away from Tab A, Tab A is not in the split and must
        //    stay unloaded.
        let owner = UUID()
        splitState.update(tabIDs: [sessionTab.id, tabB.id], owner: owner, resolveStoreID: resolveStoreID)
        #expect(isGlobalVisible())
        registry.globalBrowserVisibilityDidChange()
        #expect(contentBlockerPrepared == 1)
        #expect(!tabA.hasWebView && tabA.isUnloaded)
        #expect(!tabB.hasWebView && tabB.isUnloaded)

        // Switching focus to Tab B selects B and hydrates only B; Tab A remains unloaded.
        registry.selectTab(tabB.id, in: global)
        browserFocusStore = nil
        registry.globalBrowserVisibilityDidChange()
        #expect(tabB.hasWebView && !tabB.isUnloaded)
        #expect(!tabA.hasWebView && tabA.isUnloaded)

        // 2. Replacing a session-only split with a global tab (`show` / `beginSplit` order:
        //    select target tab -> focus store -> sync split state) hydrates only the shown tab.
        let tabC = global.newTab()
        tabC.openDeferred(try #require(URL(string: "https://example.org/tab-c")))
        global.selectTab(tabA.id)
        let sessionTab2 = session.newTab()
        sessionTab2.currentURLString = "https://example.org/session-2"
        browserFocusStore = session
        splitState.update(tabIDs: [sessionTab.id, sessionTab2.id], owner: owner, resolveStoreID: resolveStoreID)
        registry.globalBrowserVisibilityDidChange()
        #expect(!isGlobalVisible())
        #expect(!tabA.hasWebView && tabA.isUnloaded)
        #expect(!tabC.hasWebView && tabC.isUnloaded)

        // Mirrors `focusBrowserSplitTab(tabC)` followed by `syncSplitToWorkspace()`.
        registry.selectTab(tabC.id, in: global)
        browserFocusStore = nil
        registry.globalBrowserVisibilityDidChange()
        splitState.update(tabIDs: [sessionTab.id, tabC.id], owner: owner, resolveStoreID: resolveStoreID)
        registry.globalBrowserVisibilityDidChange()
        #expect(tabC.hasWebView && !tabC.isUnloaded)
        #expect(!tabA.hasWebView && tabA.isUnloaded)

        // 3. Clearing the split while global is focused and `tabA` is active hydrates `tabA` once
        //    it actually becomes the unsplit displayed tab.
        global.selectTab(tabA.id)
        splitState.clear(owner: owner)
        registry.globalBrowserVisibilityDidChange()
        #expect(tabA.hasWebView && !tabA.isUnloaded)
    }
}
