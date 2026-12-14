import AppKit
import Foundation
import Testing
@testable import Ghostty

@MainActor
struct PCodeBrowserUnloadTests {
    private func settle() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func makeStore(_ settings: PCodeBrowserSettingsStore) -> PCodeInspectorBrowserStore {
        PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
    }

    /// A tab with a built (off-screen) web view showing `url`.
    private func liveTab(_ store: PCodeInspectorBrowserStore, _ url: String) -> PCodeBrowserTab {
        let tab = store.newTab()
        tab.currentURLString = url
        _ = tab.webView
        return tab
    }

    @Test func unloadFreesTheWebViewAndReloadsOnNextUse() {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let store = makeStore(settings)
        defer { store.teardown() }
        let tab = liveTab(store, "https://example.org/page")
        tab.pageTitle = "Example"
        #expect(tab.hasWebView)
        #expect(!tab.isUnloaded)

        #expect(tab.unload())
        #expect(!tab.hasWebView)
        #expect(tab.isUnloaded)
        #expect(tab.deferredURL?.absoluteString == "https://example.org/page")
        // The sidebar and address bar keep showing the page.
        #expect(tab.currentURLString == "https://example.org/page")
        #expect(tab.addressBarText == "https://example.org/page")
        #expect(tab.pageTitle == "Example")
        // Already unloaded: nothing more to free.
        #expect(!tab.unload())

        // Showing it (or an agent using it) builds a new web view and loads the page.
        _ = tab.webView
        #expect(tab.hasWebView)
        #expect(!tab.isUnloaded)
        // The load starts now, or as soon as content blocking is ready (as for a restored tab).
        #expect(tab.deferredURL == nil || tab.extensionWait != nil)
    }

    @Test func unloadLeavesBusyAndNonWebPagesAlone() {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let store = makeStore(settings)
        defer { store.teardown() }

        let blank = store.newTab()
        _ = blank.webView
        #expect(!blank.canUnload)

        let local = liveTab(store, "file:///tmp/page.html")
        #expect(!local.canUnload)

        let neverBuilt = store.newTab()
        neverBuilt.currentURLString = "https://example.org/restored"
        #expect(!neverBuilt.canUnload)

        let playing = liveTab(store, "https://example.org/music")
        playing.isPlayingAudio = true
        #expect(!playing.canUnload)

        let waiting = liveTab(store, "https://example.org/login")
        waiting.isWaitingForHuman = true
        #expect(!waiting.canUnload)

        let held = liveTab(store, "https://example.org/agent")
        held.agentActionLockHeld = true
        #expect(!held.canUnload)
        #expect(!held.unload())
        #expect(held.hasWebView)

        let linked = liveTab(store, "https://example.org/opener")
        linked.hasWindowOpenerLink = true
        #expect(!linked.canUnload)

        let closed = liveTab(store, "https://example.org/closed")
        store.closeTab(closed.id)
        #expect(!closed.canUnload)
    }

    @Test func aPageOnScreenIsNeverUnloaded() {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let store = makeStore(settings)
        defer { store.teardown() }
        let tab = liveTab(store, "https://example.org/shown")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(tab.webView)
        #expect(!tab.canUnload)
        #expect(!tab.unload())
        tab.webView.removeFromSuperview()
        #expect(tab.canUnload)
    }

    @Test func autoUnloadTakesIdleBackgroundTabsButNotSessionsOrTheVisibleTab() async {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = makeStore(settings)
        let session = PCodeInspectorBrowserStore(projectPath: "/tmp/demo", settings: settings)
        defer {
            global.teardown()
            session.teardown()
        }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [(UUID(), { "Agent" }, session)])
        let idle = liveTab(global, "https://example.org/idle")
        let pinned = liveTab(global, "https://example.org/pinned")
        let fresh = liveTab(global, "https://example.org/fresh")
        let owned = liveTab(session, "https://example.org/session")
        let ownedOther = liveTab(session, "https://example.org/session-other")
        let visible = liveTab(global, "https://example.org/visible")
        await settle()
        #expect(global.activeTabID == visible.id)
        let old = Date().addingTimeInterval(-2 * 3600)
        for item in [idle, pinned, owned, ownedOther, visible] { registry.setLastActive(item.id, old) }
        registry.setPinned([pinned.id], true)

        #expect(registry.unloadInactiveTabs() == 2)
        #expect(idle.isUnloaded)
        #expect(pinned.isUnloaded)
        #expect(!fresh.isUnloaded && !owned.isUnloaded && !ownedOther.isUnloaded && !visible.isUnloaded)
        // Unloading isn't closing: the tabs stay in the sidebar and keep their pin.
        await settle()
        let ids = Set(registry.entries.map(\.id))
        #expect(ids.isSuperset(of: [idle.id, pinned.id]))
        #expect(registry.entries.first { $0.id == pinned.id }?.pinned == true)
        #expect(registry.dormant.isEmpty)

