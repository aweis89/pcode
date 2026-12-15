import AppKit
import Foundation
import WebKit

/// WebAuthn / passkey Safari fallback.
///
/// Ad-hoc signed builds (`CODESIGN_IDENTITY="-"`) cannot carry Apple's restricted
/// `com.apple.developer.web-browser.public-key-credential` entitlement (AMFI terminates the
/// process on launch without a provisioning profile), so `WKWebView`'s `navigator.credentials`
/// rejects `publicKey` requests with `NotAllowedError`. Rather than silently failing or
/// breaking sites that fall back to passwords, we observe `publicKey` failures in-page and
/// offer a per-page banner to open the site in Safari without forwarding query or fragment data.
enum PCodeBrowserPasskey {
    static let messageHandlerName = "pcodePasskey"
    static let safariBundleIdentifier = "com.apple.Safari"

    /// Parsed script-message payload from `scriptJS`.
    struct FailureEvent: Equatable {
        enum Operation: String, Equatable {
            case get
            case create
        }

        let operation: Operation
        let errorName: String
        let mediation: String?

        init(operation: Operation, errorName: String, mediation: String? = nil) {
            self.operation = operation
            self.errorName = errorName
            self.mediation = mediation
        }

        init?(body: Any) {
            guard let dict = body as? [String: Any],
                  let opRaw = dict["op"] as? String,
                  let operation = Operation(rawValue: opRaw),
                  let errorName = dict["errorName"] as? String,
                  !errorName.isEmpty
            else { return nil }
            let rawMediation = (dict["mediation"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            self.operation = operation
            self.errorName = errorName
            self.mediation = rawMediation?.isEmpty == true ? nil : rawMediation
        }
    }

    /// Active fallback banner shown on a tab or popup.
    struct Prompt: Equatable {
        let url: URL
        let operation: FailureEvent.Operation

        var message: String {
            let action = operation == .create ? "Passkey setup" : "Passkey sign-in"
            return "\(action) didn’t finish on \(url.host ?? "this site"). Safari uses a separate session."
        }

        func destination(currentURL: URL?, loading: Bool, suppressed: Bool) -> URL? {
            guard !loading, !suppressed, !PCodeBrowserPasskey.shouldDismissPrompt(self, currentURL: currentURL) else { return nil }
            return safariURL
        }

        /// Sign-in URLs can carry challenges, state and callback tokens. Do not
        /// forward those across browser profiles or promise a session transfer.
        var safariURL: URL? {
            guard PCodeBrowserPasskey.isSecureContext(url), url.user == nil, url.password == nil,
                  var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
            parts.query = nil
            parts.fragment = nil
            return parts.url
        }
    }

    static let maxOfferedPageKeys = 64

    /// Only errors that indicate platform/agent inability to service a WebAuthn passkey.
    static func isFallbackError(_ errorName: String) -> Bool {
        errorName == "NotAllowedError" || errorName == "NotSupportedError"
    }

    /// WebAuthn is only defined in secure contexts (`https://` or `http://localhost` / loopback).
    static func isSecureContext(scheme: String, host: String) -> Bool {
        let s = scheme.lowercased()
        let h = host.lowercased()
        guard !h.isEmpty else { return false }
        if s == "https" { return true }
        if s == "http" {
            return h == "localhost" || h == "127.0.0.1" || h == "::1" || h == "[::1]" || h.hasSuffix(".localhost")
        }
        return false
    }

    static func isSecureContext(_ url: URL) -> Bool {
        guard let scheme = url.scheme, let host = url.host else { return false }
        return isSecureContext(scheme: scheme, host: host)
    }

    /// Resolves the active document URL for a passkey failure: prefers the live URL only when it
    /// shares the committed origin (capturing SPA `pushState` path changes without trusting a
    /// provisional cross-origin navigation), otherwise falls back to `committedURL`.
    static func resolvedPageURL(committed: URL?, live: URL?) -> URL? {
        guard let committed else { return live }
        if let live,
           committed.scheme?.lowercased() == live.scheme?.lowercased(),
           committed.host?.lowercased() == live.host?.lowercased(),
           committed.port == live.port
        {
            return live
        }
        return committed
    }

    /// Whether an active passkey banner should dismiss after an SPA route change (different host or path).
    static func shouldDismissPrompt(_ prompt: Prompt, currentURL: URL?) -> Bool {
        guard let currentURL,
              let promptHost = prompt.url.host?.lowercased(),
              let currentHost = currentURL.host?.lowercased()
        else { return true }
        return promptHost != currentHost || prompt.url.path != currentURL.path
            || prompt.url.scheme != currentURL.scheme || prompt.url.port != currentURL.port
    }

    /// Rate-limit key for a page: combines `documentSerial` (so reloads/full navigations reset)
    /// with lowercased host + path (so query-param retries stay rate-limited while SPA route
    /// changes to a different path get a fresh opportunity). Returns `nil` for non-secure URLs.
    static func pageKey(documentSerial: Int, url: URL?) -> String? {
        guard let url, isSecureContext(url), url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), !host.isEmpty
        else { return nil }
        return "\(documentSerial)|\(host)\(url.path)"
    }

