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
        #expect(match("p", .command) == .print)
        #expect(match("P", .command) == .print)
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
        #expect(match("p", [.command, .shift]) == nil)
        #expect(match("p", [.command, .option]) == nil)
        #expect(match("p", []) == nil)
    }

    @Test func focusedBrowserTabTracksWebViewHierarchyOnly() {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }

        let webView = tab.webView
        let child = NSView()
        webView.addSubview(child)
        #expect(PCodeBrowserKeyFocus.focusedBrowserTab(for: webView) === tab)
        #expect(PCodeBrowserKeyFocus.focusedBrowserTab(for: child) === tab)

        let unrelated = NSTextView()
        #expect(PCodeBrowserKeyFocus.focusedBrowserTab(for: unrelated) == nil)
        #expect(PCodeBrowserKeyFocus.focusedBrowserTab(for: nil) == nil)

        tab.teardown()
        #expect(PCodeBrowserKeyFocus.focusedBrowserTab(for: child) == nil)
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

    @Test func closedTabsAreRememberedWithFolderAndScrubbedURL() async throws {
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
        registry.move(tab.id, toFolder: "Reading")

        global.closeTab(tab.id)
        await settle()
        let closed = try #require(registry.closedTabs.last)
        #expect(closed.folder == "Reading")
        #expect(closed.profileID == tab.historyProfileID)
        #expect(!closed.url.contains("#"))
        #expect(closed.url.hasPrefix("https://example.com/docs"))
        let next = global.newTab()
        next.currentURLString = "https://example.org/"
        await settle()
        global.closeTab(next.id)
        await settle()
        let rows = PCodeBrowserPaletteView.savedRows(registry: registry, profileID: closed.profileID)
        #expect(rows.map(\.id) == registry.closedTabs.reversed().map(\.id))
        #expect(PCodeBrowserPaletteView.savedRows(registry: registry, profileID: UUID()).isEmpty)
        #expect(registry.popClosedTab(id: closed.id) == closed)
        #expect(registry.popClosedTab(id: closed.id) == nil)
        #expect(registry.popClosedTab()?.url == "https://example.org/")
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

    @Test func downloadListPersistsReloadsMarksInFlightInterruptedAndHandlesMissingFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("browser-downloads.json")
        let savedFile = dir.appendingPathComponent("report.pdf")
        try Data("pdf-bytes".utf8).write(to: savedFile)

        let fixedDate = Date(timeIntervalSince1970: 1_750_000_000)
        let list = PCodeBrowserDownloadList(file: file, now: { fixedDate })

        // Completed download
        list.started(id: "done", progress: Progress(totalUnitCount: 9)) {}
        list.destinationChosen(id: "done", destination: savedFile)
        list.finished(id: "done", state: .completed, destination: savedFile, byteCount: 9)

        // Failed download
        list.started(id: "fail", progress: Progress(totalUnitCount: 50)) {}
        list.destinationChosen(id: "fail", destination: dir.appendingPathComponent("broken.zip"))
        list.finished(id: "fail", state: .failed)

        // Cancelled mid-transfer (keeps row)
        list.started(id: "cancel", progress: Progress(totalUnitCount: 20)) {}
        list.destinationChosen(id: "cancel", destination: dir.appendingPathComponent("aborted.tar"))
        list.finished(id: "cancel", state: .cancelled)

        // In-flight download (simulates quit/crash before completion)
        list.started(id: "inflight", progress: Progress(totalUnitCount: 100)) {}
        list.destinationChosen(id: "inflight", destination: dir.appendingPathComponent("partial.dmg"))

        // Reload in a fresh list: in-flight becomes interrupted, completed/failed/cancelled survive.
        let reloaded = PCodeBrowserDownloadList(file: file)
        #expect(reloaded.items.map(\.id) == ["inflight", "cancel", "fail", "done"])
        #expect(reloaded.items[0].state == .interrupted)
        #expect(reloaded.items[0].name == "partial.dmg")
        #expect(reloaded.items[0].destination == nil)
        #expect(reloaded.items[1].state == .cancelled)
        #expect(reloaded.items[1].name == "aborted.tar")
        #expect(reloaded.items[2].state == .failed)
        #expect(reloaded.items[3].state == .completed)
        #expect(reloaded.items[3].name == "report.pdf")
        #expect(reloaded.items[3].destination == savedFile)
        #expect(reloaded.items[3].byteCount == 9)
        #expect(reloaded.items[3].date == fixedDate)

        // Reveal in Finder works when the file exists, and marks missing once deleted.
        var revealed: [URL] = []
        reloaded.revealURLs = { revealed.append(contentsOf: $0) }
        #expect(reloaded.revealInFinder("done") == true)
        #expect(revealed == [savedFile])
        #expect(!reloaded.missingFileIDs.contains("done"))

        try FileManager.default.removeItem(at: savedFile)
        #expect(reloaded.revealInFinder("done") == false)
        #expect(revealed == [savedFile])
        #expect(reloaded.missingFileIDs.contains("done"))

        // Per-item remove persists.
        reloaded.remove("fail")
        #expect(PCodeBrowserDownloadList(file: file).items.map(\.id) == ["inflight", "cancel", "done"])

        // Clear removes finished/failed/cancelled/interrupted entries and persists empty list.
        reloaded.clearFinished()
        #expect(reloaded.items.isEmpty)
        #expect(PCodeBrowserDownloadList(file: file).items.isEmpty)
    }

    @Test func downloadListDecodesLenientlyAndCapsAtLimit() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("browser-downloads.json")

        let json = """
        {"version":1,"items":[
          {"bad":true},
          {"id":"ok-1","name":"a.pdf","destinationPath":"/tmp/a.pdf","byteCount":12,"date":1000,"state":"completed"},
          {"id":"waiting-1","name":"pending.zip","destinationPath":null,"byteCount":null,"date":1000,"state":"waiting"}
        ]}
        """
        try Data(json.utf8).write(to: file)
        let list = PCodeBrowserDownloadList(file: file)
        #expect(PCodeBrowserDownloadList.limit == 100)
        #expect(list.items.map(\.id) == ["ok-1", "waiting-1"])
        #expect(list.items[0].state == .completed)
        #expect(list.items[1].state == .interrupted)
    }

    @Test func copyableBrowserURLUsesFailedNavigationURLWhenShowingError() throws {
        let store = PCodeBrowserTabTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab

        #expect(PCodeWorkspace.copyableBrowserURL(of: tab) == nil)

        let failedURL = try #require(URL(string: "http://unreachable.invalid/path"))
        let error = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotFindHost,
            userInfo: [
                NSURLErrorFailingURLErrorKey: failedURL,
                NSLocalizedDescriptionKey: "Host not found.",
            ]
        )
        tab.webView(tab.webView, didFailProvisionalNavigation: nil, withError: error)
        #expect(PCodeWorkspace.copyableBrowserURL(of: tab) == failedURL.absoluteString)

        // ⌘F does not open web find or bump PDF find focus while a navigation error is showing.
        let beforeFocus = tab.find.focusRequest
        tab.showFind()
        #expect(!tab.find.isVisible)
        #expect(tab.find.focusRequest == beforeFocus)

        tab.clearNavigationError()
        tab.showFind()
        #expect(tab.find.isVisible)
        #expect(tab.find.focusRequest == beforeFocus + 1)
    }
}
