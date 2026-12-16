import AppKit
import SwiftUI
import WebKit

extension PCodeInspectorBrowserStore {
    /// Positive authentication evidence interrupts the RPC, never just the next
    /// one. A probe that raced another navigation cannot authorize an action.
    func interceptLogin(_ tab: PCodeBrowserTab, explicit: Bool = false) async -> Bool {
        guard settings.protectsAgentLogin else { return false }
        guard settings.loginBoundary == nil, !tab.isClosed, isAgentAllowed(tab) else { return true }
        let version = tab.agentAccessVersion
        let serial = tab.documentSerial
        let url = tab.committedURL
        let detected: Bool
        if explicit || tab.pageHasLoginForm || !tab.openPopupWindows.isEmpty {
            detected = true
        } else {
            detected = await tab.needsAuthenticationHandoff()
        }
        guard version == tab.agentAccessVersion, settings.loginBoundary == nil, isAgentAllowed(tab),
              serial == tab.documentSerial, tab.committedURL == url else { return true }
        guard detected else { return tab.isLoading || tab._webView?.isLoading == true || tab.pendingNavigationChecks > 0 }
        guard let request = PCodeBrowserAuthHandoff.requestID,
              let origin = PCodeBrowserAuthHandoff.root(url), !tab.isPausedOrWaiting else { return true }
        PCodeBrowserAuthHandoff(store: self, source: tab, origin: origin, request: request).start()
        return true
    }
}

/// One owner, one originating agent tab, one user-reviewed document. The agent
/// never gets an automation handle to the password manager or its website store.
@MainActor
final class PCodeBrowserAuthHandoff: ObservableObject {
    @TaskLocal static var requestID: UUID?
    let request: UUID
    let owner: UUID
    let origin: URL
    weak var source: PCodeBrowserTab?
    weak var store: PCodeInspectorBrowserStore?
    weak var destination: PCodeInspectorBrowserStore?
    private weak var approvedTab: PCodeBrowserTab?
    private var approvedSerial = 0
    private var approvedURL: URL?
    private var approvedText: String?
    private var waiter: CheckedContinuation<Bool, Never>?
    var onStop: (() -> Void)?
    private var finished = false
    @Published private(set) var sharing = false
    @Published private(set) var checking = false
    @Published private(set) var problem: String?

    init(store: PCodeInspectorBrowserStore, source: PCodeBrowserTab, origin: URL, request: UUID) {
        self.store = store
        self.source = source
        self.origin = origin
        self.request = request
        owner = store.currentAgentOwnerID
    }

    static func root(_ url: URL?) -> URL? {
        guard let url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil else { return nil }
        parts.path = "/"
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    var current: Bool {
        guard !finished, let source, let store else { return false }
        return !source.isClosed && store.tab(withID: source.id) === source && store.settings.loginBoundary === self
            && store.profile(for: source).allowAgent && !store.retired
    }

    func start() {
        guard let source, let store, store.settings.loginBoundary == nil else { return }
        let settings = store.settings
        settings.loginEpoch = UUID()
        settings.loginBoundary = self
        // Invalidate calls that have passed their first check but not acquired
        // the action lock yet, including calls queued in another session.
        for tab in settings.browserTabs.allObjects {
            tab.revokeAgentAccess()
            tab.objectWillChange.send()
        }
        source.beginAuthControl(reason: "Sign in with Bitwarden. Browser automation is paused.")
        store.selectTab(source.id)
    }

    func wait() async -> Bool {
        if !current || sharing { return current && sharing }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiter = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in self?.stop() }
        }
    }

    func stop() {
        guard !finished else { return }
        finished = true
        onStop?()
        onStop = nil
        approvedText = nil
        sharing = false
        if let settings = source?.settings ?? store?.settings, settings.loginBoundary === self {
            settings.loginEpoch = UUID()
            settings.loginBoundary = nil
            for tab in settings.browserTabs.allObjects { tab.objectWillChange.send() }
        }
        source?.cancelHumanHandoff()
        waiter?.resume(returning: false)
        waiter = nil
    }

    static var blocked: [String: Any] {
        ["ok": false, "blocked": true, "error": "Protected sign-in. Only the requesting agent may read the reviewed page after explicit approval."]
    }

    private func eligible(_ page: PCodeBrowserTab) async -> Bool {
        guard current, let destination, destination.activeTab === page,
              destination.settings.isBitwardenIsolated, page.dataStore === destination.settings.bitwardenStore,
              !destination.supportsAgent, destination.tabs.count == 1, !page.isAgentBlocked,
              Self.root(page.committedURL) == origin,
              await page.isSafeForSignedInRead() else { return false }
        return current && destination.activeTab === page && destination.tabs.count == 1
            && Self.root(page.committedURL) == origin
    }

    /// Never expose page HTML, form values, AX refs, URLs from the DOM, or
    /// navigation history. The person reviews exactly what the agent will get.
    func review(_ page: PCodeBrowserTab, confirm: (String) -> Bool) async {
        guard !checking, !sharing else { return }
        checking = true
        defer { checking = false }
        problem = "Finish sign-in and verification, close popups and extra tabs, then return to \(origin.host ?? "the original site") on a page without forms or URL parameters."
        let serial = page.documentSerial
        let url = page.committedURL
        guard await eligible(page), let url else { return }
        let response = await page.evalBridge(#"""
        (() => {
          const rows = [];
          const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
          let length = 0;
          while (walker.nextNode() && length < 6000) {
            const node = walker.currentNode, el = node.parentElement;
            if (!el || el.closest('script,style,template,form,button,input,select,textarea,option,label,[contenteditable],[hidden],[aria-hidden=true],[role=textbox]')) continue;
            const range = document.createRange(); range.selectNodeContents(node);
            if (!range.getClientRects().length || getComputedStyle(el).visibility !== 'visible') continue;
            const text = node.textContent.trim().replace(/\s+/g,' ');
            if (text) { rows.push(text); length += text.length; }
          }
          return rows.join('\n').slice(0,6000);
        })()
        """#, arguments: [:], in: nil, timeoutSeconds: 2)
        guard let raw = response["value"] as? String, !raw.isEmpty,
              await eligible(page), page.documentSerial == serial, page.committedURL == url else { return }
        let text = PCodeInspectorBrowserStore.sanitizeAgentText(raw)
        problem = nil
        guard confirm(text) else { return }
        guard await eligible(page), page.documentSerial == serial, page.committedURL == url else {
            problem = "The page changed. Review it again before resuming."
            return
        }
        approvedSerial = serial
        approvedURL = url
        approvedTab = page
        approvedText = text
        sharing = true
        waiter?.resume(returning: true)
        waiter = nil
    }

    func result(for caller: PCodeInspectorBrowserStore, action: String, params: [String: Any]) async -> [String: Any] {
        guard sharing, caller === store, caller.currentAgentOwnerID == owner, let source,
              params["tab_id"] == nil || (params["tab_id"] as? String).flatMap(UUID.init(uuidString:)) == source.id,
              action == "snapshot", let page = approvedTab, await eligible(page), sharing,
              page.documentSerial == approvedSerial, page.committedURL == approvedURL,
              let text = approvedText else { return Self.blocked }
        return ["ok": true, "tab_id": source.id.uuidString, "elements": text, "read_only": true,
                "status": "resumed", "auth_wall": ["status": "resumed"],
                "message": "User-approved page text only. No browser input, navigation or screenshots are authorized."]
    }
}
