import AppKit
import Foundation
import Testing
import WebKit
@testable import Pcode

/// Adaptive Dark Mode against real pages, by the pixels WebKit draws: it hangs off a private
/// WebKit switch, so a flag that merely reads back proves nothing.
@Suite(.serialized)
@MainActor
struct BrowserAdaptiveDarkTests {
    private static let site = URL(string: "https://www.example.com/page")!
    private static let lightPage = "<!doctype html><body style='background:#fff;color:#111'>"
        + String(repeating: "<p>Some ordinary body text on a light page.</p>", count: 12)

    private final class Fixture {
        let settings: BrowserSettingsStore
        let tab: BrowserTab
        let window: NSWindow
        private let scratch: ScratchDefaults

        @MainActor init(_ name: String, appearance: NSAppearance.Name = .darkAqua) {
            scratch = ScratchDefaults("adaptive-dark-\(name)")
            settings = BrowserSettingsStore(defaults: scratch.defaults)
            settings.setContentBlockingEnabled(false)
            tab = BrowserTab(dataStore: .nonPersistent(), settings: settings)
            window = NSWindow(
                contentRect: NSRect(x: -4000, y: -4000, width: 600, height: 500),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            tab.webView.frame = NSRect(x: 0, y: 0, width: 600, height: 500)
            window.contentView = tab.webView
            window.orderBack(nil)
        }

        @MainActor func close() {
            tab.teardown()
            window.close()
            scratch.remove()
        }
    }

    private static func isLight(_ image: NSImage) -> Bool? {
        guard let data = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data) else { return nil }
        return bitmap.colorAt(x: bitmap.pixelsWide - 20, y: bitmap.pixelsHigh - 20)?.isLightColor
    }

    private static func rendersLight(_ view: WKWebView) async -> Bool? {
        guard let image = try? await view.takeSnapshot(configuration: nil) else { return nil }
        return isLight(image)
    }

    private static func waitUntil(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<100 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return await condition()
    }

    private static func load(_ url: URL = site, in fixture: Fixture) async {
        fixture.tab.webView.loadHTMLString(lightPage, baseURL: url)
        let loaded = await waitUntil {
            fixture.tab.committedURL?.host == url.host && !fixture.tab.webView.isLoading
        }
        #expect(loaded)
    }

    @Test(.enabled(if: BrowserAdaptiveDark.isSupported))
    func togglingAdaptsALightPageLiveAndASiteCanBeLeftOut() async {
        let fixture = Fixture("toggle")
        defer { fixture.close() }
        await Self.load(in: fixture)
        let view = fixture.tab.webView
        #expect(await Self.waitUntil { await Self.rendersLight(view) == true })
        #expect(await Self.waitUntil { fixture.tab.adaptiveDark.page.isBright })
        #expect(fixture.tab.adaptiveDark.page.host == "example.com")

        fixture.settings.setAdaptiveDarkMode(true)
        #expect(await Self.waitUntil { await Self.rendersLight(view) == false })

        fixture.settings.setAdaptiveDarkModeExcluded(true, host: "example.com")
        #expect(await Self.waitUntil { await Self.rendersLight(view) == true })

        fixture.settings.setAdaptiveDarkModeExcluded(false, host: "example.com")
        #expect(await Self.waitUntil { await Self.rendersLight(view) == false })
    }

    @Test(.enabled(if: BrowserAdaptiveDark.isSupported))
    func followsTheAppearanceAroundThePage() async {
        let fixture = Fixture("appearance", appearance: .aqua)
        defer { fixture.close() }
        fixture.settings.setAdaptiveDarkMode(true)
        await Self.load(in: fixture)
        #expect(!fixture.tab.adaptiveDark.isActive)
        fixture.window.appearance = NSAppearance(named: .darkAqua)
        #expect(await Self.waitUntil { await Self.rendersLight(fixture.tab.webView) == false })
        fixture.window.appearance = NSAppearance(named: .aqua)
        #expect(await Self.waitUntil { await Self.rendersLight(fixture.tab.webView) == true })
    }

    @Test(.enabled(if: BrowserAdaptiveDark.isSupported))
    func agentScreenshotsKeepTheAuthoredColors() async throws {
        let fixture = Fixture("screenshot")
        defer { fixture.close() }
        fixture.settings.setAdaptiveDarkMode(true)
        await Self.load(in: fixture)
        let view = fixture.tab.webView
        #expect(await Self.waitUntil { await Self.rendersLight(view) == false })

        let shot = await fixture.tab.performAgentAction("screenshot", params: [:])
        let encoded = try #require(shot["png_base64"] as? String, "\(shot["error"] ?? "no image")")
        let image = try #require(Data(base64Encoded: encoded).flatMap(NSImage.init(data:)))
        #expect(Self.isLight(image) == true)

        // The user's page goes back to dark and the still that hid the switch is gone.
        #expect(await Self.waitUntil { await Self.rendersLight(view) == false })
        #expect(await Self.waitUntil { !view.subviews.contains { $0 is NSImageView } })
    }