    /// Pure decision for whether a reported passkey failure should surface the Safari banner.
    /// Returns the page key to record when the banner should be shown, or `nil` to ignore.
    static func shouldOfferSafariFallback(
        for event: FailureEvent,
        pageURL: URL?,
        documentSerial: Int,
        offeredPageKeys: Set<String>
    ) -> String? {
        guard isFallbackError(event.errorName) else { return nil }
        // Conditional mediation is passive background autofill probing on login pages;
        // ignore it so normal password logins aren't interrupted by a passkey banner.
        if event.mediation?.lowercased() == "conditional" { return nil }
        guard let key = pageKey(documentSerial: documentSerial, url: pageURL),
              !offeredPageKeys.contains(key)
        else { return nil }
        return key
    }

    /// Opens `url` explicitly in Safari (`com.apple.Safari`), never via the system default
    /// browser because Pcode itself may be registered as the default.
    @discardableResult
    static func openInSafari(_ url: URL) -> Bool {
        guard PCodeBrowserLinkTarget.isWebLink(url),
              let safariURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: safariBundleIdentifier)
        else { return false }
        NSWorkspace.shared.open(
            [url],
            withApplicationAt: safariURL,
            configuration: NSWorkspace.OpenConfiguration()
        )
        return true
    }

    /// Page-world user script (`atDocumentStart`, all frames) that wraps
    /// `navigator.credentials.create` / `.get` when `options.publicKey` is present.
    /// Always calls the real method and rethrows the exact original error so sites that fall
    /// back to passwords continue working normally.
    static let scriptJS = """
        (() => {
          const FLAG = '__pcodePasskeyWrapped';
          const HANDLER = '\(messageHandlerName)';
          const FALLBACK_ERRORS = { NotAllowedError: true, NotSupportedError: true };
          const post = (op, err, options) => {
            try {
              const name = err && typeof err.name === 'string' ? err.name : '';
              if (!FALLBACK_ERRORS[name]) return;
              const mediation = options && typeof options.mediation === 'string' ? options.mediation : '';
              if (mediation.toLowerCase() === 'conditional') return;
              if (options && options.signal && options.signal.aborted) return;
              const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[HANDLER];
              if (handler && typeof handler.postMessage === 'function') {
                handler.postMessage({ op, errorName: name, mediation });
              }
            } catch (_) {}
          };
          const wrapMethod = (target, op) => {
            const orig = target && target[op];
            if (typeof orig !== 'function' || orig[FLAG]) return;
            const wrapped = function(options) {
              const hasPublicKey = Boolean(options && typeof options === 'object' && options.publicKey != null);
              let result;
              try {
                result = orig.apply(this, arguments);
              } catch (err) {
                if (hasPublicKey) post(op, err, options);
                throw err;
              }
              if (!hasPublicKey || !result || typeof result.then !== 'function') {
                return result;
              }
              return result.then(
                (value) => value,
                (err) => {
                  post(op, err, options);
                  throw err;
                }
              );
            };
            try {
              Object.defineProperty(wrapped, FLAG, { value: true });
              Object.defineProperty(wrapped, 'name', { value: orig.name || op });
              Object.defineProperty(target, op, { value: wrapped, writable: true, configurable: true });
            } catch (_) {
              try { target[op] = wrapped; } catch (_) {}
            }
          };
          const proto = typeof CredentialsContainer !== 'undefined' ? CredentialsContainer.prototype : null;
          const container = (typeof navigator !== 'undefined' && navigator.credentials) ? navigator.credentials : null;
          if (proto && typeof proto.get === 'function' && typeof proto.create === 'function') {
            wrapMethod(proto, 'get');
            wrapMethod(proto, 'create');
          } else if (container) {
            wrapMethod(container, 'get');
            wrapMethod(container, 'create');
          }
        })();
        """
}

