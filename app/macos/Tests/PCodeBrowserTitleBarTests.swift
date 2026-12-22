import AppKit
import Foundation
import Testing
@testable import Pcode

/// Address display, ⌘L, and which controls fold into the browser toolbar's ⋯ menu.
struct PCodeBrowserTitleBarTests {
    // MARK: - Compact idle text

    @Test
    func compactShowsTheWholeHostWithItsPort() {
        // Several local dev servers must stay distinguishable.
        #expect(PCodeBrowserAddressDisplay.compact("http://localhost:3000/app?x=1") == "localhost:3000")
        #expect(PCodeBrowserAddressDisplay.compact("http://localhost:5173/") == "localhost:5173")
        #expect(PCodeBrowserAddressDisplay.compact("http://127.0.0.1:8080") == "127.0.0.1:8080")
        #expect(PCodeBrowserAddressDisplay.compact("http://[::1]:4000/x") == "[::1]:4000")
        // Subdomains (www included) are part of the site and never stripped.
        #expect(PCodeBrowserAddressDisplay.compact("https://docs.example.com/a/b") == "docs.example.com")
        #expect(PCodeBrowserAddressDisplay.compact("https://www.example.com/") == "www.example.com")
        #expect(PCodeBrowserAddressDisplay.compact("https://a.b.example.co.uk:8443/") == "a.b.example.co.uk:8443")
        // Default ports aren't written in the URL, so they aren't shown.
        #expect(PCodeBrowserAddressDisplay.compact("https://example.com/path") == "example.com")
        // Other schemes keep their full text; local files show their name.
        #expect(PCodeBrowserAddressDisplay.compact("file:///Users/me/report.html") == "report.html")
        #expect(PCodeBrowserAddressDisplay.compact("about:blank") == "about:blank")
        #expect(PCodeBrowserAddressDisplay.compact("not a url") == "not a url")
    }

    @Test
    func idleTextIsCompactOnlyForThePagesOwnURL() {
        let url = "https://github.com/org/repo/pull/1"
        #expect(PCodeBrowserAddressDisplay.idleText(addressBarText: url, currentURL: url, compact: true) == "github.com")
        #expect(PCodeBrowserAddressDisplay.idleText(addressBarText: url, currentURL: url, compact: false) == url)
        // Text the user typed and left stays visible as typed.
        #expect(PCodeBrowserAddressDisplay.idleText(addressBarText: "typed", currentURL: url, compact: true) == "typed")
        // A new tab shows its placeholder.
        #expect(PCodeBrowserAddressDisplay.idleText(addressBarText: "", currentURL: "", compact: true) == "")
    }

    // MARK: - Field

