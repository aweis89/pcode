import AppKit
import Combine
import Foundation
import WebKit

extension PCodeBrowserTab {
    // MARK: - Content Blocking

    /// Current page URL used for content-blocking allowlist and loopback checks.
    var contentBlockingURL: URL? {
        committedURL ?? _webView?.url ?? URL(string: currentURLString)
    }

    /// The toggleable site host for the page currently shown in this tab, or nil for blank,
    /// non-http(s), or loopback pages.
    var contentBlockingSiteHost: String? {
        guard !isClosed else { return nil }
        return PCodeBrowserContentBlocking.siteHost(for: contentBlockingURL)
    }

    /// True when the current page's site is on the per-site content-blocking allowlist.
    var isContentBlockingDisabledForCurrentSite: Bool {
        guard contentBlockingSiteHost != nil else { return false }
        return settings.contentBlocking.isAllowlisted(url: contentBlockingURL)
    }

    /// Toggles per-site content blocking for the current page (adds/removes its site on the
    /// allowlist, which updates and reloads any affected tabs).
    @discardableResult
    func toggleContentBlockingForCurrentSite() -> Bool {
        guard !isClosed, let url = contentBlockingURL, PCodeBrowserContentBlocking.siteHost(for: url) != nil else {
            return false
        }
        return settings.setContentBlockingDisabled(!isContentBlockingDisabledForCurrentSite, forSite: url)
    }

