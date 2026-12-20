// MARK: - Injected JavaScript

extension PCodeInspectorBrowserStore {
    /// Private-world agent bridge: ref-based snapshots, click/type/scroll, and zero-knowledge field tainting.
    /// Kept as two literals only so neither source file grows unwieldy; joined with the blank
    /// line that separated them when they were one literal.
    static let agentBridgeJS = agentBridgeJSHead + "\n\n" + agentBridgeJSTail

    /// First half of `agentBridgeJS`: bridge setup, ref-based snapshots, and masking.
    private static let agentBridgeJSHead = #"""
    (function() {
      // Once per document, not per window: when a same-origin page replaces an iframe's initial
      // about:blank, WebKit keeps the window (and anything set on it), but the new document
      // still needs its own token, registration, and taint listeners.
      var bridgeDocs = window.__pcodeBridgeDocs;
      if (!bridgeDocs) {
        bridgeDocs = new WeakSet();
        Object.defineProperty(window, '__pcodeBridgeDocs', { value: bridgeDocs });
      }
      if (bridgeDocs.has(document)) return;
      bridgeDocs.add(document);
      var bridgeDocument = document;
      // Subframes track local taint and fills. Only the main frame exposes agent actions.
      var isTopFrame = window.top === window;
      // Random per-document id, visible only in this content world. Swift uses it to tell which
      // document answered and to refuse a fill once another document has replaced it.
      var frameToken = '';
      if (!isTopFrame) {
        var tokenBytes = new Uint8Array(16);
        crypto.getRandomValues(tokenBytes);
        frameToken = Array.prototype.map.call(tokenBytes, function(b) {
          return ('0' + b.toString(16)).slice(-2);
        }).join('');
      }
      var refs = new Map();
      // Share taint within the private world: a page can adopt a human-filled node from
      // a same-origin frame, changing its ownerDocument without firing another input event.
      var tainted = new WeakSet();
      try {
        if (!window.top.__pcodeTainted) {
          Object.defineProperty(window.top, '__pcodeTainted', { value: tainted });
        }
        tainted = window.top.__pcodeTainted;
      } catch (_) { /* Cross-origin frames keep their own set. */ }
      // Track exact agent-dispatched Event instances per target element (never a global flag),
      // so neither an autofill on another field nor a page/extension listener dispatching a nested
      // synthetic input/change back onto the same element can bypass tainting.
      var agentEvents = new WeakMap();
      try {
        if (!window.top.__pcodeAgentEvents) {
          Object.defineProperty(window.top, '__pcodeAgentEvents', { value: agentEvents });
        }
        agentEvents = window.top.__pcodeAgentEvents;
      } catch (_) { /* Cross-origin frames keep their own map. */ }
      function dispatchAgentEvent(el, event) {
        if (el && el.nodeType === 1 && event) agentEvents.set(event, el);
        try {
          return el.dispatchEvent(event);
        } finally {
          if (event) agentEvents.delete(event);
        }
      }
      // Private-values mode, for tabs that run web extensions: an extension can write a login
      // into any field without firing an event, so an editable value is private unless it is
      // exactly what the agent typed there. Shared across frames like taint.
      var privateValues = window.__pcodePrivateValues === true;
      var agentValues = new WeakMap();
      try {
        if (!window.top.__pcodeAgentValues) {
          Object.defineProperty(window.top, '__pcodeAgentValues', { value: agentValues });
        }
        agentValues = window.top.__pcodeAgentValues;
      } catch (_) { /* Cross-origin frames keep their own map. */ }
      var savedMasks = [];
      var maskedState = null;
      var sensitiveRe = /(passw|passcode|otp|totp|2fa|mfa|pin|cvv|cvc|card.?num|secret|token|verification.?code|security.?code|auth.?code)/i;
      var extensionSchemeStartRe = /^\s*(?:safari-web-extension|webkit-extension|chrome-extension):/i;
      var extensionSchemeRe = /(?:safari-web-extension|webkit-extension|chrome-extension):/i;
      var shadowHostTags = {
        div: 1, span: 1, aside: 1, section: 1, header: 1, footer: 1,
        nav: 1, main: 1, article: 1, blockquote: 1
      };
      var nonExtensionRoles = {
        checkbox: 1, radio: 1, 'switch': 1, slider: 1, progressbar: 1,
        separator: 1, status: 1, alert: 1
      };
      var loginAnchorCache = null;

      function hasExtensionOrigin(el, computedStyle) {
        if (!el || el.nodeType !== 1) return false;
        try {
          if (el.ownerDocument && extensionSchemeStartRe.test(String(el.ownerDocument.URL || ''))) return true;
        } catch (_) {}
        var attrs = ['src', 'href', 'data', 'action', 'formaction'];
        for (var i = 0; i < attrs.length; i++) {
          var val = el.getAttribute(attrs[i]);
          if (val && extensionSchemeStartRe.test(val)) return true;
        }
        try {
          var style = computedStyle;
          if (!style) {
            var inlineBg = el.style && el.style.backgroundImage;
            if (inlineBg && extensionSchemeRe.test(inlineBg)) return true;
            var view = (el.ownerDocument && el.ownerDocument.defaultView) || window;
            style = view.getComputedStyle(el);
          }
          if (style && style.backgroundImage && style.backgroundImage !== 'none' &&
              extensionSchemeRe.test(style.backgroundImage)) {
            return true;
          }
        } catch (_) {}
        return false;
      }

      function collectLoginAnchorsInDoc(doc, anchors) {
        var extra = queryAllDeep(
          doc,
          'input[type="password"], input[autocomplete*="password"], input[autocomplete*="one-time-code"], input[autocomplete*="username"]'
        );
        for (var j = 0; j < extra.length; j++) {
          if (isVisible(extra[j]) && anchors.indexOf(extra[j]) === -1) anchors.push(extra[j]);
        }
        var frames = queryAllDeep(doc, 'iframe, frame');
        for (var f = 0; f < frames.length; f++) {
          try {
            var childDoc = frames[f].contentDocument;
            if (childDoc) collectLoginAnchorsInDoc(childDoc, anchors);
          } catch (_) {}
        }
      }

      function loginAnchors() {
        if (loginAnchorCache) return loginAnchorCache;
        var anchors = [];
        try {
          var f = findLoginFields();
          if (f.username) anchors.push(f.username);
          if (f.password) anchors.push(f.password);
          if (f.otp) anchors.push(f.otp);
          for (var i = 0; i < f.otpBoxes.length; i++) {
            if (anchors.indexOf(f.otpBoxes[i]) === -1) anchors.push(f.otpBoxes[i]);
          }
        } catch (_) {}
        collectLoginAnchorsInDoc(document, anchors);
        var out = [];
        for (var k = 0; k < anchors.length; k++) {
          var box = viewportBox(anchors[k]);
          if (box && box.width > 0 && box.height > 0) {
            out.push({ el: anchors[k], box: box });
          }
        }
        loginAnchorCache = out;
        queueMicrotask(function() { loginAnchorCache = null; });
        return out;
      }

      function nearLoginGeometry(el, box, margin) {
        var anchors = loginAnchors();
        if (!anchors.length || !box) return { near: false, overlaps: false };
        var near = false, overlaps = false;
        for (var i = 0; i < anchors.length; i++) {
          var a = anchors[i];
          if (a.el === el) continue;
          var ab = a.box;
          if (box.left < ab.left + ab.width && box.left + box.width > ab.left &&
              box.top < ab.top + ab.height && box.top + box.height > ab.top) {
            overlaps = true;
            near = true;
            break;
          }
          var horiz = box.left <= ab.left + ab.width + margin && box.left + box.width >= ab.left - margin;
          var vert = box.top <= ab.top + ab.height + margin && box.top + box.height >= ab.top - margin;
          if (horiz && vert) near = true;
        }
        return { near: near, overlaps: overlaps };
      }

      function hasPseudoContent(view, el) {
        try {
          var before = view.getComputedStyle(el, '::before').content;
          if (before && before !== 'none' && before !== 'normal' && before !== '""' && before !== "''") return true;
          var after = view.getComputedStyle(el, '::after').content;
          if (after && after !== 'none' && after !== 'normal' && after !== '""' && after !== "''") return true;
        } catch (_) {}
        return false;
      }

      // Best-effort stripping of extension-injected UI (known extension schemes and closed/unknown
      // shadow hosts next to login fields).
      // Limits: WebKit's agent content world shares the DOM with content scripts and cannot
      // distinguish plain first-party light DOM from light DOM injected without extension URLs;
      // similarly, `el.shadowRoot` is null for both closed shadow hosts and shadow-less elements,
      // so closed-shadow detection relies on valid shadow-host tags / custom elements with empty
      // light DOM and overlay/interactive signals adjacent to login fields. Hard isolation still
      // rests on the per-tab access gate, private-values mode, narrow tainting, and screenshot
      // revalidation/masking.
      // This world may see closed roots too (PCodeBrowserAgentReach.makeAgentWorld), but these
      // heuristics were built for a page's view of a host, where only an open root shows.
      function openShadowRoot(el) {
        var root = el && el.shadowRoot;
        return root && root.mode !== 'closed' ? root : null;
      }
      // The shadow root to read and act inside: open roots, and closed ones on page content.
      // A closed root that loads extension resources is extension UI and stays opaque.
      function shadowOf(el) {
        var root = el && el.shadowRoot;
        if (!root || root.mode !== 'closed') return root || null;
        // A tab running web extensions keeps every closed root opaque: extension UI there can't
        // be told from page content reliably (adopted stylesheets, blob: assets, CSS-in-JS).
        if (privateValues || isExtensionElement(el)) return null;
        try {
          if (root.querySelector('[src*="-extension:" i],[href*="-extension:" i],[data*="-extension:" i]')) return null;
          var styles = root.querySelectorAll('style');
          for (var i = 0; i < styles.length; i++) {
            if (extensionSchemeRe.test(styles[i].textContent || '')) return null;
          }
        } catch (_) { return null; }
        return root;
      }
      function isClosedShadowHostNearLogin(el, computedStyle) {
        if (!el || el.nodeType !== 1 || openShadowRoot(el) || el.isContentEditable) return false;
        var tag = el.localName || '';
        var isCustom = tag.indexOf('-') !== -1;
        if (!isCustom && !shadowHostTags[tag]) return false;
        if (el.childNodes.length !== 0) return false;
        if (!loginAnchors().length) return false;
        var role = (el.getAttribute('role') || '').toLowerCase();
        if (role && nonExtensionRoles[role]) return false;
        var box = viewportBox(el);
        if (!box || box.width <= 0 || box.height <= 0) return false;
        var geom = nearLoginGeometry(el, box, isCustom ? 64 : 40);
        if (!geom.near) return false;
        if (isCustom) return true;
        var view = (el.ownerDocument && el.ownerDocument.defaultView) || window;
        if (hasPseudoContent(view, el)) return false;
        var style = computedStyle || view.getComputedStyle(el);
        if (!style) return false;
        // Never treat viewport-sized modal backdrops, non-interactive decorative overlays, or
        // first-party CSS-icon buttons (background/mask image without an extension scheme) as
        // closed shadow hosts.
        var vw = Math.max(window.innerWidth || 0, 1);
        var vh = Math.max(window.innerHeight || 0, 1);
        if ((box.width >= vw * 0.6 && box.height >= vh * 0.6) || (box.width > 520 && box.height > 520)) return false;
        if (style.pointerEvents === 'none') return false;
        if ((style.backgroundImage && style.backgroundImage !== 'none') ||
            (style.maskImage && style.maskImage !== 'none') ||
            (style.webkitMaskImage && style.webkitMaskImage !== 'none')) return false;
        var positioned = style.position === 'fixed' || style.position === 'absolute';
        var z = parseInt(style.zIndex, 10);
        if (positioned && (geom.overlaps || (Number.isFinite(z) && z > 0))) return true;
        if (el.matches(semanticSelector) || el.hasAttribute('aria-label')) return true;
        return false;
      }

      function isExtensionElement(el, computedStyle) {
        if (!el || el.nodeType !== 1) return false;
        if (el === document.body || el === document.documentElement || el === annotations) return false;
        if (hasExtensionOrigin(el, computedStyle)) return true;
        return isClosedShadowHostNearLogin(el, computedStyle);
      }

      function isInsideExtensionUI(el) {
        for (var node = el; node; node = node.parentElement || (node.getRootNode && node.getRootNode().host)) {
          if (isExtensionElement(node)) return true;
        }
        return false;
      }

      function isSensitive(el) {
        if (!el || el.nodeType !== 1) return false;
        if (tainted.has(el)) return true;
        // The child, not the top window, received trusted edits and native fills.
        if (el.ownerDocument !== bridgeDocument) {
          try {
            if (el.ownerDocument.defaultView.__pcodeBrowser.isSensitive(el)) return true;
          } catch (_) { return true; }
        }
        var tag = (el.tagName || '').toLowerCase();
        var isEditable = tag === 'input' || tag === 'textarea' || el.isContentEditable;
        if (!isEditable) return false;
        var copied = filledValues();
        if (copied.length && copied.indexOf(String(el.value || el.textContent || '')) !== -1) {
          tainted.add(el);
          return true;
        }
        var type = (el.getAttribute('type') || '').toLowerCase();
        if (type === 'password') {
          tainted.add(el);
          return true;
        }
        var ac = (el.getAttribute('autocomplete') || '').toLowerCase();
        if (ac.indexOf('password') !== -1 || ac.indexOf('one-time-code') !== -1 || ac.indexOf('cc-') !== -1) {
          tainted.add(el);
          return true;
        }
        var hints = [
          el.getAttribute('name') || '',
          el.getAttribute('id') || '',
          el.getAttribute('aria-label') || '',
          el.getAttribute('placeholder') || ''
        ].join(' ');
        if (sensitiveRe.test(hints)) {
          tainted.add(el);
          return true;
        }
        if (isSplitOTPInput(el)) {
          return true;
        }
        return false;
      }

      function isSplitOTPInput(el) {
        if (!el || (el.tagName || '').toLowerCase() !== 'input') return false;
        if (!isTextLike(el) || el.maxLength !== 1) return false;
        var scope = el.form;
        if (!scope) {
          var cur = el;
          for (var depth = 0; depth < 3; depth++) {
            var next = cur.parentElement || (cur.getRootNode && cur.getRootNode().host);
            if (!next || next === document.body || next === document.documentElement) break;
            cur = next;
          }
          scope = cur === el ? el.getRootNode() : cur;
        }
        if (!scope) return false;
        var siblings = queryAllDeep(scope, 'input').filter(function(node) {
          return isTextLike(node) && node.maxLength === 1 && isVisible(node);
        });
        if (siblings.length >= 4 && siblings.length <= 8 && siblings.indexOf(el) !== -1) {
          for (var i = 0; i < siblings.length; i++) tainted.add(siblings[i]);
          return true;
        }
        return false;
      }

      function editableValue(el) {
        return String((el.isContentEditable ? el.textContent : el.value) || '');
      }

      function hasPrivateValue(el) {
        if (!privateValues || !el || el.nodeType !== 1) return false;
        // A select an extension changed (card expiry, country) is private too; its untouched
        // default isn't anyone's fill.
        if (el.tagName === 'SELECT') {
          var changed = Array.prototype.some.call(el.options, function(o) { return o.selected !== o.defaultSelected; });
          return changed && agentValues.get(el) !== el.value;
        }
        if (!el.matches('input,textarea') && !el.isContentEditable) return false;
        if (el.matches('input[type=checkbox],input[type=radio],input[type=file],input[type=submit],' +
            'input[type=button],input[type=reset],input[type=image],input[type=range],input[type=color]')) return false;
        var value = editableValue(el);
        return value !== '' && agentValues.get(el) !== value;
      }

      // Taint editable controls on trusted AND synthetic input/change events unless this exact
      // element has an in-flight agent edit. Survives password show/hide type toggles, textareas,
      // contenteditable, open shadow roots, and same-origin frames.
      function isEditableControl(el) {
        if (!el || el.nodeType !== 1) return false;
        var tag = (el.tagName || '').toLowerCase();
        return tag === 'input' || tag === 'textarea' || tag === 'select' || !!el.isContentEditable;
      }
      function taintEditable(el) {
        if (!el || el.nodeType !== 1) return;
        tainted.add(el);
        if (el.isContentEditable) {
          for (var cur = el.parentElement; cur && cur.isContentEditable; cur = cur.parentElement) {
            tainted.add(cur);
          }
        }
      }
      // Note: open shadow roots created via `attachShadow({ mode: 'open' })` on an existing node
      // after `load` do not fire `MutationObserver` `childList`; we attach listeners via `focusin`,
      // `onEdit` composedPath traversal, and DOM walks (`readPage` / `queryAllDeep`).
      function onEdit(e) {
        if (typeof e.composedPath === 'function') {
          var path = e.composedPath();
          for (var p = 0; p < path.length; p++) {
            if (path[p] && path[p].host && path[p].nodeType === 11) watchRoot(path[p]);
          }
        }
        var target = (typeof e.composedPath === 'function' && e.composedPath()[0]) || e.target;
        if (target && target.nodeType === 3) target = target.parentElement;
        if (!target || target.nodeType !== 1) return;
        if (e.isTrusted) {
          // Native checkbox activation can fire trusted input/change even for a synthetic click.
          if (target.__pcodeChecking || isNativeAgentEdit(target)) return;
          // The `change` a blur fires after the agent's native typing, while the field still
          // holds exactly that text. Any edit by a person fires trusted `input` first.
          if (e.type === 'change' && agentValues.has(target) && agentValues.get(target) === editableValue(target)) return;
          taintEditable(target);
          return;
        }
        if (!isEditableControl(target)) return;
        // Exempt only the exact Event instance dispatched by our own agent operation on this element.
        if (agentEvents.get(e) === target || target.__pcodeChecking) return;
        taintEditable(target);
      }
      // The element the agent is driving with real AppKit input right now (see
      // PCodeBrowserAgentReach.extensionJS). Its trusted edits are the agent's, not a human's;
      // a label's or a contenteditable host's own control counts too.
      var nativeAgentEdit = null;
      function isNativeAgentEdit(target) {
        var el = nativeAgentEdit;
        if (!el || !target) return false;
        return target === el || (el.contains && el.contains(target)) ||
          (el.tagName === 'LABEL' && el.control === target);
      }
      // Inputs that were ever password fields, so a "show password" toggle to type=text still
      // counts as holding a credential (`hasPendingCredential`).
      var credentialInputs = new WeakSet();
      var watchedRoots = new WeakSet();
      function scanTreeForTaintAndShadows(node) {
        if (!node) return;
        if (node.nodeType === 1) {
          if ((node.tagName || '').toLowerCase() === 'input' &&
              (node.getAttribute('type') || '').toLowerCase() === 'password') {
            tainted.add(node);
          }
          if (node.shadowRoot) {
            watchRoot(node.shadowRoot);
            scanTreeForTaintAndShadows(node.shadowRoot);
          }
        }
        if (typeof node.querySelectorAll === 'function') {
          var pws = node.querySelectorAll('input[type="password"]');
          for (var i = 0; i < pws.length; i++) tainted.add(pws[i]);
          var all = node.querySelectorAll('*');
          for (var j = 0; j < all.length; j++) {
            if (all[j].shadowRoot) {
              watchRoot(all[j].shadowRoot);
              scanTreeForTaintAndShadows(all[j].shadowRoot);
            }
          }
        }
      }
      function watchRoot(root) {
        if (!root || watchedRoots.has(root)) return;
        watchedRoots.add(root);
        root.addEventListener('input', onEdit, true);
        root.addEventListener('change', onEdit, true);
        if (typeof MutationObserver === 'function') {
          try {
            var mo = new MutationObserver(function(records) {
              for (var i = 0; i < records.length; i++) {
                var r = records[i];
                if (r.type === 'attributes' && r.attributeName === 'type') {
                  var target = r.target;
                  if (target && target.nodeType === 1) {
                    if ((r.oldValue || '').toLowerCase() === 'password' ||
                        (target.getAttribute('type') || '').toLowerCase() === 'password') {
                      tainted.add(target);
                      credentialInputs.add(target);
                    }
                  }
                } else if (r.type === 'childList') {
                  for (var j = 0; j < r.addedNodes.length; j++) {
                    scanTreeForTaintAndShadows(r.addedNodes[j]);
                  }
                }
              }
            });
            mo.observe(root, {
              subtree: true,
              childList: true,
              attributes: true,
              attributeFilter: ['type'],
              attributeOldValue: true
            });
          } catch (_) {}
        }
      }
      watchRoot(document);
      document.addEventListener('DOMContentLoaded', function() { scanTreeForTaintAndShadows(document); }, { once: true });
      window.addEventListener('load', function() { scanTreeForTaintAndShadows(document); }, { once: true });
      document.addEventListener('focusin', function(e) {
        if (typeof e.composedPath !== 'function') return;
        var path = e.composedPath();
        for (var i = 0; i < path.length; i++) {
          if (path[i] && path[i].host && path[i].nodeType === 11) {
            watchRoot(path[i]);
            scanTreeForTaintAndShadows(path[i]);
          }
        }
      }, true);

      // Current private text values here and in same-origin frames, so a copy the page made of
      // one (a "Continue as ..." chip, the title, an error) is scrubbed too. A value copied and
      // then cleared from its field can't be caught. Cached for one synchronous pass.
      var privateCache = null;
      function privateCopies() {
        if (!privateValues) return [];
        if (privateCache) return privateCache;
        var out = [];
        var all = queryAllDeep(document, editableSelector);
        for (var i = 0; i < all.length; i++) {
          var el = all[i];
          if (el.tagName === 'IFRAME') {
            try {
              var child = el.contentWindow && el.contentWindow.__pcodeBrowser;
              if (child && child.privateCopies) out = out.concat(child.privateCopies());
            } catch (_) {}
          } else if (el.tagName !== 'SELECT' && hasPrivateValue(el)) {
            var v = editableValue(el);
            if (v.length >= 3) out.push(v);
          }
        }
        privateCache = out;
        queueMicrotask(function() { privateCache = null; });
        return out;
      }

      var editableSelector = 'input, textarea, select, [contenteditable]:not([contenteditable=false]), iframe';

      function queryAllDeep(root, selector) {
        var out = [];
        if (!root || typeof root.querySelectorAll !== 'function') return out;
        var matched = root.querySelectorAll(selector);
        for (var i = 0; i < matched.length; i++) {
          out.push(matched[i]);
        }
        var all = root.querySelectorAll('*');
        for (var j = 0; j < all.length; j++) {
          if (all[j].shadowRoot) {
            watchRoot(all[j].shadowRoot);
            var inner = queryAllDeep(all[j].shadowRoot, selector);
            for (var k = 0; k < inner.length; k++) out.push(inner[k]);
          }
        }
        return out;
      }

      function isVisible(el) {
        if (!el || !el.getBoundingClientRect) return false;
        var view = (el.ownerDocument && el.ownerDocument.defaultView) || window;
        var style = view.getComputedStyle(el);
        if (!style || style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') {
          return false;
        }
        var r = el.getBoundingClientRect();
        return r.width > 0 && r.height > 0;
      }

      function redact(value) {
        var text = String(value || '');
        // Scrub before clipping or quoting. A truncation boundary can bisect a password.
        filledValues().concat(privateCopies()).forEach(function(v) { text = text.split(v).join('[REDACTED]'); });
        return text;
      }

      function labelFor(el, noText) {
        function caption(node) {
          // An ancestor's innerText can include a tainted editor or a textarea's default.
          if (!node || isSensitive(node) || node.isContentEditable || node.matches('input,textarea,select') ||
              node.querySelector('textarea,[contenteditable]') || node.shadowRoot) return '';
          return node.innerText || '';
        }
        var ids = (el.getAttribute('aria-labelledby') || '').trim();
        var label = ids && ids.split(/\s+/).map(function(id) {
          return caption(el.getRootNode().getElementById(id));
        }).join(' ').trim();
        label = label || el.getAttribute('aria-label') || caption(el.labels && el.labels[0]) ||
          el.getAttribute('alt') || el.getAttribute('placeholder') || el.getAttribute('title');
        if (!label && !noText && !isSensitive(el)) {
          label = el.matches('input[type=submit],input[type=button],input[type=reset]') ? el.value : caption(el);
        }
        return redact(label).replace(/\s+/g, ' ').trim().slice(0, 100);
      }

      // Identity belongs to a node, not its position. A stale ref must never target a replacement.
      var nodeRefs = new WeakMap();
      var nextRef = 1;
      function refFor(el) {
        if (isInsideExtensionUI(el)) return null;
        var key = nodeRefs.get(el);
        if (!key) {
          key = '@e' + nextRef++;
          nodeRefs.set(el, key);
        }
        refs.set(key, el);
        return key;
      }

      function resolveRef(raw) {
        var key = String(raw || '').trim();
        if (!key.startsWith('@')) key = '@' + key;
        var el = refs.get(key);
        if (el && isInsideExtensionUI(el)) {
          refs.delete(key);
          return null;
        }
        try {
          // isConnected stays true in a detached frame's old document.
          for (var node = el; node && node.isConnected;) {
            var doc = node.ownerDocument;
            if (doc === document) return el;
            node = doc.defaultView && doc.defaultView.frameElement;
            if (!node || node.contentDocument !== doc) break;
          }
        } catch (_) {}
        refs.delete(key);
        return null;
      }

      function inViewport(el) {
        var r = el.getBoundingClientRect();
        var view = el.ownerDocument.defaultView;
        while (view) {
          if (r.bottom <= 0 || r.right <= 0 || r.top >= view.innerHeight || r.left >= view.innerWidth) return false;
          if (view === window) return true;
          var frame = view.frameElement;
          if (!frame) return false;
          var box = frame.getBoundingClientRect();
          var x = box.left + frame.clientLeft, y = box.top + frame.clientTop;
          r = { top: y + r.top, bottom: y + r.bottom, left: x + r.left, right: x + r.right };
          view = frame.ownerDocument.defaultView;
        }
        return false;
      }

      function disabled(el) {
        return el.matches(':disabled') || !!el.closest('[inert],[aria-disabled=true]');
      }

      function describe(el) {
        var tag = el.localName;
        var role = el.getAttribute('role') || (tag === 'input' ? 'input:' + el.type :
          el.matches('a[href]') ? 'link' : /^h[1-6]$/.test(tag) ? 'heading' : tag);
        var line = '[' + redact(role).replace(/\s+/g, ' ').slice(0, 40) + '] ' + JSON.stringify(labelFor(el));
        if (disabled(el)) line += ' disabled';
        if (el.required) line += ' required';
        if (!isSensitive(el) && !hasPrivateValue(el) && el.matches('input,textarea,select') && el.matches(':user-invalid')) line += ' invalid';
        if (el.tagName === 'SELECT' && !isSensitive(el)) {
          line += ' options=' + JSON.stringify(Array.from(el.options).slice(0, 12).map(o => redact(o.value).slice(0, 40)));
        }
        if (el.readOnly) line += ' readonly';
        if (el.matches(':focus')) line += ' focused';
        ['checked', 'expanded', 'pressed', 'selected', 'current', 'invalid', 'required'].forEach(function(name) {
          var state = el.getAttribute('aria-' + name);
          if (state) line += ' ' + name + '=' + redact(state).replace(/\s+/g, ' ').slice(0, 24);
        });
        if (el.matches('input,textarea,select') || el.isContentEditable) {
          if (isSensitive(el) || hasPrivateValue(el)) line += ' value=[REDACTED]';
          else if (el.matches('input[type=checkbox],input[type=radio]')) line += el.checked ? ' checked' : ' unchecked';
          else if (el.value && el.type !== 'file') line += ' value=' + JSON.stringify(redact(el.value).slice(0, 60));
        }
        if (el.ownerDocument !== document) line += ' (frame)';
        if (el.getRootNode().host) line += ' (shadow)';
        return line;
      }

      var semanticSelector = 'a[href],button,input:not([type=hidden]),textarea,select,summary,dialog,h1,h2,h3,h4,h5,h6,' +
        '[tabindex]:not([tabindex="-1"]),[contenteditable]:not([contenteditable=false]),' +
        '[role]:not([role=presentation]):not([role=none]):not([role=generic])';

      // Walk the composed tree once, including assigned slots. Never mutate the page to hide
      // editors, and never fall back to reading a cross-origin or uninstrumented document.
      function readPage(scope, root) {
        var controls = [], text = [], dialog = false, frames = [];
        var stack = [{ node: document.body, scoped: !root, dialog: false }];
        while (stack.length) {
          var item = stack.pop(), el = item.node;
          if (!el) continue;
          var inside = item.scoped || el === root;
          var include = inside && (scope !== 'dialog' || item.dialog);
          if (el.nodeType === 3) {
            if (include && item.visible) text.push(el.data);
            continue;
          }
          if (el.nodeType !== 1 || el.matches('script,style,noscript,template,[aria-hidden=true]')) continue;
          if (isExtensionElement(el)) continue;
          var style = el.ownerDocument.defaultView.getComputedStyle(el);
          if (style.display === 'none' || style.opacity === '0' || style.contentVisibility === 'hidden') continue;
          var visible = style.visibility === 'visible' && (scope !== 'viewport' || inViewport(el));
          var isDialog = el.matches('dialog[open],[role=dialog],[role=alertdialog]') && isVisible(el);
          if (isDialog) {
            dialog = true;
            include = inside;
          }
          if (include && visible) {
            if (el.localName === 'br' || !style.display.startsWith('inline')) text.push('\n');
            if (el.matches(semanticSelector) && isVisible(el)) controls.push(el);
          }
          if (el.matches('input,textarea,select') || isSensitive(el) || hasPrivateValue(el)) continue;
          if (el.shadowRoot) watchRoot(el.shadowRoot);
          var children = (shadowOf(el) || el).childNodes;
          if (el.localName === 'slot' && el.assignedNodes) {
            var assigned = el.assignedNodes({ flatten: true });
            if (assigned.length) children = assigned;
          } else if (el.matches('iframe,frame')) {
            if (!isVisible(el)) continue;
            try {
              var child = el.contentDocument;
              // Another origin's document: its own bridge reads it, and Swift merges that in.
              if (!child && include && visible && el.contentWindow) frames.push(el);
              if (!child || !child.defaultView.__pcodeBrowser?.isSensitive) continue;
              children = [child.body];
            } catch (_) { continue; }
          }
          for (var i = children.length - 1; i >= 0; i--) {
            stack.push({ node: children[i], scoped: inside, dialog: item.dialog || isDialog, visible: visible });
          }
        }
        return { controls: controls, dialog: dialog, frames: frames,
          text: redact(text.join('')).replace(/[^\S\n]+/g, ' ').replace(/ *\n\s*/g, '\n').trim() };
      }

      function containsText(haystack, needle) {
        return haystack.toLowerCase().includes(String(needle).toLowerCase());
      }

      var agentSensitiveNames = {
        code:1, token:1, access_token:1, id_token:1, refresh_token:1, auth:1, key:1,
        sig:1, signature:1, password:1, passwd:1, pwd:1, pass:1, passcode:1, secret:1,
        reset:1, reset_token:1, otp:1, totp:1, mfa:1, '2fa':1, pin:1, jwt:1, session:1,
        sessionid:1, sid:1, jsessionid:1, phpsessid:1, code_verifier:1, magic:1,
        magic_link:1, credential:1, credentials:1, apikey:1, bearer:1, cookie:1,
        nonce:1, assertion:1, saml:1, ticket:1, grant:1, cvv:1, cvc:1
      };
      var agentSensitiveWords = {
        token:1, secret:1, password:1, passwd:1, pwd:1, passcode:1, otp:1, totp:1,
        mfa:1, '2fa':1, apikey:1, jwt:1, bearer:1, credential:1, credentials:1,
        signature:1, cookie:1, magic:1, reset:1, saml:1, jsessionid:1, phpsessid:1, verifier:1
      };
      var agentCodePrefixes = {
        auth:1, authorization:1, verify:1, verification:1, security:1, otp:1, totp:1,
        mfa:1, '2fa':1, pass:1, login:1, confirm:1, confirmation:1, reset:1, access:1,
        secret:1, recovery:1, backup:1, challenge:1, invite:1, device:1, user:1,
        one:1, time:1, pin:1, email:1, sms:1
      };
      var agentKeyPrefixes = {
        api:1, access:1, auth:1, secret:1, private:1, session:1, client:1, signing:1,
        master:1, encryption:1
      };
      function isAgentSensitiveQueryKey(raw) {
        var decoded = String(raw || '');
        try { decoded = decodeURIComponent(decoded); } catch (_) {}
        var lower = decoded.toLowerCase();
        if (agentSensitiveNames[lower] || /_token$/.test(lower)) return true;
        var split = decoded.replace(/([A-Z]+)([A-Z][a-z])/g, '$1_$2').replace(/([a-z0-9])([A-Z])/g, '$1_$2');
        var words = split.toLowerCase().split(/[_\-.\[\]]+/).filter(Boolean);
        if (!words.length) return false;
        for (var i = 0; i < words.length; i++) if (agentSensitiveWords[words[i]]) return true;
        var last = words[words.length - 1];
        if (last === 'code') {
          for (var j = 0; j < words.length - 1; j++) if (agentCodePrefixes[words[j]]) return true;
        }
        if (last === 'key') {
          for (var k = 0; k < words.length - 1; k++) if (agentKeyPrefixes[words[k]]) return true;
        }
        if (last === 'id') {
          for (var m = 0; m < words.length - 1; m++) if (words[m] === 'session') return true;
        }
        return false;
      }
      function stripAgentUrlFallback(raw) {
        var base = String(raw || '').split(/[?#]/)[0];
        base = base.replace(/^([a-z][a-z0-9+.-]*:\/\/)[^/?#]*@/i, '$1');
        return base.replace(/^[^/?#:]+:[^/?#@]*@/, '');
      }
      function scrubAgentUrl(raw, depth) {
        if ((depth || 0) > 2) return stripAgentUrlFallback(raw);
        try {
          var u = new URL(String(raw || ''));
          if (u.protocol === 'http:' || u.protocol === 'https:') {
            u.username = '';
            u.password = '';
            u.hash = '';
            var kept = [];
            u.searchParams.forEach(function(val, key) {
              if (isAgentSensitiveQueryKey(key)) return;
              var outVal = /^https?:\/\//i.test(val) ? scrubAgentUrl(val, (depth || 0) + 1) : val;
              kept.push(encodeURIComponent(key) + '=' + encodeURIComponent(outVal));
            });
            return u.origin + u.pathname + (kept.length ? '?' + kept.join('&') : '');
          }
          return u.origin !== 'null' ? (u.origin + u.pathname) : stripAgentUrlFallback(raw);
        } catch (_) {
          return stripAgentUrlFallback(raw);
        }
      }

      // Polls must not allocate refs or consume a changes_only baseline.
      function probe(params = {}) {
        var page = readPage('page', null);
        var lines = page.controls.map(describe);
        var content = lines.join('\n') + '\n' + page.text;
        var safeUrl = scrubAgentUrl(location.href);
        var matched = (!params.text || containsText(content, params.text)) &&
          (!params.gone || !containsText(content, params.gone)) &&
          (!params.url_contains || safeUrl.includes(params.url_contains)) &&
          (typeof params.dialog !== 'boolean' || page.dialog === params.dialog);
        if (params.ref) {
          var el = resolveRef(params.ref);
          var visible = !!el && page.controls.includes(el);
          matched = matched && (params.state === 'hidden' ? !visible :
            visible && (params.state !== 'enabled' || !disabled(el)));
        }
        return { ok: true, matched: matched, summary: 'dialog=' + page.dialog + '\n' +
          lines.join('\n').slice(0, 2000) + '\n' + page.text.slice(0, 1000) };
      }

      // `window.frames` indices from this window down to `win`. Every step is allowed across
      // origins (parent, frames, length, index access and identity), so it works for any frame.
      function relativeFramePath(win) {
        var path = [];
        try {
          for (var depth = 0; win && win !== window && depth < 16; depth++) {
            var parent = win.parent, index = -1;
            if (!parent || parent === win) return null;
            for (var i = 0; i < parent.frames.length; i++) {
              if (parent.frames[i] === win) { index = i; break; }
            }
            if (index < 0) return null;
            path.unshift(index);
            win = parent;
          }
        } catch (_) { return null; }
        return win === window ? path : null;
      }

      // Keep a few independent baselines so a scoped find doesn't consume the page diff.
      var baselines = new Map();
      function snapshot(params = {}) {
        for (var key of refs.keys()) resolveRef(key);
        var root = params.ref ? resolveRef(params.ref) : null;
        if (params.ref && !root) return { ok: false, error: 'Stale or unknown ref. Run browser_snapshot again.' };
        var scope = params.scope || 'page', query = String(params.query || '').trim();
        var page = readPage(scope, root);
        var rows = new Map();
        page.controls.forEach(function(el) {
          var line = describe(el);
          if (!query || containsText(line, query)) {
            var ref = refFor(el);
            if (ref) rows.set(ref, line);
          }
        });
        var text = page.text;
        if (query) text = text.split('\n').filter(function(s) { return containsText(s, query); }).join('\n');
        var id = JSON.stringify([scope, root && nodeRefs.get(root), query.toLowerCase()]);
        var offset = Math.max(0, Math.floor(Number(params.offset) || 0));
        var last = baselines.get(id);
        var before = params.changes_only && last && (offset ? last.before : last.current);
        var lines = [];
        rows.forEach(function(line, ref) {
          if (!before || before.rows.get(ref) !== line) lines.push(ref + ' ' + line);
        });
        if (before) before.rows.forEach(function(_, ref) {
          if (!rows.has(ref)) lines.push(ref + ' [removed]');
        });
        if (!offset) {
          baselines.set(id, { current: { rows: rows, text: text }, before: before });
          if (baselines.size > 6) baselines.delete(baselines.keys().next().value);
        }
        if (before) {
          // Never replay old text: a field can become sensitive between snapshots.
          var oldLines = new Set(before.text.split('\n'));
          text = text.split('\n').filter(function(s) { return !oldLines.has(s); }).join('\n');
        }
        var end = offset + 120, result = lines.slice(offset, end);
        if (lines.length > end) result.push('[truncated: ' + lines.length + ' rows; next offset=' + end + ']');
        if (text.length > 4000) text = text.slice(0, 4000) + '\n[truncated: narrow the scope or query]';
        var pageResult = { ok: true, url: scrubAgentUrl(location.href), title: redact(document.title), elements: result.join('\n'), text: text };
        // Visible cross-origin frames in scope, as window.frames index paths from this window.
        pageResult.frames = page.frames.map(function(el) { return relativeFramePath(el.contentWindow); })
          .filter(function(path) { return path !== null; });
        if (params.workflow) {
          pageResult.destinations = {};
          for (var ref of Array.from(rows.keys()).slice(offset, end)) {
            var el = resolveRef(ref), link = el.closest('a[href]'), form = el.form;
            pageResult.destinations[ref] = JSON.stringify([el.ownerDocument.URL, link?.href, link?.target,
              form?.action, form?.method, form?.target, el.formAction, el.formMethod, el.formTarget]);
          }
        }
        return pageResult;
      }

      function setNativeValue(el, value, composed = false, isAgent = false) {
        var view = el.ownerDocument.defaultView;
        var proto = el.tagName === 'TEXTAREA'
          ? view.HTMLTextAreaElement.prototype
          : view.HTMLInputElement.prototype;
        var desc = Object.getOwnPropertyDescriptor(proto, 'value');
        if (desc && desc.set) {
          desc.set.call(el, value);
        } else {
          el.value = value;
        }
        var inputEvt = new Event('input', { bubbles: true, composed: composed });
        var changeEvt = new Event('change', { bubbles: true });
        if (isAgent) {
          dispatchAgentEvent(el, inputEvt);
          dispatchAgentEvent(el, changeEvt);
        } else {
          el.dispatchEvent(inputEvt);
          el.dispatchEvent(changeEvt);
        }
      }

      function collectMaskTargets(doc) {
        var targets = [];
        var seen = new Set();
        function addTarget(node) {
          if (!seen.has(node)) {
            seen.add(node);
            targets.push(node);
          }
        }
        var all = queryAllDeep(doc, editableSelector);
        for (var i = 0; i < all.length; i++) {
          var el = all[i];
          if (!isVisible(el)) continue;
          var tag = (el.tagName || '').toLowerCase();
          if (tag === 'iframe') {
            // Mask cross-origin iframes (e.g., Stripe/Auth0/Okta login/payment embeds) during capture.
            var childDoc = null;
            try { childDoc = el.contentDocument; } catch (_) { childDoc = null; }
            if (!childDoc) {
              addTarget(el);
              continue;
            }
            // Same-origin frame: mask its sensitive fields too, asking its own bridge first since
            // only it knows what it filled. Mask the whole frame if that fails.
            try {
              var childBridge = el.contentWindow && el.contentWindow.__pcodeBrowser;
              var inner = childBridge && childBridge.maskTargets
                ? childBridge.maskTargets()
                : collectMaskTargets(childDoc);
              for (var j = 0; j < inner.length; j++) addTarget(inner[j]);
            } catch (_) {
              addTarget(el);
            }
          } else if (isSensitive(el) || hasPrivateValue(el)) {
            addTarget(el);
          }
        }
        // Also mask visible extension-injected overlays/shadow hosts so inline vault popups
        // never appear unmasked in screenshots.
        var allEls = queryAllDeep(doc, '*');
        for (var e = 0; e < allEls.length; e++) {
          var node = allEls[e];
          if (seen.has(node)) continue;
          var view = (node.ownerDocument && node.ownerDocument.defaultView) || window;
          var style = view.getComputedStyle(node);
          if (!style || style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') continue;
          var r = node.getBoundingClientRect();
          if (r.width <= 0 || r.height <= 0) continue;
          if (isExtensionElement(node, style)) {
            addTarget(node);
          }
        }
        return targets;
      }
    """#
}
