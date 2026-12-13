import AppKit
import Foundation
import Testing
import WebKit
@testable import Ghostty

@MainActor
struct PCodeBrowserIsolationTests {
    private func pageJS(_ tab: PCodeBrowserTab, _ script: String) async throws -> Any? {
        try await tab.webView.callAsyncJavaScript(script, contentWorld: .page)
    }

    private func waitForConsoleCount(_ tab: PCodeBrowserTab, atLeast count: Int) async throws {
        for _ in 0..<80 where tab.consoleEntries.count < count {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    // MARK: - 1. Access Gate

    @Test func overlappingBlocksRequireEveryOwnerToRelease() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(
            tab,
            "<label>Search <input id='q' value='hello'></label><button id='go'>Go</button>"
        )

        let baseline = await store.performRPCAction("snapshot", params: [:])
        #expect(baseline["ok"] as? Bool == true)

        let popover = tab.beginAgentBlock(.extensionPopover)
        let prompt = tab.beginAgentBlock(.permissionPrompt)
        #expect(tab.isAgentBlocked)
        #expect(tab.activeAgentBlockReasons == [.extensionPopover, .permissionPrompt])

        // While blocked, every read and mutation action is refused.
        for (action, params): (String, [String: Any]) in [
            ("snapshot", [:]),
            ("screenshot", [:]),
            ("console_logs", [:]),
            ("click", ["ref": "@e2"]),
            ("type", ["ref": "@e1", "text": "x"]),
            ("navigate", ["url": "http://localhost/next"]),
        ] {
            let res = await store.performRPCAction(action, params: params)
            #expect(res["ok"] as? Bool == false, "expected \(action) to be refused: \(res)")
            #expect(res["blocked"] as? Bool == true, "expected blocked=true for \(action): \(res)")
        }

        // Releasing one owner's token must not clear the other.
        tab.endAgentBlock(popover)
        #expect(tab.isAgentBlocked)
        #expect(tab.activeAgentBlockReasons == [.permissionPrompt])
        let stillBlocked = await store.performRPCAction("snapshot", params: [:])
        #expect(stillBlocked["ok"] as? Bool == false)

        // Releasing the last token restores access.
        tab.endAgentBlock(prompt)
        #expect(!tab.isAgentBlocked)
        let after = await store.performRPCAction("snapshot", params: [:])
        #expect(after["ok"] as? Bool == true)
        #expect("\(after)".contains("Go"))
    }

    @Test func resumeDoesNotClearOverlappingExtensionPopover() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<button>OK</button>")

        store.takeControl(tabID: tab.id)
        let popover = tab.beginAgentBlock(.extensionPopover)
        #expect(tab.activeAgentBlockReasons == [.humanControl, .extensionPopover])

        // Explicit Resume clears human control, but the extension popover stays active.
        store.resumeAgent(tabID: tab.id)
        #expect(!tab.isPausedByUser)
        #expect(tab.isAgentBlocked)
        #expect(tab.activeAgentBlockReasons == [.extensionPopover])
        let refused = await store.performRPCAction("snapshot", params: [:])
        #expect(refused["ok"] as? Bool == false)

        tab.endAgentBlock(popover)
        #expect(!tab.isAgentBlocked)
        let ok = await store.performRPCAction("snapshot", params: [:])
        #expect(ok["ok"] as? Bool == true)
    }

    @Test func authHandoffRefusesActionsRequiresExplicitResumeAndResetsStateOnResume() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(
            tab,
            "<label>Search <input id='q'></label><button id='btn'>Continue</button>"
        )

