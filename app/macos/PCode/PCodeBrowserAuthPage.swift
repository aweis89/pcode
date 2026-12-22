import Foundation
import WebKit

@MainActor
extension PCodeBrowserTab {
    /// A positive result describes only this document, not an enduring grant. In particular,
    /// neither a cached login-form flag nor the absence of a proactive handoff is sufficient.
    func isSafeForSignedInRead() async -> Bool {
        guard let view = _webView, let url = committedURL, let committedAt = documentCommittedAt,
              PCodeBrowserAuthHandoff.reviewableURL(url) else { return false }
        let serial = documentSerial
        func stable() -> Bool {
            !Task.isCancelled && !isClosed && !isPlaceholder && _webView === view && documentSerial == serial &&
                documentCommittedAt == committedAt && committedURL == url && view.url == url &&
                !view.isLoading && !isLoading && activeNavigation == nil && navigationContinuation == nil &&
                pendingNavigationChecks == 0 && pendingUserLoad == nil && !userLoadInFlight &&
                pendingMainFrameResponse == nil && !pendingContentBlockingReload && pdfDocument == nil &&
                !isExtensionPageWebView && extensionPageContext == nil && extensionPageBlock == nil &&
                !isAgentBlocked(for: .extensionPopover) && !isAgentBlocked(for: .permissionPrompt) &&
                popups.isEmpty && openDialogs.isEmpty && view.window?.attachedSheet == nil &&
                pendingMediaPrompts.isEmpty && pendingUpload == nil && passkeyFallbackPrompt == nil && !isPrinting
        }
        guard stable(), await authPageProbe(requireSafe: true) == true else { return false }
        return stable()
    }

    /// Why the page can't be shared, for the person deciding. It explains a refusal and never
    /// authorizes anything: `isSafeForSignedInRead` stays the only gate.
    func signedInReadObstacle() async -> String? {
        let result = await evalBridge(
            Self.authPageJS, arguments: ["requireSafe": "explain"], in: nil, timeoutSeconds: 2
        )
        return result["value"] as? String
    }

    /// Look for positive evidence of authentication, not just an obstacle to a safe read.
    /// For example a video iframe prevents resuming but shouldn't itself prompt for login.
    func needsAuthenticationHandoff() async -> Bool {
        guard let view = _webView, !isClosed, !isExtensionPageWebView else { return false }
        let serial = documentSerial
        let url = view.url
        func current() -> Bool {
            !Task.isCancelled && !isClosed && _webView === view && documentSerial == serial && view.url == url
        }
        if await authPageProbe(requireSafe: false) != false { return current() }
        // Cross-origin documents can't be inspected from their parent. WebKit gives us an
        // isolated world in each registered frame; a detached frame fails the probe.
        guard current() else { return false }
        // Bound the wait to one probe timeout even if several frames have stopped answering.
        let probes = registeredFrames.values.map { frame in
            Task { @MainActor in
                guard current() else { return false }
                return await self.authPageProbe(requireSafe: false, frame: frame.frameInfo) != false
            }
        }
        for probe in probes {
            if await probe.value { return current() }
        }
        return false
    }

    static let pendingCredentialResult: [String: Any] = [
        "ok": false,
        "error": "This page holds a password or code the user filled. The agent can't click, type or "
            + "press keys here until the user finishes signing in or the page navigates. "
            + "Call browser_request_human so the user can submit it.",
        "pending_credential": true,
    ]

    /// Agent actions that can submit a form or otherwise trigger page code.
    static let credentialGatedActions: Set<String> = [
        "click", "click_at", "type", "press", "hover", "drag", "select", "check", "fill_form",
    ]

