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
}
