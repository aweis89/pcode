import AppKit
import Foundation
import WebKit

// MARK: - WKUIDelegate (OAuth / target="_blank" popups)

extension BrowserTab: WKUIDelegate {
    nonisolated func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        MainActor.assumeIsolated {
            guard !self.isClosed, !self.settings.isReviewBrowser else { return nil }

            if let url = navigationAction.request.url,
               BrowserExtensions.isExtensionPage(url),
               self.requiredExtensionContext(for: url) == nil {
                return nil
            }

            // External app links (`window.open("slack://...")`, `<a target="_blank" href="com.okta.authenticator://...">`)
            // hand off directly instead of opening a dead blank popup window. Pass `popup: nil`
            // because `webView` is the opener, never a redirect-only popup to auto-close.
            if let url = navigationAction.request.url, Self.isExternalAppURL(url) {
                self.decideNavigation(navigationAction, in: webView, popup: nil) { _ in }
                return nil
            }

            // New-window requests from this tab's page to an http(s) URL without a size
            // (`<a target="_blank">`, or `window.open(url)` as Okta tiles use) open in a new
            // tab, like Safari. The tab's web view is built from WebKit's `configuration`, so
            // the opener keeps a live handle and WebKit loads the request itself (form POSTs
            // included). Sized `window.open` calls are OAuth-style popups, and an empty URL
            // means the opener will script the new window, so both get a child window sharing
            // this WKWebViewConfiguration and WKWebsiteDataStore, as do requests from inside a
            // popup. While the agent acts, link clicks stay in-pane so they remain under this
            // tab's trusted-sites gate.
            if navigationAction.targetFrame == nil,
               windowFeatures.width == nil,
               windowFeatures.height == nil,
               let url = navigationAction.request.url,
               let scheme = url.scheme?.lowercased(),
               (scheme == "http" || scheme == "https")
            {
                if webView === self._webView, !self.agentIsActing,
                   let opened = self.openInNewTab?(configuration)
                {
                    return opened
                }
                if navigationAction.navigationType == .linkActivated {
                    webView.load(navigationAction.request)
                    return nil
                }
            }

            // Give popups their own WKUserContentController so content-blocking state on the
            // opener tab and popup stay independent, except for extension-page popups whose
            // WebKit-provided controller must stay intact.
            let isExtensionTarget = self.isExtensionPageWebView
                || BrowserExtensions.isExtensionPage(navigationAction.request.url)
            if !isExtensionTarget {
                configuration.userContentController = WKUserContentController()
                BrowserAdaptiveDark.isolatePreferences(of: configuration)
            }
            let openerPopup = webView === self._webView ? nil : self.popups.first { $0.webView === webView }
            let openerByAgent = self.hasRecentAgentActivity()
                || (openerPopup?.isAgentAssociated ?? self.committedPageByAgent)
            let popup = BrowserPopupWindow(
                configuration: configuration,
                windowFeatures: windowFeatures,
                openerWindow: webView.window ?? self._webView?.window,
                uiDelegate: self,
                openedByAgent: openerByAgent,
                inspectable: !self.settings.isBitwardenIsolated,
                makeGate: { [weak self] popup in
                    PopupNavigationGate(tab: self, popup: popup)
                },
                onOpenInBrowser: { [weak self] url in
                    _ = self?.externalURLOpener(url)
                },
                onOpenInSafari: { [weak self] url in
                    self?.safariURLOpener(url) ?? BrowserPasskey.openInSafari(url)
                },
                onPrint: { [weak self] popupWebView in
                    self?.printWebView(popupWebView, frame: nil, initiatedByPage: false) ?? false
                },
                isPasskeySuppressed: { [weak self] isAgentAssociated in
                    guard let self else { return true }
                    return self.isClosed || (self.isAuthBlocked && !self.canOfferPasskeyHelp)
                        || (isAgentAssociated && self.agentIsActing)
                },
                onClose: { [weak self] popup in
                    self?.removePopup(popup, closeWindow: false)
                }
            )
            self.popups.append(popup)
            if !isExtensionTarget, !self.settings.isBitwardenIsolated {
                popup.adaptiveDark.attach(to: popup.webView, settings: self.settings)
            }
            self.syncPopupContentBlocking(popup, for: navigationAction.request.url, reloadIfChanged: false)
            popup.show()
            return popup.webView
        }
    }

    nonisolated func webViewDidClose(_ webView: WKWebView) {
        Task { @MainActor in
            if let popup = self.popups.first(where: { $0.webView === webView }) {
                self.removePopup(popup, closeWindow: true)
            }
        }
    }

    /// WebKit private `WKUIDelegatePrivate` callback invoked when a video in `webView` enters or
    /// leaves Picture-in-Picture. Scoped to this tab's own view so popup PiP doesn't clobber it.
    @objc(_webView:hasVideoInPictureInPictureDidChange:)
    nonisolated func _webView(_ webView: WKWebView, hasVideoInPictureInPictureDidChange hasVideo: Bool) {
        Task { @MainActor [weak self] in
            guard let self, webView === self._webView, self.isPictureInPictureActive != hasVideo else { return }
            self.isPictureInPictureActive = hasVideo
        }
    }

    /// WebKit private `WKUIDelegatePrivate` callback sent when the user clicks the PiP window's
    /// return button (`pipShouldClose:`; its close button pauses instead and never sends this).
    /// WebKit animates the video back into this view, which only works when it's on screen, so
    /// ask the workspace to show this tab first, as Safari does.
    @objc(_webViewFullscreenMayReturnToInline:)
    nonisolated func _webViewFullscreenMayReturnToInline(_ webView: WKWebView) {
        let request: @MainActor () -> Void = { [weak self] in
            guard let self, webView === self._webView, self.isPictureInPictureActive else { return }
            NotificationCenter.default.post(name: Self.pictureInPictureReturnRequest, object: self)
        }
        // On the main thread already: post now, before WebKit asks for the inline frame.
        if Thread.isMainThread {
            MainActor.assumeIsolated(request)
        } else {
            Task { @MainActor in request() }
        }
    }

    /// WebKit private `WKUIDelegatePrivate` callback invoked by a page's `window.print()`.
    /// WebKit waits on `completionHandler` before resuming script execution.
    @objc(_webView:printFrame:pdfFirstPageSize:completionHandler:)
    nonisolated func _webView(
        _ webView: WKWebView,
        printFrame frame: AnyObject,
        pdfFirstPageSize: CGSize,
        completionHandler: @escaping () -> Void
    ) {
        MainActor.assumeIsolated {
            var completed = false
            let finish = {
                guard !completed else { return }
                completed = true
                completionHandler()
            }
            _ = self.printWebView(webView, frame: frame, initiatedByPage: true) { _ in
                finish()
            }
        }
    }

    /// Legacy 2-argument `WKUIDelegatePrivate` print callback for WebKit builds that invoke it
    /// instead of `_webView:printFrame:pdfFirstPageSize:completionHandler:`.
    @objc(_webView:printFrame:)
    nonisolated func _webView(_ webView: WKWebView, printFrame frame: AnyObject) {
        MainActor.assumeIsolated {
            _ = self.printWebView(webView, frame: frame, initiatedByPage: true)
        }
    }

    // MARK: External App Handoff (slack://, com.okta.authenticator://, mailto:, ...)

    private func externalAppName(for appURL: URL) -> String {
        let name = FileManager.default.displayName(atPath: appURL.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    private func externalAppSource(for navigationAction: WKNavigationAction, in webView: WKWebView) -> (key: String?, display: String) {
        let sourceFrame = navigationAction.value(forKey: "sourceFrame") as? WKFrameInfo
        let originURL: URL?
        if let sourceFrame {
            // Trust only the initiating frame's security origin: if a sandboxed iframe has an
            // opaque origin (`host == ""`), never fall back to the top-level `webView.url`,
            // which would spoof the top site's host and inherit its "Always allow" grant.
            let origin = sourceFrame.securityOrigin
            if !origin.host.isEmpty,
               let string = Self.originString(scheme: origin.protocol, host: origin.host, port: origin.port)
            {
                originURL = URL(string: string)
            } else {
                originURL = nil
            }
        } else {
            originURL = webView.url
        }
        return externalAppSource(for: originURL)
    }

    private func externalAppSource(for originURL: URL?) -> (key: String?, display: String) {
        if let originURL,
           let scheme = originURL.scheme?.lowercased(),
           scheme == "http" || scheme == "https",
           let host = originURL.host, !host.isEmpty
        {
            let port = originURL.port ?? 0
            let key = Self.originString(scheme: scheme, host: host, port: port) ?? host.lowercased()
            let display = key.hasPrefix("https://") ? String(key.dropFirst("https://".count)) : key
            return (key, display)
        }
        return (nil, "This page")
    }

    /// Hands a non-WebKit URL clicked in a native overlay (such as the PDF viewer) to macOS
    /// through the same external-app confirmation sheet used for WebKit navigations.
    func handleExternalAppURL(_ url: URL, from window: NSWindow? = nil) {
        guard !isClosed, Self.isExternalAppURL(url) else { return }
        handleExternalAppURL(
            url,
            source: externalAppSource(for: committedURL ?? _webView?.url),
            webView: _webView,
            sourceWindow: window,
            popup: nil,
            isMainTabMainFrame: false,
            alreadyApprovedByAgentGate: false
        )
    }

    /// Hands a non-WebKit URL (`slack://`, `com.okta.authenticator://`, `mailto:`, etc.) to macOS
    /// after confirming with the user (or immediately if already approved for this site & scheme
    /// or via the agent's trusted-sites gate). Closes a redirect-only popup that never committed
    /// an http(s) document once the handoff finishes.
    func handleExternalAppURL(
        _ url: URL,
        navigationAction: WKNavigationAction,
        in webView: WKWebView,
        popup: BrowserPopupWindow?,
        alreadyApprovedByAgentGate: Bool
    ) {
        let source = externalAppSource(for: navigationAction, in: webView)
        let isMainTabMainFrame = popup == nil && webView === _webView && (navigationAction.targetFrame?.isMainFrame ?? false)
        handleExternalAppURL(
            url,
            source: source,
            webView: webView,
            sourceWindow: nil,
            popup: popup,
            isMainTabMainFrame: isMainTabMainFrame,
            alreadyApprovedByAgentGate: alreadyApprovedByAgentGate
        )
    }

    private func handleExternalAppURL(
        _ url: URL,
        source: (key: String?, display: String),
        webView: WKWebView?,
        sourceWindow: NSWindow?,
        popup: BrowserPopupWindow?,
        isMainTabMainFrame: Bool,
        alreadyApprovedByAgentGate: Bool
    ) {
        let scheme = url.scheme?.lowercased() ?? "unknown"
        guard let appURL = externalURLAppResolver(url) else {
            let message = "No installed app can open \"\(scheme):\" links."
            if let popup {
                popup.showMessage(message)
            } else {
                appendConsoleEntry(level: "warn", message: message)
            }
            return
        }
        let appName = externalAppName(for: appURL)
        let allowKey = source.key.map { "\($0)|\(scheme)" }
        let dedupeKey = "\(source.key ?? "opaque")|\(scheme)"

        if alreadyApprovedByAgentGate || (allowKey.map { allowedExternalApps.contains($0) } ?? false) {
            _ = externalURLOpener(url)
            if isMainTabMainFrame, activeNavigation != nil {
                resolveNavigation(.success(()))
            }
            if let popup, !popup.hasCommittedWebPage {
                removePopup(popup, closeWindow: true)
            }
            return
        }

        guard pendingExternalAppKeys.insert(dedupeKey).inserted else {
            if let popup, !popup.hasCommittedWebPage {
                removePopup(popup, closeWindow: true)
            }
            return
        }

        let previous = lastExternalAppTask
        let task = Task { @MainActor [weak self, weak webView, weak sourceWindow, weak popup] in
            if let previous {
                _ = await previous.value
            }
            guard let self else { return }
            defer { self.pendingExternalAppKeys.remove(dedupeKey) }
            guard !self.isClosed, !Task.isCancelled else { return }
            if let popup, !self.popups.contains(where: { $0 === popup }) {
                return
            }

            // Re-check allowlist in case an earlier queued prompt granted "Always allow".
            if let allowKey, self.allowedExternalApps.contains(allowKey) {
                _ = self.externalURLOpener(url)
                if let popup, !popup.hasCommittedWebPage {
                    self.removePopup(popup, closeWindow: true)
                }
                return
            }

            let targetWindow: NSWindow? = {
                if let w = sourceWindow, w.isVisible { return w }
                if let w = webView?.window, w.isVisible { return w }
                if let w = self._webView?.window, w.isVisible { return w }
                if let w = self.pdfView?.window, w.isVisible { return w }
                return nil
            }()

            let choice: ExternalAppChoice
            let promptBlock = self.beginAgentBlock(.permissionPrompt)
            defer { self.endAgentBlock(promptBlock) }
            if let customPrompt = self.externalAppPrompt {
                choice = await customPrompt(url, appName, source.display, targetWindow)
            } else if let targetWindow {
                choice = await self.presentExternalAppSheet(
                    appName: appName,
                    scheme: scheme,
                    source: source.display,
                    canAlwaysAllow: allowKey != nil,
                    on: targetWindow,
                    for: webView ?? self._webView
                )
            } else {
                choice = ExternalAppChoice(allow: false)
            }

            guard !self.isClosed, !Task.isCancelled else { return }
            if choice.allow {
                if choice.alwaysAllow, let allowKey {
                    self.allowedExternalApps.insert(allowKey)
                }
                _ = self.externalURLOpener(url)
            }
            if let popup, !popup.hasCommittedWebPage, self.popups.contains(where: { $0 === popup }) {
                self.removePopup(popup, closeWindow: true)
            }
        }
        lastExternalAppTask = task
    }

    private func presentExternalAppSheet(
        appName: String,
        scheme: String,
        source: String,
        canAlwaysAllow: Bool,
        on window: NSWindow,
        for webView: WKWebView?
    ) async -> ExternalAppChoice {
        await withCheckedContinuation { cont in
            let alert = NSAlert()
            alert.messageText = "Allow \(source) to open \(appName)?"
            alert.informativeText = "This will open a \"\(scheme):\" link in \(appName)."
            // Cancel is the default button (Return) so a stray keypress while typing can never
            // approve a background iframe or redirect launching an external app.
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Open \(appName)")
            alert.buttons[0].keyEquivalent = "\r"
            alert.buttons[1].keyEquivalent = ""
            if canAlwaysAllow {
                alert.showsSuppressionButton = true
                alert.suppressionButton?.title = "Always allow \(source) to open \(appName)"
            }
            self.trackDialog(alert.window, on: window, for: webView)
            alert.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated {
                    self.untrackDialog(alert.window)
                    let allowed = response == .alertSecondButtonReturn
                    let always = allowed && canAlwaysAllow && (alert.suppressionButton?.state == .on)
                    cont.resume(returning: ExternalAppChoice(allow: allowed, alwaysAllow: always))
                }
            }
        }
    }

    // MARK: Camera and microphone (getUserMedia)
    //
    // Who's asking comes from the requesting frame's security origin, never page data. A
    // remembered "Always Allow" (per profile and origin) grants at once; otherwise the user gets
    // one sheet per tab at a time, queued behind external-app prompts. While the agent acts on
    // this tab's page every request is denied, so a page can't stall it or get the camera
    // through it. Popups (a Meet window) are the human's and always ask.

    nonisolated func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
    ) {
        MainActor.assumeIsolated {
            let frameOrigin = frame.securityOrigin
            self.handleMediaCaptureRequest(
                origin: Self.originString(scheme: frameOrigin.protocol, host: frameOrigin.host, port: frameOrigin.port),
                request: BrowserMediaRequest(type),
                isMainFrame: frame.isMainFrame,
                in: webView,
                decisionHandler: decisionHandler
            )
        }
    }

    /// The decision behind the WebKit callback, with the origin already taken from the frame.
    func handleMediaCaptureRequest(
        origin: String?,
        request: BrowserMediaRequest?,
        isMainFrame: Bool,
        in webView: WKWebView,
        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
    ) {
        let viewID = ObjectIdentifier(webView)
        let key = Self.mediaRequestKey(origin: origin, request: request, isMainFrame: isMainFrame)
        let permissions = settings.mediaPermissions
        let profile = historyProfileID
        let isAgentView = webView === _webView
        let popup = isAgentView ? nil : popups.first { $0.webView === webView }
        // Fail closed for an unrecognized or already-closed popup web view.
        if !isAgentView, popup == nil {
            decisionHandler(.deny)
            return
        }
        let agentActingForView = (isAgentView || (popup?.isAgentAssociated ?? false)) && agentIsActing
        // A grant is for the site as the page the user is on. Embedded, the same origin asks
        // again (otherwise any page could iframe an always-allowed site and get the camera),
        // and so does a page (or popup) the agent navigated to or opened. Evaluated dynamically so
        // queued prompts see any agent association acquired while waiting.
        let granted: @MainActor () -> Set<BrowserMediaDevice> = { [weak self, weak webView] in
            guard let self, let webView, isMainFrame, let origin else { return [] }
            let currentIsAgentView = webView === self._webView
            let currentPopup = currentIsAgentView ? nil : self.popups.first { $0.webView === webView }
            if !currentIsAgentView, currentPopup == nil { return [] }
            let currentAgentOriginView = currentIsAgentView
                ? self.committedPageByAgent
                : (currentPopup?.isAgentAssociated ?? true)
            guard !currentAgentOriginView else { return [] }
            return permissions.granted(origin: origin, profileID: profile)
        }
        let decision = BrowserMediaDecision.decide(
            origin: origin,
            request: request,
            isClosed: isClosed,
            agentActing: agentActingForView,
            granted: granted(),
            deniedOnPage: deniedMediaRequests[viewID]?.contains(key) ?? false
        )
        switch decision {
        case .grant:
            decisionHandler(.grant)
            return
        case .deny(let reason):
            if reason == .agentActing, let request {
                appendConsoleEntry(level: "warn", message: "Page request for \(request.label) denied while the agent is acting")
            }
            decisionHandler(.deny)
            return
        case .prompt:
            break
        }
        // `decide` only prompts with both present.
        guard let origin, let request else { decisionHandler(.deny); return }

        let pending = PendingMediaPrompt(view: viewID, key: key)
        if let waiters = pendingMediaPrompts[pending] {
            waiters.add(decisionHandler)
            return
        }
        let waiters = MediaPromptWaiters(decisionHandler)
        pendingMediaPrompts[pending] = waiters
        // Remembering a grant for an embedded frame would let any page that embeds it use the
        // camera silently, so subframes only get a one-time Allow.
        let canAlwaysAllow = isMainFrame

        let previous = lastExternalAppTask
        lastExternalAppTask = Task { @MainActor [weak self, weak webView] in
            var choice = BrowserMediaChoice.deny
            /// Only an explicit Don't Allow sticks for the page; a dismissed sheet asks again.
            var userAnswered = false
            defer {
                // Every waiting handler runs exactly once: `answer` empties the list, and
                // teardown or a closing popup may already have answered them.
                if let self, self.pendingMediaPrompts[pending] === waiters {
                    self.pendingMediaPrompts[pending] = nil
                }
                waiters.answer(choice.allows ? .grant : .deny)
            }
            if let previous { _ = await previous.value }
            guard let self, !self.isClosed, !Task.isCancelled, let webView else { return }
            let isMainWebView = webView === self._webView
            let currentPopup = isMainWebView ? nil : self.popups.first { $0.webView === webView }
            if !isMainWebView, currentPopup == nil { return }
            let stillAgentView = isMainWebView || (currentPopup?.isAgentAssociated ?? false)
            if stillAgentView, self.agentIsActing { return }
            if request.devices.isSubset(of: granted()) {
                choice = .allow // An earlier queued prompt chose Always Allow.
                return
            }

            let promptBlock = self.beginAgentBlock(.permissionPrompt)
            defer { self.endAgentBlock(promptBlock) }
            if let customPrompt = self.mediaPermissionPrompt {
                choice = await customPrompt(origin, request, canAlwaysAllow)
                userAnswered = true
            } else if let window = webView.window, window.isVisible,
                      let answer = await self.presentMediaPermissionSheet(
                          origin: origin, request: request, isMainFrame: isMainFrame,
                          canAlwaysAllow: canAlwaysAllow, on: window, for: webView)
            {
                choice = answer
                userAnswered = true
            }
            guard !self.isClosed else { choice = .deny; return }
            switch choice {
            case .alwaysAllow where canAlwaysAllow:
                permissions.grant(request.devices, origin: origin, profileID: profile)
            case .deny where userAnswered:
                self.deniedMediaRequests[viewID, default: []].insert(key)
            default:
                break
            }
        }
    }

    private func presentMediaPermissionSheet(
        origin: String,
        request: BrowserMediaRequest,
        isMainFrame: Bool,
        canAlwaysAllow: Bool,
        on window: NSWindow,
        for webView: WKWebView
    ) async -> BrowserMediaChoice? {
        await withCheckedContinuation { cont in
            let source = BrowserSitePermissionItems.display(origin)
            let alert = NSAlert()
            if isMainFrame {
                alert.messageText = "\(source) wants to \(request.action)"
            } else {
                let top = webView.url?.host ?? "this page"
                alert.messageText = "\(source), embedded in \(top), wants to \(request.action)"
            }
            alert.informativeText = canAlwaysAllow
                ? "Always Allow remembers this for the site in this profile. Revoke it from the page menu while you're on the site."
                : "Embedded pages can only be allowed once."
            // Don't Allow is the default (Return), so a stray keypress never turns on the camera.
            alert.addButton(withTitle: "Don't Allow")
            alert.addButton(withTitle: "Allow")
            alert.buttons[0].keyEquivalent = "\r"
            alert.buttons[1].keyEquivalent = ""
            if canAlwaysAllow {
                alert.addButton(withTitle: "Always Allow")
                alert.buttons[2].keyEquivalent = ""
            }
            self.trackDialog(alert.window, on: window, for: webView)
            alert.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated {
                    self.untrackDialog(alert.window)
                    switch response {
                    case .alertSecondButtonReturn: cont.resume(returning: .allow)
                    case .alertThirdButtonReturn where canAlwaysAllow: cont.resume(returning: .alwaysAllow)
                    case .alertFirstButtonReturn: cont.resume(returning: .deny)
                    default: cont.resume(returning: nil) // Ended for the agent, or the tab closed.
                    }
                }
            }
        }
    }

    /// The current page's http(s) origin, the key its media grants are remembered under.
    var mediaPermissionOrigin: String? {
        guard let url = URL(string: currentURLString), let scheme = url.scheme, let host = url.host else { return nil }
        return Self.originString(scheme: scheme, host: host, port: url.port ?? 0)
    }

    /// Forgets the site's remembered camera/microphone grant in this tab's profile and stops
    /// any capture running on that site in this tab or its popups.
    func revokeMediaPermissions(origin: String) {
        settings.mediaPermissions.revoke(origin: origin, profileID: historyProfileID)
        if notificationsAllowedOnPage == origin {
            notificationsAllowedOnPage = nil
        }
        syncNotificationPermission(for: origin)
        let views = ([_webView].compactMap { $0 } + popups.map(\.webView)).filter { view in
            guard let url = view.url, let scheme = url.scheme, let host = url.host else { return false }
            return Self.originString(scheme: scheme, host: host, port: url.port ?? 0) == origin
        }
        for view in views {
            if view.cameraCaptureState != .none { view.setCameraCaptureState(.none, completionHandler: nil) }
            if view.microphoneCaptureState != .none { view.setMicrophoneCaptureState(.none, completionHandler: nil) }
            Self.stopDisplayCapture(in: view)
        }
    }

    // MARK: JavaScript dialogs and file uploads
    //
    // WKWebView drops these unless the UI delegate implements them. They show as sheets on the
    // web view's window for the human. On the tab's own page they're answered at once while
    // the agent is acting (alert OK, confirm false, prompt and file picker nil, as WebKit's
    // default would), and one already open is dismissed when an action starts: a page can't
    // stall the agent behind a modal. Popups (OAuth) are the human's, so theirs always show.

    nonisolated func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable () -> Void
    ) {
        MainActor.assumeIsolated {
            let alert = self.dialog(message: message, frame: frame)
            alert.addButton(withTitle: "OK")
            let shown = self.presentDialog(alert, in: webView, kind: "alert", message: message) { _ in
                completionHandler()
            }
            if !shown { completionHandler() }
        }
    }

    nonisolated func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        MainActor.assumeIsolated {
            let alert = self.dialog(message: message, frame: frame)
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Cancel")
            let shown = self.presentDialog(alert, in: webView, kind: "confirm", message: message) {
                completionHandler($0 == .alertFirstButtonReturn)
            }
            if !shown { completionHandler(false) }
        }
    }

    nonisolated func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable (String?) -> Void
    ) {
        MainActor.assumeIsolated {
            let alert = self.dialog(message: prompt, frame: frame)
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Cancel")
            let field = NSTextField(string: defaultText ?? "")
            field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
            alert.accessoryView = field
            let shown = self.presentDialog(alert, in: webView, kind: "prompt", message: prompt) { response in
                completionHandler(response == .alertFirstButtonReturn ? field.stringValue : nil)
            }
            if shown {
                alert.window.makeFirstResponder(field)
            } else {
                completionHandler(nil)
            }
        }
    }

    /// A single main-frame file picker may bypass automatic dialog dismissal.
    /// Only the user's Open selection ever goes back to WebKit, never a suggested path.
    @MainActor final class UploadRequest {
        let suggestions: String
        var panel: NSOpenPanel?
        var selectedCount: Int?

        init(paths: [String]) {
            suggestions = paths.prefix(8).map { path in
                let name = (path as NSString).lastPathComponent
                return String(name.components(separatedBy: .controlCharacters.union(.newlines)).joined().prefix(80))
            }.joined(separator: ", ")
        }
    }

    func cancelUpload() {
        let request = pendingUpload
        pendingUpload = nil
        if request?.selectedCount == nil { request?.panel?.cancel(nil) }
    }

    func transferAction(_ action: String, params: [String: Any]) async -> [String: Any] {
        guard !isClosed else { return Self.closedResult }
        if action == "downloads" { return downloads.status() }
        if action == "upload", let ref = params["ref"] as? String,
           BrowserAgentReach.Ref(ref)?.frameID != nil
        {
            return ["ok": false, "error": "browser_upload only supports main-frame refs (@eN), not cross-origin frame refs (@fN:eM)."]
        }
        guard action == "upload", let ref = params["ref"] as? String, !ref.isEmpty,
              pendingUpload == nil, !isPausedOrWaiting, let window = webView.window,
              window.isVisible, window.attachedSheet == nil,
              !suppressedDialogViews.contains(ObjectIdentifier(webView)) else {
            return ["ok": false, "error": "Upload requires a file input in the visible tab with dialogs enabled."]
        }
        let request = UploadRequest(paths: params["paths"] as? [String] ?? [])
        pendingUpload = request
        defer { if pendingUpload === request { cancelUpload() } }
        let result = await evalBridge("window.__pcodeBrowser.upload(ref)", arguments: ["ref": ref],
                                      in: nil, timeoutSeconds: 3)
        guard result["ok"] as? Bool == true || request.panel != nil else {
            return ["ok": false, "error": "Choose an enabled file input from a fresh snapshot."]
        }
        // WebKit may deliver the delegate callback after the click returns. Expire
        // an unclaimed request quickly, but let the user take time in the sheet.
        let deadline = ContinuousClock.now + .seconds(2)
        while pendingUpload === request, request.selectedCount == nil, !Task.isCancelled, !isPausedOrWaiting {
            if request.panel == nil && ContinuousClock.now >= deadline {
                return ["ok": false, "error": "The page did not open a file picker."]
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let count = request.selectedCount, count > 0 else {
            return ["ok": false, "error": "File selection cancelled."]
        }
        return ["ok": true, "message": "User selected \(count) file(s) for the page. Check the page for upload status."]
    }

    nonisolated func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void
    ) {
        MainActor.assumeIsolated {
            let request = webView === self._webView ? self.pendingUpload : nil
            let window: NSWindow
            if let request {
                let origin = frame.securityOrigin
                guard request.panel == nil, frame.isMainFrame, !parameters.allowsDirectories,
                      !self.isClosed, !self.isPausedOrWaiting,
                      Self.originString(scheme: origin.protocol, host: origin.host, port: origin.port) != nil,
                      !self.suppressedDialogViews.contains(ObjectIdentifier(webView)),
                      let parent = webView.window, parent.isVisible, parent.attachedSheet == nil else {
                    completionHandler(nil)
                    return
                }
                window = parent
            } else if let parent = self.dialogWindow(for: webView, kind: "file picker", message: "") {
                window = parent
            } else {
                completionHandler(nil)
                return
            }
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = parameters.allowsDirectories
            panel.allowsMultipleSelection = parameters.allowsMultipleSelection
            panel.message = "\(Self.dialogSource(frame)) wants to upload"
                + (parameters.allowsMultipleSelection ? " files" : " a file")
            if let request {
                request.panel = panel
                panel.prompt = "Upload"
                if !request.suggestions.isEmpty {
                    panel.message += "\nSuggested by agent: \(request.suggestions)"
                }
            }
            self.trackDialog(panel, on: window, for: webView)
            panel.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated {
                    self.untrackDialog(panel)
                    let valid = request == nil || (self.pendingUpload === request && !self.isPausedOrWaiting
                        && !self.isClosed && webView.window === window && window.isVisible)
                    let urls = response == .OK && valid ? panel.urls : nil
                    request?.selectedCount = urls?.count ?? 0
                    completionHandler(urls)
                }
            }
        }
    }

    /// Longest page text a dialog shows; past it the sheet can outgrow the screen.
    private static let maxDialogMessage = 2_000

    private func dialog(message: String, frame: WKFrameInfo) -> NSAlert {
        let alert = NSAlert()
        let source = Self.dialogSource(frame)
        alert.messageText = frame.isMainFrame ? "\(source) says:" : "An embedded page at \(source) says:"
        alert.informativeText = message.count > Self.maxDialogMessage
            ? String(message.prefix(Self.maxDialogMessage)) + "…"
            : message
        // A page looping on alert() would otherwise lock the window.
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't allow more dialogs from this page"
        return alert
    }

    /// Who's asking, as an origin (`https://` left off).
    private static func dialogSource(_ frame: WKFrameInfo) -> String {
        let origin = frame.securityOrigin
        guard let origin = originString(scheme: origin.protocol, host: origin.host, port: origin.port) else {
            return "This page"
        }
        return origin.hasPrefix("https://") ? String(origin.dropFirst("https://".count)) : origin
    }

    /// The window to show a dialog from `webView` on, or nil when it's to be answered at once:
    /// the web view isn't in a window, the user silenced its dialogs, or the agent is acting on
    /// this tab's page (logged to the console so the agent can see what it missed).
    private func dialogWindow(for webView: WKWebView, kind: String, message: String) -> NSWindow? {
        guard let window = webView.window, !suppressedDialogViews.contains(ObjectIdentifier(webView)) else {
            return nil
        }
        if webView === _webView, agentIsActing {
            let shown = message.count > 200 ? String(message.prefix(200)) + "…" : message
            appendConsoleEntry(
                level: "warn",
                message: shown.isEmpty ? "Page \(kind) dismissed automatically" : "Page \(kind) dismissed automatically: \(shown)"
            )
            return nil
        }
        return window
    }

    /// Show `alert` as a sheet, or return false (without calling `completion`) when it's to be
    /// answered at once (see `dialogWindow`).
    private func presentDialog(
        _ alert: NSAlert,
        in webView: WKWebView,
        kind: String,
        message: String,
        completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) -> Bool {
        guard let window = dialogWindow(for: webView, kind: kind, message: message) else { return false }
        trackDialog(alert.window, on: window, for: webView)
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                self.untrackDialog(alert.window)
                if alert.suppressionButton?.state == .on {
                    self.suppressedDialogViews.insert(ObjectIdentifier(webView))
                }
                completion(response)
            }
        }
        return true
    }

    private func trackDialog(_ sheet: NSWindow, on parent: NSWindow, for webView: WKWebView?) {
        openDialogs.append(OpenDialog(sheet: sheet, parent: parent, webView: webView.map(ObjectIdentifier.init)))
    }

    private func untrackDialog(_ sheet: NSWindow) {
        openDialogs.removeAll { $0.sheet === sheet }
    }

    /// Ends open dialogs with their default answer (OK, false, nil): those from `webView`, or
    /// all of them. WebKit requires each one's completion handler to run, so a dialog can't
    /// just be dropped when its window or tab goes away.
    func dismissDialogs(from webView: WKWebView? = nil) {
        let key = webView.map(ObjectIdentifier.init)
        for dialog in openDialogs where key == nil || dialog.webView == key {
            dialog.parent.endSheet(dialog.sheet, returnCode: .abort)
        }
        let printTargets = activePrintWindows.filter { targetKey, _ in
            key == nil || targetKey == key
        }
        for (_, window) in printTargets {
            if let sheet = window.attachedSheet {
                window.endSheet(sheet, returnCode: .abort)
            }
        }
    }

    var openDialogCount: Int { openDialogs.count }

    /// Dismisses dialogs open on the tab's own page, before an agent action starts.
    func dismissPageDialogsForAgent() {
        if let view = _webView { dismissDialogs(from: view) }
    }

    func clearSuppressedDialogs(for webView: WKWebView) {
        let key = ObjectIdentifier(webView)
        suppressedDialogViews.remove(key)
        deniedMediaRequests[key] = nil
        pagePrintGuards[key] = nil
    }

    private func removePopup(_ popup: BrowserPopupWindow, closeWindow: Bool) {
        dismissDialogs(from: popup.webView)
        suppressedDialogViews.remove(ObjectIdentifier(popup.webView))
        let popupID = ObjectIdentifier(popup.webView)
        deniedMediaRequests[popupID] = nil
        for (pending, waiters) in pendingMediaPrompts where pending.view == popupID {
            pendingMediaPrompts[pending] = nil
            waiters.answer(.deny)
        }
        let key = ObjectIdentifier(popup.webView)
        contentBlocker.unregister(owner: popup)
        popupPendingContentBlockingReload.remove(key)
        humanInputTracker.clear(for: popup.webView)
        if let ruleList = popupAttachedRuleLists.removeValue(forKey: key) {
            popup.webView.configuration.userContentController.remove(ruleList)
        }
        popups.removeAll(where: { $0 === popup })
        popup.teardown(closeWindow: closeWindow)
    }
}

