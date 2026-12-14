import AppKit
import Combine
import Foundation
import WebKit

extension PCodeInspectorBrowserStore {
    // MARK: - Trusted Sites

    nonisolated static func blockedNavigationMessage(_ host: String) -> String {
        "The user blocked navigation to \(host)."
    }

    /// What a prompt names and Allow Once remembers: the normalized host for http(s) URLs, or
    /// the scheme (`file:`, `slack:`, etc.) for anything else. A `blob:` URL (or an `about:`
    /// document with a known `origin`) is keyed by its origin's host, as
    /// `PCodeBrowserTrust.trustURL` judges it.
    nonisolated static func trustKey(for url: URL, origin: URL? = nil) -> String {
        let url = PCodeBrowserTrust.trustURL(for: url, origin: origin)
        let scheme = url.scheme?.lowercased()
        if (scheme == "http" || scheme == "https"), let host = url.host, !host.isEmpty {
            return PCodeBrowserTrust.normalizedHost(host)
        }
        return (scheme ?? "unknown") + ":"
    }

    func beginAgentScope(_ tabID: UUID) {
        // Actions on a tab are serialized by its agent action lock, so one scope has one principal.
        if (agentScopes[tabID]?.depth ?? 0) == 0 {
            agentScopes[tabID, default: AgentScope()].assistantGrant = Self.assistantGrant
        }
        agentScopes[tabID, default: AgentScope()].depth += 1
        objectWillChange.send()
    }

    /// Ends one agent action's scope on the tab; returns the host the user blocked during it
    /// and the hosts they allowed once.
    @discardableResult
    func endAgentScope(_ tabID: UUID) -> (blocked: String?, allowedOnce: Set<String>) {
        guard var scope = agentScopes[tabID] else { return (nil, []) }
        scope.depth -= 1
        if scope.depth <= 0 {
            agentScopes[tabID] = nil
            tab(withID: tabID)?.recordAgentActivityEnd()
        } else {
            agentScopes[tabID] = scope
        }
        objectWillChange.send()
        return (scope.blockedHost, scope.allowedOnce)
    }

    /// The trusted-sites gate for `url` on a tab: nil when the navigation may go ahead now
    /// (no agent action is running there, the site is trusted, it was allowed once in this
    /// action, or the tab is on that site with the user's Allow Once), else a task resolving
    /// to whether the user allowed it. `initiatorOrigin` is the origin of the frame that
    /// started the navigation, which an `about:blank` document inherits.
    func agentNavigationCheck(for url: URL, initiatorOrigin: URL? = nil, tabID: UUID) -> Task<Bool, Never>? {
        // Called from WebKit, outside the action's task: rebind its assistant grant (if any) so
        // the check and the prompt task it starts judge access by the grant, not pane consent.
        if Self.assistantGrant == nil, let grant = agentScopes[tabID]?.assistantGrant {
            return Self.$assistantGrant.withValue(grant) {
                checkAgentNavigation(for: url, initiatorOrigin: initiatorOrigin, tabID: tabID)
            }
        }
        return checkAgentNavigation(for: url, initiatorOrigin: initiatorOrigin, tabID: tabID)
    }

    private func pageApprovalToken(for tabID: UUID) -> PCodeBrowserAssistantGrant.PageApprovalToken {
        .init(storeID: storeID, trustRevision: trustSettingsVersion, hostRevision: tabHostRevision[tabID] ?? 0)
    }

    func approvedPageHost(for tabID: UUID) -> String? {
        if let grant = Self.assistantGrant {
            return grant.approvedPageHost(for: tabID, matching: pageApprovalToken(for: tabID))
        }
        return agentPageApproved[tabID]
    }

    func setApprovedPageHost(_ key: String, for tabID: UUID) {
        if let grant = Self.assistantGrant {
            if lastCommittedTrustKey[tabID] == nil { lastCommittedTrustKey[tabID] = key }
            grant.approvePage(key, for: tabID, token: pageApprovalToken(for: tabID))
        } else {
            agentPageApproved[tabID] = key
        }
    }