        // Memory pressure reaches tabs idle for minutes, and every idle tab when critical.
        registry.setLastActive(fresh.id, Date().addingTimeInterval(-10 * 60))
        registry.handleMemoryPressure(critical: false)
        #expect(fresh.isUnloaded)
        let recent = liveTab(global, "https://example.org/recent")
        await settle()
        global.selectTab(visible.id)
        await settle()
        registry.handleMemoryPressure(critical: false)
        #expect(!recent.isUnloaded)
        registry.handleMemoryPressure(critical: true)
        #expect(recent.isUnloaded)
        #expect(!visible.isUnloaded)

        // Manual unload works on a session's background tab; never on what a store shows.
        #expect(registry.unload([ownedOther.id, owned.id, visible.id]) == 1)
        #expect(session.activeTabID == ownedOther.id)
        #expect(owned.isUnloaded)
        #expect(!ownedOther.isUnloaded)
    }

    @Test func neverTurnsOffAutomaticUnloading() async {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = makeStore(settings)
        defer { global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [])
        let idle = liveTab(global, "https://example.org/idle")
        _ = liveTab(global, "https://example.org/visible")
        await settle()
        registry.setLastActive(idle.id, .distantPast)
        settings.setAutoUnload(.never)
        #expect(registry.unloadInactiveTabs() == 0)
        registry.handleMemoryPressure(critical: true)
        #expect(!idle.isUnloaded)
        // Manual unload doesn't depend on the setting.
        #expect(registry.unload([idle.id]) == 1)
    }

    @Test func autoUnloadSettingRoundTripsAndDefaultsToAnHour() throws {
        #expect(PCodeBrowserSettings().autoUnload == .hour)
        var value = PCodeBrowserSettings()
        value.autoUnload = .fourHours
        let decoded = try JSONDecoder().decode(PCodeBrowserSettings.self, from: JSONEncoder().encode(value))
        #expect(decoded.autoUnload == .fourHours)
        let legacy = try JSONDecoder().decode(PCodeBrowserSettings.self, from: Data("{}".utf8))
        #expect(legacy.autoUnload == .hour)
    }

    @Test func siteDataRecordsMatchTheirRegistrableDomain() {
        #expect(PCodeBrowserSiteData.record("example.com", belongsTo: "example.com"))
        #expect(PCodeBrowserSiteData.record("example.com", belongsTo: "accounts.example.com"))
        #expect(PCodeBrowserSiteData.record("example.co.uk", belongsTo: "WWW.Example.co.uk."))
        #expect(PCodeBrowserSiteData.record("localhost", belongsTo: "localhost"))
        #expect(PCodeBrowserSiteData.record("127.0.0.1", belongsTo: "127.0.0.1"))
        #expect(!PCodeBrowserSiteData.record("example.com", belongsTo: "notexample.com"))
        #expect(!PCodeBrowserSiteData.record("other.com", belongsTo: "example.com"))
        #expect(!PCodeBrowserSiteData.record("app.example.com", belongsTo: "example.com"))
        #expect(!PCodeBrowserSiteData.record("myapp.vercel.app", belongsTo: "theirs.vercel.app"))
        #expect(PCodeBrowserSiteData.record("myapp.vercel.app", belongsTo: "myapp.vercel.app"))
        #expect(!PCodeBrowserSiteData.record("vercel.app", belongsTo: "myapp.vercel.app"))
        // IP addresses only match themselves, never by suffix.
        #expect(!PCodeBrowserSiteData.record("2.3.4", belongsTo: "1.2.3.4"))
        // A bare public suffix is never one site's data.
        #expect(!PCodeBrowserSiteData.record("co.uk", belongsTo: "example.co.uk"))
        #expect(!PCodeBrowserSiteData.record("com", belongsTo: "example.com"))
        #expect(!PCodeBrowserSiteData.record("", belongsTo: "example.com"))
        #expect(PCodeBrowserSiteData.displayHost(for: "www.Example.com") == "example.com")
        // The prompt names the records that go, which can be wider than the page's host.
        #expect(PCodeBrowserSiteData.describe(["google.com"], host: "mail.google.com") == "google.com")
        #expect(PCodeBrowserSiteData.describe([], host: "www.example.com") == "example.com")
        #expect(PCodeBrowserSiteData.describe(["b.com", "a.com", "a.com"], host: "x.a.com") == "a.com and b.com")
    }

    @Test func onlyWebPagesOfferSiteDataClearing() {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let store = makeStore(settings)
        defer { store.teardown() }
        let tab = store.newTab()
        #expect(tab.siteDataHost == nil)
        tab.currentURLString = "file:///tmp/a.html"
        #expect(tab.siteDataHost == nil)
        tab.currentURLString = "https://Accounts.Example.com/login"
        #expect(tab.siteDataHost == "accounts.example.com")
    }
}