    /// Masking keeps a filled password out of the agent's reads, but not out of a form it
    /// submits. True while the main frame or any registered frame holds a credential the agent
    /// didn't type. A frame that doesn't answer counts as clear: it can't be driven either.
    func hasPendingCredential() async -> Bool {
        let body = "window.__pcodeBrowser && window.__pcodeBrowser.hasPendingCredential ? "
            + "window.__pcodeBrowser.hasPendingCredential() : {ok: true, pending: false}"
        func probe(_ frame: WKFrameInfo?) async -> Bool {
            let result = await evalBridge(body, arguments: [:], in: frame, timeoutSeconds: 2)
            return result["pending"] as? Bool == true
        }
        // In parallel, so the wait is one probe timeout however many frames there are.
        let probes = [Task { @MainActor in await probe(nil) }]
            + registeredFrames.values.filter { !$0.unresponsive }.map { frame in
                Task { @MainActor in await probe(frame.frameInfo) }
            }
        for task in probes where await task.value {
            probes.forEach { $0.cancel() }
            return true
        }
        return false
    }

    private func authPageProbe(requireSafe: Bool, frame: WKFrameInfo? = nil) async -> Bool? {
        let result = await evalBridge(
            Self.authPageJS, arguments: ["requireSafe": requireSafe], in: frame, timeoutSeconds: 2
        )
        return result["value"] as? Bool
    }

