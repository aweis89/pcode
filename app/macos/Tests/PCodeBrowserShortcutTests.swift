import AppKit
import Foundation
import Testing
import WebKit
@testable import Ghostty

@MainActor
struct PCodeBrowserShortcutTests {
    private func settle() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func match(_ chars: String, _ flags: NSEvent.ModifierFlags) -> PCodeBrowserShortcut? {
        PCodeBrowserShortcut.match(charactersIgnoringModifiers: chars, modifierFlags: flags)
    }

    // MARK: Shortcuts

    @Test func matchesTheBrowserShortcuts() {
        #expect(match("t", [.command, .shift]) == .reopenClosedTab)
        #expect(match("T", [.command, .shift]) == .reopenClosedTab)
        #expect(match("c", [.command, .shift]) == .copyURL)
        #expect(match("f", .command) == .find)
        #expect(match("1", .command) == .selectTab(1))
        #expect(match("9", .command) == .selectTab(9))
        #expect(match("=", .command) == .zoom(.increase))
        #expect(match("+", [.command, .shift]) == .zoom(.increase))
        #expect(match("-", .command) == .zoom(.decrease))
        #expect(match("0", .command) == .zoom(.reset))
    }

    @Test func leavesOtherChordsAlone() {
        #expect(match("t", .command) == nil)            // New Tab
        #expect(match("c", .command) == nil)            // Copy
        #expect(match("1", [.command, .option]) == nil) // inspector tabs
        #expect(match("f", [.command, .shift]) == nil)  // expand inspector
        #expect(match("f", [.command, .control]) == nil)
        #expect(match("t", [.command, .shift, .option]) == nil)
        #expect(match("f", []) == nil)
    }

    @Test func digitsPickSidebarRowsAndNineIsTheLast() {
        let rows = (0..<12).map { _ in UUID() }
        #expect(PCodeBrowserShortcut.tab(forDigit: 1, in: rows) == rows[0])
        #expect(PCodeBrowserShortcut.tab(forDigit: 8, in: rows) == rows[7])
        #expect(PCodeBrowserShortcut.tab(forDigit: 9, in: rows) == rows[11])
        let short = Array(rows.prefix(3))
        #expect(PCodeBrowserShortcut.tab(forDigit: 4, in: short) == nil)
        #expect(PCodeBrowserShortcut.tab(forDigit: 9, in: short) == short[2])
        #expect(PCodeBrowserShortcut.tab(forDigit: 1, in: []) == nil)
    }

    // MARK: Who keeps the keyboard

    @Test func textInputsOutsideThePageKeepTheirKeys() {
        #expect(PCodeBrowserKeyFocus.allows(nil))
        #expect(PCodeBrowserKeyFocus.allows(NSView()))
        // The composer and other text views.
        #expect(!PCodeBrowserKeyFocus.allows(NSTextView()))
        let editor = NSTextView()
        editor.isFieldEditor = true
        #expect(!PCodeBrowserKeyFocus.allows(editor))

        let web = WKWebView(frame: .zero)
        let inner = NSView()
        web.addSubview(inner)
        #expect(PCodeBrowserKeyFocus.allows(web))
        #expect(PCodeBrowserKeyFocus.allows(inner))
    }

    @Test func browserChromeFieldEditorsAllowButOtherFieldsDont() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let find = PCodeBrowserFindField(frame: NSRect(x: 0, y: 0, width: 150, height: 22))
        let other = NSTextField(frame: NSRect(x: 200, y: 0, width: 150, height: 22))
        window.contentView?.addSubview(find)
        window.contentView?.addSubview(other)