    @MainActor
    private func makeField(_ tab: PCodeBrowserTab) -> (NSWindow, PCodeBrowserAddressField.AddressTextField, PCodeBrowserAddressField.Coordinator) {
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 800, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let field = PCodeBrowserAddressField.AddressTextField(frame: NSRect(x: 40, y: 570, width: 300, height: 22))
        window.contentView?.addSubview(field)
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 550)
        window.contentView?.addSubview(tab.webView)
        let coordinator = PCodeBrowserAddressField.Coordinator()
        coordinator.compactAtRest = true
        coordinator.attach(field, tab: tab)
        return (window, field, coordinator)
    }

    @MainActor
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(50))
    }

    @Test @MainActor
    func focusExpandsTheSiteToTheFullSelectedURLAndLeavingCompactsIt() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<title>One</title>", base: "http://localhost:3000/one?q=1")
        try await settle()
        let (window, field, coordinator) = makeField(tab)
        defer { coordinator.detach(); window.close() }
        coordinator.show(tab)
        #expect(field.stringValue == "localhost:3000")

        let point = field.convert(NSPoint(x: 20, y: field.bounds.midY), to: nil)
        let click = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        field.mouseDown(with: click)
        let editor = try #require(field.currentEditor() as? NSTextView)
        // Copy or edit works on the real address, fully selected.
        #expect(editor.string == "http://localhost:3000/one?q=1")
        #expect(editor.selectedRange == NSRange(location: 0, length: (editor.string as NSString).length))
        #expect(coordinator.isEditing)

        // Navigation updates don't clobber the full text mid-edit.
        coordinator.show(tab)
        #expect(field.stringValue == "http://localhost:3000/one?q=1")

        // Esc reverts and leaves: back to the site.
        #expect(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(field.currentEditor() == nil)
        #expect(!coordinator.isEditing)
        #expect(field.stringValue == "localhost:3000")
        #expect(tab.addressBarText == "http://localhost:3000/one?q=1")

        // Typed text left behind stays visible rather than collapsing to the site.
        #expect(window.makeFirstResponder(field))
        let again = try #require(field.currentEditor() as? NSTextView)
        again.insertText("half typed", replacementRange: again.selectedRange())
        window.makeFirstResponder(nil)
        #expect(field.stringValue == "half typed")
    }

    @Test @MainActor
    func focusChangesReachSwiftUIOffTheUpdatePass() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<title>One</title>", base: "http://localhost/one")
        let (window, field, coordinator) = makeField(tab)
        defer { coordinator.detach(); window.close() }
        var reported: [Bool] = []
        coordinator.onFocusChange = { reported.append($0) }
        #expect(window.makeFirstResponder(field))
        #expect(reported.isEmpty)
        try await settle()
        #expect(reported == [true])
        window.makeFirstResponder(nil)
        try await settle()
        #expect(reported == [true, false])
    }

    @Test @MainActor
    func commandLMatchesOnlyPlainCommandL() throws {
        func key(_ chars: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 37))
        }
        #expect(PCodeBrowserAddressField.Coordinator.isCommandL(try key("l", .command)))
        #expect(PCodeBrowserAddressField.Coordinator.isCommandL(try key("l", [.command, .capsLock])))
        #expect(!PCodeBrowserAddressField.Coordinator.isCommandL(try key("l", [.command, .shift])))
        #expect(!PCodeBrowserAddressField.Coordinator.isCommandL(try key("l", [.command, .option])))
        #expect(!PCodeBrowserAddressField.Coordinator.isCommandL(try key("l", [])))
        #expect(!PCodeBrowserAddressField.Coordinator.isCommandL(try key("k", .command)))
    }

    @Test @MainActor
    func commandLFocusesTheFieldOnlyWhenEnabled() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        let tab = store.activeTab
        let address = "http://localhost:3000/one"
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<title>One</title>", base: address)
        // WebKit can finish before the URL observation reaches the tab model.
        for _ in 0..<100 where tab.addressBarText != address {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(tab.addressBarText == address)
        let (window, field, coordinator) = makeField(tab)
        defer { coordinator.detach(); window.close() }
        coordinator.show(tab)
        var enabled = false
        coordinator.commandLEnabled = { enabled }
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "l",
            charactersIgnoringModifiers: "l", isARepeat: false, keyCode: 37))

        // Disabled: the event passes on (to the model picker's ⌘L, say).
        #expect(coordinator.handleCommandL(event) === event)
        #expect(field.currentEditor() == nil)

        enabled = true
        #expect(coordinator.handleCommandL(event) == nil)
        let editor = try #require(field.currentEditor())
        #expect(editor.string == "http://localhost:3000/one")
        #expect(editor.selectedRange == NSRange(location: 0, length: (editor.string as NSString).length))
    }

    // MARK: - Overflow layout

    private typealias Layout = PCodeBrowserTitleBarLayout
    private var allWidths: [Layout.Item: CGFloat] {
        Layout.itemWidths(isConnectedOrBusy: true, showsProfile: true)
    }

    @Test
    func automaticPlacementKeepsTheAddressUntilOptionalControlsAreGone() {
        let minimum = Layout.fixedWidth + Layout.restingAddressWidth + Layout.controlReserve
        #expect(Layout.fitsAddress(width: minimum))
        #expect(!Layout.fitsAddress(width: minimum - 1))
        #expect(Layout.inlineItems(width: minimum - Layout.controlReserve, widths: allWidths, addressFocused: false).isEmpty)
    }

    @Test
    func splitPanesKeepOverflowWhenTheAssistantLeavesLittleRoom() {
        #expect(Layout.needsCompactBar(width: 120))
        #expect(!Layout.needsCompactBar(width: 320 - 16))
    }

    @Test
    func wideBarsShowEveryAvailableControlInline() {
        let all = Layout.inlineItems(width: 1400, widths: allWidths, addressFocused: false)
        #expect(all == Set(Layout.Item.allCases))
        // Resting pages without a connected session or non-default profile never reserve those slots.
        let resting = Layout.itemWidths(isConnectedOrBusy: false, showsProfile: false)
        let shown = Layout.inlineItems(width: 1400, widths: resting, addressFocused: false)
        #expect(!shown.contains(.connection))
        #expect(!shown.contains(.profile))
        #expect(shown == [.forward, .split, .viewport, .assistantLabel])
    }

    @Test
    func anActiveViewportBudgetsRoomForItsSizeLabel() {
        let resting = Layout.itemWidths(isConnectedOrBusy: false, showsProfile: false)
        let active = Layout.itemWidths(isConnectedOrBusy: false, showsProfile: false, viewportActive: true)
        #expect((active[.viewport] ?? 0) > (resting[.viewport] ?? 0))
    }

    @Test
    func defaultProfileStaysQuietWhileCustomProfilesShowInline() {
        #expect(!Layout.showsProfileInline(profileID: PCodeBrowserProfile.defaultID))
        #expect(Layout.showsProfileInline(profileID: UUID()))
    }

    @Test
    func browserNavigationAlignsWithViewportAcrossSidebarModes() {
        // Pinned or revealed sidebar: aligns with sidebar width.
        #expect(Layout.browserLeadingClearance(baseLeading: 110, sidebarVisible: true, sidebarWidth: 230) == 230)
        // Narrow sidebars never push navigation back into the traffic-light/sidebar-toggle zone.
        #expect(Layout.browserLeadingClearance(baseLeading: 110, sidebarVisible: true, sidebarWidth: 80) == 110)
        // Auto-hidden sidebar: PCodeGlobalBrowserView renders an inline sidebar (panelOuterInset + 224 + 1 = 233).
        #expect(Layout.browserLeadingClearance(baseLeading: 110, sidebarVisible: false, sidebarWidth: 230)
            == PCodeChromeStyle.panelOuterInset + PCodeGlobalBrowserView.inlineSidebarWidth + 1)
    }

    @Test
    func narrowBarsFoldTheLeastCommonControlsFirst() {
        let fixed = Layout.fixedWidth + Layout.restingAddressWidth
        // Only room for Forward.
        #expect(Layout.inlineItems(width: fixed + 40, widths: allWidths, addressFocused: false) == [.forward])
        // Nothing optional fits: everything is in the ⋯ menu, nothing wraps.
        #expect(Layout.inlineItems(width: fixed, widths: allWidths, addressFocused: false).isEmpty)
        #expect(Layout.inlineItems(width: 0, widths: allWidths, addressFocused: false).isEmpty)
        // A middling bar keeps navigation and active state pills while folding split & assistant text label.
        let middling = Layout.inlineItems(width: fixed + 290, widths: allWidths, addressFocused: false)
        #expect(middling == [.forward, .connection, .profile])
        #expect(!middling.contains(.split))
        #expect(!middling.contains(.assistantLabel))
    }

    @Test
    func activeDownloadsReserveSpaceAndFoldOptionalItemsEarlier() {
        let fixed = Layout.fixedWidth + Layout.restingAddressWidth
        let width = fixed + 34 // Just enough for Forward without downloads.
        #expect(Layout.inlineItems(width: width, widths: allWidths, addressFocused: false, hasDownloads: false) == [.forward])
        #expect(Layout.inlineItems(width: width, widths: allWidths, addressFocused: false, hasDownloads: true).isEmpty)
    }

    @Test
    func focusingTheAddressFoldsControlsToGiveItRoom() {
        let width: CGFloat = 700
        let resting = Layout.inlineItems(width: width, widths: allWidths, addressFocused: false)
        let focused = Layout.inlineItems(width: width, widths: allWidths, addressFocused: true)
        #expect(focused.isSubset(of: resting))
        #expect(focused.count < resting.count)
    }

    @Test
    func windowTitleBarReservesLayoutMenuAndBellOnRight() {
        typealias Metrics = PCodeWindowTitleBarMetrics
        let toggle = Metrics.toggleWidth
        let divider = Metrics.dividerWidth
        let rightPad = Metrics.trailingInset - 4

        let persistent = rightPad + 2 * toggle // Layout and notifications
        #expect(Metrics.trailingClearance(sessionVisible: true, showingBrowserToolbar: false, hasSplit: true)
            == persistent + 3 * toggle + 4)
        #expect(Metrics.trailingClearance(sessionVisible: false, showingBrowserToolbar: true, hasSplit: true)
            == persistent + toggle + divider)
        #expect(Metrics.trailingClearance(sessionVisible: true, showingBrowserToolbar: false) == persistent + 2 * toggle + 4)
        #expect(Metrics.trailingClearance(sessionVisible: false, showingBrowserToolbar: true) == persistent + divider)
        #expect(Metrics.trailingClearance(sessionVisible: false, showingBrowserToolbar: false) == persistent + 4)
        #expect(Metrics.trailingClearance(sessionVisible: false, showingBrowserToolbar: false, hasQuickKeys: true)
            == persistent + toggle + 4)
    }
}
