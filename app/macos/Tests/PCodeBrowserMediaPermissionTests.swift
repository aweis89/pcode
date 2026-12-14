import Foundation
import Testing
import WebKit
@testable import Ghostty

/// Camera/microphone permission decisions for Browser pages (getUserMedia).
struct PCodeBrowserMediaPermissionTests {
    private static let meet = "https://meet.google.com"
    private static let both = PCodeBrowserMediaRequest(devices: [.camera, .microphone])
    private static let mic = PCodeBrowserMediaRequest(devices: [.microphone])

    // MARK: Decision

    private func decide(
        origin: String? = meet,
        request: PCodeBrowserMediaRequest? = both,
        isClosed: Bool = false,
        agentActing: Bool = false,
        granted: Set<PCodeBrowserMediaDevice> = [],
        deniedOnPage: Bool = false
    ) -> PCodeBrowserMediaDecision {
        PCodeBrowserMediaDecision.decide(
            origin: origin, request: request, isClosed: isClosed,
            agentActing: agentActing, granted: granted, deniedOnPage: deniedOnPage)
    }

    @Test func promptsWithoutAGrant() {
        #expect(decide() == .prompt)
        #expect(decide(granted: [.camera]) == .prompt) // Mic not covered.
    }

    @Test func persistedGrantCoveringTheRequestGrants() {
        #expect(decide(granted: [.camera, .microphone]) == .grant)
        #expect(decide(request: Self.mic, granted: [.camera, .microphone]) == .grant)
        // A grant beats an earlier Don't Allow on the page.
        #expect(decide(granted: [.camera, .microphone], deniedOnPage: true) == .grant)
    }

    @Test func deniesWhenAgentActsEvenIfGranted() {
        #expect(decide(agentActing: true) == .deny(.agentActing))
        #expect(decide(agentActing: true, granted: [.camera, .microphone]) == .deny(.agentActing))
    }

    @Test func deniesOpaqueOriginsClosedTabsAndUnknownTypes() {
        #expect(decide(origin: nil, granted: [.camera, .microphone]) == .deny(.opaqueOrigin))
        #expect(decide(isClosed: true) == .deny(.unavailable))
        #expect(decide(request: nil) == .deny(.unavailable))
    }

    @Test func dontAllowSticksForThePage() {
        #expect(decide(deniedOnPage: true) == .deny(.deniedOnPage))
    }

    @Test func captureTypesMapToDevices() {
        #expect(PCodeBrowserMediaRequest(.camera)?.devices == [.camera])
        #expect(PCodeBrowserMediaRequest(.microphone)?.devices == [.microphone])
        #expect(PCodeBrowserMediaRequest(.cameraAndMicrophone)?.label == "camera and microphone")
    }

    // MARK: Store

