import CoreLocation
import Foundation
import Testing
import WebKit
@testable import Ghostty

/// Screen sharing, geolocation and web notification permissions for Browser pages.
struct PCodeBrowserSitePermissionTests {
    private static let site = "https://chat.example.com"

    // MARK: Labels

    @Test func requestsDescribeWhatThePageWants() {
        #expect(PCodeBrowserMediaRequest.screen.action == "share your screen")
        #expect(PCodeBrowserMediaRequest.location.action == "know your location")
        #expect(PCodeBrowserMediaRequest.notifications.action == "show notifications")
        #expect(PCodeBrowserMediaRequest(devices: [.camera, .microphone]).action == "use your camera and microphone")
        #expect(PCodeBrowserMediaRequest.screen.label == "screen")
        #expect(PCodeBrowserMediaRequest(devices: [.camera, .location]).label == "camera and location")
        #expect(PCodeBrowserMediaRequest(devices: []).label == "nothing")
    }

    @Test func revokeTitleListsEveryGrant() {
        #expect(PCodeBrowserSitePermissionItems.title([.camera, .microphone]) == "Camera & Microphone")
        #expect(PCodeBrowserSitePermissionItems.title([.notifications]) == "Notifications")
        #expect(PCodeBrowserSitePermissionItems.title([.notifications, .camera, .location])
            == "Camera, Location & Notifications")
        #expect(PCodeBrowserSitePermissionItems.symbol([.location]) == "location.slash")
    }

    @Test func eachKindNeedsItsOwnGrant() {
        func decide(_ request: PCodeBrowserMediaRequest, granted: Set<PCodeBrowserMediaDevice>) -> PCodeBrowserMediaDecision {
            .decide(origin: Self.site, request: request, isClosed: false, agentActing: false,
                    granted: granted, deniedOnPage: false)
        }
        #expect(decide(.screen, granted: [.camera, .microphone]) == .prompt)
        #expect(decide(.screen, granted: [.screen]) == .grant)
        #expect(decide(.location, granted: [.notifications]) == .prompt)
        #expect(decide(.notifications, granted: [.notifications]) == .grant)
    }

    @Test func oldGrantsStillDecode() throws {
        let data = Data(#"{"p":{"https://meet.google.com":["camera","microphone"]}}"#.utf8)
        let decoded = try JSONDecoder().decode([String: [String: Set<PCodeBrowserMediaDevice>]].self, from: data)
        #expect(decoded["p"]?["https://meet.google.com"] == [.camera, .microphone])
    }

    // MARK: Notification messages

    @Test func parsesShimMessages() {
        #expect(PCodeBrowserNotificationMessage.parse(["type": "init"]) == .initialize)
        #expect(PCodeBrowserNotificationMessage.parse(["type": "request"]) == .requestPermission)
        #expect(PCodeBrowserNotificationMessage.parse([
            "type": "show", "id": "n1_abc", "title": "Hi", "body": "There", "tag": "chat-1", "silent": true,
        ]) == .show(PCodeBrowserNotificationContent(id: "n1_abc", title: "Hi", body: "There", tag: "chat-1", silent: true)))
        #expect(PCodeBrowserNotificationMessage.parse(["type": "close", "id": "n1", "tag": ""]) == .close(id: "n1", tag: nil))
    }

    @Test func rejectsMalformedMessages() {
        #expect(PCodeBrowserNotificationMessage.parse("show") == nil)
        #expect(PCodeBrowserNotificationMessage.parse(["type": "explode"]) == nil)
        #expect(PCodeBrowserNotificationMessage.parse(["id": "n1"]) == nil)
        #expect(PCodeBrowserNotificationMessage.parse(["type": "show", "title": "No id"]) == nil)
        #expect(PCodeBrowserNotificationMessage.parse(["type": "show", "id": "bad id", "title": "x"]) == nil)
        #expect(PCodeBrowserNotificationMessage.parse(["type": "show", "id": String(repeating: "a", count: 65), "title": "x"]) == nil)
        #expect(PCodeBrowserNotificationMessage.parse(["type": "show", "id": 7, "title": "x"]) == nil)
        // Nothing to show.
        #expect(PCodeBrowserNotificationMessage.parse(["type": "show", "id": "n1", "title": " \u{202E} ", "body": "\n"]) == nil)
        #expect(PCodeBrowserNotificationMessage.parse(["type": "close"]) == nil)
    }

    @Test func tagsPreserveDistinctStringsAndAvoidCollisions() {
        #expect(PCodeBrowserNotificationMessage.tag("room/42 ü") == "room/42 ü")
        #expect(PCodeBrowserNotificationMessage.tag("") == nil)
        #expect(PCodeBrowserNotificationMessage.tag(nil) == nil)
        #expect(PCodeBrowserNotificationMessage.tag(String(repeating: "t", count: 600))?.count == 512)

        let tab = UUID()
        // Punctuation differences stay distinct (no collision after stripping).
        #expect(PCodeBrowserWebNotificationCenter.identifier(tabID: tab, id: "n1", tag: "room/1")
            != PCodeBrowserWebNotificationCenter.identifier(tabID: tab, id: "n1", tag: "room:1"))
        // Untagged id starting with "tag-" never collides with a tagged notification.
        #expect(PCodeBrowserWebNotificationCenter.identifier(tabID: tab, id: "tag-foo", tag: nil)
            != PCodeBrowserWebNotificationCenter.identifier(tabID: tab, id: "n1", tag: "foo"))
    }

    @Test @MainActor func closeBeforeDeliveryAndReplacedTagDoNotClobber() {
        let center = PCodeBrowserWebNotificationCenter.shared
        let tab = UUID()
        defer { center.cleanup(tabID: tab) }

        center.registerPost(id: "n1", tag: "chat", tabID: tab)
        #expect(center.shouldDeliver(id: "n1", tag: "chat", tabID: tab))

        // n2 replaces n1 under the same tag.
        center.registerPost(id: "n2", tag: "chat", tabID: tab)
        #expect(!center.shouldDeliver(id: "n1", tag: "chat", tabID: tab))
        #expect(center.shouldDeliver(id: "n2", tag: "chat", tabID: tab))

        // Closing the replaced n1 must not dismiss n2.
        #expect(!center.registerClose(id: "n1", tag: "chat", tabID: tab))
        #expect(center.shouldDeliver(id: "n2", tag: "chat", tabID: tab))

        // Closing n2 before delivery cancels it.
        #expect(center.registerClose(id: "n2", tag: "chat", tabID: tab))
        #expect(!center.shouldDeliver(id: "n2", tag: "chat", tabID: tab))
    }

    @Test func sanitizesTitleAndBody() {
        typealias C = PCodeBrowserNotificationContent
        #expect(C.sanitize("  New\tmessage\nfrom\u{0007} Ann  ", limit: 120, multiline: false) == "New message from Ann")
        #expect(C.sanitize("pay\u{202E}gpj.exe\u{2066}x", limit: 120, multiline: false) == "paygpj.exex")
        #expect(C.sanitize("one\r\n\n\n\ntwo  three\n", limit: 500, multiline: true) == "one\n\ntwo three")
        let long = C.sanitize(String(repeating: "a", count: 200), limit: 120, multiline: false)
        #expect(long.count == 120)
        #expect(long.hasSuffix("…"))
        #expect(C.sanitize("héllo 👋🏽", limit: 120, multiline: false) == "héllo 👋🏽")
    }

    @Test func showParsingAppliesTheLimits() {
        guard case .show(let content)? = PCodeBrowserNotificationMessage.parse([
            "type": "show", "id": "n1",
            "title": String(repeating: "t", count: 500), "body": String(repeating: "b", count: 5000),
        ]) else { Issue.record("not parsed"); return }
        #expect(content.title.count == PCodeBrowserNotificationContent.maxTitleLength)
        #expect(content.body.count == PCodeBrowserNotificationContent.maxBodyLength)
        #expect(content.tag == nil)
        #expect(!content.silent)
    }

    @Test func permissionState() {
        typealias P = PCodeBrowserNotificationPermission
        #expect(P.state(granted: false, allowedOnPage: false, deniedOnPage: false) == .default)
        #expect(P.state(granted: true, allowedOnPage: false, deniedOnPage: true) == .granted)
        #expect(P.state(granted: false, allowedOnPage: true, deniedOnPage: false) == .granted)
        #expect(P.state(granted: false, allowedOnPage: false, deniedOnPage: true) == .denied)
    }

    @Test func rateLimiterAllowsBurstsThenRecovers() {
        var limiter = PCodeBrowserNotificationRateLimiter(limit: 3, window: 10)
        let start = Date(timeIntervalSince1970: 1000)
        let results = [0, 1, 2, 5, 10, 10.5].map { limiter.allow(at: start.addingTimeInterval($0)) }
        // Three fit; the fourth waits until the first leaves the window.
        #expect(results == [true, true, true, false, true, false])
    }

    @Test func notificationIdentifiersReplaceByTag() {
        let tab = UUID()
        #expect(PCodeBrowserWebNotificationCenter.identifier(tabID: tab, id: "n1", tag: "room")
            == PCodeBrowserWebNotificationCenter.identifier(tabID: tab, id: "n2", tag: "room"))
        #expect(PCodeBrowserWebNotificationCenter.identifier(tabID: tab, id: "n1", tag: nil)
            != PCodeBrowserWebNotificationCenter.identifier(tabID: tab, id: "n2", tag: nil))
        #expect(PCodeBrowserWebNotificationCenter.identifier(tabID: tab, id: "n1", tag: nil)
            != PCodeBrowserWebNotificationCenter.identifier(tabID: UUID(), id: "n1", tag: nil))
    }

    @Test func locationAuthorizationStatus() {
        #expect(PCodeBrowserLocationAuthorization.isAuthorized(.authorized) == true)
        #expect(PCodeBrowserLocationAuthorization.isAuthorized(.denied) == false)
        #expect(PCodeBrowserLocationAuthorization.isAuthorized(.restricted) == false)
        #expect(PCodeBrowserLocationAuthorization.isAuthorized(.notDetermined) == nil)
    }

    // MARK: Tab flow

    @MainActor
    private final class Replies {
        var values: [String] = []
        func handler() -> @MainActor @Sendable (Any?) -> Void {
            { [self] in values.append($0.map { "\($0)" } ?? "nil") }
        }
    }

    @MainActor
    private func makeTab() -> PCodeBrowserTab {
        let defaults = UserDefaults(suiteName: "pcode-site-perm-tests-\(UUID().uuidString)")!
        let settings = PCodeBrowserSettingsStore(defaults: defaults, profileDeleted: { _ in })
        return PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings)
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private static func show(_ id: String) -> PCodeBrowserNotificationMessage {
        .show(PCodeBrowserNotificationContent(id: id, title: "Ping", body: "", tag: nil, silent: false))
    }

    @Test @MainActor
    func allowOnceGrantsNotificationsForThePageOnly() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        var prompts: [PCodeBrowserMediaRequest] = []
        tab.mediaPermissionPrompt = { _, request, canAlwaysAllow in
            prompts.append(request)
            #expect(canAlwaysAllow)
            return .allow
        }
        var delivered: [String] = []
        tab.deliverWebNotification = { content, origin in delivered.append("\(origin) \(content.id)") }
        let replies = Replies()
        let view = tab.webView

        tab.handleNotificationMessage(.initialize, origin: Self.site, isMainFrame: true, in: view, reply: replies.handler())
        tab.handleNotificationMessage(Self.show("n0"), origin: Self.site, isMainFrame: true, in: view, reply: replies.handler())
        #expect(replies.values == ["default", "false"])

        tab.handleNotificationMessage(.requestPermission, origin: Self.site, isMainFrame: true, in: view, reply: replies.handler())
        try await waitUntil { replies.values.count == 3 }
        #expect(replies.values.last == "granted")
        #expect(prompts == [.notifications])
        #expect(tab.settings.mediaPermissions.grants.isEmpty)

        tab.handleNotificationMessage(Self.show("n1"), origin: Self.site, isMainFrame: true, in: view, reply: replies.handler())
        #expect(replies.values.last == "true")
        #expect(delivered == ["\(Self.site) n1"])

        // Another origin on the same page (after a cross-origin navigation) isn't covered.
        tab.handleNotificationMessage(.initialize, origin: "https://other.example", isMainFrame: true, in: view, reply: replies.handler())
        #expect(replies.values.last == "default")
    }

    @Test @MainActor
    func revokingNotificationsStopsCurrentPageImmediately() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        tab.mediaPermissionPrompt = { _, _, _ in .alwaysAllow }
        var delivered = 0
        tab.deliverWebNotification = { _, _ in delivered += 1 }
        let replies = Replies()
        let view = tab.webView

        tab.handleNotificationMessage(.requestPermission, origin: Self.site, isMainFrame: true, in: view, reply: replies.handler())
        try await waitUntil { replies.values.count == 1 }
        #expect(replies.values == ["granted"])

        tab.handleNotificationMessage(Self.show("n1"), origin: Self.site, isMainFrame: true, in: view, reply: replies.handler())
        #expect(replies.values.last == "true")
        #expect(delivered == 1)

        tab.revokeMediaPermissions(origin: Self.site)
        #expect(tab.notificationPermission(origin: Self.site) == .default)
        tab.handleNotificationMessage(Self.show("n2"), origin: Self.site, isMainFrame: true, in: view, reply: replies.handler())
        #expect(replies.values.last == "false")
        #expect(delivered == 1)
    }

    @Test @MainActor
    func notificationsRespectAgentIsolationAndDocumentNavigation() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        tab.settings.mediaPermissions.grant([.notifications], origin: Self.site, profileID: tab.historyProfileID)
        var delivered = 0
        tab.deliverWebNotification = { _, _ in delivered += 1 }
        let replies = Replies()
        let view = tab.webView

        // Agent-navigated page does not inherit Always Allow.
        tab.committedPageByAgent = true
        #expect(tab.notificationPermission(origin: Self.site) == .default)
        tab.handleNotificationMessage(Self.show("n1"), origin: Self.site, isMainFrame: true, in: view, reply: replies.handler())
        #expect(replies.values.last == "false")
        #expect(delivered == 0)

        // Human page blocks .show and .requestPermission while the agent is actively acting.
        tab.committedPageByAgent = false
        tab.activeAgentActions = 1
        tab.handleNotificationMessage(Self.show("n2"), origin: Self.site, isMainFrame: true, in: view, reply: replies.handler())
        tab.handleNotificationMessage(.requestPermission, origin: "https://other.example", isMainFrame: true, in: view, reply: replies.handler())
        #expect(replies.values.suffix(2) == ["false", "denied"])
        #expect(delivered == 0)

        // Navigating mid-prompt discards a stale allow grant.
        tab.activeAgentActions = 0
        tab.mediaPermissionPrompt = { _, _, _ in
            tab.documentSerial += 1
            return .allow
        }
        let beforeCount = replies.values.count
        tab.handleNotificationMessage(.requestPermission, origin: "https://other.example", isMainFrame: true, in: view, reply: replies.handler())
        try await waitUntil { replies.values.count == beforeCount + 1 }
        #expect(replies.values.last == "denied")
        #expect(tab.notificationsAllowedOnPage == nil)
    }

    @Test @MainActor
    func alwaysAllowPersistsAndRateLimitsShows() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        tab.mediaPermissionPrompt = { _, _, _ in .alwaysAllow }
        var delivered = 0
        tab.deliverWebNotification = { _, _ in delivered += 1 }
        let replies = Replies()
        let view = tab.webView

        tab.handleNotificationMessage(.requestPermission, origin: Self.site, isMainFrame: true, in: view, reply: replies.handler())
        try await waitUntil { replies.values.count == 1 }
        #expect(replies.values == ["granted"])
        #expect(tab.settings.mediaPermissions.granted(origin: Self.site, profileID: tab.historyProfileID) == [.notifications])

        // Already granted: no second prompt.
        tab.mediaPermissionPrompt = { _, _, _ in Issue.record("prompted again"); return .deny }
        tab.handleNotificationMessage(.requestPermission, origin: Self.site, isMainFrame: true, in: view, reply: replies.handler())
        #expect(replies.values.last == "granted")

        for i in 0..<7 {
            tab.handleNotificationMessage(Self.show("n\(i)"), origin: Self.site, isMainFrame: true, in: view, reply: replies.handler())
        }
        #expect(delivered == 5)
        #expect(replies.values.suffix(7) == ["true", "true", "true", "true", "true", "false", "false"])
    }

    @Test @MainActor
    func dontAllowSticksAndSubframesAreRefused() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        var prompts = 0
        tab.mediaPermissionPrompt = { _, _, _ in prompts += 1; return .deny }
        tab.deliverWebNotification = { _, _ in Issue.record("delivered") }
        let replies = Replies()
        let view = tab.webView

        tab.handleNotificationMessage(.requestPermission, origin: Self.site, isMainFrame: true, in: view, reply: replies.handler())
        try await waitUntil { replies.values.count == 1 }
        #expect(replies.values == ["denied"])
        tab.handleNotificationMessage(.requestPermission, origin: Self.site, isMainFrame: true, in: view, reply: replies.handler())
        tab.handleNotificationMessage(.initialize, origin: Self.site, isMainFrame: true, in: view, reply: replies.handler())
        #expect(replies.values == ["denied", "denied", "denied"])
        #expect(prompts == 1)

        // Subframes, opaque origins, foreign web views and junk never prompt or show.
        tab.handleNotificationMessage(.requestPermission, origin: Self.site, isMainFrame: false, in: view, reply: replies.handler())
        tab.handleNotificationMessage(.requestPermission, origin: nil, isMainFrame: true, in: view, reply: replies.handler())
        tab.handleNotificationMessage(Self.show("n1"), origin: Self.site, isMainFrame: true, in: WKWebView(), reply: replies.handler())
        tab.handleNotificationMessage(nil, origin: Self.site, isMainFrame: true, in: view, reply: replies.handler())
        #expect(replies.values.suffix(4) == ["denied", "denied", "false", "nil"])
        #expect(prompts == 1)
    }

    @Test @MainActor
    func geolocationNeedsTheSiteAndMacOS() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        var prompts: [PCodeBrowserMediaRequest] = []
        tab.mediaPermissionPrompt = { _, request, _ in prompts.append(request); return .alwaysAllow }
        var systemAllows = false
        var systemAsks = 0
        tab.locationAuthorization = { systemAsks += 1; return systemAllows }
        var decisions: [WKPermissionDecision] = []
        let view = tab.webView

        tab.handleGeolocationRequest(origin: Self.site, isMainFrame: true, in: view) { decisions.append($0) }
        try await waitUntil { decisions.count == 1 }
        #expect(decisions == [.deny]) // The site may, macOS said no.
        #expect(prompts == [.location])
        #expect(tab.settings.mediaPermissions.granted(origin: Self.site, profileID: tab.historyProfileID) == [.location])

        systemAllows = true
        tab.handleGeolocationRequest(origin: Self.site, isMainFrame: true, in: view) { decisions.append($0) }
        try await waitUntil { decisions.count == 2 }
        #expect(decisions == [.deny, .grant])
        #expect(prompts.count == 1)
        #expect(systemAsks == 2)

        // A site the user turns down never reaches the macOS check.
        tab.mediaPermissionPrompt = { _, _, _ in .deny }
        tab.handleGeolocationRequest(origin: "https://maps.example", isMainFrame: true, in: view) { decisions.append($0) }
        try await waitUntil { decisions.count == 3 }
        #expect(decisions.last == .deny)
        #expect(systemAsks == 2)
    }

    @Test @MainActor
    func screenSharingUsesTheSamePromptAndStore() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        var prompts: [PCodeBrowserMediaRequest] = []
        tab.mediaPermissionPrompt = { _, request, _ in prompts.append(request); return .alwaysAllow }
        var decisions: [WKPermissionDecision] = []
        tab.handleMediaCaptureRequest(origin: Self.site, request: .screen, isMainFrame: true, in: tab.webView) {
            decisions.append($0)
        }
        try await waitUntil { decisions.count == 1 }
        #expect(decisions == [.grant])
        #expect(prompts == [.screen])
        #expect(tab.settings.mediaPermissions.granted(origin: Self.site, profileID: tab.historyProfileID) == [.screen])
        tab.revokeMediaPermissions(origin: Self.site)
        #expect(tab.settings.mediaPermissions.grants.isEmpty)
    }

    @Test @MainActor
    func webViewsEnableScreenCapture() {
        let preferences = WKPreferences()
        PCodeBrowserTab.enableScreenCapture(on: preferences)
        let selector = NSSelectorFromString("_screenCaptureEnabled")
        guard preferences.responds(to: selector), let imp = preferences.method(for: selector) else { return }
        typealias Getter = @convention(c) (AnyObject, Selector) -> ObjCBool
        #expect(unsafeBitCast(imp, to: Getter.self)(preferences, selector).boolValue)
    }
}