    private func checkAgentNavigation(for url: URL, initiatorOrigin: URL?, tabID: UUID) -> Task<Bool, Never>? {
        guard let scope = agentScopes[tabID], scope.depth > 0 else { return nil }
        guard let tab = tab(withID: tabID), agentBlockedError(for: tab) == nil else { return Task { false } }
        let version = tab.agentAccessVersion
        let url = PCodeBrowserTrust.trustURL(for: url, origin: initiatorOrigin)
        guard settings.trust.decision(for: url, isMainFrame: true) == .prompt else { return nil }
        let key = Self.trustKey(for: url)
        if scope.allowedOnce.contains(key) || approvedPageHost(for: tabID) == key { return nil }
        if scope.blocked.contains(key) { return Task { false } }
        let window = tab.loadedWebView?.window ?? activeTab.loadedWebView?.window
        return Task { @MainActor [weak self] in
            guard let self, version == tab.agentAccessVersion, self.isAgentAllowed(tab) else { return false }
            // A prior prompt can finish between the navigation callback and this task.
            guard let current = self.agentScopes[tabID], current.assistantGrant === Self.assistantGrant,
                  !current.blocked.contains(key) else { return false }
            if current.allowedOnce.contains(key) { return true }
            let choice = await self.askTrust(key: key, url: url, window: window, tabID: tabID)
            guard version == tab.agentAccessVersion, self.isAgentAllowed(tab),
                  self.agentScopes[tabID]?.assistantGrant === Self.assistantGrant else { return false }
            switch choice {
            case .allowOnce:
                self.agentScopes[tabID]?.allowedOnce.insert(key)
                return true
            case .alwaysAllow:
                return true
            case .block:
                self.agentScopes[tabID]?.blockedHost = key
                self.agentScopes[tabID]?.blocked.insert(key)
                return false
            }
        }
    }

    /// Shows one prompt at a time; asking about a host that is already being asked about
    /// by the same principal shares that answer.
    private func askTrust(key: String, url: URL, window: NSWindow?, tabID: UUID) async -> TrustChoice {
        let promptKey = TrustPromptKey(ownerID: currentAgentOwnerID, host: key)
        if let existing = trustPromptsByHost[promptKey] {
            trustPromptsByHost[promptKey]?.waiters.insert(tabID)
            let joinBlock = tab(withID: tabID)?.beginAgentBlock(.permissionPrompt, ownerID: currentAgentOwnerID)
            defer {
                if let joinBlock { tab(withID: tabID)?.endAgentBlock(joinBlock) }
            }
            return await existing.task.value
        }
        let previous = lastTrustPrompt
        let token = UUID()
        let task = Task { @MainActor [weak self] () -> TrustChoice in
            _ = await previous?.value
            guard let self else { return .block }
            // Withdrawn while queued: every tab that asked has closed, or the grant was revoked.
            if Task.isCancelled || Self.assistantGrant?.isRevoked == true { return .block }
            // An earlier prompt may have trusted this host (Always Allow) while this one waited.
            if self.settings.trust.decision(for: url, isMainFrame: true) == .allowed { return .alwaysAllow }
            let promptOwner = self.currentAgentOwnerID
            let promptBlock = self.tab(withID: tabID)?.beginAgentBlock(.permissionPrompt, ownerID: promptOwner)
            defer {
                if let promptBlock {
                    self.tab(withID: tabID)?.endAgentBlock(promptBlock)
                }
            }
            let choice = await self.trustPrompt(key, window)
            // Withdrawn while showing: the sheet ended as Block, and a closed tab's or
            // cancelled request's answer never trusts a site.
            if Task.isCancelled || Self.assistantGrant?.isRevoked == true { return .block }
            if choice == .alwaysAllow {
                if key.hasSuffix(":") || !self.settings.alwaysTrust(host: key) {
                    // No storable host (a `file:`, `data:`, or app-scheme URL): it only counts for this action.
                    return .allowOnce
                }
            }
            return choice
        }
        lastTrustPrompt = task
        trustPromptsByHost[promptKey] = PendingTrustPrompt(token: token, task: task, waiters: [tabID])
        let choice = await task.value
        // Dropped here, not when the prompt task ends: the caller records the answer (a
        // block in its scope) without suspending after this, so a navigation WebKit asks about
        // in between shares this answer instead of prompting again. Never kept longer, so a
        // later ask never reuses a stale answer.
        if trustPromptsByHost[promptKey]?.token == token { trustPromptsByHost[promptKey] = nil }
        return choice
    }

