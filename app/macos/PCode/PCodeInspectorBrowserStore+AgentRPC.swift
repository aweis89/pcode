import AppKit
import Combine
import Foundation
import WebKit

extension PCodeInspectorBrowserStore {
    // MARK: - Agent RPC Bridge

    func performRPCAction(_ action: String, params: [String: Any]) async -> [String: Any] {
        guard supportsAgent || Self.assistantGrant != nil, !retired else { return Self.accessDenied }
        guard !settings.manualSignIn else { return PCodeBrowserAuthHandoff.blocked }
        if let boundary = settings.loginBoundary {
            if action == "cancel_handoff", boundary.owner == currentAgentOwnerID {
                boundary.stop()
                return ["ok": true]
            }
            return await boundary.result(for: self, action: action, params: params)
        }
        let epoch = settings.loginEpoch
        let request = UUID()
        let response = await PCodeBrowserAuthHandoff.$requestID.withValue(request) {
            await dispatchBrowserAction(action, params: params)
        }
        if let boundary = settings.loginBoundary, boundary.request == request {
            // Ended unshared: the user said no, or something closed the request.
            // Say so: "Tab unavailable" reads as agent control being off, which it isn't.
            guard await boundary.wait(), !Task.isCancelled else {
                // Many stops do revoke access (profile switched off, tab closed, /browser off):
                // only claim control is still on when it actually is.
                guard !Task.isCancelled, !retired, let tab = tab(withID: boundary.sourceID),
                      isAgentAllowed(tab) else { return Self.accessDenied }
                return PCodeBrowserAuthHandoff.ended(declined: boundary.declined, perPage: boundary.perPage)
            }
            return await boundary.result(for: self, action: "snapshot", params: [:])
        }
        return epoch == settings.loginEpoch ? response : PCodeBrowserAuthHandoff.blocked
    }

