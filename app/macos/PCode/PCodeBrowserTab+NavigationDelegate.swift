import AppKit
import Foundation
import WebKit

// MARK: - WKNavigationDelegate

extension PCodeBrowserTab: WKNavigationDelegate {
    nonisolated func webView(
        _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
        MainActor.assumeIsolated {
            let policy = PCodeBrowserDownloads.policy(for: navigationResponse)
            if self.settings.isBitwardenIsolated, policy == .download {
                decisionHandler(.cancel)
                return
            }
            if webView === self._webView, navigationResponse.isForMainFrame {
                self.pendingMainFrameResponse = policy == .allow
                    ? PCodeBrowserPDF.ResponseInfo(response: navigationResponse.response)
                    : nil
                if policy != .allow {
                    self.syncContentBlocking(for: self.contentBlockingURL, reloadIfChanged: false)
                }
            }
            decisionHandler(policy)
        }
    }

    nonisolated func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        MainActor.assumeIsolated {
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            let policy = self.downloadPolicy(isMainFrame: isMainFrame, in: webView)
            self.downloads.start(download, triggeredByAgent: policy.triggeredByAgent, allowAutoSave: policy.allowAutoSave)
        }
    }

    nonisolated func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        MainActor.assumeIsolated {
            let policy = self.downloadPolicy(isMainFrame: navigationResponse.isForMainFrame, in: webView)
            self.downloads.start(download, triggeredByAgent: policy.triggeredByAgent, allowAutoSave: policy.allowAutoSave)
        }
    }

    /// Trusted-sites gate for navigations the agent causes. Only the main frame is checked;
    /// subframes load freely. WebKit's own `request.url` is what gets checked, so a URL the
    /// agent wrote can't parse one way here and another way in WebKit.
    nonisolated func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        MainActor.assumeIsolated {
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            let url = navigationAction.request.url
            let isExternal = url.map(Self.isExternalAppURL) ?? false
            if self.settings.isBitwardenIsolated && navigationAction.shouldPerformDownload {
                decisionHandler(.cancel)
                return
            }
            if self.settings.isReviewBrowser {
                guard isMainFrame,
                      navigationAction.navigationType != .formSubmitted, navigationAction.navigationType != .formResubmitted,
                      self.settings.reviewBoundary?.allowsReviewLoad(navigationAction.request) == true else {
                    if isMainFrame { self.settings.reviewBoundary?.reviewNavigationBlocked() }
                    decisionHandler(.cancel)
                    return
                }
            }
            if isMainFrame {
                self.expectHandoffNavigation(navigationAction)
                let byUser = self.takeUserLoad(navigationAction)
                    || (self.userLoadInFlight && navigationAction.navigationType == .other)
                if webView === self._webView, !self.isClosed, let url,
                   PCodeBrowserExtensions.isExtensionPage(url),
                   self.requiredExtensionContext(for: url) == nil {
                    decisionHandler(.cancel)
                    return
                }
                if webView === self._webView, !self.isClosed, let url, !isExternal, self.needsWebViewSwap(for: url) {
                    // Crossing between an extension's own pages and ordinary pages requires
                    // swapping the web view. Never swap for an agent-driven navigation.
                    let maySwap = byUser || (!self.agentIsActing && (self.isExtensionPageWebView || !self.openedByAgent))
                    decisionHandler(.cancel)
                    if maySwap {
                        if PCodeBrowserExtensions.isExtensionPage(url) {
                            self.syncExtensionPageBlock(for: url)
                        }
                        self.prepareWebView(for: url)
                        self.pendingUserLoad = .load(url)
                        _ = self.webView.load(navigationAction.request)
                    }
                    return
                }
                self.mainFrameNavigationByUser = byUser
                if byUser {
                    // The user's own load from the chrome (or its server redirect): never gated,
                    // kept in history. External app links (slack://, okta-verify://, etc.) still
                    // hand off to macOS instead of failing inside WebKit with -1002.
                    self.openedByAgent = false
                    self.mainFrameNavigationByAgent = false
                    if isExternal, let url {
                        self.userLoadInFlight = false
                        decisionHandler(.cancel)
                        if !self.isClosed {
                            self.handleExternalAppURL(
                                url,
                                navigationAction: navigationAction,
                                in: webView,
                                popup: nil,
                                alreadyApprovedByAgentGate: false
                            )
                        }
                        return
                    }
                    self.userLoadInFlight = true
                    if !self.isClosed && !navigationAction.shouldPerformDownload && navigationAction.targetFrame?.isMainFrame == true {
                        self.syncContentBlocking(for: url, reloadIfChanged: false)
                    }
                    decisionHandler(self.isClosed ? .cancel : (navigationAction.shouldPerformDownload ? .download : .allow))
                    return
                }
                self.userLoadInFlight = false
                self.mainFrameNavigationByAgent = self.agentIsActing || self.openedByAgent
            }
            self.decideNavigation(navigationAction, in: webView, popup: nil, decisionHandler: decisionHandler)
        }
    }

    /// The origin of the frame that started a navigation, as a URL. `sourceFrame` is declared
    /// non-null but is nil for loads the app starts, so it is read without trusting that.
    static func initiatorOrigin(of navigationAction: WKNavigationAction) -> URL? {
        guard let frame = navigationAction.value(forKey: "sourceFrame") as? WKFrameInfo else { return nil }
        let origin = frame.securityOrigin
        guard !origin.host.isEmpty,
              let string = originString(scheme: origin.protocol, host: origin.host, port: origin.port)
        else { return nil }
        return URL(string: string)
    }

    /// Shared by this tab's web view and its popups (which act for the same tab and profile).
    /// Runs the trusted-sites gate when an agent action is active, and hands external app schemes
    /// (`slack://`, `com.okta.authenticator://`, `mailto:`, etc.) off to macOS even when triggered
    /// from a redirect or hidden iframe.
    func decideNavigation(
        _ navigationAction: WKNavigationAction,
        in webView: WKWebView,
        popup: PCodeBrowserPopupWindow?,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let policy: WKNavigationActionPolicy = navigationAction.shouldPerformDownload ? .download : .allow
        guard let url = navigationAction.request.url else {
            decisionHandler(policy)
            return
        }
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let isExternal = Self.isExternalAppURL(url)
        guard isMainFrame || isExternal else {
            decisionHandler(policy)
            return
        }
        let initiatorOrigin = Self.initiatorOrigin(of: navigationAction)
        if let check = agentNavigationGate?(url, initiatorOrigin) {
            pendingNavigationChecks += 1
            Task { @MainActor [weak self] in
                let allowed = await check.value
                guard let self else {
                    decisionHandler(.cancel)
                    return
                }
                self.pendingNavigationChecks = max(0, self.pendingNavigationChecks - 1)
                if !allowed {
                    // An agent `navigate` waiting on this load ends now with the block, rather
                    // than on a timeout (WebKit doesn't always report a policy cancel).
                    let effective = PCodeBrowserTrust.trustURL(for: url, origin: initiatorOrigin)
                    let host = PCodeInspectorBrowserStore.trustKey(for: effective)
                    self.resolveNavigation(.failure(BrowserError.blockedByUser(host)))
                    decisionHandler(.cancel)
                    return
                }
                if self.isClosed {
                    decisionHandler(.cancel)
                    return
                }
                if isExternal {
                    decisionHandler(.cancel)
                    self.handleExternalAppURL(
                        url,
                        navigationAction: navigationAction,
                        in: webView,
                        popup: popup,
                        alreadyApprovedByAgentGate: true
                    )
                } else {
                    if navigationAction.targetFrame?.isMainFrame == true && policy == .allow {
                        if let popup {
                            self.syncPopupContentBlocking(popup, for: url, reloadIfChanged: false)
                        } else {
                            self.syncContentBlocking(for: url, reloadIfChanged: false)
                        }
                    }
                    decisionHandler(policy)
                }
            }
            return
        }
        if isExternal {
            decisionHandler(.cancel)
            if !isClosed {
                // If an agent action is active and `agentNavigationGate` returned nil above,
                // the trusted-sites gate already approved this scheme in the current scope.
                handleExternalAppURL(
                    url,
                    navigationAction: navigationAction,
                    in: webView,
                    popup: popup,
                    alreadyApprovedByAgentGate: agentIsActing
                )
            }
            return
        }
        if navigationAction.targetFrame?.isMainFrame == true && policy == .allow && !isClosed {
            if let popup {
                syncPopupContentBlocking(popup, for: url, reloadIfChanged: false)
            } else {
                syncContentBlocking(for: url, reloadIfChanged: false)
            }
        }
        decisionHandler(policy)
    }

    nonisolated func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        MainActor.assumeIsolated {
            self.handleAuthenticationChallenge(challenge, completionHandler: completionHandler)
        }
    }

    /// Resolves TLS client certificates (e.g. Okta Device Trust / mTLS) from the macOS Keychain
    /// off the main thread because WKWebView's `.performDefaultHandling` does not pick client
    /// identities automatically. Every other challenge (including server trust) stays on
    /// `.performDefaultHandling`.
    func handleAuthenticationChallenge(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodClientCertificate,
              challenge.previousFailureCount == 0
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let host = space.host
        let distinguishedNames = space.distinguishedNames
        let resolver = clientCertificateResolver
        Task.detached(priority: .userInitiated) {
            let credential = resolver(host, distinguishedNames)
            await MainActor.run {
                if let credential {
                    completionHandler(.useCredential, credential)
                } else {
                    completionHandler(.performDefaultHandling, nil)
                }
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            if webView === self._webView {
                self.clearNavigationError()
                self.settings.reviewBoundary?.reviewLoadStarted()
                self.pendingMainFrameResponse = nil
            }
            self.markUsed()
        }
        Task { @MainActor in
            self.syncNavigationState()
        }
    }

    nonisolated func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            if webView === self._webView {
                self.syncContentBlocking(for: webView.url, reloadIfChanged: false)
                if !self.isAuthBlocked { self.activity.redirect() }
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // Synchronously, before the new document's subframes can register (every registered
        // frame belonged to the old page), and before another navigation can commit (so the
        // URL and agent flag recorded in history are this navigation's).
        let (url, byAgent) = MainActor.assumeIsolated {
            self.cancelUpload()
            self.clearFrameRegistry()
            // "Don't allow more dialogs" lasts for that page only, as does Don't Allow for media.
            let viewKey = ObjectIdentifier(webView)
            self.suppressedDialogViews.remove(viewKey)
            self.deniedMediaRequests[viewKey] = nil
            self.pagePrintGuards[viewKey] = nil
            if webView === self._webView { self.notificationsAllowedOnPage = nil }
            self.userLoadInFlight = false
            self.committedURL = webView.url
            self.documentCommittedAt = Date()
            if webView === self._webView {
                self.clearNavigationError()
                self.consoleEpoch &+= 1
                if !self.consoleEntries.isEmpty {
                    self.consoleEntries.removeAll()
                }
                self.committedMainFrameResponse = self.pendingMainFrameResponse
                self.pendingMainFrameResponse = nil
                self.applySavedZoom(webView)
                self.reapplyAudioMuteIfNeeded(to: webView)
                // The old document's pagehide report can arrive late (or never, across a
                // process swap); the new one's frames can't have reported yet.
                self.clearPictureInPictureVideos()
                self.syncContentBlocking(for: webView.url, reloadIfChanged: false)
                self.syncExtensionPageBlock(for: webView.url)
            }
            self.resetPageTools()
            if self.resumeOnNavigation {
                if let url = webView.url, url == self.handoff?.destination {
                    self.handoff?.committedNavigation = navigation
                } else {
                    self.resumeOnNavigation = false
                }
            }
            let byAgent = self.mainFrameNavigationByAgent
                || (self.agentIsActing && !self.mainFrameNavigationByUser)
            if !self.isAuthBlocked { self.activity.navigation(byAgent: byAgent) }
            self.committedPageByAgent = byAgent
            return (webView.url, byAgent)
        }
        Task { @MainActor in
            // A tab closed since: nothing to show, and nothing goes into history.
            guard !self.isClosed else { return }
            self.syncNavigationState()
            self.recordCommittedPage(url, byAgent: byAgent)
            if !byAgent { self.endAgentControlLinger() }
            // A ring on a new document would point at something that's gone; keep the caption.
            if self.agentMark?.rect != nil { self.agentMark?.rect = nil }
            // A new document: any picker or fill status belongs to the old page.
            self.pageHasLoginForm = false
            self.onDocumentCommitted?(url)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.syncNavigationState()
            // The title may match the previous page's, in which case it never changed.
            self.updateRecordedTitle()
            self.resolveNavigation(.success(()), matching: navigation)
            if self.resumeOnNavigation, let navigation, navigation === self.handoff?.committedNavigation,
               let url = webView.url, url == self.handoff?.destination, !webView.isLoading,
               self.handoff?.stillAllowed() == true {
                // Opt-in permits a native login-shape check only. No page content goes to
                // the agent, and a failed check or changed navigation leaves control here.
                let form = await self.describeLoginForm()
                guard self.resumeOnNavigation, navigation === self.handoff?.committedNavigation,
                      self.handoff?.stillAllowed() == true, !webView.isLoading, webView.url == url,
                      form.pageURL == url, !form.opaqueOrigin, !form.hasFillableFields else { return }
                self.resumeAgent()
            }
            if !self.isPausedOrWaiting && self.detectsLoginForms() {
                await self.refreshLoginFormState()
            }
            await self.loadNativePDFIfNeeded(webView)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        MainActor.assumeIsolated {
            if webView === self._webView && !self.isClosed {
                self.recordNavigationError(nsError, in: webView, isProvisional: false)
            }
            self.userLoadInFlight = false
        }
        Task { @MainActor in
            self.syncNavigationState()
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            self.resolveNavigation(.failure(error), matching: navigation)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        MainActor.assumeIsolated {
            if webView === self._webView {
                self.pendingMainFrameResponse = nil
                self.syncContentBlocking(for: self.contentBlockingURL, reloadIfChanged: false)
                self.syncExtensionPageBlock(for: webView.url)
                if !self.isClosed {
                    self.recordNavigationError(nsError, in: webView, isProvisional: true)
                }
            }
            self.userLoadInFlight = false
        }
        Task { @MainActor in
            self.syncNavigationState()
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            self.resolveNavigation(.failure(error), matching: navigation)
        }
    }

    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor in
            self.isPictureInPictureActive = false
            // A crashed process sends no `pagehide`, so its frames can't report their videos gone.
            if webView === self._webView { self.clearPictureInPictureVideos() }
            self.resolveNavigation(.failure(BrowserError.contentProcessTerminated))
        }
    }
}