        #expect(window.makeFirstResponder(find))
        #expect((window.firstResponder as? NSTextView)?.isFieldEditor == true)
        #expect(PCodeBrowserKeyFocus.allows(window.firstResponder))
        #expect(window.makeFirstResponder(other))
        #expect(!PCodeBrowserKeyFocus.allows(window.firstResponder))
    }

    // MARK: Page zoom

    @Test func zoomSiteKeysAreHostAndPort() {
        #expect(PCodeBrowserZoomStore.siteKey(for: URL(string: "https://Example.com/a?b")) == "example.com")
        #expect(PCodeBrowserZoomStore.siteKey(for: URL(string: "http://localhost:3000/x")) == "localhost:3000")
        #expect(PCodeBrowserZoomStore.siteKey(for: URL(string: "about:blank")) == nil)
        #expect(PCodeBrowserZoomStore.siteKey(for: nil) == nil)
    }

    @Test func zoomStepsClampAndReset() {
        #expect(PCodeBrowserZoomStore.next(1, .increase) == 1.15)
        #expect(PCodeBrowserZoomStore.next(1, .decrease) == 0.85)
        #expect(PCodeBrowserZoomStore.next(3, .increase) == 3)
        #expect(PCodeBrowserZoomStore.next(0.5, .decrease) == 0.5)
        #expect(PCodeBrowserZoomStore.next(1.2, .increase) == 1.25)
        #expect(PCodeBrowserZoomStore.next(2, .reset) == 1)
    }

    @Test func zoomIsRememberedPerSitePerProfile() throws {
        let suite = "PCodeBrowserShortcutTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PCodeBrowserZoomStore(defaults: defaults)
        let work = UUID(), personal = UUID()
        store.setZoom(1.25, site: "example.com", profile: work)
        #expect(store.zoom(site: "example.com", profile: work) == 1.25)
        #expect(store.zoom(site: "example.com", profile: personal) == 1)
        #expect(store.zoom(site: "localhost:3000", profile: work) == 1)
        // Back to 100% forgets the site rather than storing a default.
        store.setZoom(1, site: "example.com", profile: work)
        #expect(defaults.dictionary(forKey: PCodeBrowserZoomStore.defaultsKey)?.isEmpty ?? true)
        // Persisted, not just in memory.
        store.setZoom(0.75, site: "example.com", profile: personal)
        #expect(PCodeBrowserZoomStore(defaults: defaults).zoom(site: "example.com", profile: personal) == 0.75)
    }

    // MARK: Reopen closed tabs

    @Test func closedTabsAreRememberedWithProjectFolderAndScrubbedURL() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = PCodeInspectorBrowserStore(supportsAgent: false, settings: settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [])
        let keep = global.newTab()
        keep.currentURLString = "https://keep.example/"
        let tab = global.newTab()
        tab.currentURLString = "https://example.com/docs?page=2#section"
        await settle()
        registry.assign(tab.id, projectPath: "/tmp/demo")
        registry.move(tab.id, toFolder: "Reading")

        global.closeTab(tab.id)
        await settle()
        let closed = try #require(registry.closedTabs.last)
        #expect(closed.projectPath == "/tmp/demo")
        #expect(closed.folder == "Reading")
        #expect(closed.profileID == tab.historyProfileID)
        #expect(!closed.url.contains("#"))
        #expect(closed.url.hasPrefix("https://example.com/docs"))
        #expect(registry.popClosedTab() == closed)
        #expect(registry.popClosedTab() == nil)
    }

    @Test func tabsMovingBetweenStoresAreNotClosed() async {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = PCodeInspectorBrowserStore(supportsAgent: false, settings: settings)
        let session = PCodeInspectorBrowserStore(projectPath: "/tmp/demo", settings: settings)
        defer { global.teardown(); session.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [(UUID(), { "S" }, session)])
        let tab = global.newTab()
        tab.currentURLString = "https://example.com/"
        await settle()
        // Leaving the registry's view without closing (a transfer in flight) records nothing.
        registry.sync(global: session, sessions: [])
        await settle()
        #expect(registry.closedTabs.isEmpty)
    }

    @Test func blankTabsAreNotWorthReopening() async {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = PCodeInspectorBrowserStore(supportsAgent: false, settings: settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [])
        let blank = global.newTab()
        blank.markUsed()
        _ = global.newTab()
        await settle()
        global.closeTab(blank.id)
        await settle()
        #expect(registry.closedTabs.isEmpty)
    }

    // MARK: Sidebar rows

    @Test func sidebarRowsFollowTheDrawnSidebarAndDropClosedTabs() async {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = PCodeInspectorBrowserStore(supportsAgent: false, settings: settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [])
        let a = global.newTab(), b = global.newTab(), c = global.newTab()
        for tab in [a, b, c] { tab.markUsed() }
        await settle()
        // Undrawn: pinned first, then the Tabs view's newest-first opening order.
        registry.setPinned([a.id], true)
        let fallback = registry.sidebarRows
        #expect(fallback.first == a.id)
        #expect(fallback.firstIndex(of: c.id)! < fallback.firstIndex(of: b.id)!)

        registry.sidebarRows = [b.id, UUID(), c.id]
        #expect(registry.sidebarRows == [b.id, c.id])
    }

    // MARK: Edge drop

    @Test func edgeZonesAreTheOuterThirds() {
        #expect(PCodeBrowserEdgeDrop.side(x: 10, width: 1000) == .leading)
        #expect(PCodeBrowserEdgeDrop.side(x: 299, width: 1000) == .leading)
        #expect(PCodeBrowserEdgeDrop.side(x: 500, width: 1000) == nil)
        #expect(PCodeBrowserEdgeDrop.side(x: 990, width: 1000) == .trailing)
        #expect(PCodeBrowserEdgeDrop.side(x: 10, width: 0) == nil)
    }

    @Test func edgeDropsGoToTheBrowserShowingThePage() {
        let owner = UUID(), page = UUID(), dropped = UUID()
        var performed: [(UUID, PCodeBrowserSplit.Side)] = []
        PCodeBrowserEdgeDrop.register(owner: owner, PCodeBrowserEdgeDrop.Handler(
            preview: { id, side in id == page ? .half(side) : nil },
            perform: { id, _, side in performed.append((id, side)); return true }))
        defer { PCodeBrowserEdgeDrop.unregister(owner: owner) }

        #expect(PCodeBrowserEdgeDrop.preview(page: page, side: .leading) == .half(.leading))
        #expect(PCodeBrowserEdgeDrop.preview(page: UUID(), side: .leading) == nil)
        #expect(!PCodeBrowserEdgeDrop.drop(dropped, page: UUID(), side: .trailing))
        #expect(PCodeBrowserEdgeDrop.drop(dropped, page: page, side: .trailing))
        #expect(performed.count == 1 && performed[0].0 == dropped && performed[0].1 == .trailing)

        PCodeBrowserEdgeDrop.unregister(owner: owner)
        #expect(PCodeBrowserEdgeDrop.preview(page: page, side: .leading) == nil)
    }

    // MARK: Downloads popover

    @Test func downloadListTracksATransferThroughToDone() {
        let list = PCodeBrowserDownloadList()
        var cancelled = false
        list.started(id: "a", progress: Progress(totalUnitCount: 10)) { cancelled = true }
        #expect(list.hasActive)
        #expect(list.items.first?.state == .waiting)
        list.destinationChosen(id: "a", destination: URL(fileURLWithPath: "/tmp/report.pdf"))
        #expect(list.items.first?.name == "report.pdf")
        #expect(list.items.first?.state == .downloading)
        list.cancelDownload("a")
        #expect(cancelled)
        list.finished(id: "a", state: .completed)
        #expect(!list.hasActive)
        #expect(list.items.first?.state == .completed)
        #expect(list.items.first?.fraction == 1)
        list.clearFinished()
        #expect(list.items.isEmpty)
    }

    @Test func aCancelledSavePanelLeavesNoRowAndTheListIsBounded() {
        let list = PCodeBrowserDownloadList()
        list.started(id: "skip", progress: Progress()) {}
        list.finished(id: "skip", state: .cancelled)
        #expect(list.items.isEmpty)

        for index in 0..<(PCodeBrowserDownloadList.limit + 5) {
            list.started(id: "\(index)", progress: Progress()) {}
            list.destinationChosen(id: "\(index)", destination: URL(fileURLWithPath: "/tmp/\(index)"))
            list.finished(id: "\(index)", state: .failed)
        }
        list.started(id: "live", progress: Progress()) {}
        #expect(list.items.count == PCodeBrowserDownloadList.limit)
        #expect(list.items.first?.id == "live")
        #expect(list.items.last?.destination == nil)
    }
}
