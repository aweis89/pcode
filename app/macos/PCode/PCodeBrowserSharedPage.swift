import Foundation
import WebKit

/// One reviewed document. References are single-use and never recycled, even across grants.
@MainActor
final class PCodeBrowserSharedPage {
    private let tab: PCodeBrowserTab
    private weak var view: WKWebView?
    private let serial: Int
    private let committedAt: Date?
    private let url: URL?
    private static var nextRef = 1
    private let grant = UUID().uuidString
    private var refs: Set<String> = []
    private var busy = false
    var isAuthorized: () -> Bool = { true }

    init(tab: PCodeBrowserTab) {
        self.tab = tab
        view = tab._webView
        serial = tab.documentSerial
        committedAt = tab.documentCommittedAt
        url = tab.committedURL
    }

    private var current: Bool {
        !Task.isCancelled && isAuthorized() && !tab.isClosed && view != nil && tab._webView === view &&
            tab.documentSerial == serial && tab.documentCommittedAt == committedAt &&
            tab.committedURL == url && view?.url == url
    }

    private func run(_ operation: String, ref: String = "", distance: Int = 0,
                     input: String = "", includeOffscreen: Bool = false) async -> [String: Any]? {
        guard current, let url, await tab.isSafeForSignedInRead(), current else { return nil }
        let start = Self.nextRef
        if operation == "preview" { Self.nextRef += Self.limit }
        // Use the direct bridge, not the timeout wrapper that schedules a separate task.
        let result = await tab.evalBridge(Self.script, arguments: [
            "operation": operation, "ref": ref, "distance": distance, "expectedURL": url.absoluteString,
            "input": input, "includeOffscreen": includeOffscreen,
            "start": start, "limit": Self.limit, "requireSafe": true, "grant": grant
        ])
        guard current, result["operation"] as? String == operation else { return nil }
        return result
    }