    /// Withdraws pending prompts matching `tabID` (or any tab when nil) and `ownerID` (or any
    /// owner when nil). A prompt another waiter still needs stays.
    func withdrawTrustPrompts(for tabID: UUID?, ownerID: UUID? = nil) {
        for (promptKey, var pending) in trustPromptsByHost {
            if let ownerID, promptKey.ownerID != ownerID { continue }
            if let tabID {
                guard pending.waiters.remove(tabID) != nil else { continue }
                guard pending.waiters.isEmpty else {
                    trustPromptsByHost[promptKey] = pending
                    continue
                }
            }
            trustPromptsByHost[promptKey] = nil
            pending.task.cancel()
        }
    }

    /// An unanswered prompt blocks after this long, so a hidden sheet can't hold a navigation
    /// (and the agent action) forever.
    static let trustPromptTimeoutSeconds: UInt64 = 300

    /// The default prompt: a sheet on the browser's window. Block is the default button, so a
    /// stray Return never lets the agent through.
    static func presentTrustPrompt(host: String, window: NSWindow?) async -> TrustChoice {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "The agent wants to open \(host)"
        alert.informativeText = "This site isn't in your trusted sites. Allow Once lets the agent use it in this tab until the tab leaves the site."
        alert.addButton(withTitle: "Block")
        alert.addButton(withTitle: "Allow Once")
        alert.addButton(withTitle: "Always Allow")
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[1].keyEquivalent = ""
        let map: (NSApplication.ModalResponse) -> TrustChoice = { response in
            switch response {
            case .alertSecondButtonReturn: return .allowOnce
            case .alertThirdButtonReturn: return .alwaysAllow
            default: return .block
            }
        }
        guard let window = window ?? NSApp.keyWindow ?? NSApp.mainWindow else {
            return map(alert.runModal())
        }
        let timeout = Task { @MainActor [weak window, weak alert] in
            try? await Task.sleep(nanoseconds: trustPromptTimeoutSeconds * 1_000_000_000)
            guard !Task.isCancelled, let window, let sheet = alert?.window, window.attachedSheet === sheet else { return }
            window.endSheet(sheet, returnCode: .abort)
        }
        defer { timeout.cancel() }
        if Task.isCancelled { return .block }
        // Withdrawn (the tab that asked closed): end the sheet as Block.
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                alert.beginSheetModal(for: window) { response in
                    cont.resume(returning: map(response))
                }
            }
        } onCancel: {
            Task { @MainActor [weak window, weak alert] in
                guard let window, let sheet = alert?.window, window.attachedSheet === sheet else { return }
                window.endSheet(sheet, returnCode: .abort)
            }
        }
    }

    /// Agent actions after which a newly shown sign-in form pauses the agent for the user.
    static func triggersAuthWallCheck(action: String, params: [String: Any], result: [String: Any]) -> Bool {
        guard (result["ok"] as? Bool) == true else { return false }
        switch action {
        case "navigate", "click", "press", "click_at", "history", "select", "check", "drag", "fill_form", "upload": return true
        case "type": return (params["submit"] as? Bool) == true
        default: return false
        }
    }

    private func handoffPageAllowed(_ tab: PCodeBrowserTab) -> Bool {
        guard !tab.isClosed, self.tab(withID: tab.id) != nil, agentBlockedError(for: tab) == nil,
              let url = tab.committedURL, ["http", "https"].contains(url.scheme ?? ""),
              !tab.webView.isLoading, tab.webView.url == url else { return false }
        return settings.trust.decision(for: url, isMainFrame: true) == .allowed
            || approvedPageHost(for: tab.id) == Self.trustKey(for: url)
    }

    func requestHumanHandoff(
        reason: String, tab: PCodeBrowserTab, kind: PCodeBrowserTab.Handoff.Kind, params: [String: Any] = [:]
    ) async -> [String: Any] {
        guard self.tab(withID: tab.id) != nil, !tab.isClosed else {
            return ["ok": false, "status": "cancelled", "error": "The browser tab was closed."]
        }
        guard !tab.isPausedOrWaiting else {
            return ["ok": false, "status": "cancelled", "error": "This tab is already waiting for the user."]
        }
        // Bring a pinned background tab forward, without interrupting a different handoff or Fill.
        if !activeTab.isPausedOrWaiting && pendingFill == nil { selectTab(tab.id) }
        let version = tab.agentAccessVersion
        var highlighted = false
        if let ref = params["ref"] as? String, !ref.isEmpty {
            highlighted = await tab.withAgentActionLock {
                guard version == tab.agentAccessVersion, !tab.isPausedOrWaiting, handoffPageAllowed(tab) else { return false }
                beginAgentScope(tab.id)
                defer { endAgentScope(tab.id) }
                let result = await tab.evalBridge(
                    "window.__pcodeBrowser?.peek(ref, 'handoff')", arguments: ["ref": ref]
                )
                return result["ok"] as? Bool == true
            }
            guard version == tab.agentAccessVersion, !tab.isPausedOrWaiting, !tab.isClosed, self.tab(withID: tab.id) != nil,
                  agentBlockedError(for: tab) == nil else {
                return ["ok": false, "status": "cancelled", "error": "Tab unavailable for handoff."]
            }
        }
        var details = PCodeBrowserTab.Handoff(
            kind: kind, nextStep: params["next_step"] as? String, highlighted: highlighted,
            resumeOnNavigation: params["resume_on_navigation"] as? Bool == true && !tab.pageHasLoginForm && handoffPageAllowed(tab)
        )
        let grant = Self.assistantGrant
        let isAssistant = grant != nil
        details.stillAllowed = { [weak self, weak tab, weak grant] in
            guard let self, let tab else { return false }
            if isAssistant {
                guard let grant else { return false }
                return Self.$assistantGrant.withValue(grant) {
                    self.activeTabID == tab.id && self.handoffPageAllowed(tab)
                }
            }
            return self.activeTabID == tab.id && self.handoffPageAllowed(tab)
        }
        objectWillChange.send()
        let status = await tab.requestHumanHandoff(reason: reason, ownerID: currentAgentOwnerID, details: details)
        objectWillChange.send()
        guard self.tab(withID: tab.id) != nil, !tab.isClosed else {
            return ["ok": false, "status": "cancelled", "error": "The browser tab was closed or detached."]
        }
        await tab.awaitPendingBridgeStateReset()
        if tab.isAgentBlocked {
            return tab.agentBlockedResult(for: "request_human")
        }
        tab.syncNavigationState()
        return [
            "ok": status == "resumed",
            "status": status,
            "url": Self.agentFacingURL(tab.currentURLString),
            "title": Self.sanitizeAgentText(tab.pageTitle),
            "error": status == "resumed" ? NSNull() : "Human handoff \(status).",
        ]
    }

    // MARK: - Auth Wall

    /// Origin + path, so `/login?next=a` and `/login?next=b` count as the same sign-in page.
    static func authWallKey(for url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.query = nil
        components?.fragment = nil
        components?.user = nil
        components?.password = nil
        return components?.string ?? url.absoluteString
    }

    /// `authWallKey(for:)` within one profile: profiles hold different accounts on one site,
    /// so signing in under one doesn't sign in the other.
    static func authWallKey(for url: URL, profileID: UUID) -> String {
        profileID.uuidString + " " + authWallKey(for: url)
    }

    /// Where the login just filled on `host` is remembered for its OTP step, per profile.
    static func fillMemoryKey(host: String, profileID: UUID) -> String {
        profileID.uuidString + " " + host
    }

    /// Hands the browser to the user when the agent lands on a sign-in page it hasn't seen yet.
    func pauseForAuthWallIfNeeded(
        after action: String,
        on tab: PCodeBrowserTab,
        result: [String: Any]
    ) async -> [String: Any] {
        // runAgentAction already waited for a click's navigation to settle.
        guard !tab.isPausedOrWaiting, handoffPageAllowed(tab) else { return result }
        let form = await tab.describeLoginForm()
        // A tab closed mid-action can't be handed to the user.
        guard form.isAuthWall, let url = form.pageURL, agentBlockedError(for: tab) == nil else { return result }
        let key = Self.authWallKey(for: url, profileID: tab.historyProfileID)
        guard !authWallHandledPages.contains(key) else { return result }
        tab.pageHasLoginForm = true

        let host = url.host ?? "this page"
        let status: String
        if tab.isAgentBlocked {
            // If an independent block (extension popover, permission prompt, auth, or another
            // session's pause) became active while describing the form, refuse instead of waiting
            // on a waiter that won't be resumed by that owner.
            if tab.shouldRefuseImmediately(
                for: currentAgentOwnerID,
                action: action,
                isSecondarySession: Self.assistantGrant != nil
            ) {
                return tab.agentBlockedResult(for: action)
            }
            // The user already has this tab (Take Control, Fill, or another handoff): upgrade to
            // an authentication block so console capture is suppressed and post-auth cleanup runs
            // on resume, without replacing their banner.
            tab.ensureAuthBlock()
            let resumed = await tab.waitForResume(ownerID: currentAgentOwnerID)
            status = resumed ? "resumed" : "cancelled"
        } else {
            let fillHint = credentialProviders.isEmpty ? "" : " (or click Fill)"
            let handoff = await requestHumanHandoff(
                reason: "Sign-in required on \(host). Sign in here\(fillHint), then click Resume Agent.",
                tab: tab, kind: .login
            )
            if handoff["blocked"] as? Bool == true {
                return handoff
            }
            status = (handoff["status"] as? String) ?? "cancelled"
        }
        // A tab closed or detached during handoff must not run post-handoff JS or leak its URL/title.
        guard self.tab(withID: tab.id) != nil, !tab.isClosed else {
            var detached = result
            detached["ok"] = false
            detached["auth_wall"] = ["status": "cancelled", "host": host]
            detached["error"] = "The browser tab was closed or detached during sign-in."
            return detached
        }
        if tab.isAgentBlocked {
            return tab.agentBlockedResult(for: action)
        }
        // Only a completed handoff counts; after a cancel the agent is paused again next time.
        if status == "resumed" {
            authWallHandledPages.insert(key)
        }
        tab.syncNavigationState()
        var merged = result
        merged["auth_wall"] = ["status": status, "host": host]
        merged["url"] = Self.agentFacingURL(tab.currentURLString)
        merged["title"] = Self.sanitizeAgentText(tab.pageTitle)
        if status == "resumed", !tab.isPausedOrWaiting, handoffPageAllowed(tab) {
            merged["has_password_field"] = await tab.describeLoginForm().isAuthWall
        }
        if status != "resumed" {
            merged["ok"] = false
            merged["error"] = "The user did not complete sign-in on \(host) (handoff \(status))."
        }
        return merged
    }
}