    private func dispatchBrowserAction(_ action: String, params: [String: Any]) async -> [String: Any] {
        if action == "open" {
            guard let tab = resolveTab(params) else { return missingTabResult(params) }
            if requiresTabConsent && !isAgentAllowed(tab) { return Self.accessDenied }
            if settings.requiresPageApproval(tab.historyProfileID) {
                return ["ok": true, "tab_id": tab.id.uuidString, "agent_allowed": isAgentAllowed(tab)]
            }
            // A restored background tab stays unloaded: its first action loads it and waits.
            if tab.deferredURL == nil { _ = tab.webView }
            if agentBlockedError(for: tab) != nil {
                // Don't reveal what the user has open in a profile the agent may not use.
                return ["ok": true, "tab_id": tab.id.uuidString, "agent_allowed": false]
            }
            if tab.isAgentBlocked {
                return tab.agentBlockedResult(for: action)
            }
            if await interceptLogin(tab) { return PCodeBrowserAuthHandoff.blocked }
            return [
                "ok": true,
                "url": Self.agentFacingURL(tab.currentURLString),
                "title": Self.sanitizeAgentText(tab.pageTitle),
                "tab_id": tab.id.uuidString,
            ]
        }

        if action == "cancel_handoff" {
            if params["tab_id"] != nil {
                guard let tab = resolveTab(params, required: true), isAgentAllowed(tab) else { return Self.accessDenied }
                tab.cancelOwnedHandoffs(ownerID: storeID)
                objectWillChange.send()
            } else {
                cancelAllHumanHandoffs()
            }
            return ["ok": true]
        }

        switch action {
        case "tabs":
            let visible = requiresTabConsent ? tabs.filter { isAgentAllowed($0) } : tabs
            return ["ok": true, "tabs": visible.map(describe)]

        case "new_tab":
            let profile = profileForNewTab()
            guard profile.allowAgent else {
                if requiresTabConsent { return Self.accessDenied }
                return [
                    "ok": false,
                    "error": "New tabs in this project use the \(profile.name) profile, which doesn't allow agent control. Ask the user to change the project's default browser profile or to open the page themselves.",
                ]
            }
            var url: URL?
            if let raw = (params["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                guard let parsed = Self.normalizeURL(raw) else {
                    return ["ok": false, "error": "Invalid URL."]
                }
                url = parsed
            }
            // Do not steal focus from a tab the user is actively filling or has paused.
            let shouldActivate = params["background"] as? Bool != true && !activeTab.isPausedOrWaiting && pendingFill == nil
            let tab = newTab(activate: shouldActivate)
            setAgentAllowed(true, for: tab)
            guard let url else {
                return ["ok": true, "tab": describe(tab), "tab_id": tab.id.uuidString]
            }
            let version = tab.agentAccessVersion
            var result = await runAgentAction("navigate", on: tab, params: ["url": url.absoluteString])
            guard version == tab.agentAccessVersion, isAgentAllowed(tab) else { return Self.accessDenied }
            if !tab.isClosed && self.tab(withID: tab.id) != nil {
                result["tab_id"] = tab.id.uuidString
            }
            return result

        case "switch_tab", "close_tab":
            guard let tab = resolveTab(params, required: true) else {
                return missingTabResult(params)
            }
            if let blocked = agentBlockedError(for: tab) {
                return ["ok": false, "error": blocked]
            }
            if action == "switch_tab" {
                if params["background"] as? Bool == true {
                    return ["ok": true, "tab": describe(tab), "tab_id": tab.id.uuidString]
                }
                if activeTab.isPausedOrWaiting || pendingFill != nil {
                    return [
                        "ok": false,
                        "error": "Cannot switch tabs while the active tab is paused for the user.",
                    ]
                }
                selectTab(tab.id)
                return ["ok": true, "tab": describe(tab), "tab_id": tab.id.uuidString]
            }
            let version = tab.agentAccessVersion
            // Never let an agent close a tab while any access-gate block is active.
            while tab.isAgentBlocked {
                if tab.shouldRefuseImmediately(
                    for: currentAgentOwnerID,
                    action: action,
                    isSecondarySession: Self.assistantGrant != nil
                ) {
                    return tab.agentBlockedResult(for: action)
                }
                let resumed = await tab.waitForResume(ownerID: currentAgentOwnerID)
                if !resumed || tab.isClosed || self.tab(withID: tab.id) == nil {
                    return ["ok": false, "error": "Cancelled by user while browser was paused."]
                }
                if let blocked = agentBlockedError(for: tab) {
                    return ["ok": false, "error": blocked]
                }
            }
            guard version == tab.agentAccessVersion else { return Self.accessDenied }
            closeTab(tab.id)
            var result: [String: Any] = ["ok": true, "closed": tab.id.uuidString]
            if !requiresTabConsent || isAgentAllowed(activeTab) { result["active_tab"] = describe(activeTab) }
            return result

        default:
            break
        }

        guard let tab = resolveTab(params) else {
            return missingTabResult(params)
        }
        // Checked now, not when the tab opened, so turning agent control off in Settings
        // applies to the very next action.
        if let blocked = agentBlockedError(for: tab) {
            let named = (params["tab_id"] as? String)?.trimmingCharacters(in: .whitespaces).isEmpty == false
            return [
                "ok": false,
                "error": named ? blocked : blocked + " It is the active tab: open a new tab with `new_tab`, or ask the user to switch to a tab the agent may use.",
            ]
        }

        let version = tab.agentAccessVersion
        // Enforce the per-tab access gate across all overlapping block reasons (human control,
        // authentication, extension popover, permission prompt). Refuse immediately during auth,
        // extension popover, permission prompt, or when a second session touches a paused tab;
        // hold same-session human-control pauses until every active block clears.
        while tab.isAgentBlocked {
            if action == "request_human" && !tab.isPausedByUser
                && !tab.shouldRefuseImmediately(
                    for: currentAgentOwnerID,
                    action: action,
                    isSecondarySession: Self.assistantGrant != nil
                )
            {
                break
            }
            if tab.shouldRefuseImmediately(
                for: currentAgentOwnerID,
                action: action,
                isSecondarySession: Self.assistantGrant != nil
            ) {
                return tab.agentBlockedResult(for: action)
            }
            let resumed = await tab.waitForResume(ownerID: currentAgentOwnerID)
            if !resumed || tab.isClosed || self.tab(withID: tab.id) == nil {
                return ["ok": false, "error": "Cancelled by user while browser was paused."]
            }
            if let blocked = agentBlockedError(for: tab) {
                return ["ok": false, "error": blocked]
            }
        }

        guard version == tab.agentAccessVersion else { return Self.accessDenied }
        if settings.requiresPageApproval(tab.historyProfileID) {
            return requestScopedPage(tab, action: action, params: params)
        }
        // Every result names its tab, so the agent keeps acting there (see `pane_browser_capability`).
        var result: [String: Any]
        if action == "request_human" {
            let reason = (params["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let kind = PCodeBrowserTab.Handoff.Kind(rawValue: params["kind"] as? String ?? "manual") else {
                return ["ok": false, "error": "Unknown handoff kind."]
            }
            if await interceptLogin(tab, explicit: kind == .login) {
                return PCodeBrowserAuthHandoff.blocked
            }
            result = await requestHumanHandoff(
                reason: reason?.isEmpty == false ? reason! : "Manual action needed in the browser.",
                tab: tab, kind: kind, params: params
            )
        } else {
            // Only the shown tab's WebView is in the window; a background one can't be captured.
            if (action == "screenshot" || action == "upload") && tab.id != activeTabID {
                guard !activeTab.isPausedOrWaiting, pendingFill == nil else {
                    return ["ok": false, "error": "Cannot reveal a background tab while the user has control."]
                }
                selectTab(tab.id)
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard version == tab.agentAccessVersion, isAgentAllowed(tab) else { return Self.accessDenied }
            result = await runAgentAction(action, on: tab, params: params)
        }
        guard version == tab.agentAccessVersion, isAgentAllowed(tab) else { return Self.accessDenied }
        result["tab_id"] = tab.id.uuidString
        return result
    }

    // MARK: - Browser Assistant

    /// The grant of the browser-assistant action running in this task, if any. Bound only by
    /// `performAssistantAction`, so a pane agent's actions never see it.
    @TaskLocal static var assistantGrant: PCodeBrowserAssistantGrant?

    /// The principal owning the current agent call: the browser-assistant grant when inside
    /// `performAssistantAction`, else this store's identity for the pane's own agent.
    var currentAgentOwnerID: UUID { Self.assistantGrant?.ownerID ?? storeID }

    /// Page actions the browser assistant may run. No tab management, uploads or downloads:
    /// it works only in the tabs the user shared, and leaves files alone.
    nonisolated static let assistantActions: Set<String> = [
        "navigate", "snapshot", "screenshot", "click", "type", "press", "select", "check", "hover",
        "drag", "scroll_to", "fill_form", "click_at", "history", "wait_for", "scroll", "console_logs",
        "network", "timeline", "request_human", "resize_viewport",
    ]

    /// Runs a browser-assistant action on one of this store's tabs, authorized by `grant`
    /// alone (not by pane consent, and works in the agent-less Global Browser too). The
    /// trusted-sites gate, profile agent setting, pauses and handoffs all still apply.
    func performAssistantAction(
        _ action: String, params: [String: Any], grant: PCodeBrowserAssistantGrant
    ) async -> [String: Any] {
        guard Self.assistantActions.contains(action) else {
            return ["ok": false, "error": "The browser assistant can't use `\(action)`."]
        }
        guard let raw = (params["tab_id"] as? String)?.trimmingCharacters(in: .whitespaces),
              let id = UUID(uuidString: raw), grant.allows(id)
        else {
            return ["ok": false, "error": "That tab isn't shared with this request."]
        }
        guard let tab = tab(withID: id) else { return missingTabResult(params) }
        guard profile(for: tab).allowAgent else {
            return ["ok": false, "error": "This tab's profile (\(profile(for: tab).name)) doesn't allow agent control."]
        }
        grant.registerCleanup(for: storeID) { [weak self] revoked in
            self?.revokeAssistantGrant(revoked)
        }
        return await Self.$assistantGrant.withValue(grant) {
            await performRPCAction(action, params: params)
        }
    }

    /// Ends any live work started under `grant`: its handoffs and pause waiters, its pending
    /// trust prompts, and any in-flight navigation or page action whose scope belongs to it.
    /// Leaves pane-agent trust, handoffs, prompts, and active pane actions untouched.
    func revokeAssistantGrant(_ grant: PCodeBrowserAssistantGrant) {
        if settings.loginBoundary?.owner == grant.ownerID { settings.loginBoundary?.stop() }
        var revokedAny = false
        for tab in tabs where grant.tabIDs.contains(tab.id) {
            let wasWaiting = tab.isWaitingForHuman
            tab.cancelOwnedHandoffs(ownerID: grant.ownerID)
            if wasWaiting != tab.isWaitingForHuman { revokedAny = true }
            if agentScopes[tab.id]?.assistantGrant === grant {
                tab.revokeAgentAccess()
                revokedAny = true
            }
        }
        withdrawTrustPrompts(for: nil, ownerID: grant.ownerID)
        if revokedAny { objectWillChange.send() }
    }

    private static var accessDenied: [String: Any] {
        ["ok": false, "status": "cancelled", "error": "Tab unavailable for agent control."]
    }

    /// Never silently repurpose a human page. Only the untouched lazy blank can be
    /// claimed by the first agent command, otherwise create a separate agent tab.
    private func resolveTab(_ params: [String: Any], required: Bool = false) -> PCodeBrowserTab? {
        guard let raw = (params["tab_id"] as? String)?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
            guard !required, params["tab_id"] == nil else { return nil }
            guard requiresTabConsent, !isAgentAllowed(activeTab) else { return activeTab }
            if let shared = tabs.first(where: { isAgentAllowed($0) }) { return shared }
            guard profileForNewTab().allowAgent else { return activeTab }
            let tab = isPristineBlank && activeTab.historyProfileID == profileForNewTab().id
                ? activeTab : newTab(activate: !activeTab.isPausedOrWaiting && pendingFill == nil)
            setAgentAllowed(true, for: tab)
            return tab
        }
        guard let id = UUID(uuidString: raw) else { return nil }
        return tab(withID: id)
    }

    /// Why the agent may not act on `tab`, or nil if it may.
    func agentBlockedError(for tab: PCodeBrowserTab) -> String? {
        let profile = profile(for: tab)
        if isAgentAllowed(tab), !tab.agentActionRevoked { return nil }
        if !requiresTabConsent && !profile.allowAgent {
            return "This tab's profile (\(profile.name)) doesn't allow agent control."
        }
        return "Tab unavailable for agent control."
    }

    /// The error for a `tab_id` that names no open tab. A tab closed in this pane says so (with
    /// `tab_closed`), so an agent pinned to it knows to pick another.
    private func missingTabResult(_ params: [String: Any]) -> [String: Any] {
        guard let raw = (params["tab_id"] as? String)?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
            return ["ok": false, "error": "Missing tab_id."]
        }
        if let id = UUID(uuidString: raw), closedTabIDs.contains(id) {
            return ["ok": false, "error": "Browser tab \(raw) was closed.", "tab_closed": true]
        }
        return ["ok": false, "error": "No browser tab with id \(raw). Call `tabs` to list open tabs."]
    }

