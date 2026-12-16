import Foundation
import Testing
import WebKit
@testable import Ghostty

@MainActor
struct PCodeBrowserExtensionToolbarTests {
    @Test func pinsPersistInOrderAndUnpinOnlyInTheCurrentProfile() {
        let defaults = PCodeBrowserExtensionTests.makeDefaults()
        let first = PCodeBrowserProfile.defaultID
        let second = UUID()
        let pins = PCodeBrowserExtensionPins(defaults: defaults)
        pins.setPinned(true, id: "reader", profile: first)
        pins.setPinned(true, id: "contrast", profile: first)
        pins.setPinned(true, id: "reader", profile: first)
        #expect(pins.identifiers(for: second).isEmpty)
        pins.setPinned(true, id: "reader", profile: second)

        let restored = PCodeBrowserExtensionPins(defaults: defaults)
        #expect(restored.identifiers(for: first) == ["reader", "contrast"])
        restored.setPinned(false, id: "reader", profile: first)
        let reopened = PCodeBrowserExtensionPins(defaults: defaults)
        #expect(reopened.identifiers(for: first) == ["contrast"])
        #expect(reopened.identifiers(for: second) == ["reader"])
    }

    @Test func bitwardenPinsCollapseAtFirstPositionInOneProfile() {
        let defaults = PCodeBrowserExtensionTests.makeDefaults()
        let pins = PCodeBrowserExtensionPins(defaults: defaults)
        let first = UUID(), second = UUID()
        let protectedID = PCodeBrowserExtensionPins.bitwardenID
        for id in ["reader", "vault", "contrast", protectedID] {
            pins.setPinned(true, id: id, profile: first)
        }
        pins.setPinned(true, id: "vault", profile: second)
        pins.consolidateBitwardenPins(["vault"], profile: first)
        let restored = PCodeBrowserExtensionPins(defaults: defaults)
        #expect(restored.identifiers(for: first) == ["reader", protectedID, "contrast"])
        #expect(restored.identifiers(for: second) == ["vault"])
        restored.setPinned(false, id: protectedID, profile: first)
        restored.consolidateBitwardenPins(["vault"], profile: first)
        #expect(restored.identifiers(for: first) == ["reader", "contrast"])
    }

    @Test func regularActionsNeverAppearInProtectedOrReviewSurfaces() {
        guard #available(macOS 15.4, *) else { return }
        let defaults = PCodeBrowserExtensionTests.makeDefaults()
        let regular = PCodeBrowserSettingsStore(defaults: defaults)
        #expect(!PCodeBrowserExtensionToolbar.available(in: regular))
        defaults.set(true, forKey: PCodeBrowserExtensions.enabledKey)
        #expect(PCodeBrowserExtensionToolbar.available(in: regular))
        let isolated = PCodeBrowserSettingsStore(defaults: defaults, isolatedBitwarden: true)
        let review = PCodeBrowserSettingsStore(defaults: defaults, isolatedBitwarden: true, reviewStore: .nonPersistent())
        #expect(!PCodeBrowserExtensionToolbar.available(in: isolated))
        #expect(!PCodeBrowserExtensionToolbar.available(in: review))
    }

    @Test func extensionButtonsFoldBeforeTheAddressFieldShrinks() {
        typealias Layout = PCodeBrowserTitleBarLayout
        let slot = PCodeChromeStyle.titleBarIconWidth + Layout.spacing
        let width = Layout.fixedWidth + Layout.restingAddressWidth + 3 * slot
        func slots(focused: Bool, downloads: Bool) -> Int {
            Layout.layout(width: width, widths: [.forward: PCodeChromeStyle.titleBarIconWidth],
                          addressFocused: focused, hasDownloads: downloads, addressInSidebar: false).extensionSlots
        }
        #expect(slots(focused: false, downloads: false) == 2)
        #expect(slots(focused: false, downloads: true) == 1)
        #expect(slots(focused: true, downloads: false) == 0)
    }
}