    // Only a boolean crosses the isolated-world boundary. Don't read field values, serialize
    // forms, or rely on visibility: a hidden step of a multi-stage login is still sensitive.
    static let authPageJS = #"""
    (() => {
      // `requireSafe` is true, false or 'explain'. Only 'explain' names the obstacle, from this
      // fixed list, so callers testing the result for truth never see a string.
      const no = why => requireSafe === 'explain' ? why : false;
      const login = () => requireSafe ? no('login') : true;
      const loginRoute = /(?:^|[^a-z0-9])(?:log[-_]?in|sign[-_]?(?:in|up|on)|sso|oauth2?|oidc|saml2?|auth(?:n|z|entication|enticate|orize|orization)?|challenge|verify|verification|mfa|2fa|otp|totp|passkey|password|two[-_]?(?:step|factor))(?:$|[^a-z0-9])/i;
      const unsafeRoute = /redirect|callback|return[-_]?url|log[-_]?out|sign[-_]?out|consent|approv|confirm|recover|reset|token|secret|session[-_]?id|magic[-_]?link|login|sign[-_]?in|challenge|password|oauth|authenticate|authorize/i;
      const credential = /user[-_ ]?(?:name|id)|(?:^|\W)user(?:$|\W)|password|passwd|passcode|passkey|one[-_ ]?time|(?:^|[^a-z])(?:[th]?otp|mfa|2fa|pin|pwd)(?:code|input|field|digit|$|[^a-z])|two[-_ ]?(?:step|factor)|(?:security|auth(?:entication|enticator)?|verification|verify|sms|backup|recovery)[-_ ]?code|log[-_ ]?in|sign[-_ ]?in|webauthn/i;
      const attr = (el, names) => names.map(name => el.getAttribute(name) || '').join(' ');
      // A frame the page never renders (signed-in Google pages always carry a hidden cookie-rotation
      // frame) shows and takes nothing. Anything else framed, or a frame we can't find, blocks a safe read.
      const unrendered = el => {
        const box = el.getBoundingClientRect();
        return !el.getClientRects().length || box.width < 2 || box.height < 2 || getComputedStyle(el).visibility !== 'visible';
      };
      // Apps keep closed dialogs in the page. One counts as closed only if nothing in it can be on
      // screen: a zero-size or transparent one, or one whose contents we can't see into, still
      // counts as open. Its fields are checked either way. Uses the native parent getter because a
      // form field named `parentElement` or `parentNode` replaces the form's own property.
      const parentOf = Object.getOwnPropertyDescriptor(Node.prototype, 'parentNode').get;
      const closed = el => {
        if (!(el instanceof HTMLElement)) return false;
        for (let node = el; node instanceof Element;) {
          if (getComputedStyle(node).display === 'none') return true;
          const parent = parentOf.call(node);
          node = parent instanceof ShadowRoot ? parent.host : parent;
        }
        return [el, ...el.querySelectorAll('*')].every(node =>
          !node.shadowRoot && !node.localName.includes('-') && node.localName !== 'slot' &&
          [null, '::before', '::after', '::marker', '::backdrop'].every(pseudo =>
            getComputedStyle(node, pseudo).visibility !== 'visible'));
      };
      const inputs = 'input,textarea,select,form,[contenteditable],iframe,frame,object,embed';
      const hiddenFrames = [];
      const docs = [document];
      while (docs.length) {
        const doc = docs.pop();
        const url = new URL(doc.URL);
        const route = url.hostname + decodeURIComponent(url.pathname);
        if (requireSafe && (window !== top || window.opener ||
            !window.origin || window.origin === 'null' || window.origin !== url.origin ||
            url.protocol !== 'https:' || url.username || url.password || (url.search && !/^\?page=[1-9][0-9]{0,4}$/.test(url.search)) || url.hash ||
            route.includes('%') || unsafeRoute.test(route))) return no('address');
        if (requireSafe && doc.readyState !== 'complete') return no('loading');
        if (requireSafe && (doc.contentType !== 'text/html' || !doc.body)) return no('kind');
        if (loginRoute.test(route) || loginRoute.test(decodeURIComponent(url.hash))) return login();
        const roots = [doc];
        while (roots.length) {
          for (const el of roots.pop().querySelectorAll('*')) {
            if (el.shadowRoot) roots.push(el.shadowRoot);
            if (el.matches('iframe,frame,object,embed')) {
              if (requireSafe) {
                const inner = el.contentDocument;
                if (!el.matches('iframe,frame') || !unrendered(el) || (inner && inner.querySelector(inputs))) return no('frame');
                if (el.contentWindow) hiddenFrames.push(el.contentWindow);
                continue;
              }
              if (el.contentDocument) docs.push(el.contentDocument);
              else if (loginRoute.test(attr(el, ['src', 'name', 'title']))) return true;
              continue;
            }
            if (requireSafe && el.matches('dialog[open],[aria-modal="true" i],[role="dialog" i],[role="alertdialog" i]') && !closed(el)) return no('dialog');
            if (requireSafe && el.matches('meta[http-equiv="refresh" i]')) return no('refresh');
            if (el.matches('form') && loginRoute.test(attr(el, ['action', 'id', 'name']))) return login();
            if (!el.matches('input,textarea,[contenteditable],[role="textbox" i]')) continue;
            const hints = attr(el, ['type', 'autocomplete', 'name', 'id', 'aria-label', 'placeholder', 'title']) +
              ' ' + Array.from(el.labels || [], label => label.textContent).join(' ');
            if (credential.test(hints)) return login();
            const form = el.form || el.closest('form,[role="form"]') || el.parentElement;
            const email = /e[-_ ]?mail|identifier|account[-_ ]?id/i.test(hints);
            const code = /(?:^|\W)code(?:$|\W)/i.test(hints) ||
              (el.inputMode === 'numeric' && [1, 4, 5, 6, 8].includes(el.maxLength));
            if (requireSafe && (email || code || /(?:^|\W)(?:phone|tel)(?:$|\W)/i.test(hints))) return no('field');
            if (el.inputMode === 'numeric' && el.maxLength === 1 &&
                form?.querySelectorAll('input[maxlength="1"]').length >= 4) return login();
            if ((email || code || el.type === 'text' || el.type === 'tel') && form) {
              const context = Array.from(form.querySelectorAll('button,[role="button"],input[type=submit],legend,h1,h2,h3'),
                item => item.localName === 'input' ? item.getAttribute('value') : item.textContent).join(' ');
              if (/sign in|log in|verify|authenticate|one.time|enter (?:the |your )?code/i.test(context) ||
                  ((email || code || el.type === 'tel') && /continue|next/i.test(context))) return login();
            }
          }
        }
      }
      // Every child frame must be one of the hidden ones found above (not, say, in a closed shadow root).
      if (!requireSafe) return false;
      for (let i = 0; i < window.length; i++) if (!hiddenFrames.includes(window[i])) return no('frame');
      return true;
    })()
    """#
}