    @Test(.enabled(if: BrowserAdaptiveDark.isSupported))
    func openedPagesKeepTheirOwnPreferences() {
        let opener = WKWebViewConfiguration()
        BrowserTab.enablePictureInPicture(on: opener.preferences)
        // What WebKit hands `createWebViewWith`: a copy that still shares the preferences.
        let opened = opener.copy() as! WKWebViewConfiguration
        #expect(opened.preferences === opener.preferences)
        BrowserAdaptiveDark.isolatePreferences(of: opened)
        #expect(opened.preferences !== opener.preferences)
        #expect(BrowserTab.allowsPictureInPicture(on: opened.preferences))
    }

    @Test(.enabled(if: BrowserAdaptiveDark.isSupported), arguments: [true, false])
    func aPageOpenedFromAnAdaptedOneDoesNotStayDark(excluded: Bool) async throws {
        let opener = Fixture("opener")
        defer { opener.close() }
        opener.settings.setAdaptiveDarkMode(true)
        await Self.load(in: opener)
        #expect(await Self.waitUntil { opener.tab.adaptiveDark.isActive })

        // Lands either on a left-out site in a dark window, or on any site in a light one.
        if excluded { opener.settings.setAdaptiveDarkModeExcluded(true, host: "other.test") }
        let configuration = opener.tab.webView.configuration
        let opened = BrowserTab(dataStore: configuration.websiteDataStore, settings: opener.settings)
        defer { opened.teardown() }
        let view = try #require(opened.makeOpenedWebView(configuration))
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 500)
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 600, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: excluded ? .darkAqua : .aqua)
        window.contentView = view
        window.orderBack(nil)
        view.loadHTMLString(Self.lightPage, baseURL: URL(string: "https://other.test/")!)
        #expect(await Self.waitUntil { view.url?.host == "other.test" && !view.isLoading })
        #expect(await Self.waitUntil { await Self.rendersLight(view) == true })
        #expect(await Self.rendersLight(opener.tab.webView) == false)
    }

    @Test(.enabled(if: BrowserAdaptiveDark.isSupported))
    func overlappingCapturesShareOneStillAndRestoreThePage() async {
        let fixture = Fixture("overlap")
        defer { fixture.close() }
        fixture.settings.setAdaptiveDarkMode(true)
        await Self.load(in: fixture)
        let view = fixture.tab.webView
        let dark = fixture.tab.adaptiveDark
        #expect(await Self.waitUntil { await Self.rendersLight(view) == false })

        func capture() async -> (light: Bool?, stills: Int) {
            await dark.withOriginalColors {
                (await Self.rendersLight(view), view.subviews.count { $0 is NSImageView })
            }
        }
        async let first = capture()
        async let second = capture()
        for shot in await [first, second] {
            #expect(shot.light == true)
            #expect(shot.stills == 1)
        }
        #expect(await Self.waitUntil { await Self.rendersLight(view) == false })
        #expect(await Self.waitUntil { !view.subviews.contains { $0 is NSImageView } })
    }

    @Test
    func siteChoicesCoverSubdomainsAndLocalhostAndSurviveCoding() throws {
        var mode = BrowserAdaptiveDarkMode()
        #expect(!mode.enabled && !mode.introduced)
        #expect(BrowserAdaptiveDarkMode.siteHost(for: Self.site) == "example.com")
        #expect(BrowserAdaptiveDarkMode.siteHost(for: URL(string: "http://localhost:3000/")) == "localhost")
        #expect(BrowserAdaptiveDarkMode.siteHost(for: URL(string: "about:blank")) == nil)

        mode.setExcluded(true, host: "example.com")
        mode.setExcluded(true, host: "localhost")
        #expect(mode.excludes(host: "docs.example.com"))
        #expect(mode.excludes(host: "localhost"))
        #expect(!mode.excludes(host: "notexample.com"))
        #expect(!mode.excludes(host: nil))

        var settings = BrowserSettings()
        settings.adaptiveDarkMode = mode
        let decoded = try JSONDecoder().decode(BrowserSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded.adaptiveDarkMode == mode)

        mode.setExcluded(false, host: "docs.example.com")
        #expect(mode.excludedHosts == ["localhost"])
    }
}