    private static func clean(_ text: String) -> String {
        PCodeInspectorBrowserStore.sanitizeAgentText(PCodeBrowserBrief.sanitized(text))
            .replacingOccurrences(of: #"@e[0-9]+"#, with: "[page reference]", options: .regularExpression)
    }

    func preview(includeOffscreen: Bool = false) async -> String? {
        guard !busy else { return nil }
        busy = true
        defer { busy = false }
        refs.removeAll()
        guard let result = await run("preview", includeOffscreen: includeOffscreen), let text = result["text"] as? String,
              let controls = result["controls"] as? [[String: String]] else { return nil }
        var lines = ""
        for control in controls {
            guard let ref = control["ref"], let label = control["label"], Self.clean(label) == label else { continue }
            let line = "@\(ref) \(label)\n"
            guard lines.count + line.count <= 3000 else { break }
            refs.insert(ref)
            lines += line
        }
        return String((lines + Self.clean(text)).prefix(6000))
    }

    func perform(_ action: String, params: [String: Any], confirm: (String) async -> Bool) async -> Bool {
        guard !busy, current else { return false }
        busy = true
        defer { busy = false }
        switch action {
        case "scroll":
            guard params.keys.allSatisfy({ ["direction", "amount"].contains($0) }),
                  let direction = params["direction"] as? String,
                  let amount = (params["amount"] ?? 500) as? Int, (1...10000).contains(amount) else { return false }
            let distance: Int
            switch direction {
            case "up": distance = -amount
            case "down": distance = amount
            case "top": distance = -Int(Int32.max)
            case "bottom": distance = Int(Int32.max)
            default: return false
            }
            // Scrolling never refreshes the approved text or discovers new refs.
            return await run("scroll", distance: distance) != nil
        case "click", "type":
            guard let raw = params["ref"] as? String,
                  action == "click" || params["text"] is String else { return false }
            let ref = raw.hasPrefix("@") ? String(raw.dropFirst()) : raw
            guard refs.contains(ref) else { return false }
            refs.removeAll()
            guard let result = await run("describe", ref: ref), let label = result["label"] as? String,
                  let target = result["target"] as? String, current else { return false }
            if action == "type" {
                guard target == "text field", params.keys.allSatisfy({ ["ref", "text", "submit"].contains($0) }),
                      (params["submit"] ?? false) as? Bool == false, let text = params["text"] as? String,
                      !text.isEmpty, text.utf8.count <= 512, Self.clean(text) == text,
                      text.range(of: #"[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]"#, options: .regularExpression) == nil,
                      await confirm("Enter this text in “\(label)” on \(url?.host ?? "this site")?\nThe site may save it immediately.\n\n\(text)") else { return false }
                return await run("type", ref: ref, input: text) != nil
            }
            guard params.count == 1, target != "text field",
                  await confirm("Click “\(label)”?\nTarget: \(target)") else { return false }
            return await run("click", ref: ref) != nil
        default: return false
        }
    }

    private static let limit = 30
    // Only the isolated world retains nodes. Repeat the entire auth probe in this same
    // synchronous JS turn: neither a prompt nor an IPC round trip is an atomic guard.
    private static let script = #"""
    (() => {
      if (location.href !== expectedURL || document.URL !== expectedURL || !(\#(PCodeBrowserTab.authPageJS))) return null;
      const key = Symbol.for('pcode.sharedPage');
      const state = globalThis[key];
      if (operation !== 'preview' && (state?.grant !== grant || state.doc !== document)) return null;
      if (operation === 'scroll') {
        window.scrollBy({top: distance, behavior: 'instant'});
        return {operation};
      }
      const hidden = 'select,option,script,style,noscript,template,[contenteditable],[role="textbox" i],[hidden],[inert],[aria-hidden="true" i]';
      const excluded = 'input,textarea,' + hidden;
      function visible(el, rect, field = false) {
        if (!rect || el.closest(field ? hidden : excluded)) return false;
        const l = Math.max(0, rect.left), r = Math.min(innerWidth, rect.right);
        const t = Math.max(0, rect.top), b = Math.min(innerHeight, rect.bottom);
        if (l >= r || t >= b || !el.contains(document.elementFromPoint((l+r)/2, (t+b)/2))) return false;
        for (let node = el; node; node = node.parentElement) {
          const css = getComputedStyle(node);
          if (css.visibility !== 'visible' || Number(css.opacity) === 0 || css.contentVisibility === 'hidden' ||
              css.webkitTextSecurity && css.webkitTextSecurity !== 'none') return false;
        }
        return true;
      }
      const sensitive = /sign[ _-]?(in|up|out|on)|log[ _-]?(in|out)|auth|oauth|sso|saml|oidc|pass(word|code|key)|verify|verification|challenge|otp|2fa|mfa|token|secret|session|reset|recover|redirect|callback|consent|approve|confirm|submit|magic[ _-]?link|api[ _-]?key|credential|webauthn|access[ _-]?key|bearer|(?:^|\W)(?:pin|key|code|invite|pwd|ticket)(?:$|\W)/i;
      function describe(el) {
        const field = el instanceof HTMLTextAreaElement || (el instanceof HTMLInputElement && el.type === 'search');
        if (!el.isConnected || el.ownerDocument !== document || !visible(el, el.getBoundingClientRect(), field) ||
            el.closest('form,label,[role="form" i],[aria-disabled="true" i],:disabled') ||
            el.parentElement?.closest('button,a') || el.querySelector('button,a,input,textarea,select,[contenteditable]')) return null;
        if (field) {
          // Only empty, standalone, explicitly labelled searches and drafts. Never
          // focus a field, synthesize keystrokes, submit, or return its value.
          const label = el.getAttribute('aria-label') || el.placeholder;
          if (el.form || el.readOnly || el.value.length || el.matches('[form],[list],[pattern],[required],[autofocus]') ||
              (el.autocomplete && el.autocomplete !== 'off') || sensitive.test(el.id + ' ' + el.name) ||
              !/^(search(?: issues| events| projects| tasks)?|draft|comment|description|notes|message)$/i.test(label)) return null;
          // The human must be able to identify the exact target by its label.
          for (const other of document.querySelectorAll('input,textarea')) {
            if (other !== el && (other.getAttribute('aria-label') || other.placeholder || '').trim().toLowerCase() === label.toLowerCase()) return null;
          }
          return {label: '[text] ' + label, target: 'text field'};
        }
        if (!(el instanceof HTMLButtonElement || el instanceof HTMLAnchorElement)) return null;
        for (const child of el.querySelectorAll('*')) {
          if (!visible(child, child.getBoundingClientRect())) return null;
        }
        const label = el.innerText.trim().replace(/\s+/g, ' ');
        if (!label || label.length > 120 || /[\p{Cc}\p{Cf}]/u.test(label) || sensitive.test(label)) return null;
        if (el instanceof HTMLButtonElement && el.type === 'button' && !el.form &&
            !el.matches('[form],[formaction],[popovertarget],[commandfor]')) return {label, target: 'button on ' + expectedURL};
        if (!(el instanceof HTMLAnchorElement) || !el.hasAttribute('href') ||
            el.matches('[download],[ping],[attributionsrc]') || (el.target && el.target !== '_self') ||
            document.querySelector('base[target]')) return null;
        const url = new URL(el.href);
        if (url.protocol !== 'https:' || url.origin !== location.origin || url.username || url.password ||
            /[?#]/.test(url.href) || !/^\/[a-zA-Z0-9_\-./]*$/.test(url.pathname) ||
            sensitive.test(url.pathname) || /[a-z0-9_-]{24,}/i.test(url.pathname) || url.href.length > 300) return null;
        return {label, target: url.href};
      }
      if (operation === 'preview') {
        const refs = new Map(), controls = [];
        globalThis[key] = {doc: document, grant, refs};
        for (const el of document.querySelectorAll('button,a[href],input[type=search],textarea')) {
          const info = describe(el);
          if (!info) continue;
          const ref = 'e' + (start + refs.size);
          refs.set(ref, {el, ...info});
          controls.push({ref, label: info.label});
          if (refs.size === limit) break;
        }
        // Walk rendered text nodes, never field values, HTML, attributes or editable text.
        const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
        const range = document.createRange();
        let text = '';
        while (walker.nextNode() && text.length < 12000) {
          const node = walker.currentNode, el = node.parentElement;
          if (!el || el.closest(excluded)) continue;
          range.selectNodeContents(node);
          const rect = range.getBoundingClientRect();
          if (rect.top < 0 || rect.height <= 0 || rect.width <= 0 || rect.left < 0 || rect.right > innerWidth) continue;
          if (rect.bottom <= innerHeight) {
            if (!visible(el, rect)) continue;
          } else {
            if (!includeOffscreen || rect.bottom + scrollY > document.documentElement.scrollHeight ||
                el.closest('form,[role=form]') || !el.checkVisibility?.({opacityProperty:true,visibilityProperty:true})) continue;
            let clipped = false;
            for (let parent = el; parent; parent = parent.parentElement) {
              const css = getComputedStyle(parent);
              if (css.clipPath !== 'none' || css.clip !== 'auto' || css.position === 'fixed' ||
                  css.webkitTextSecurity && css.webkitTextSecurity !== 'none') { clipped = true; break; }
              if (parent === document.scrollingElement) continue;
              const box = parent.getBoundingClientRect();
              if ((css.overflowY !== 'visible' && (rect.top < box.top || rect.bottom > box.bottom)) ||
                  (css.overflowX !== 'visible' && (rect.left < box.left || rect.right > box.right))) { clipped = true; break; }
            }
            if (clipped) continue;
          }
          text += node.data.slice(0, 12000).replace(/\s+/g, ' ') + ' ';
        }
        return {operation, text, controls};
      }
      const saved = state.refs.get(ref);
      if (!saved) return null;
      const info = describe(saved.el);
      if (!info || info.label !== saved.label || info.target !== saved.target) return null;
      if (operation === 'describe') return {operation, ...info};
      if (operation === 'type' && info.target === 'text field') {
        state.refs.clear();
        saved.el.value = input;
        saved.el.dispatchEvent(new Event('input', {bubbles:true}));
        return {operation};
      }
      if (operation !== 'click' || info.target === 'text field') return null;
      state.refs.clear();
      saved.el.click();
      return {operation};
    })()
    """#
}