    func setupContentBlocking() {
        syncContentBlocking(for: contentBlockingURL, policy: settings.contentBlocking, reloadIfChanged: false)
        contentBlockingSubscription = settings.$settings
            .map(\.contentBlocking)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] next in
                MainActor.assumeIsolated {
                    guard let self, !self.isClosed else { return }
                    self.syncContentBlocking(for: self.contentBlockingURL, policy: next, reloadIfChanged: true)
                    for popup in self.popups {
                        self.syncPopupContentBlocking(popup, for: popup.webView.url, policy: next, reloadIfChanged: true)
                    }
                }
            }
        contentRuleListSubscription = contentBlocker.ruleListChanged
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isClosed else { return }
                    // Only tabs with blocking attached swap; new rules apply from the next load.
                    if self.attachedContentRuleList != nil {
                        let targetURL = (self._webView?.isLoading == true ? self._webView?.url : nil)
                            ?? self.contentBlockingURL
                        self.syncContentBlocking(for: targetURL, reloadIfChanged: false)
                    }
                    for popup in self.popups
                    where self.popupAttachedRuleLists[ObjectIdentifier(popup.webView)] != nil {
                        self.syncPopupContentBlocking(popup, for: popup.webView.url, reloadIfChanged: false)
                    }
                }
            }
    }

    /// Attaches or detaches the compiled content-blocker rule list on this tab's
    /// `WKUserContentController` to match `policy` (defaulting to `settings.contentBlocking`)
    /// and `url`. When `reloadIfChanged` is true (settings/allowlist toggle) and the tab's
    /// effective blocking state changed while showing a loaded page, reloads the tab.
    func syncContentBlocking(
        for url: URL?,
        policy: PCodeBrowserContentBlocking? = nil,
        reloadIfChanged: Bool
    ) {
        guard !isClosed, let view = _webView else { return }
        let effectivePolicy = policy ?? settings.contentBlocking
        let desired = effectivePolicy.shouldBlock(url: url)
        let changed = desired != lastDesiredContentBlocking
        lastDesiredContentBlocking = desired

        if desired {
            if let ruleList = contentBlocker.compiledRuleList {
                pendingContentBlockingReload = false
                if attachedContentRuleList !== ruleList {
                    if let previous = attachedContentRuleList {
                        view.configuration.userContentController.remove(previous)
                    }
                    view.configuration.userContentController.add(ruleList)
                    attachedContentRuleList = ruleList
                    isContentBlockingActive = true
                }
                if changed && reloadIfChanged {
                    reloadForContentBlockingChange(view)
                }
            } else {
                if changed && reloadIfChanged {
                    pendingContentBlockingReload = true
                }
                contentBlocker.register(owner: self) { [weak self] _ in
                    self?.applyContentBlockingAfterCompile()
                }
            }
        } else {
            pendingContentBlockingReload = false
            contentBlocker.unregister(owner: self)
            let wasAttached = attachedContentRuleList != nil
            if let ruleList = attachedContentRuleList {
                view.configuration.userContentController.remove(ruleList)
                attachedContentRuleList = nil
            }
            if isContentBlockingActive {
                isContentBlockingActive = false
            }
            if wasAttached && changed && reloadIfChanged {
                reloadForContentBlockingChange(view)
            }
        }
    }

    private func applyContentBlockingAfterCompile() {
        guard !isClosed, let view = _webView, let ruleList = contentBlocker.compiledRuleList else { return }
        let targetURL = (view.isLoading ? view.url : nil) ?? contentBlockingURL
        let desired = settings.contentBlocking.shouldBlock(url: targetURL)
        lastDesiredContentBlocking = desired
        let shouldReload = pendingContentBlockingReload
        pendingContentBlockingReload = false

        if desired {
            if attachedContentRuleList !== ruleList {
                if let previous = attachedContentRuleList {
                    view.configuration.userContentController.remove(previous)
                }
                view.configuration.userContentController.add(ruleList)
                attachedContentRuleList = ruleList
                isContentBlockingActive = true
            }
            if shouldReload {
                reloadForContentBlockingChange(view)
            }
        } else if let previous = attachedContentRuleList {
            view.configuration.userContentController.remove(previous)
            attachedContentRuleList = nil
            isContentBlockingActive = false
        }
    }

    private func applyPopupContentBlockingAfterCompile(_ popup: PCodeBrowserPopupWindow) {
        guard !isClosed, popups.contains(where: { $0 === popup }) else { return }
        let key = ObjectIdentifier(popup.webView)
        let shouldReload = popupPendingContentBlockingReload.remove(key) != nil
        let targetURL = popup.webView.url
        syncPopupContentBlocking(popup, for: targetURL, reloadIfChanged: shouldReload)
    }

    /// Keeps a popup window's isolated `WKUserContentController` in sync with content-blocking rules.
    /// Uses `popup` (not `self`) as its `PCodeBrowserContentBlocker` registration owner so tab and
    /// popup registrations never clobber each other (L1).
    func syncPopupContentBlocking(
        _ popup: PCodeBrowserPopupWindow,
        for url: URL?,
        policy: PCodeBrowserContentBlocking? = nil,
        reloadIfChanged: Bool
    ) {
        guard !isClosed else { return }
        let effectivePolicy = policy ?? settings.contentBlocking
        let desired = effectivePolicy.shouldBlock(url: url)
        let key = ObjectIdentifier(popup.webView)
        let controller = popup.webView.configuration.userContentController
        let previous = popupAttachedRuleLists[key]

        if desired {
            if let ruleList = contentBlocker.compiledRuleList {
                popupPendingContentBlockingReload.remove(key)
                if previous !== ruleList {
                    if let previous { controller.remove(previous) }
                    controller.add(ruleList)
                    popupAttachedRuleLists[key] = ruleList
                    if reloadIfChanged, let loaded = popup.webView.url, loaded.scheme?.lowercased() != "about" {
                        popup.webView.reload()
                    }
                }
            } else {
                if reloadIfChanged {
                    popupPendingContentBlockingReload.insert(key)
                }
                contentBlocker.register(owner: popup) { [weak self, weak popup] _ in
                    guard let self, let popup else { return }
                    self.applyPopupContentBlockingAfterCompile(popup)
                }
            }
        } else {
            popupPendingContentBlockingReload.remove(key)
            contentBlocker.unregister(owner: popup)
            if let previous {
                controller.remove(previous)
                popupAttachedRuleLists.removeValue(forKey: key)
                if reloadIfChanged, let loaded = popup.webView.url, loaded.scheme?.lowercased() != "about" {
                    popup.webView.reload()
                }
            }
        }
    }

    private func reloadForContentBlockingChange(_ view: WKWebView) {
        let loadedURL = committedURL ?? view.url
        guard let loadedURL, loadedURL.scheme?.lowercased() != "about" else { return }
        contentBlockingReloadCount += 1
        pendingUserLoad = .reload
        view.reload()
    }

    /// The address bar's dropdown for typed `text`: history matches in this tab's profile,
    /// then a search (or open) row.
    func addressSuggestions(for text: String, boosts: [String: Double] = [:]) -> PCodeBrowserAddressSuggestions {
        PCodeBrowserAddressSuggestions(
            query: text,
            history: history.suggestions(
                for: text, profileID: historyProfileID, limit: PCodeBrowserAddressSuggestions.historyLimit, boosts: boosts),
            engine: settings.searchEngine
        )
    }

    func goBack() {
        guard !isClosed else { return }
        if navigationError != nil {
            // A provisional failure leaves the prior committed page intact in `_webView`:
            // dismiss the error to reveal it instead of skipping a history entry.
            if hasPriorCommittedPage {
                dismissNavigationError()
                return
            }
            // Post-commit `didFail` only goes back when real history exists behind the broken page.
            guard webView.canGoBack else { return }
            clearNavigationError()
            pendingUserLoad = .backForward
            webView.goBack()
            return
        }
        guard webView.canGoBack else { return }
        pendingUserLoad = .backForward
        webView.goBack()
    }

    func goForward() {
        guard !isClosed, webView.canGoForward else { return }
        clearNavigationError()
        pendingUserLoad = .backForward
        webView.goForward()
    }

    /// Retries the failed navigation target (falling back to reloading the web view if no URL was captured).
    @discardableResult
    func retryFailedNavigation() -> Bool {
        guard !isClosed, let error = navigationError else { return false }
        if let failedURL = error.url {
            open(failedURL)
            return true
        }
        clearNavigationError()
        pendingUserLoad = .reload
        webView.reload()
        return true
    }

    func reloadOrStop() {
        guard !isClosed else { return }
        if deferredURL != nil {
            clearNavigationError()
            return hydrate()
        }
        if isLoading {
            clearNavigationError()
            userLoadInFlight = false
            webView.stopLoading()
            resolveNavigation(.failure(BrowserError.cancelled))
        } else if navigationError != nil {
            _ = retryFailedNavigation()
        } else {
            clearNavigationError()
            pendingUserLoad = .reload
            webView.reload()
        }
    }

    /// Whether WebKit's main-frame `navigationAction` is the load the user just started from
    /// the pane's chrome. Consumes the mark only when it matches, so an unrelated in-flight
    /// agent navigation can't steal it.
    func takeUserLoad(_ navigationAction: WKNavigationAction) -> Bool {
        guard let pending = pendingUserLoad else { return false }
        let matched: Bool
        switch (pending, navigationAction.navigationType) {
        case (.backForward, .backForward), (.reload, .reload):
            matched = true
        case (.load(let url), .other):
            // WebKit canonicalizes the URL (a trailing slash, case), so match on the site.
            if let requested = navigationAction.request.url {
                matched = PCodeInspectorBrowserStore.trustKey(for: requested)
                    == PCodeInspectorBrowserStore.trustKey(for: url)
            } else {
                matched = false
            }
        default:
            matched = false
        }
        if matched {
            pendingUserLoad = nil
        }
        return matched
    }

    func clearConsole() {
        consoleEntries.removeAll()
    }
}
