import AppKit
import Foundation
import WebKit

extension PCodeBrowserTab {
    // MARK: - Per-Tab Pause & Human Handoff

    /// Serializes agent page actions on this tab across concurrent callers/sessions so
    /// `@eN` DOM refs, navigations, and screenshot masking cannot interleave.
    func withAgentActionLock<T>(_ body: () async -> T) async -> T {
        if agentActionLockHeld {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                agentActionLockWaiters.append(cont)
            }
        }
        agentActionLockHeld = true
        defer {
            agentActionRevoked = false
            if !agentActionLockWaiters.isEmpty {
                let next = agentActionLockWaiters.removeFirst()
                next.resume()
            } else {
                agentActionLockHeld = false
                let drained = onAgentActionsDrained
                onAgentActionsDrained = nil
                drained?()
            }
        }
        return await body()
    }

    /// Begins an independent agent block for `reason` and returns a token that releases only
    /// this entry when passed to `endAgentBlock(_:)`. Releasing one reason never clears others.
    @discardableResult
    func beginAgentBlock(_ reason: AgentBlockReason, ownerID: UUID? = nil) -> AgentBlockToken {
        let token = AgentBlockToken(id: UUID(), reason: reason)
        guard !isClosed else { return token }
        agentBlocks[token.id] = AgentBlockEntry(token: token, ownerID: ownerID)
        agentBlockEpoch &+= 1
        userResumedWhileBlocked = false
        if reason == .authentication {
            needsPostAuthCleanup = true
            consoleEpoch &+= 1
            handoff?.armedAt = nil
        } else if reason == .humanControl {
            handoff?.armedAt = nil
        }
        refreshAgentControl()
        objectWillChange.send()
        return token
    }

    /// Releases only the block represented by `token`; all other active blocks remain in force.
    func endAgentBlock(_ token: AgentBlockToken) {
        guard let removed = agentBlocks.removeValue(forKey: token.id) else { return }
        agentBlockEpoch &+= 1
        if userPauseBlockToken == token {
            userPauseBlockToken = nil
            isPausedByUser = false
        }
        if handoffBlockToken == token {
            handoffBlockToken = nil
        }
        if authControlBlockToken == token {
            authControlBlockToken = nil
        }
        if removed.token.reason == .authentication, !isAuthBlocked {
            performPostAuthCleanup()
        }
        drainPauseWaitersIfUnblocked()
        refreshAgentControl()
        objectWillChange.send()
    }

    private func drainPauseWaitersIfUnblocked() {
        guard !isAgentBlocked, userResumedWhileBlocked else { return }
        userResumedWhileBlocked = false
        let waiters = pauseWaiters
        pauseWaiters.removeAll()
        for entry in waiters {
            entry.cont.resume(returning: true)
        }
    }

    /// Whether an incoming RPC action from `ownerID` must be refused immediately rather than
    /// waiting for a same-session user pause to resume.
    func shouldRefuseImmediately(for ownerID: UUID, action: String, isSecondarySession: Bool) -> Bool {
        guard isAgentBlocked else { return false }
        if settings.loginPaused || isAuthBlocked || isAgentBlocked(for: .extensionPopover) || isAgentBlocked(for: .permissionPrompt) {
            return true
        }
        if isSecondarySession {
            return true
        }
        if let handoffOwner = humanHandoffOwnerID, handoffOwner != ownerID {
            return true
        }
        if agentBlocks.values.contains(where: { $0.ownerID != nil && $0.ownerID != ownerID }) {
            return true
        }
        return false
    }

    func agentBlockedResult(for action: String? = nil) -> [String: Any] {
        if settings.loginPaused { return PCodeBrowserAuthHandoff.blocked }
        let reasons = activeAgentBlockReasons.map(\.rawValue).sorted()
        let reasonList = reasons.isEmpty ? "paused" : reasons.joined(separator: ", ")
        let verb = action.map { "Refused `\($0)`: " } ?? ""
        return [
            "ok": false,
            "blocked": true,
            "block_reasons": reasons,
            "error": "\(verb)Tab is blocked for agent access (\(reasonList)).",
        ]
    }

    private func performPostAuthCleanup() {
        needsPostAuthCleanup = false
        consoleEpoch &+= 1
        clearConsole()
        activity.clear()
        scheduleBridgeStateReset()
    }

    private func scheduleBridgeStateReset() {
        guard !isClosed, _webView != nil else { return }
        let previous = pendingBridgeResetTask
        pendingBridgeResetTask = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, !self.isClosed else { return }
            _ = await self.evalBridge(
                "window.__pcodeBrowser && window.__pcodeBrowser.resetAgentState ? window.__pcodeBrowser.resetAgentState() : {ok: true}",
                arguments: [:]
            )
        }
    }

    func awaitPendingBridgeStateReset() async {
        while let task = pendingBridgeResetTask {
            await task.value
            if pendingBridgeResetTask == task {
                pendingBridgeResetTask = nil
                break
            }
        }
    }

    func takeControl(reason: String? = nil) {
        guard !isClosed else { return }
        userResumedWhileBlocked = false
        isPausedByUser = true
        if let reason {
            humanHandoffReason = reason
        } else if humanHandoffReason == nil {
            humanHandoffReason = "Paused by you. Interact with the page, then click Resume Agent."
        }
    }

    /// Upgrades an existing pause or handoff to hold an `.authentication` block without
    /// altering the active banner text. Released automatically when the pause/handoff exits.
    func ensureAuthBlock() {
        guard !isClosed, authControlBlockToken == nil else { return }
        authControlBlockToken = beginAgentBlock(.authentication)
    }

    /// Pauses for credential fill: holds an `.authentication` block so console output during
    /// fill is suppressed and post-auth cleanup runs when exited, and enters user-control pause
    /// when no active handoff banner is already shown (or when `preserveHandoff` is false).
    func beginAuthControl(reason: String, preserveHandoff: Bool = false) {
        guard !isClosed else { return }
        if !preserveHandoff || !isWaitingForHuman {
            takeControl(reason: reason)
        }
        ensureAuthBlock()
    }

    func resumeAgent() {
        guard !settings.loginPaused else { return }
        let wasAuth = isAuthBlocked || needsPostAuthCleanup
        let hadBlocks = isAgentBlocked
        isWaitingForHuman = false
        isPausedByUser = false
        humanHandoffReason = nil
        // Explicit Resume clears human-control and auth blocks, but never clears independent
        // non-user blocks such as an open extension popover or permission prompt.
        agentBlocks = agentBlocks.filter { _, entry in
            entry.token.reason != .humanControl && entry.token.reason != .authentication
        }
        userPauseBlockToken = nil
        handoffBlockToken = nil
        authControlBlockToken = nil
        if hadBlocks { agentBlockEpoch &+= 1 }
        if wasAuth {
            performPostAuthCleanup()
        }
        if let cont = humanContinuation {
            humanContinuation = nil
            humanHandoffOwnerID = nil
            cont.resume(returning: "resumed")
        }
        userResumedWhileBlocked = true
        drainPauseWaitersIfUnblocked()
        refreshAgentControl()
        objectWillChange.send()
    }

    /// Fail-closed reset of all pause/handoff state when a tab leaves a store (e.g., detaching
    /// to Global Browser): any lingering handoff/waiter is cancelled, never resumed.
    func clearPauseState() {
        if #available(macOS 15.4, *) {
            if !settings.isBitwardenIsolated {
                PCodeBitwardenBrowser.shared.end(sourceID: id)
            }
            (extensionWindow as? PCodeBrowserExtensionWindow)?.dismissPopup(for: self)
        }
        if settings.isManualSignInSource(id) {
            settings.setManualSignIn(false, source: id)
        }
        if settings.loginBoundary?.source === self { settings.loginBoundary?.stop() }
        let wasAuth = isAuthBlocked || needsPostAuthCleanup
        let hadBlocks = isAgentBlocked
        extensionPageBlock = nil
        agentBlocks.removeAll()
        userPauseBlockToken = nil
        handoffBlockToken = nil
        authControlBlockToken = nil
        userResumedWhileBlocked = false
        needsPostAuthCleanup = false
        isWaitingForHuman = false
        isPausedByUser = false
        humanHandoffReason = nil
        if hadBlocks { agentBlockEpoch &+= 1 }
        if wasAuth {
            performPostAuthCleanup()
        }
        // Keep the agent gated if this tab is still showing an extension's own page.
        if !isClosed, isExtensionPageWebView || PCodeBrowserExtensions.isExtensionPage(_webView?.url ?? committedURL) {
            extensionPageBlock = beginAgentBlock(.extensionPopover)
        }
        if let cont = humanContinuation {
            humanContinuation = nil
            humanHandoffOwnerID = nil
            cont.resume(returning: "cancelled")
        }
        let waiters = pauseWaiters
        pauseWaiters.removeAll()
        for entry in waiters {
            entry.cont.resume(returning: false)
        }
        refreshAgentControl()
        objectWillChange.send()
    }

    func cancelHumanHandoff() {
        let wasAuth = isAuthBlocked || needsPostAuthCleanup
        let wasWaitingForHuman = isWaitingForHuman
        isWaitingForHuman = false
        // Rejecting an agent-initiated handoff must not silently clear an explicit user pause
        // or independent blocks held by other owners (e.g. extension popover, permission prompt).
        if !wasWaitingForHuman {
            isPausedByUser = false
            humanHandoffReason = nil
        } else if !isPausedByUser {
            humanHandoffReason = nil
        } else {
            humanHandoffReason = "Paused by you. Interact with the page, then click Resume Agent."
        }
        if !isWaitingForHuman, !isPausedByUser, let token = authControlBlockToken {
            authControlBlockToken = nil
            if agentBlocks.removeValue(forKey: token.id) != nil {
                agentBlockEpoch &+= 1
            }
        }
        if wasAuth && !isAuthBlocked {
            performPostAuthCleanup()
        }
        if let cont = humanContinuation {
            humanContinuation = nil
            humanHandoffOwnerID = nil
            cont.resume(returning: "cancelled")
        }
        if !isAgentBlocked {
            userResumedWhileBlocked = false
            let waiters = pauseWaiters
            pauseWaiters.removeAll()
            for entry in waiters {
                entry.cont.resume(returning: false)
            }
        }
        refreshAgentControl()
        objectWillChange.send()
    }

    /// Cancels only the handoff and pause waiters belonging to `ownerID` (e.g., when a
    /// session disables `/browser off` or closes), never clearing `isPausedByUser` or
    /// another session's handoff or independent block on a shared pinned tab.
    func cancelOwnedHandoffs(ownerID: UUID) {
        let wasAuth = isAuthBlocked || needsPostAuthCleanup
        let beforeCount = agentBlocks.count
        if humanHandoffOwnerID == ownerID {
            isWaitingForHuman = false
            humanHandoffOwnerID = nil
            if !isPausedByUser {
                humanHandoffReason = nil
            }
            if let cont = humanContinuation {
                humanContinuation = nil
                cont.resume(returning: "cancelled")
            }
        }
        agentBlocks = agentBlocks.filter { _, entry in entry.ownerID != ownerID }
        if !isWaitingForHuman, !isPausedByUser, let token = authControlBlockToken {
            authControlBlockToken = nil
            agentBlocks.removeValue(forKey: token.id)
        }
        if agentBlocks.count != beforeCount { agentBlockEpoch &+= 1 }
        if wasAuth && !isAuthBlocked {
            performPostAuthCleanup()
        }
        var remaining: [(ownerID: UUID?, cont: CheckedContinuation<Bool, Never>)] = []
        var cancelled: [CheckedContinuation<Bool, Never>] = []
        for entry in pauseWaiters {
            if entry.ownerID == ownerID {
                cancelled.append(entry.cont)
            } else {
                remaining.append(entry)
            }
        }
        pauseWaiters = remaining
        for cont in cancelled {
            cont.resume(returning: false)
        }
        drainPauseWaitersIfUnblocked()
        refreshAgentControl()
        objectWillChange.send()
    }

    /// Suspends until this tab is resumed (`true`) or cancelled/closed (`false`).
    func waitForResume(ownerID: UUID? = nil) async -> Bool {
        guard !isClosed else { return false }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            pauseWaiters.append((ownerID: ownerID, cont: cont))
        }
    }

    /// Suspends until the user resumes (`"resumed"`), cancels (`"cancelled"`), or another
    /// handoff supersedes this one (`"superseded"`).
    func requestHumanHandoff(reason: String, ownerID: UUID? = nil, details: Handoff = Handoff()) async -> String {
        guard !isClosed else { return "cancelled" }
        _ = webView
        if let existing = humanContinuation {
            humanContinuation = nil
            humanHandoffOwnerID = nil
            existing.resume(returning: "superseded")
        }
        if let oldToken = handoffBlockToken {
            handoffBlockToken = nil
            agentBlocks.removeValue(forKey: oldToken.id)
        }
        userResumedWhileBlocked = false
        let blockReason: AgentBlockReason = details.kind == .login ? .authentication : .humanControl
        let token = AgentBlockToken(id: UUID(), reason: blockReason)
        handoffBlockToken = token
        agentBlocks[token.id] = AgentBlockEntry(token: token, ownerID: ownerID)
        agentBlockEpoch &+= 1
        if blockReason == .authentication {
            needsPostAuthCleanup = true
            consoleEpoch &+= 1
        }
        handoff = details
        isWaitingForHuman = true
        humanHandoffOwnerID = ownerID
        humanHandoffReason = reason
        refreshAgentControl()
        objectWillChange.send()
        return await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
            self.humanContinuation = cont
        }
    }

    var canOfferNavigationResume: Bool {
        isWaitingForHuman && !isPausedByUser && !isAuthBlocked
            && !isAgentBlocked(for: .extensionPopover) && !isAgentBlocked(for: .permissionPrompt)
            && agentBlocks.keys.allSatisfy { $0 == handoffBlockToken?.id }
            && !pageHasLoginForm && handoff?.resumeOnNavigation == true
    }

    var resumeOnNavigation: Bool {
        get { canOfferNavigationResume && handoff?.armedAt != nil }
        set {
            let arm = canOfferNavigationResume && newValue && !webView.isLoading
            handoff?.armedAt = arm ? ProcessInfo.processInfo.systemUptime : nil
            handoff?.destination = nil
            handoff?.committedNavigation = nil
        }
    }

    // WebKit can classify synthetic activations as links or submissions. Require a recent
    // native interaction in the page after opt-in, not just the reported navigation type.
    private var recentPageInput: Bool {
        guard let armedAt = handoff?.armedAt, let event = NSApp.currentEvent,
              let window = webView.window, event.window === window, event.timestamp > armedAt,
              ProcessInfo.processInfo.systemUptime - event.timestamp < 1 else { return false }
        switch event.type {
        case .leftMouseUp, .leftMouseDown:
            return webView.bounds.contains(webView.convert(event.locationInWindow, from: nil))
        case .keyDown, .keyUp:
            return (window.firstResponder as? NSView)?.isDescendant(of: webView) == true
        default:
            return false
        }
    }

    func expectHandoffNavigation(_ action: WKNavigationAction) {
        guard resumeOnNavigation else { return }
        guard recentPageInput, action.sourceFrame.isMainFrame, action.targetFrame?.isMainFrame == true,
              action.navigationType == .linkActivated || action.navigationType == .formSubmitted,
              !action.shouldPerformDownload, let source = committedURL, let target = action.request.url,
              Handoff.matchesTransition(from: source, to: target) else {
            resumeOnNavigation = false
            return
        }
        handoff?.destination = target
    }
}