        // Populate pre-auth console, refs, and snapshot diff baseline.
        _ = try await pageJS(tab, "console.log('pre-auth-log');")
        try await waitForConsoleCount(tab, atLeast: 1)
        let firstSnap = await store.performRPCAction("snapshot", params: [:])
        #expect(firstSnap["ok"] as? Bool == true)
        let elements = (firstSnap["elements"] as? String) ?? ""
        let btnRef = try #require(
            elements.split(separator: "\n")
                .first { $0.contains("\"Continue\"") }
                .flatMap { $0.split(separator: " ").first }
                .map(String.init)
        )
        // Baseline exists: changes_only right now should be empty.
        let emptyDelta = await store.performRPCAction("snapshot", params: ["changes_only": true])
        #expect((emptyDelta["elements"] as? String ?? "").isEmpty)

        // Start an auth handoff; navigation auto-resume must stay disabled.
        let handoffTask = Task { @MainActor in
            await store.performRPCAction("request_human", params: [
                "tab_id": tab.id.uuidString,
                "reason": "Sign in",
                "kind": "login",
                "resume_on_navigation": true,
            ])
        }
        for _ in 0..<100 where !tab.isWaitingForHuman { await Task.yield() }
        try #require(tab.isWaitingForHuman)
        #expect(tab.isAuthBlocked)
        #expect(!tab.canOfferNavigationResume)
        tab.resumeOnNavigation = true
        #expect(!tab.resumeOnNavigation)

        // Overlapping popover released must NOT clear authentication.
        let popover = tab.beginAgentBlock(.extensionPopover)
        tab.endAgentBlock(popover)
        #expect(tab.isAuthBlocked)

        // Log during auth and verify all agent actions are refused while auth is active.
        _ = try await pageJS(tab, "console.log('during-auth-secret-777');")
        try await Task.sleep(nanoseconds: 50_000_000)

        for (action, params): (String, [String: Any]) in [
            ("snapshot", [:]),
            ("screenshot", [:]),
            ("console_logs", [:]),
            ("click", ["ref": btnRef]),
            ("type", ["ref": "@e1", "text": "hi"]),
            ("navigate", ["url": "http://localhost/after"]),
        ] {
            let res = await store.performRPCAction(action, params: params)
            #expect(res["ok"] as? Bool == false, "\(action) must be refused during auth")
            #expect(res["blocked"] as? Bool == true, "\(action) must report blocked=true")
        }

        // Explicit Resume finishes auth and clears console, refs, and snapshot baselines.
        store.resumeAgent(tabID: tab.id)
        let handoffResult = await handoffTask.value
        #expect(handoffResult["ok"] as? Bool == true)
        #expect(handoffResult["status"] as? String == "resumed")
        #expect(!tab.isAgentBlocked)

        // Buffered console entries (pre-auth and during-auth) are gone.
        let logs = await store.performRPCAction("console_logs", params: [:])
        #expect(logs["ok"] as? Bool == true)
        let entries = (logs["entries"] as? [[String: Any]]) ?? []
        #expect(entries.isEmpty, "expected cleared console after auth resume, got \(entries)")

        // Stale pre-auth ref is rejected.
        let staleClick = await store.performRPCAction("click", params: ["ref": btnRef])
        #expect(staleClick["ok"] as? Bool == false, "expected stale ref after auth resume: \(staleClick)")

        // Snapshot baseline was dropped, so changes_only returns full elements again.
        let postSnap = await store.performRPCAction("snapshot", params: ["changes_only": true])
        #expect(postSnap["ok"] as? Bool == true)
        #expect(((postSnap["elements"] as? String) ?? "").contains("\"Continue\""))
    }

    @Test func secondSessionRefusedWhileTabIsPausedOrBlocked() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(
            tab,
            "<label>Note <input id='n' value='hello'></label><button>Save</button>"
        )
        let secondSessionGrant = PCodeBrowserAssistantGrant(tabIDs: [tab.id])

        // 1. User pause blocks second session immediately.
        store.takeControl(tabID: tab.id)
        for (action, params): (String, [String: Any]) in [
            ("snapshot", ["tab_id": tab.id.uuidString]),
            ("screenshot", ["tab_id": tab.id.uuidString]),
            ("console_logs", ["tab_id": tab.id.uuidString]),
            ("click", ["tab_id": tab.id.uuidString, "ref": "@e1"]),
            ("navigate", ["tab_id": tab.id.uuidString, "url": "http://localhost/x"]),
        ] {
            let res = await store.performAssistantAction(action, params: params, grant: secondSessionGrant)
            #expect(res["ok"] as? Bool == false, "second session \(action) must fail while paused")
            #expect(res["blocked"] as? Bool == true)
        }
        store.resumeAgent(tabID: tab.id)

        // 2. Second session's handoff blocks pane session immediately.
        let assistantHandoff = Task { @MainActor in
            await store.performAssistantAction(
                "request_human",
                params: ["tab_id": tab.id.uuidString, "reason": "Approve", "kind": "manual"],
                grant: secondSessionGrant
            )
        }
        for _ in 0..<100 where !tab.isWaitingForHuman { await Task.yield() }
        try #require(tab.isWaitingForHuman)

        let paneRead = await store.performRPCAction("snapshot", params: ["tab_id": tab.id.uuidString])
        #expect(paneRead["ok"] as? Bool == false)
        #expect(paneRead["blocked"] as? Bool == true)
        let paneLogs = await store.performRPCAction("console_logs", params: ["tab_id": tab.id.uuidString])
        #expect(paneLogs["ok"] as? Bool == false)

        store.resumeAgent(tabID: tab.id)
        let handoffDone = await assistantHandoff.value
        #expect(handoffDone["ok"] as? Bool == true)
    }
}
