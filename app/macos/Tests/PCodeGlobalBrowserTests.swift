import Foundation
import Testing
import WebKit
@testable import Ghostty

@MainActor
struct PCodeGlobalBrowserTests {
    @Test func webKitChildKeepsBackgroundOpenersFolder() throws {
        let store = PCodeInspectorBrowserStore(settings: PCodeBrowserProfileTrustTests.makeSettings())
        let registry = PCodeBrowserRegistry(file: nil)
        defer { registry.stop(); store.teardown() }
        registry.sync(global: store, sessions: [])
        let opener = store.newTab()
        registry.move(opener.id, toFolder: "/a")
        let selected = store.newTab()
        registry.move(selected.id, toFolder: "/b")
        _ = try #require(opener.openInNewTab?(WKWebViewConfiguration()))
        let child = try #require(store.tabs.last)
        #expect(child.id != selected.id)
        #expect(store.activeTabID == selected.id)
        #expect(registry.entries.first { $0.id == child.id }?.folder == "/a")
    }

    @Test func sharingKeepsTheLoginButNewSessionTabsUseTheSessionDefault() throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let work = try #require(settings.addProfile(name: "Work"))
        settings.setDefaultProfile(work.id, forProject: "/repo")
        let global = PCodeInspectorBrowserStore(supportsAgent: false, settings: settings)
        let session = PCodeInspectorBrowserStore(projectPath: "/repo", settings: settings)
        let registry = PCodeBrowserRegistry(file: nil)
        defer { registry.stop(); session.teardown(); global.teardown() }
        let id = UUID()
        func sync() { registry.sync(global: global, sessions: [(id, { "Session" }, session)]) }
        sync()
        let shared = global.newTab()
        #expect(global.transferTab(shared.id, to: session) === shared)
        sync()
        #expect(registry.entries.first { $0.id == shared.id }?.projectPath == "/repo")
        let fresh = registry.newTab(in: session, inheritingFrom: session)
        #expect(fresh.profileID == work.id)
        #expect(shared.profileID == PCodeBrowserProfile.defaultID)
        #expect(session.transferTab(shared.id, to: global) === shared)
        sync()
        #expect(registry.entries.contains { $0.id == shared.id && $0.projectPath == nil })
    }

    @Test func followSessionUsesLatestSelectionEvenWhenSessionsShareAProject() {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = PCodeInspectorBrowserStore(supportsAgent: false, settings: settings)
        let session = PCodeInspectorBrowserStore(projectPath: "/a", settings: settings)
        let registry = PCodeBrowserRegistry(file: nil)
        defer { registry.stop(); session.teardown(); global.teardown() }
        let other = PCodeInspectorBrowserStore(projectPath: "/a", settings: settings)
        defer { other.teardown() }
        let a = UUID(), b = UUID()
        registry.sync(global: global, sessions: [(a, { "A" }, session), (b, { "B" }, other)])
        let first = session.newTab()
        let second = session.newTab()
        let sibling = other.newTab()
        #expect(registry.mostRecentTab(sessionID: a)?.id == second.id)
        session.selectTab(first.id)
        #expect(registry.mostRecentTab(sessionID: a)?.id == first.id)
        #expect(registry.mostRecentTab(sessionID: b)?.id == sibling.id)
        #expect(registry.mostRecentTab(sessionID: UUID()) == nil)
        session.selectTab(second.id)
        session.isAgentDriving = true
        #expect(registry.mostRecentTab(sessionID: a)?.canAutomaticallySelect == true)
        _ = session.newTab()
        #expect(registry.entries.first { $0.id == second.id }?.canAutomaticallySelect == false)
    }

    @Test func deniedAgentConsentStillReportsFillFailureWithoutHandoff() async throws {
        let store = PCodeInspectorBrowserStore(requiresTabConsent: true,
                                               settings: PCodeBrowserProfileTrustTests.makeSettings())
        defer { store.teardown() }
        let tab = store.activeTab
        store.installedCredentialProviders = [.bitwarden]
        store.listItems = { _, _ in throw PCodeCredentialError.commandFailed(.bitwarden, "Retry Fill or sign in manually.") }
        try await PCodeCredentialProviderTests.loadLoginPage(store, "<form><input type=password></form>")
        store.beginFill(from: .bitwarden)
        for _ in 0..<100 where store.isFetchingCredentials {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(!tab.isPausedByUser && !tab.isWaitingForHuman)
        #expect(store.standaloneFillStatus == "Bitwarden: Retry Fill or sign in manually.")
        tab.beginAuthControl(reason: "Sign in", preserveHandoff: true)
        #expect(store.standaloneFillStatus == nil)
    }

    @Test func grantingConsentDuringCredentialLookupRequiresResume() {
        let store = PCodeInspectorBrowserStore(requiresTabConsent: true,
                                               settings: PCodeBrowserProfileTrustTests.makeSettings())
        defer { store.teardown() }
        let tab = store.activeTab
        tab.currentURLString = "https://example.org/"
        store.installedCredentialProviders = [.onePassword]
        store.settings.setCLIFillEnabled(true)
        store.beginFill(from: .onePassword)
        #expect(store.isFetchingCredentials)
        #expect(!store.canAutomaticallySwitchTabs)
        store.setAgentAllowed(true, for: tab)
        #expect(tab.isPausedByUser)
    }

    @Test func consentHidesHumanPagesAndKeepsAgentOnItsOwnTab() async {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let store = PCodeInspectorBrowserStore(requiresTabConsent: true, settings: settings)
        defer { store.teardown() }
        let human = store.activeTab
        #expect(human.isPlaceholder)
        human.currentURLString = "https://private.example/"
        #expect(!human.isPlaceholder)
        #expect(!store.isAgentAllowed(human))
        #expect(store.describe(human)["id"] == nil)
        for action in ["open", "switch_tab", "close_tab", "console_logs", "navigate", "request_human", "cancel_handoff"] {
            let denied = await store.performRPCAction(action, params: ["tab_id": human.id.uuidString])
            #expect(denied["ok"] as? Bool == false)
        }
        let opened = await store.performRPCAction("open", params: [:])
        let agent = store.activeTab
        #expect(agent !== human)
        #expect(opened["tab_id"] as? String == agent.id.uuidString)
        #expect(store.isAgentAllowed(agent))
        store.selectTab(human.id)
        let listed = await store.performRPCAction("tabs", params: [:])
        let visible = listed["tabs"] as? [[String: Any]]
        #expect(visible?.count == 1)
        #expect(visible?.first?["id"] as? String == agent.id.uuidString)
        let closed = await store.performRPCAction("close_tab", params: ["tab_id": agent.id.uuidString])
        #expect(closed["active_tab"] == nil)
        #expect(store.activeTab === human)
    }

    @Test func consentRevocationCancelsHandoffAndNeverTravelsWithTab() async {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let store = PCodeInspectorBrowserStore(requiresTabConsent: true, settings: settings)
        let other = PCodeInspectorBrowserStore(requiresTabConsent: true, settings: settings)
        defer { store.teardown(); other.teardown() }
        let tab = store.newTab()
        store.setAgentAllowed(true, for: tab)
        let handoff = Task { @MainActor in
            await store.performRPCAction("request_human", params: ["tab_id": tab.id.uuidString])
        }
        for _ in 0..<20 where !tab.isWaitingForHuman { await Task.yield() }
        #expect(tab.isWaitingForHuman)
        store.setAgentAllowed(false, for: tab)
        let cancelled = await handoff.value
        #expect(cancelled["status"] as? String == "cancelled")
        #expect(cancelled["url"] == nil)
        #expect(!tab.isWaitingForHuman)
        store.setAgentAllowed(true, for: tab)
        #expect(store.transferTab(tab.id, to: other) === tab)
        #expect(!other.isAgentAllowed(tab))
        settings.setAllowAgent(false, forProfile: tab.historyProfileID)
        other.setAgentAllowed(true, for: tab)
        #expect(!other.isAgentAllowed(tab))
    }

    @Test func retirementPreservesExplicitBlanksAndDrainsBusyTabsBeforeMoving() async {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let store = PCodeInspectorBrowserStore(requiresTabConsent: true, settings: settings)
        let global = PCodeInspectorBrowserStore(supportsAgent: false, settings: settings)
        defer { global.teardown() }
        let placeholder = store.activeTab
        let blank = store.newTab()
        let created = await store.performRPCAction("new_tab", params: [:])
        let busy = store.activeTab
        #expect(created["tab_id"] as? String == busy.id.uuidString)
        #expect(store.isAgentAllowed(busy))
        let registry = PCodeBrowserRegistry(file: nil)
        registry.sync(global: global, sessions: [(UUID(), { "Session" }, store)])
        registry.togglePin(busy.id)
        await busy.withAgentActionLock {
            #expect(!store.canTransferTab(busy.id))
            store.retireTabs(to: global)
            registry.sync(global: global, sessions: [])
            #expect(registry.entries.contains { $0.id == busy.id && $0.sessionID == nil })
            store.teardown()
            #expect(!store.isAgentAllowed(busy))
            #expect(global.tabs.map(\.id) == [blank.id])
            #expect(!busy.isClosed)
        }
        registry.sync(global: global, sessions: [])
        #expect(registry.entries.contains { $0.id == busy.id && $0.pinned && $0.projectPath == nil })
        #expect(placeholder.isClosed)
        #expect(global.tabs.map(\.id) == [blank.id, busy.id])
        #expect(!global.isAgentAllowed(busy))
        #expect(!busy.isClosed)
        let denied = await store.performRPCAction("new_tab", params: [:])
        #expect(denied["ok"] as? Bool == false)
    }

    @Test func transferTabSessionToGlobalAndBackPreservesTabIdentityAndReplacesPristineBlank() {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let session = PCodeInspectorBrowserStore(projectPath: "/tmp/demo", settings: settings)
        let global = PCodeInspectorBrowserStore(projectPath: nil, settings: settings)
        defer {
            session.teardown()
            global.teardown()
        }

        let originalTab = session.activeTab
        originalTab.currentURLString = "https://example.com"
        originalTab.pageTitle = "Example"
        let placeholderGlobalTab = global.activeTab
        #expect(global.isPristineBlank)

        // Detach Session -> Global replaces Global's untouched blank tab and leaves Session with a fresh blank tab.
        let movedToGlobal = session.transferTab(originalTab.id, to: global, clearPauseState: true)
        #expect(movedToGlobal === originalTab)
        #expect(!originalTab.isClosed)
        #expect(placeholderGlobalTab.isClosed)
        #expect(global.tabs.map(\.id) == [originalTab.id])
        #expect(global.activeTabID == originalTab.id)
        #expect(session.tabs.count == 1)
        #expect(session.activeTab.id != originalTab.id)
        #expect(session.isPristineBlank)

        // Attach Global -> Session replaces Session's untouched blank tab without closing or reloading the tab.
        let sessionPlaceholder = session.activeTab
        let movedBack = global.transferTab(originalTab.id, to: session)
        #expect(movedBack === originalTab)
        #expect(!originalTab.isClosed)
        #expect(sessionPlaceholder.isClosed)
        #expect(session.tabs.map(\.id) == [originalTab.id])
        #expect(session.activeTabID == originalTab.id)
        #expect(global.tabs.count == 1)
        #expect(global.isPristineBlank)
    }

    @Test func transferAllTabsPreservesOrderAndActiveSelectionAndAppendsWhenTargetIsNonBlank() {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let session = PCodeInspectorBrowserStore(projectPath: "/tmp/demo", settings: settings)
        let global = PCodeInspectorBrowserStore(projectPath: nil, settings: settings)
        defer {
            session.teardown()
            global.teardown()
        }

        let existingGlobal = global.activeTab
        existingGlobal.currentURLString = "https://docs.example.com"
        existingGlobal.pageTitle = "Docs"

        let tab1 = session.activeTab
        tab1.currentURLString = "https://one.example.com"
        let tab2 = session.newTab()
        tab2.currentURLString = "https://two.example.com"
        session.selectTab(tab1.id)

        let moved = session.transferAllTabs(to: global, clearPauseState: true)
        #expect(moved.map(\.id) == [tab1.id, tab2.id])
        #expect(global.tabs.map(\.id) == [existingGlobal.id, tab1.id, tab2.id])
        #expect(global.activeTabID == tab1.id)
        #expect(session.tabs.count == 1)
        #expect(session.isPristineBlank)
    }

    @Test func transferToGlobalCancelsOwnedHandoffAndClearsUserPause() async {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let session = PCodeInspectorBrowserStore(projectPath: "/tmp/demo", settings: settings)
        let global = PCodeInspectorBrowserStore(projectPath: nil, settings: settings)
        defer {
            session.teardown()
            global.teardown()
        }

        let tab = session.activeTab
        tab.currentURLString = "https://auth.example.com"

        let handoffTask = Task { @MainActor in
            await session.performRPCAction(
                "request_human",
                params: ["tab_id": tab.id.uuidString, "reason": "Sign in"]
            )
        }
        await Task.yield()
        #expect(tab.isWaitingForHuman)

        let moved = session.transferTab(tab.id, to: global, clearPauseState: true)
        #expect(moved === tab)
        let result = await handoffTask.value
        #expect((result["ok"] as? Bool) == false)
        #expect((result["status"] as? String) == "cancelled")
        #expect(!tab.isWaitingForHuman)
        #expect(!tab.isPausedByUser)

        // Detaching marks the tab closed on the source session so a pinned agent gets `tab_closed`.
        let staleResult = await session.performRPCAction("console_logs", params: ["tab_id": tab.id.uuidString])
        #expect((staleResult["ok"] as? Bool) == false)
        #expect((staleResult["tab_closed"] as? Bool) == true)

        // Attaching the tab back clears `closedTabIDs` so the session can use it again.
        _ = global.transferTab(tab.id, to: session)
        let restoredResult = await session.performRPCAction("console_logs", params: ["tab_id": tab.id.uuidString])
        #expect((restoredResult["ok"] as? Bool) == true)
    }

    @Test func transferPreservesNoAgentProfileRestrictionAcrossGlobalToSessionAttach() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let privateProfile = try #require(settings.addProfile(name: "Personal"))
        settings.setAllowAgent(false, forProfile: privateProfile.id)
        let global = PCodeInspectorBrowserStore(projectPath: nil, settings: settings)
        let session = PCodeInspectorBrowserStore(projectPath: "/tmp/demo", settings: settings)
        defer {
            global.teardown()
            session.teardown()
        }

        let privateTab = global.newTab(profileID: privateProfile.id)
        privateTab.currentURLString = "https://bank.example.com"

        _ = global.transferTab(privateTab.id, to: session)
        #expect(session.activeTabID == privateTab.id)
        #expect(session.agentBlockedError(for: privateTab) != nil)

        let result = await session.performRPCAction("console_logs", params: ["tab_id": privateTab.id.uuidString])
        #expect((result["ok"] as? Bool) == false)
    }

    @Test func transferToSameStoreIsNoOp() {
        let store = PCodeBrowserTabTests.makeStore()
        defer { store.teardown() }

        let tab = store.activeTab
        #expect(store.transferTab(tab.id, to: store) == nil)
        #expect(store.transferAllTabs(to: store).isEmpty)
        #expect(store.tabs.map(\.id) == [tab.id])
    }

    @Test func transferRefusedWhileAgentNavigationTrustPromptIsPendingAndTargetBlankIsNotReplaced() async {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        var promptContinuation: CheckedContinuation<PCodeInspectorBrowserStore.TrustChoice, Never>?
        let session = PCodeInspectorBrowserStore(
            projectPath: "/tmp/demo",
            settings: settings,
            trustPrompt: { _, _ in
                await withCheckedContinuation { cont in
                    promptContinuation = cont
                }
            }
        )
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        defer {
            promptContinuation?.resume(returning: .block)
            session.teardown()
            global.teardown()
        }

        let blankSessionTab = session.activeTab
        // Start an agent navigation to an untrusted host so a trust prompt is pending on the blank tab.
        let navTask = Task { @MainActor in
            await session.performRPCAction("navigate", params: ["url": "https://untrusted.example.test"])
        }
        // Wait briefly for the trust prompt closure to suspend.
        for _ in 0..<20 where promptContinuation == nil {
            await Task.yield()
        }
        #expect(promptContinuation != nil)

        // Regression for #1: session's blank tab has an active agent scope, so it is NOT pristine blank,
        // cannot be transferred out, and must NOT be torn down when Global attaches a tab to this session.
        #expect(!session.isPristineBlank)
        #expect(!session.canTransferTab(blankSessionTab.id))
        #expect(!session.canTransferAllTabs())
        #expect(session.transferTab(blankSessionTab.id, to: global, clearPauseState: true) == nil)

        let globalTab = global.activeTab
        globalTab.currentURLString = "https://docs.example.com"
        _ = global.transferTab(globalTab.id, to: session, clearPauseState: true)
        #expect(!blankSessionTab.isClosed)
        #expect(session.tabs.map(\.id) == [blankSessionTab.id, globalTab.id])

        promptContinuation?.resume(returning: .block)
        promptContinuation = nil
        let navResult = await navTask.value
        #expect((navResult["ok"] as? Bool) == false)
    }

    @Test func globalBrowserBeginFillDoesNotPauseNonexistentAgent() {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let global = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        defer { global.teardown() }

        global.listItems = { _, _ in [] }
        let tab = global.activeTab
        tab.currentURLString = "https://example.com/login"
        global.installedCredentialProviders = [.onePassword]
        global.beginFill(from: .onePassword)
        #expect(!global.isFetchingCredentials)
        #expect(global.fillStatus == nil)
        settings.setCLIFillEnabled(true)
        global.beginFill(from: .onePassword)

        #expect(!tab.isPausedByUser)
        #expect(!tab.isWaitingForHuman)
        #expect(global.fillStatus != nil)
        global.clearFillStatus()
        #expect(global.fillStatus == nil)
    }

    @Test func clearPauseStateFailsClosedOnPendingHandoffAndWaiters() async {
        let store = PCodeBrowserTabTests.makeStore()
        defer { store.teardown() }

        let tab = store.activeTab
        let handoffTask = Task { @MainActor in
            await store.performRPCAction(
                "request_human",
                params: ["tab_id": tab.id.uuidString, "reason": "Manual step"]
            )
        }
        await Task.yield()
        #expect(tab.isWaitingForHuman)

        tab.clearPauseState()
        let result = await handoffTask.value
        #expect((result["ok"] as? Bool) == false)
        #expect((result["status"] as? String) == "cancelled")
        #expect(!tab.isWaitingForHuman)
        #expect(!tab.isPausedByUser)
    }

    @Test func perTabHandoffAndPauseDoNotBlockOtherTabs() async {
        let store = PCodeBrowserTabTests.makeStore()
        defer { store.teardown() }

        let tab1 = store.activeTab
        let tab2 = store.newTab()
        store.selectTab(tab1.id)

        // Request human handoff on Tab 1.
        let handoffTask = Task { @MainActor in
            await store.performRPCAction(
                "request_human",
                params: ["tab_id": tab1.id.uuidString, "reason": "Sign in on Tab 1"]
            )
        }
        await Task.yield()

        #expect(tab1.isWaitingForHuman)
        #expect(tab1.humanHandoffReason == "Sign in on Tab 1")
        #expect(!tab2.isWaitingForHuman)
        #expect(!tab2.isPausedByUser)
        #expect(tab2.humanHandoffReason == nil)

        // Switching to Tab 2 reflects Tab 2's unpaused state on the store conveniences.
        store.selectTab(tab2.id)
        #expect(!store.isWaitingForHuman)
        #expect(!store.isPausedByUser)
        #expect(store.hasAnyTabWaitingForHuman)

        // Agent actions targeting Tab 2 proceed immediately even while Tab 1 is waiting for human.
        let tab2Result = await store.performRPCAction("console_logs", params: ["tab_id": tab2.id.uuidString])
        #expect((tab2Result["ok"] as? Bool) == true)

        // Agent actions targeting Tab 1 wait until Tab 1 is resumed.
        let tab1BlockedTask = Task { @MainActor in
            await store.performRPCAction("console_logs", params: ["tab_id": tab1.id.uuidString])
        }
        await Task.yield()

        store.resumeAgent(tabID: tab1.id)
        let handoffResult = await handoffTask.value
        let tab1Result = await tab1BlockedTask.value
        #expect((handoffResult["ok"] as? Bool) == true)
        #expect((tab1Result["ok"] as? Bool) == true)
        #expect(!tab1.isWaitingForHuman)
    }

    @Test func closingPausedTabCancelsItsHandoff() async {
        let store = PCodeBrowserTabTests.makeStore()
        defer { store.teardown() }

        let tab1 = store.activeTab
        _ = store.newTab()

        let handoffTask = Task { @MainActor in
            await store.performRPCAction(
                "request_human",
                params: ["tab_id": tab1.id.uuidString, "reason": "Enter code"]
            )
        }
        await Task.yield()
        #expect(tab1.isWaitingForHuman)

        store.closeTab(tab1.id)
        let result = await handoffTask.value
        #expect((result["ok"] as? Bool) == false)
        #expect((result["status"] as? String) == "cancelled")
        #expect(!tab1.isWaitingForHuman)
    }

    @Test func hostClientStateDecodesBrowserPaneEnabled() {
        var state = PCodeHostClientState()
        #expect(!state.browserPaneEnabled)

        state.applySession(["browser_pane": true])
        #expect(state.browserPaneEnabled)

        state.applySession(["browser_pane": false])
        #expect(!state.browserPaneEnabled)
    }

    @Test func closeTabWaitsWhileTabIsPaused() async {
        let store = PCodeBrowserTabTests.makeStore()
        defer { store.teardown() }

        let tab1 = store.activeTab
        let tab2 = store.newTab()
        store.selectTab(tab1.id)
        store.takeControl(tabID: tab1.id)

        let closeTask = Task { @MainActor in
            await store.performRPCAction("close_tab", params: ["tab_id": tab1.id.uuidString])
        }
        await Task.yield()
        // Still open while paused.
        #expect(store.tab(withID: tab1.id) != nil)
        #expect(store.tab(withID: tab2.id) != nil)

        store.cancelHumanHandoff(tabID: tab1.id)
        let result = await closeTask.value
        #expect((result["ok"] as? Bool) == false)
        #expect(store.tab(withID: tab1.id) != nil)
    }

    @Test func newBlankTabRequestsAddressFocusOnlyWhenNoURLIsProvided() throws {
        let store = PCodeBrowserTabTests.makeStore()
        defer { store.teardown() }

        let blank = store.newTab()
        #expect(blank.addressFocusRequest == 0)
        PCodeWorkspace.configureNewBrowserTab(blank, url: nil)
        #expect(blank.addressFocusRequest == 1)

        let withURL = store.newTab()
        let url = try #require(URL(string: "https://example.com/docs"))
        PCodeWorkspace.configureNewBrowserTab(withURL, url: url)
        #expect(withURL.addressFocusRequest == 0)
        #expect(withURL.addressBarText == url.absoluteString)

        let standaloneBlank = PCodeBrowserWindowController.openNewTab(in: store)
        #expect(standaloneBlank.addressFocusRequest == 1)

        let vaultResult = PCodeWorkspace.routeBrowserPalette(.all, poppedOut: false, vault: store)
        #expect(vaultResult == nil)
        #expect(store.activeTab.addressFocusRequest == 1)
    }

    @Test func windowTitleReflectsFailedNavigationHostAndHostlessURL() throws {
        let store = PCodeBrowserTabTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        tab.pageTitle = "Loaded Page"

        let failedURL = try #require(URL(string: "http://unreachable.invalid/page"))
        let error = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotFindHost,
            userInfo: [
                NSURLErrorFailingURLErrorKey: failedURL,
                NSLocalizedDescriptionKey: "A server with the specified hostname could not be found.",
            ]
        )
        tab.webView(tab.webView, didFailProvisionalNavigation: nil, withError: error)
        #expect(PCodeGlobalBrowserWindowController.windowTitle(for: store) == "unreachable.invalid — Browser")
        #expect(PCodeGlobalBrowserTitleContent.title(for: store) == "unreachable.invalid")

        // A hostless URL (e.g. file://) failing over a committed page must not fall back to the hidden pageTitle.
        let missingFile = try #require(URL(string: "file:///tmp/missing.html"))
        let fileError = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorFileDoesNotExist,
            userInfo: [
                NSURLErrorFailingURLErrorKey: missingFile,
                NSLocalizedDescriptionKey: "File not found.",
            ]
        )
        tab.webView(tab.webView, didFailProvisionalNavigation: nil, withError: fileError)
        #expect(PCodeGlobalBrowserWindowController.windowTitle(for: store) == "missing.html — Browser")
        #expect(PCodeGlobalBrowserTitleContent.title(for: store) == "missing.html")
    }
}
