import Foundation
import Testing
import WebKit
@testable import Pcode

@MainActor
struct BrowserExtensionToolbarTests {
    @Test func pinsPersistInOrderAndUnpinOnlyInTheCurrentProfile() {
        let defaults = BrowserExtensionTests.makeDefaults()
        let first = BrowserProfile.defaultID
        let second = UUID()
        let pins = BrowserExtensionPins(defaults: defaults)
        pins.setPinned(true, id: "reader", profile: first)
        pins.setPinned(true, id: "contrast", profile: first)
        pins.setPinned(true, id: "reader", profile: first)
        #expect(pins.identifiers(for: second).isEmpty)
        pins.setPinned(true, id: "reader", profile: second)

        let restored = BrowserExtensionPins(defaults: defaults)
        #expect(restored.identifiers(for: first) == ["reader", "contrast"])
        restored.setPinned(false, id: "reader", profile: first)
        let reopened = BrowserExtensionPins(defaults: defaults)
        #expect(reopened.identifiers(for: first) == ["contrast"])
        #expect(reopened.identifiers(for: second) == ["reader"])
    }

    @Test func bitwardenPinsCollapseAtFirstPositionInOneProfile() {
        let defaults = BrowserExtensionTests.makeDefaults()
        let pins = BrowserExtensionPins(defaults: defaults)
        let first = UUID(), second = UUID()
        let protectedID = BrowserExtensionPins.bitwardenID
        for id in ["reader", "vault", "contrast", protectedID] {
            pins.setPinned(true, id: id, profile: first)
        }
        pins.setPinned(true, id: "vault", profile: second)
        pins.consolidateBitwardenPins(["vault"], profile: first)
        let restored = BrowserExtensionPins(defaults: defaults)
        #expect(restored.identifiers(for: first) == ["reader", protectedID, "contrast"])
        #expect(restored.identifiers(for: second) == ["vault"])
        restored.setPinned(false, id: protectedID, profile: first)
        restored.consolidateBitwardenPins(["vault"], profile: first)
        #expect(restored.identifiers(for: first) == ["reader", "contrast"])
    }

    @Test func regularActionsNeverAppearInProtectedOrReviewSurfaces() {
        guard #available(macOS 15.4, *) else { return }
        let defaults = BrowserExtensionTests.makeDefaults()
        let regular = BrowserSettingsStore(defaults: defaults)
        #expect(!BrowserExtensionToolbar.available(in: regular))
        defaults.set(true, forKey: BrowserExtensions.enabledKey)
        #expect(BrowserExtensionToolbar.available(in: regular))
        let isolated = BrowserSettingsStore(defaults: defaults, isolatedBitwarden: true)
        let review = BrowserSettingsStore(defaults: defaults, isolatedBitwarden: true, reviewStore: .nonPersistent())
        #expect(!BrowserExtensionToolbar.available(in: isolated))
        #expect(!BrowserExtensionToolbar.available(in: review))
    }

    @Test func extensionButtonsFoldBeforeTheAddressFieldShrinks() {
        typealias Layout = BrowserTitleBarLayout
        let slot = ChromeStyle.titleBarIconWidth + Layout.spacing
        let width = Layout.fixedWidth + Layout.restingAddressWidth + 3 * slot
        func slots(focused: Bool, downloads: Bool) -> Int {
            Layout.layout(width: width, widths: [.forward: ChromeStyle.titleBarIconWidth],
                          addressFocused: focused, hasDownloads: downloads, addressInSidebar: false).extensionSlots
        }
        #expect(slots(focused: false, downloads: false) == 2)
        #expect(slots(focused: false, downloads: true) == 1)
        #expect(slots(focused: true, downloads: false) == 0)
    }
}