    private func runAgentAction(_ action: String, on tab: PCodeBrowserTab, params: [String: Any]) async -> [String: Any] {
        let version = tab.agentAccessVersion
        return await tab.withAgentActionLock {
            if settings.requiresPageApproval(tab.historyProfileID) {
                guard version == tab.agentAccessVersion else { return Self.accessDenied }
                return requestScopedPage(tab, action: action, params: params)
            }
            guard version == tab.agentAccessVersion, isAgentAllowed(tab) else {
                return ["ok": false, "error": "The browser tab was closed."]
            }
            // Refuse before starting a scope, dismissing open sheets (e.g. permission prompts),
            // or evaluating page JS if a block became active while waiting for the action lock.
            guard !tab.isAgentBlocked else {
                return tab.agentBlockedResult(for: action)
            }
            activeAgentActions += 1
            isAgentDriving = true
            defer {
                activeAgentActions = max(0, activeAgentActions - 1)
                isAgentDriving = activeAgentActions > 0
            }
            // While the scope is open, main-frame navigations on this tab (the agent's navigate,
            // or a link, form or redirect its click set off) go through the trusted-sites gate.
            beginAgentScope(tab.id)
            // An open alert/confirm/prompt blocks the page's script, so every bridge call
            // would hang behind it.
            tab.dismissPageDialogsForAgent()
            // A restored background tab loads its saved page (as the user's own load, as at
            // launch) before the page is judged or probed. Still uncommitted means unjudgeable.
            if action != "navigate", tab.deferredURL != nil {
                tab.hydrate()
                await tab.waitForPageToSettle()
                guard version == tab.agentAccessVersion, !tab.isClosed else {
                    endAgentScope(tab.id)
                    return ["ok": false, "error": "The browser tab was closed."]
                }
                guard tab.committedURL != nil else {
                    endAgentScope(tab.id)
                    return ["ok": false, "error": "The tab's page is still loading. Try again shortly."]
                }
            }
            if action != "navigate", let blocked = await checkCurrentPageTrust(tab) {
                endAgentScope(tab.id)
                return ["ok": false, "error": Self.blockedNavigationMessage(blocked), "blocked_host": blocked]
            }
            guard agentBlockedError(for: tab) == nil else {
                endAgentScope(tab.id)
                return Self.accessDenied
            }
            guard !tab.isAgentBlocked else {
                endAgentScope(tab.id)
                return tab.agentBlockedResult(for: action)
            }
            await tab.awaitPendingBridgeStateReset()
            guard !tab.isAgentBlocked, !tab.isClosed, agentBlockedError(for: tab) == nil else {
                endAgentScope(tab.id)
                return tab.isAgentBlocked ? tab.agentBlockedResult(for: action) : Self.accessDenied
            }
            if await interceptLogin(tab) {
                endAgentScope(tab.id)
                return PCodeBrowserAuthHandoff.blocked
            }
            let observing = Self.observedActions.contains(action)
            var conditions = action == "wait_for" ? params : (params["wait_for"] as? [String: Any] ?? [:])
            conditions.removeValue(forKey: "tab_id")
            if action == "wait_for" || params["wait_for"] != nil, let error = Self.waitError(conditions) {
                endAgentScope(tab.id)
                return ["ok": false, "error": error]
            }
            let before = observing ? await probe(tab)["summary"] as? String : nil
            let transfers = tab.downloads.status()
            let completed = transfers["completed"] as? Int ?? 0
            guard !tab.isAgentBlocked, !tab.isClosed, agentBlockedError(for: tab) == nil else {
                endAgentScope(tab.id)
                return tab.isAgentBlocked ? tab.agentBlockedResult(for: action) : ["ok": false, "error": "Tab is no longer available for agent control."]
            }
            var result: [String: Any]
            if action == "wait_for" {
                result = ["ok": true]
            } else if action == "navigate" {
                result = await agentNavigate(tab, params: params)
            } else {
                result = await tab.performAgentAction(action, params: params)
            }
            let checksAuthWall = Self.triggersAuthWallCheck(action: action, params: params, result: result)
            if (checksAuthWall || action == "navigate"), agentBlockedError(for: tab) == nil {
                // Keep the gate armed until the navigation the action caused (a click's link, or a
                // redirect a loaded page fires at once) and any prompt it raised settle, so a
                // block lands in this action's result.
                await tab.waitForPageToSettle()
            }
            // Stop before observe() can return a snapshot, logs or redirect URL.
            if await interceptLogin(tab) {
                endAgentScope(tab.id)
                return PCodeBrowserAuthHandoff.blocked
            }
            if (observing || action == "wait_for"), result["ok"] as? Bool == true,
               agentScopes[tab.id]?.blockedHost == nil, agentBlockedError(for: tab) == nil {
                result = await observe(tab, conditions: conditions, before: before, completed: completed,
                                       includeSnapshot: params["return_snapshot"] as? Bool == true, result: result)
                if observing, let status = tab.downloads.status()["message"] as? String,
                   status != transfers["message"] as? String, let message = result["message"] as? String {
                    result["message"] = message + "\nDownloads: " + status
                }
            }
            let scope = endAgentScope(tab.id)
            if await interceptLogin(tab) { return PCodeBrowserAuthHandoff.blocked }
            if let host = scope.blocked {
                result["ok"] = false
                result["error"] = Self.blockedNavigationMessage(host)
                result["blocked_host"] = host
                tab.syncNavigationState()
                result["url"] = Self.agentFacingURL(tab.currentURLString)
                return result
            }
            // The action ended on a site the user allowed once in it (the agent's navigate, or a
            // click or redirect it set off): the agent may go on using that page.
            if !scope.allowedOnce.isEmpty, let url = await tab.currentTrustURL(), agentBlockedError(for: tab) == nil {
                let key = Self.trustKey(for: url)
                if scope.allowedOnce.contains(key) {
                    setApprovedPageHost(key, for: tab.id)
                }
            }
            // A failed wait doesn't undo the click: the page may be asking for sign-in
            // instead of showing the requested result.
            guard checksAuthWall, !tab.isClosed, !tab.isPausedOrWaiting, agentBlockedError(for: tab) == nil else {
                return result
            }
            if settings.protectsAgentLogin { return result }
            return await pauseForAuthWallIfNeeded(after: action, on: tab, result: result)
        }
    }