    @MainActor
    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "pcode-media-tests-\(UUID().uuidString)")!
    }

    @Test @MainActor func grantsPersistPerProfileAndOrigin() {
        let defaults = makeDefaults()
        let work = UUID()
        let store = PCodeBrowserMediaPermissionStore(defaults: defaults)
        store.grant([.microphone], origin: Self.meet, profileID: work)
        store.grant([.camera], origin: Self.meet, profileID: work)

        let reloaded = PCodeBrowserMediaPermissionStore(defaults: defaults)
        #expect(reloaded.granted(origin: Self.meet, profileID: work) == [.camera, .microphone])
        #expect(reloaded.granted(origin: Self.meet, profileID: PCodeBrowserProfile.defaultID).isEmpty)
        #expect(reloaded.granted(origin: "https://zoom.us", profileID: work).isEmpty)
        #expect(reloaded.origins(profileID: work) == [Self.meet])

        reloaded.revoke(origin: Self.meet, profileID: work)
        #expect(PCodeBrowserMediaPermissionStore(defaults: defaults).grants.isEmpty)
    }

    @Test @MainActor func deletingAProfileForgetsItsGrants() throws {
        guard PCodeBrowserSettingsStore.canCreateProfiles else { return }
        let defaults = makeDefaults()
        let settings = PCodeBrowserSettingsStore(defaults: defaults, profileDeleted: { _ in })
        let work = try #require(settings.addProfile(name: "Work"))
        settings.mediaPermissions.grant([.camera], origin: Self.meet, profileID: work.id)
        settings.mediaPermissions.grant([.camera], origin: Self.meet, profileID: PCodeBrowserProfile.defaultID)
        settings.deleteProfile(work.id)
        #expect(settings.mediaPermissions.granted(origin: Self.meet, profileID: work.id).isEmpty)
        #expect(settings.mediaPermissions.granted(origin: Self.meet, profileID: PCodeBrowserProfile.defaultID) == [.camera])
    }

    // MARK: Tab flow

    /// Records WebKit decisions handed back for each request.
    @MainActor
    private final class Decisions {
        var values: [WKPermissionDecision] = []
        func handler() -> @MainActor @Sendable (WKPermissionDecision) -> Void {
            { [self] in values.append($0) }
        }
    }

    @MainActor
    private func makeTab() -> PCodeBrowserTab {
        let settings = PCodeBrowserSettingsStore(defaults: makeDefaults(), profileDeleted: { _ in })
        return PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings)
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    @Test @MainActor
    func duplicateRequestsShareOnePromptAndAlwaysAllowPersists() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        var prompts = 0
        var release: CheckedContinuation<Void, Never>?
        tab.mediaPermissionPrompt = { origin, request, canAlwaysAllow in
            prompts += 1
            #expect(origin == Self.meet)
            #expect(request == Self.both)
            #expect(canAlwaysAllow)
            await withCheckedContinuation { release = $0 }
            return .alwaysAllow
        }
        let decisions = Decisions()
        for _ in 0..<3 {
            tab.handleMediaCaptureRequest(
                origin: Self.meet, request: Self.both, isMainFrame: true,
                in: tab.webView, decisionHandler: decisions.handler())
        }
        try await waitUntil { release != nil }
        #expect(prompts == 1)
        #expect(decisions.values.isEmpty)
        release?.resume()
        try await waitUntil { decisions.values.count == 3 }
        #expect(decisions.values == [.grant, .grant, .grant])
        #expect(tab.settings.mediaPermissions.granted(origin: Self.meet, profileID: tab.historyProfileID)
            == [.camera, .microphone])

        // Remembered: granted at once, no new prompt.
        tab.handleMediaCaptureRequest(
            origin: Self.meet, request: Self.mic, isMainFrame: true,
            in: tab.webView, decisionHandler: decisions.handler())
        #expect(decisions.values.count == 4 && decisions.values.last == .grant)
        #expect(prompts == 1)

        tab.revokeMediaPermissions(origin: Self.meet)
        #expect(tab.settings.mediaPermissions.granted(origin: Self.meet, profileID: tab.historyProfileID).isEmpty)
    }

    @Test @MainActor
    func dontAllowDeniesRepeatsOnThePageWithoutPrompting() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        var prompts = 0
        tab.mediaPermissionPrompt = { _, _, _ in
            prompts += 1
            return .deny
        }
        let decisions = Decisions()
        tab.handleMediaCaptureRequest(
            origin: Self.meet, request: Self.both, isMainFrame: true,
            in: tab.webView, decisionHandler: decisions.handler())
        try await waitUntil { decisions.values.count == 1 }
        #expect(decisions.values == [.deny])

        tab.handleMediaCaptureRequest(
            origin: Self.meet, request: Self.both, isMainFrame: true,
            in: tab.webView, decisionHandler: decisions.handler())
        #expect(decisions.values == [.deny, .deny])
        #expect(prompts == 1)
        #expect(tab.settings.mediaPermissions.grants.isEmpty)

        // A different device set is a different question.
        tab.handleMediaCaptureRequest(
            origin: Self.meet, request: Self.mic, isMainFrame: true,
            in: tab.webView, decisionHandler: decisions.handler())
        try await waitUntil { decisions.values.count == 3 }
        #expect(prompts == 2)
    }

    @Test @MainActor
    func embeddedFramesCanOnlyBeAllowedOnce() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        var offeredAlways: [Bool] = []
        tab.mediaPermissionPrompt = { _, _, canAlwaysAllow in
            offeredAlways.append(canAlwaysAllow)
            return .alwaysAllow
        }
        let decisions = Decisions()
        tab.handleMediaCaptureRequest(
            origin: "https://embed.example", request: Self.mic, isMainFrame: false,
            in: tab.webView, decisionHandler: decisions.handler())
        try await waitUntil { decisions.values.count == 1 }
        #expect(decisions.values == [.grant])
        #expect(offeredAlways == [false])
        #expect(tab.settings.mediaPermissions.grants.isEmpty)
    }

    @Test @MainActor
    func rememberedGrantDoesNotCoverTheSiteEmbedded() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        tab.settings.mediaPermissions.grant([.camera, .microphone], origin: Self.meet, profileID: tab.historyProfileID)
        var prompts = 0
        tab.mediaPermissionPrompt = { _, _, _ in
            prompts += 1
            return .deny
        }
        let decisions = Decisions()
        tab.handleMediaCaptureRequest(
            origin: Self.meet, request: Self.mic, isMainFrame: true,
            in: tab.webView, decisionHandler: decisions.handler())
        #expect(decisions.values == [.grant])
        #expect(prompts == 0)

        // Another page iframing the same origin is asked about, not granted silently.
        tab.handleMediaCaptureRequest(
            origin: Self.meet, request: Self.mic, isMainFrame: false,
            in: tab.webView, decisionHandler: decisions.handler())
        try await waitUntil { decisions.values.count == 2 }
        #expect(decisions.values == [.grant, .deny])
        #expect(prompts == 1)
    }

    @Test @MainActor
    func opaqueOriginIsDeniedWithoutPrompting() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        var prompts = 0
        tab.mediaPermissionPrompt = { _, _, _ in
            prompts += 1
            return .allow
        }
        let decisions = Decisions()
        tab.handleMediaCaptureRequest(
            origin: nil, request: Self.both, isMainFrame: true,
            in: tab.webView, decisionHandler: decisions.handler())
        #expect(decisions.values == [.deny])
        #expect(prompts == 0)
    }

    @Test @MainActor
    func teardownDeniesPendingRequests() async throws {
        let tab = makeTab()
        var release: CheckedContinuation<Void, Never>?
        tab.mediaPermissionPrompt = { _, _, _ in
            await withCheckedContinuation { release = $0 }
            return .allow
        }
        let decisions = Decisions()
        tab.handleMediaCaptureRequest(
            origin: Self.meet, request: Self.both, isMainFrame: true,
            in: tab.webView, decisionHandler: decisions.handler())
        tab.handleMediaCaptureRequest(
            origin: Self.meet, request: Self.both, isMainFrame: true,
            in: tab.webView, decisionHandler: decisions.handler())
        try await waitUntil { release != nil }
        tab.teardown()
        #expect(decisions.values == [.deny, .deny])
        release?.resume()
        try await Task.sleep(nanoseconds: 50_000_000)
        // The prompt finishing later doesn't answer again.
        #expect(decisions.values == [.deny, .deny])
    }

    @Test @MainActor
    func agentOpenedPopupIgnoresRememberedGrantsAndDeniesWhileAgentActs() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        tab.settings.mediaPermissions.grant([.camera, .microphone], origin: Self.meet, profileID: tab.historyProfileID)

        let agentPopup = PCodeBrowserPopupWindow(
            configuration: WKWebViewConfiguration(),
            windowFeatures: WKWindowFeatures(),
            openerWindow: nil,
            uiDelegate: tab,
            openedByAgent: true,
            makeGate: { _ in tab },
            onOpenInBrowser: { _ in },
            onClose: { _ in }
        )
        let userPopup = PCodeBrowserPopupWindow(
            configuration: WKWebViewConfiguration(),
            windowFeatures: WKWindowFeatures(),
            openerWindow: nil,
            uiDelegate: tab,
            openedByAgent: false,
            makeGate: { _ in tab },
            onOpenInBrowser: { _ in },
            onClose: { _ in }
        )
        tab.popups.append(contentsOf: [agentPopup, userPopup])

        var prompts = 0
        tab.mediaPermissionPrompt = { _, _, _ in
            prompts += 1
            return .allow
        }
        let decisions = Decisions()

        // 1. While the agent is acting, an agent-opened popup is denied immediately despite Always Allow.
        tab.isInAgentScope = { true }
        tab.handleMediaCaptureRequest(
            origin: Self.meet, request: Self.both, isMainFrame: true,
            in: agentPopup.webView, decisionHandler: decisions.handler())
        #expect(decisions.values == [.deny])
        #expect(prompts == 0)

        // 2. Once the agent stops acting, an agent-opened popup still must prompt (ignores grants).
        tab.isInAgentScope = { false }
        tab.handleMediaCaptureRequest(
            origin: Self.meet, request: Self.both, isMainFrame: true,
            in: agentPopup.webView, decisionHandler: decisions.handler())
        try await waitUntil { decisions.values.count == 2 }
        #expect(decisions.values == [.deny, .grant])
        #expect(prompts == 1)

        // 3. A user-opened popup still honors the remembered grant without prompting.
        tab.handleMediaCaptureRequest(
            origin: Self.meet, request: Self.mic, isMainFrame: true,
            in: userPopup.webView, decisionHandler: decisions.handler())
        #expect(decisions.values == [.deny, .grant, .grant])
        #expect(prompts == 1)

        // 4. An unrecognized/closed popup web view fails closed.
        let orphan = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        tab.handleMediaCaptureRequest(
            origin: Self.meet, request: Self.mic, isMainFrame: true,
            in: orphan, decisionHandler: decisions.handler())
        #expect(decisions.values == [.deny, .grant, .grant, .deny])
        #expect(prompts == 1)
    }

    @Test @MainActor func newTabOpenedByAgentCommittedPageDoesNotUseRememberedGrants() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        defer { store.teardown() }
        let opener = store.activeTab
        settings.mediaPermissions.grant([.camera, .microphone], origin: Self.meet, profileID: opener.historyProfileID)
        opener.committedPageByAgent = true

        let openedView = try #require(opener.openInNewTab?(WKWebViewConfiguration()))
        let childTab = try #require(store.tabs.first { $0.id != opener.id })
        #expect(childTab.openedByAgent)
        #expect(childTab.committedPageByAgent)

        var prompts = 0
        childTab.mediaPermissionPrompt = { _, _, _ in
            prompts += 1
            return .allow
        }
        let decisions = Decisions()
        childTab.handleMediaCaptureRequest(
            origin: Self.meet, request: Self.both, isMainFrame: true,
            in: openedView, decisionHandler: decisions.handler())
        try await waitUntil { decisions.values.count == 1 }
        #expect(decisions.values == [.grant])
        #expect(prompts == 1)
    }
}