/// A popup's navigation delegate: runs the owning tab's trusted-sites gate, hands off external
/// app schemes (`slack://`, `com.okta.authenticator://`), resolves mTLS client certs, and
/// surfaces load failures in the popup's banner instead of leaving a silent blank window.
private final class PopupNavigationGate: NSObject, WKNavigationDelegate {
    nonisolated func webView(
        _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
        MainActor.assumeIsolated { decisionHandler(BrowserDownloads.policy(for: navigationResponse)) }
    }

    nonisolated func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        MainActor.assumeIsolated {
            guard let tab = self.tab else { return }
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            let policy = tab.downloadPolicy(
                isMainFrame: isMainFrame,
                in: webView,
                popup: self.popup,
                popupMainFrameByAgent: self.mainFrameNavigationByAgent
            )
            tab.downloads.start(download, triggeredByAgent: policy.triggeredByAgent, allowAutoSave: policy.allowAutoSave)
        }
    }

    nonisolated func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        MainActor.assumeIsolated {
            guard let tab = self.tab else { return }
            let policy = tab.downloadPolicy(
                isMainFrame: navigationResponse.isForMainFrame,
                in: webView,
                popup: self.popup,
                popupMainFrameByAgent: self.mainFrameNavigationByAgent
            )
            tab.downloads.start(download, triggeredByAgent: policy.triggeredByAgent, allowAutoSave: policy.allowAutoSave)
        }
    }

    weak var tab: BrowserTab?
    weak var popup: BrowserPopupWindow?
    @MainActor private var mainFrameNavigationByAgent = false

    init(tab: BrowserTab?, popup: BrowserPopupWindow) {
        self.tab = tab
        self.popup = popup
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        MainActor.assumeIsolated {
            guard let tab, !tab.isClosed else {
                decisionHandler(.cancel)
                return
            }
            if navigationAction.targetFrame?.isMainFrame ?? true {
                self.mainFrameNavigationByAgent = tab.agentIsActing
            }
            tab.decideNavigation(navigationAction, in: webView, popup: self.popup, decisionHandler: decisionHandler)
        }
    }

    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        MainActor.assumeIsolated {
            guard let tab, !tab.isClosed else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            tab.handleAuthenticationChallenge(challenge, completionHandler: completionHandler)
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            self.tab?.clearSuppressedDialogs(for: webView)
            if self.mainFrameNavigationByAgent || (self.tab?.agentIsActing ?? false) {
                self.popup?.committedPageByAgent = true
            }
            self.popup?.recordCommit(url: webView.url)
            if let popup = self.popup {
                self.tab?.syncPopupContentBlocking(popup, for: webView.url, reloadIfChanged: false)
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            self.popup?.syncState()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated {
            self.popup?.recordFailure(error)
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated {
            self.popup?.recordFailure(error)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        MainActor.assumeIsolated {
            self.popup?.recordContentProcessTerminated()
        }
    }
}