    /// Applies the trusted-sites rules to the page the tab shows now, before the agent reads or
    /// acts on it. Returns the blocked host, or nil to go ahead.
    func checkCurrentPageTrust(_ tab: PCodeBrowserTab) async -> String? {
        // The committed document's URL, captured when WebKit commits it: not `webView.url`,
        // which shows a provisional navigation's URL before anything of it is on screen, and
        // not `currentURLString`, which is synced a beat later (stale right after a load).
        // A `blob:` or `about:` document is judged by its origin.
        for _ in 0..<3 {
            guard let url = await tab.currentTrustURL(),
                  !tab.isClosed,
                  self.tab(withID: tab.id) != nil
            else { return nil }
            let key = Self.trustKey(for: url)
            if approvedPageHost(for: tab.id) == key { return nil }
            guard let check = agentNavigationCheck(for: url, tabID: tab.id) else { return nil }
            guard await check.value else { return key }
            // Re-verify after awaiting: the tab may have closed or navigated to another host
            // while the prompt was open.
            guard !tab.isClosed, self.tab(withID: tab.id) != nil else { return key }
            guard let current = await tab.currentTrustURL(), agentBlockedError(for: tab) == nil else { return nil }
            if Self.trustKey(for: current) == key {
                setApprovedPageHost(key, for: tab.id)
                return nil
            }
        }
        if let current = await tab.currentTrustURL() {
            return Self.trustKey(for: current)
        }
        return nil
    }

    /// An agent `navigate`: asks about an untrusted site before loading anything, then loads.
    /// The load itself still goes through the WebKit policy gate (with WebKit's parsed URL),
    /// which also catches redirects.
    private func agentNavigate(_ tab: PCodeBrowserTab, params: [String: Any]) async -> [String: Any] {
        guard let raw = params["url"] as? String, let url = Self.normalizeURL(raw) else {
            return ["ok": false, "error": "Invalid URL."]
        }
        if let check = agentNavigationCheck(for: url, tabID: tab.id), !(await check.value) {
            // The block is reported once, by runAgentAction.
            return ["ok": false, "error": Self.blockedNavigationMessage(Self.trustKey(for: url))]
        }
        guard agentBlockedError(for: tab) == nil else { return Self.accessDenied }
        return await tab.performAgentAction("navigate", params: ["url": url.absoluteString])
    }
}
