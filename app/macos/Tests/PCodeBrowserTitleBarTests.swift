import AppKit
import Foundation
import Testing
@testable import Ghostty

/// The docked Browser's title-bar toolbar: the address field resting on the site and
/// expanding to the full URL on focus, ⌘L, and which controls fold into the ⋯ menu.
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
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<title>One</title>", base: "http://localhost:3000/one")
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
    private let widths: [Layout.Item: CGFloat] = [
        .navigationExtras: 50, .point: 22, .tabControls: 156, .split: 22, .fill: 22, .assistantLabel: 64,
    ]

    @Test
    func wideBarsShowEveryAvailableControlInline() {
        let all = Layout.inlineItems(width: 1400, widths: widths, addressFocused: false)
        #expect(all == Set(Layout.Item.allCases))
        // Unavailable controls (no credential provider: no fill) never take a slot.
        var noFill = widths
        noFill[.fill] = nil
        #expect(!Layout.inlineItems(width: 1400, widths: noFill, addressFocused: false).contains(.fill))
    }

    @Test
    func narrowBarsFoldTheLeastCommonControlsFirst() {
        let fixed = Layout.fixedWidth + Layout.restingAddressWidth
        // Only room for forward/reload.
        #expect(Layout.inlineItems(width: fixed + 60, widths: widths, addressFocused: false) == [.navigationExtras])
        // Nothing optional fits: everything is in the ⋯ menu, nothing wraps.
        #expect(Layout.inlineItems(width: fixed, widths: widths, addressFocused: false).isEmpty)
        #expect(Layout.inlineItems(width: 0, widths: widths, addressFocused: false).isEmpty)
        // A middling bar drops the label and fill before navigation or the tab controls.
        let middling = Layout.inlineItems(width: fixed + 300, widths: widths, addressFocused: false)
        #expect(middling.isSuperset(of: [.navigationExtras, .point, .tabControls]))
        #expect(!middling.contains(.assistantLabel))
    }

    @Test
    func focusingTheAddressFoldsControlsToGiveItRoom() {
        let width: CGFloat = 700
        let resting = Layout.inlineItems(width: width, widths: widths, addressFocused: false)
        let focused = Layout.inlineItems(width: width, widths: widths, addressFocused: true)
        #expect(focused.isSubset(of: resting))
        #expect(focused.count < resting.count)
    }
}
