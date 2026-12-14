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
/// offer a non-modal per-page banner to reopen the current URL explicitly in Safari.
enum PCodeBrowserPasskey {
    static let messageHandlerName = "pcodePasskey"
    static let safariBundleIdentifier = "com.apple.Safari"
    static let bannerMessage = "This site wants a passkey, which Pcode can't provide. Open in Safari?"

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
    }

    /// Only errors that indicate platform/agent inability to service a WebAuthn passkey.
    static func isFallbackError(_ errorName: String) -> Bool {
        errorName == "NotAllowedError" || errorName == "NotSupportedError"
    }

    /// Rate-limit key for a page: combines `documentSerial` (so reloads/full navigations reset)
    /// with lowercased host + path (so query-param retries stay rate-limited while SPA route
    /// changes to a different path get a fresh opportunity). Returns `nil` for non-web URLs.
    static func pageKey(documentSerial: Int, url: URL?) -> String? {
        guard let url, PCodeBrowserLinkTarget.isWebLink(url),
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
    /// Handles a `pcodePasskey` script message from this tab's page (main frame or subframe).
    @discardableResult
    func handlePasskeyScriptMessage(_ message: WKScriptMessage) -> Bool {
        guard !isClosed, let view = _webView, message.webView === view else { return false }
        return handlePasskeyFailureBody(message.body, pageURL: view.url ?? URL(string: currentURLString))
    }

    /// Pure-ish entry point for tests and `handlePasskeyScriptMessage`.
    @discardableResult
    func handlePasskeyFailureBody(_ body: Any, pageURL: URL?) -> Bool {
        guard !isClosed, let event = PCodeBrowserPasskey.FailureEvent(body: body) else { return false }
        guard let key = PCodeBrowserPasskey.shouldOfferSafariFallback(
            for: event,
            pageURL: pageURL,
            documentSerial: documentSerial,
            offeredPageKeys: passkeyOfferedPageKeys
        ), let url = pageURL else { return false }
        passkeyOfferedPageKeys.insert(key)
        passkeyFallbackPrompt = PCodeBrowserPasskey.Prompt(url: url, operation: event.operation)
        return true
    }

    /// Opens the active passkey fallback URL explicitly in Safari and dismisses the banner.
    @discardableResult
    func openPasskeyPageInSafari() -> Bool {
        guard !isClosed, let url = passkeyFallbackPrompt?.url else { return false }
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