@MainActor
extension PCodeBrowserTab {
    /// A user signing in during a handoff needs the fallback most. The banner
    /// grants no access: only a native button can open Safari, never a page message.
    var canOfferPasskeyHelp: Bool {
        !isClosed && !agentIsActing && (!isAuthBlocked || isPausedByUser || isWaitingForHuman)
    }

    /// Handles a `pcodePasskey` script message from this tab's page (main frame or subframe).
    @discardableResult
    func handlePasskeyScriptMessage(_ message: WKScriptMessage) -> Bool {
        guard canOfferPasskeyHelp, let view = _webView, message.webView === view
        else { return false }
        let origin = message.frameInfo.securityOrigin
        guard PCodeBrowserPasskey.isSecureContext(scheme: origin.protocol, host: origin.host) else {
            return false
        }
        let pageURL = PCodeBrowserPasskey.resolvedPageURL(
            committed: committedURL,
            live: view.url ?? URL(string: currentURLString)
        )
        return handlePasskeyFailureBody(message.body, pageURL: pageURL)
    }

    /// Pure-ish entry point for tests and `handlePasskeyScriptMessage`.
    @discardableResult
    func handlePasskeyFailureBody(_ body: Any, pageURL: URL?) -> Bool {
        guard canOfferPasskeyHelp, let event = PCodeBrowserPasskey.FailureEvent(body: body)
        else { return false }
        guard let key = PCodeBrowserPasskey.shouldOfferSafariFallback(
            for: event,
            pageURL: pageURL,
            documentSerial: documentSerial,
            offeredPageKeys: passkeyOfferedPageKeys
        ), let url = pageURL else { return false }
        if passkeyOfferedPageKeys.count >= PCodeBrowserPasskey.maxOfferedPageKeys {
            passkeyOfferedPageKeys.removeAll()
        }
        passkeyOfferedPageKeys.insert(key)
        passkeyFallbackPrompt = PCodeBrowserPasskey.Prompt(url: url, operation: event.operation)
        return true
    }

    /// Dismisses a passkey banner when an SPA navigates to a different route (`history.pushState`).
    func dismissPasskeyFallbackIfRouteChanged() {
        guard let prompt = passkeyFallbackPrompt,
              let view = _webView, !view.isLoading
        else { return }
        let liveURL = PCodeBrowserPasskey.resolvedPageURL(committed: committedURL, live: view.url)
        if PCodeBrowserPasskey.shouldDismissPrompt(prompt, currentURL: liveURL) {
            passkeyFallbackPrompt = nil
        }
    }

    /// Opens the active passkey fallback URL explicitly in Safari and dismisses the banner.
    @discardableResult
    func openPasskeyPageInSafari() -> Bool {
        guard let url = passkeyFallbackPrompt?.destination(
            currentURL: _webView?.url ?? committedURL, loading: _webView?.isLoading == true, suppressed: !canOfferPasskeyHelp
        ) else { return false }
        let opened = safariURLOpener(url)
        if opened {
            passkeyFallbackPrompt = nil
        }
        return opened
    }

    /// Dismisses the passkey fallback banner for the current page (the page remains rate-limited).
    func dismissPasskeyFallback() {
        passkeyFallbackPrompt = nil
    }
}
