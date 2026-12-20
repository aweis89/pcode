// MARK: - Injected JavaScript

extension PCodeInspectorBrowserStore {
    /// Second half of `agentBridgeJS`: sign-in detection, password-manager fill, and page
    /// interactions (click/type/scroll).
    static let agentBridgeJSTail = #"""
      // ---- Sign-in form detection and password-manager fill ----
      // Letter boundaries rather than \b so `otp_code` matches but `footprint` / `hotpot` don't.
      // No `security code`: that is a card's CVV, not a sign-in code.
      var otpHintRe = /(^|[^a-z])(otp|totp|2fa|mfa|passcode)([^a-z]|$)|one.?time|verification.?code|auth.?code/i;
      var cardHintRe = /(card|cvv|cvc|ccv|expir|security.?code|\bcc.?csc\b)/i;
      var nonLoginRe = /sign.?up|regist(er|ration)|create.?account|new.?account|new.?user.?name|new.?pass(word)?|newsletter|subscribe|checkout|shipping|billing|place.?order|pay.?now/i;
      var personalNameRe = /(?:first|middle|last|full|family|given)[_ -]?name|surname/i;
      var userHintRe = /(user|email|e-mail|login|account|identifier)/i;
      var filledRefs = [];

      // Values the password manager wrote, read live from the filled elements so nothing is
      // kept here. Used to redact copies a page makes ("show password" swaps, username chips).
      // Includes what the bridges of same-origin child frames filled, since this page can read
      // and copy those too.
      function ownFilledValues() {
        var out = [];
        filledRefs = filledRefs.filter(function(ref) { return !!ref.deref(); });
        filledRefs.forEach(function(ref) {
          var v = String(ref.deref().value || '');
          if (v.length >= 3 && out.indexOf(v) === -1) out.push(v);
        });
        return out;
      }
      // Cached for one synchronous pass (a snapshot calls this per element); cleared on the
      // next microtask, so a later fill is always seen.
      var filledCache = null;
      function filledValues() {
        if (filledCache) return filledCache;
        var out = ownFilledValues();
        // Frame elements, including inside shadow roots and <object>. Cross-origin children
        // throw and are skipped.
        var frameEls = [];
        (function collect(root) {
          var els = root.querySelectorAll('*');
          for (var j = 0; j < els.length; j++) {
            var tag = els[j].tagName;
            if (tag === 'IFRAME' || tag === 'FRAME' || tag === 'OBJECT') frameEls.push(els[j]);
            if (els[j].shadowRoot) collect(els[j].shadowRoot);
          }
        })(document);
        for (var i = 0; i < frameEls.length; i++) {
          try {
            var childWindow = frameEls[i].contentWindow;
            var childBridge = childWindow && childWindow.__pcodeBrowser;
            if (!childBridge || !childBridge.filledValues) continue;
            childBridge.filledValues().forEach(function(v) {
              if (out.indexOf(v) === -1) out.push(v);
            });
          } catch (_) {}
        }
        filledCache = out;
        queueMicrotask(function() { filledCache = null; });
        return out;
      }
      // A document whose own origin is opaque (sandboxed iframe, CSP `sandbox`, srcdoc frames
      // whose URL origin differs) is never described as fillable and never filled.
      function hasOwnOrigin() {
        try {
          return self.origin !== 'null' && self.origin === location.origin;
        } catch (_) {
          return false;
        }
      }
      function isSearchLike(el) {
        var name = (el.getAttribute('name') || '').toLowerCase();
        return name === 'q' || (el.getAttribute('role') || '') === 'searchbox' || /search/i.test(hintsOf(el));
      }
      function isCardField(el) {
        return autocompleteOf(el).indexOf('cc-') !== -1 || cardHintRe.test(hintsOf(el));
      }
      var textLikeTypes = { text: 1, email: 1, tel: 1, number: 1 };

      function inputType(el) {
        return (el.getAttribute('type') || 'text').toLowerCase();
      }
      function autocompleteOf(el) {
        return (el.getAttribute('autocomplete') || '').toLowerCase();
      }
      function hintsOf(el) {
        return [
          el.getAttribute('name') || '',
          el.getAttribute('id') || '',
          el.getAttribute('aria-label') || '',
          el.getAttribute('placeholder') || ''
        ].join(' ');
      }
      function isTextLike(el) {
        return !!textLikeTypes[inputType(el)];
      }
      function isBefore(a, b) {
        var pos = a.compareDocumentPosition(b);
        if (!(pos & Node.DOCUMENT_POSITION_DISCONNECTED)) {
          return !!(pos & Node.DOCUMENT_POSITION_FOLLOWING);
        }
        function rootChain(node) {
          var chain = [node];
          var cur = node;
          while (cur && cur.getRootNode) {
            var r = cur.getRootNode();
            if (r && r.host) {
              chain.push(r.host);
              cur = r.host;
            } else {
              break;
            }
          }
          return chain;
        }
        var ca = rootChain(a);
        var cb = rootChain(b);
        for (var i = 0; i < ca.length; i++) {
          for (var j = 0; j < cb.length; j++) {
            if (ca[i] === cb[j]) continue;
            var p = ca[i].compareDocumentPosition(cb[j]);
            if (!(p & Node.DOCUMENT_POSITION_DISCONNECTED)) {
              return !!(p & Node.DOCUMENT_POSITION_FOLLOWING);
            }
          }
        }
        return false;
      }

      // A chooser or Touch ID can outlive the form, even on an unchanged URL. Opaque
      // IDs stay stable only for the same DOM nodes in this isolated document.
      var loginNodeIDs = new WeakMap();
      var loginRoute = '';
      function loginTargetID(f) {
        // Subframes don't send their full URL across the bridge. Invalidate the
        // local IDs on same-document route changes without revealing the path.
        if (loginRoute !== location.href) {
          loginRoute = location.href;
          loginNodeIDs = new WeakMap();
        }
        function id(node) {
          if (!node) return '-';
          if (!loginNodeIDs.has(node)) {
            loginNodeIDs.set(node, Array.from(crypto.getRandomValues(new Uint32Array(4))).join('.'));
          }
          return loginNodeIDs.get(node);
        }
        return [f.username, f.password, f.otp].concat(f.otpBoxes).map(function(el) {
          return id(el) + ':' + id(el && el.form);
        }).join('/');
      }

      // Finds the username, current-password, and OTP fields a password manager should fill.
      // Signup/change-password forms (only `new-password` fields) yield no password field.
      function findLoginFields() {
        var inputs = queryAllDeep(document, 'input').filter(function(el) {
          return (isTextLike(el) || inputType(el) === 'password') && !el.disabled && !el.readOnly && isVisible(el);
        });
        // A page can contain separate sign-in, registration and checkout forms.
        // Never pick a masked card code or borrow fields from a different form.
        var ignored = new Set();
        // A registration form can use a plain password field, or even incorrectly
        // specify current-password. Only examine the form's submit controls.
        var seenForms = new Set();
        var passwords = new Map();
        var hasPassword = false;
        inputs.forEach(function(el) {
          var owner = el.form;
          var hint = hintsOf(el);
          var ac = autocompleteOf(el);
          if (inputType(el) === 'password') hasPassword = true;
          if (owner && !seenForms.has(owner)) {
            seenForms.add(owner);
            var submits = Array.from(owner.querySelectorAll('button:not([type]),button[type=submit],input[type=submit]'));
            var titles = submits.map(function(b) { return b.tagName === 'INPUT' ? b.value : b.textContent; });
            if (titles.some(function(t) { return nonLoginRe.test(t); })) ignored.add(owner);
          }
          var loginOwner = owner && /log.?in|sign.?in/i.test(hintsOf(owner));
          if ((owner && nonLoginRe.test(hintsOf(owner))) || nonLoginRe.test(hint) || isCardField(el) ||
              (!loginOwner && personalNameRe.test(hint)) || /new-password|given-name|family-name|address-line|postal-code/.test(ac)) {
            ignored.add(owner);
          }
          if (inputType(el) !== 'password' || isCardField(el) || /one-time-code/.test(ac) ||
              otpHintRe.test(hint) || /(?:mfa|otp|2fa)[_-]?code/i.test(hint)) return;
          if (!passwords.has(owner)) passwords.set(owner, []);
          passwords.get(owner).push(el);
        });
        inputs = inputs.filter(function(el) { return !ignored.has(el.form); });
        var password = null;
        var best = 0;
        var tied = false;
        passwords.forEach(function(fields, owner) {
          if (ignored.has(owner)) return;
          var explicit = fields.filter(function(el) { return autocompleteOf(el).includes('current-password'); });
          // Without a unique explicit target, multiple passwords suggest confirmation.
          if (fields.length > 1 && explicit.length !== 1) return;
          var score = explicit.length ? 6 : owner && /log.?in|sign.?in/i.test(hintsOf(owner)) ? 4 : 2;
          // Focus can resolve a tie, never override stronger evidence with a checkbox.
          if (fields.includes(document.activeElement)) score += 1;
          if (score > best) {
            password = explicit[0] || fields[0];
            best = score;
            tied = false;
          } else if (score === best) {
            tied = true;
          }
        });
        // Do not guess between equally plausible forms. Focusing a field resolves the tie.
        if (tied) return { username: null, password: null, otp: null, otpBoxes: [] };

        var otp = null;
        var otpBoxes = [];
        var ambiguousOTP = false;
        for (var i = 0; i < inputs.length; i++) {
          var el = inputs[i];
          if (password && el.form !== password.form && (el.form || el.getRootNode() === document)) continue;
          if (el === password || !isTextLike(el) || isCardField(el)) continue;
          if (autocompleteOf(el).indexOf('one-time-code') !== -1 || otpHintRe.test(hintsOf(el))) {
            if (otp && (el.form !== otp.form || otp.maxLength !== 1 || el.maxLength !== 1)) ambiguousOTP = true;
            if (!otp) otp = el;
          }
        }
        var singles = inputs.filter(function(el) {
          return isTextLike(el) && el.maxLength === 1 && (!password || el.form === password.form) && (!otp || el.form === otp.form);
        });
        if (otp && otp.maxLength === 1) {
          otpBoxes = singles.filter(function(el) {
            return el.parentElement === otp.parentElement
              || (el.parentElement && otp.parentElement && el.parentElement.parentElement === otp.parentElement.parentElement);
          });
        } else if (!otp && singles.length >= 4 && singles.length <= 8 &&
                   singles.every(function(el) { return el.form === singles[0].form; })) {
          otp = singles[0];
          otpBoxes = singles;
        }

        if (ambiguousOTP) { otp = null; otpBoxes = []; }

        var username = null;
        var candidates = inputs.filter(function(el) {
          var t = inputType(el);
          return (t === 'text' || t === 'email' || t === 'tel') && el !== otp && otpBoxes.indexOf(el) === -1
            && !otpHintRe.test(hintsOf(el)) && autocompleteOf(el).indexOf('one-time-code') === -1
            && !isSearchLike(el) && !isCardField(el) && !personalNameRe.test(hintsOf(el));
        });
        function looksLikeUsername(el) {
          var ac = autocompleteOf(el);
          return ac.indexOf('username') !== -1 || ac.indexOf('email') !== -1 || inputType(el) === 'email'
            || userHintRe.test(hintsOf(el));
        }
        if (password) {
          var before = candidates.filter(function(el) {
            return isBefore(el, password) && el.form === password.form;
          });
          // Without a <form> to scope it, the nearest text box is too often unrelated.
          username = before.filter(looksLikeUsername).pop() || (password.form && before.length === 1 ? before[0] : null);
        } else if (!otp && !ambiguousOTP && !hasPassword) {
          // Don't mistake a checkout contact email for a username-first login.
          var firstStep = candidates.filter(function(el) {
            return autocompleteOf(el).includes('username') || (looksLikeUsername(el) &&
              (candidates.length === 1 || /user|login|identifier/i.test(hintsOf(el))));
          });
          if (firstStep.length === 1) username = firstStep[0];
        }

        if (password) tainted.add(password);
        if (otp) tainted.add(otp);
        otpBoxes.forEach(function(el) { tainted.add(el); });
        return { username: username, password: password, otp: otp, otpBoxes: otpBoxes };
      }

      function failure(error) { return { ok: false, error: error }; }
      function success(message) { return { ok: true, message: message }; }
      var staleRef = 'Unknown or stale ref. Run browser_snapshot again.';
      var privateField = 'Refused to interact with a sensitive field. Call browser_request_human.';
      var stalePoint = 'No matching screenshot or layout changed. Take another browser_screenshot.';

      function protectedTarget(el) {
        for (var node = el; node; node = node.parentElement || node.getRootNode().host) {
          if (isSensitive(node) || isExtensionElement(node) || node.type === 'file') return true;
          if (node.tagName === 'LABEL' && node.control &&
              (isSensitive(node.control) || isExtensionElement(node.control) || node.control.type === 'file')) return true;
        }
        return false;
      }

      // Frame borders and CSS scaling affect both screenshot coordinates and the inspector overlay.
      function frameBox(frame) {
        var r = frame.getBoundingClientRect();
        var sx = r.width / frame.offsetWidth, sy = r.height / frame.offsetHeight;
        return { x: r.left + frame.clientLeft * sx, y: r.top + frame.clientTop * sy, sx: sx, sy: sy };
      }
      function viewportBox(el) {
        var r = el.getBoundingClientRect();
        var x = r.left, y = r.top, w = r.width, h = r.height;
        for (var view = el.ownerDocument.defaultView; view !== window; view = view.parent) {
          if (!view || !view.frameElement) return null;
          var f = frameBox(view.frameElement);
          x = f.x + x * f.sx; y = f.y + y * f.sy;
          w *= f.sx; h *= f.sy;
        }
        return { left: x, top: y, width: w, height: h };
      }

      // Keep only geometry and weak identities, never copied text or values. A hit must match
      // the captured node and box at every frame/shadow boundary, not just the window size.
      var capture = null;
      function forgetLayout() {
        if (capture) capture.observer.disconnect();
        capture = null;
      }
      function rememberLayout() {
        forgetLayout();
        var boxes = new WeakMap();
        // An unchanged box can become the top hit when a dialog disappears. Invalidate on
        // DOM/stacking changes too, even when the newly exposed target didn't move at all.
        var observer = new MutationObserver(forgetLayout);
        function visit(root) {
          observer.observe(root, { subtree: true, childList: true, characterData: true,
            attributes: true, attributeFilter: ['class', 'style', 'hidden', 'open', 'inert'] });
          for (var el of root.querySelectorAll('*')) {
            var r = el.getBoundingClientRect(), view = el.ownerDocument.defaultView;
            if (r.width && r.height && r.bottom > 0 && r.right > 0 &&
                r.left < view.innerWidth && r.top < view.innerHeight && isVisible(el)) {
              boxes.set(el, r);
              if (el.tagName === 'IFRAME' && el.contentDocument) visit(el.contentDocument);
            }
            if (shadowOf(el)) visit(shadowOf(el));
          }
        }
        visit(document);
        capture = { observer: observer, boxes: boxes, width: innerWidth, height: innerHeight, x: scrollX, y: scrollY };
      }
      function resolveClickAt(x, y) {
        if (!Number.isFinite(x) || !Number.isFinite(y) || x < 0 || y < 0 || x >= innerWidth || y >= innerHeight)
          return failure('Expected viewport CSS pixel coordinates.');
        if (capture && capture.observer.takeRecords().length) forgetLayout();
        if (!capture || capture.width !== innerWidth || capture.height !== innerHeight ||
            capture.x !== scrollX || capture.y !== scrollY) return failure(stalePoint);
        var root = document, lx = x, ly = y;
        while (root) {
          var el = root.elementFromPoint(lx, ly);
          if (!el || el === root.host) return failure(stalePoint);
          var before = capture.boxes.get(el), now = el.getBoundingClientRect();
          if (!before || before.left !== now.left || before.top !== now.top ||
              before.width !== now.width || before.height !== now.height) return failure(stalePoint);
          if (isInsideExtensionUI(el)) return failure('Refused to interact with browser extension UI.');
          if (protectedTarget(el)) return failure(privateField);
          if (el.tagName === 'IFRAME') {
            if (!el.contentDocument) return failure('Cannot click inside a cross-origin frame.');
            var f = frameBox(el);
            lx = (lx - f.x) / f.sx; ly = (ly - f.y) / f.sy;
            root = el.contentDocument;
          } else if (shadowOf(el)) {
            root = shadowOf(el);
          } else {
            return { ok: true, el: el, localPoint: { clientX: lx, clientY: ly } };
          }
        }
        return failure(stalePoint);
      }
      function clickAt(x, y) {
        var resolved = resolveClickAt(x, y);
        if (!resolved.ok) return resolved;
        forgetLayout();
        return activate(resolved.el, resolved.localPoint);
      }

      var annotations = null;
      function annotate(enabled) {
        if (annotations) {
          annotations.remove();
          if (capture) capture.observer.takeRecords(); // Ignore our own overlay removal.
        }
        annotations = null;
        if (enabled) {
          annotations = document.createElement('div');
          annotations.setAttribute('aria-hidden', 'true');
          annotations.style.cssText = 'all:initial!important;position:fixed!important;inset:0!important;pointer-events:none!important;z-index:2147483647!important;overflow:hidden!important';
          var layer = annotations.attachShadow({ mode: 'closed' });
          for (var control of readPage('viewport', null).controls) refFor(control);
          for (var ref of refs.keys()) {
            var el = resolveRef(ref);
            if (!el || !isVisible(el)) continue;
            var r = viewportBox(el);
            if (!r || r.left + r.width <= 0 || r.top + r.height <= 0 || r.left >= innerWidth || r.top >= innerHeight) continue;
            var label = document.createElement('span');
            label.textContent = ref;
            label.style.cssText = 'position:absolute;background:#5025af;color:white;border:1px solid white;padding:1px 3px;font:bold 12px monospace;pointer-events:none';
            label.style.left = Math.max(0, r.left) + 'px';
            label.style.top = Math.max(0, r.top - 15) + 'px';
            layer.appendChild(label);
          }
          document.documentElement.appendChild(annotations);
        }
        return success(enabled ? 'Added ref labels.' : 'Removed ref labels.');
      }

      function center(el) {
        el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
        var r = el.getBoundingClientRect();
        return { clientX: r.left + r.width / 2, clientY: r.top + r.height / 2 };
      }
      function mouse(el, type, point, buttons) {
        var view = el.ownerDocument.defaultView;
        var enter = type.endsWith('enter');
        var EventClass = type.startsWith('pointer') ? view.PointerEvent : view.MouseEvent;
        return el.dispatchEvent(new EventClass(type, {
          ...point, view: view, bubbles: !enter, cancelable: !enter, composed: !enter,
          pointerType: 'mouse', pointerId: 1, isPrimary: true, buttons: buttons || 0,
          detail: /^(mousedown|mouseup|click)$/.test(type) ? 1 : 0
        }));
      }
      function hover(el, point) {
        for (var type of ['pointerover', 'pointerenter', 'mouseover', 'mouseenter', 'pointermove', 'mousemove']) {
          mouse(el, type, point);
        }
      }
      function activate(el, point) {
        if (el.closest(':disabled,[inert]')) return failure('Control is disabled.');
        point = point || center(el);
        hover(el, point);
        var down = mouse(el, 'pointerdown', point, 1);
        if (down && mouse(el, 'mousedown', point, 1)) {
          var focus = el.closest('input,textarea,select,button,a[href],[tabindex],[contenteditable]');
          if (focus) focus.focus({ preventScroll: true });
        }
        mouse(el, 'pointerup', point);
        if (down) mouse(el, 'mouseup', point);
        if (!el.isConnected) return failure(staleRef);
        // A single MouseEvent performs native activation (including checkbox toggling).
        var toggle = el.matches('input[type=checkbox],input[type=radio]');
        if (toggle) el.__pcodeChecking = true;
        try { mouse(el, 'click', point); }
        finally { if (toggle) delete el.__pcodeChecking; }
        return success('Clicked element.');
      }

      function drag(el, target) {
        if (!target || !isVisible(target)) return failure(staleRef);
        if (protectedTarget(target)) return failure(privateField);
        var view = el.ownerDocument.defaultView;
        if (target.ownerDocument !== el.ownerDocument) return failure('Cannot drag across documents.');
        var data = new view.DataTransfer();
        function send(node, type, point) {
          return node.dispatchEvent(new view.DragEvent(type, {
            ...point, dataTransfer: data, bubbles: true, composed: true, cancelable: true
          }));
        }
        var start = center(el);
        if (!send(el, 'dragstart', start)) return failure('Drag cancelled.');
        var end = center(target);
        send(target, 'dragenter', end);
        send(target, 'dragover', end);
        send(target, 'drop', end);
        send(el, 'dragend', end);
        return success('Dispatched drag and drop.');
      }

      function implicitSubmit(form) {
        var controls = Array.from(form.elements);
        var submit = controls.find(node => node.type === 'submit' || node.type === 'image');
        if (submit) {
          if (!submit.matches(':disabled')) submit.click();
        } else if (controls.filter(node => node.tagName === 'INPUT' &&
            /^(text|search|tel|url|email|password|date|month|week|time|datetime-local|number)$/.test(node.type)).length <= 1) {
          form.requestSubmit();
        }
      }

      function press(el, key) {
        if (typeof key !== 'string' || !key) return failure('Expected a key.');
        center(el);
        el.focus();
        if (protectedTarget(el)) return failure(privateField);
        var view = el.ownerDocument.defaultView;
        var parts = key.split('+');
        key = parts.pop();
        var modifiers = new Set(parts);
        if (key === 'Space') key = ' ';
        var code = key === ' ' ? 'Space' : /^[a-z]$/i.test(key) ? 'Key' + key.toUpperCase() : key;
        function send(type) {
          return el.dispatchEvent(new view.KeyboardEvent(type, {
            key: key, code: code, bubbles: true, cancelable: true, composed: true,
            shiftKey: modifiers.has('Shift'), altKey: modifiers.has('Alt'),
            metaKey: modifiers.has('Meta'), ctrlKey: modifiers.has('Control')
          }));
        }
        if (send('keydown') && el.isConnected && !protectedTarget(el)) {
          if (key === 'Tab') {
            var container = el.closest('dialog[open],[aria-modal=true]') || el.getRootNode();
            var stops = Array.from(container.querySelectorAll(semanticSelector)).filter(node =>
              node.tabIndex >= 0 && isVisible(node) && !disabled(node));
            var next = stops[stops.indexOf(el) + (modifiers.has('Shift') ? -1 : 1)];
            if (next && !protectedTarget(next)) next.focus();
          } else if (key === 'Escape' && el.closest('dialog[open]')) {
            var dialog = el.closest('dialog[open]');
            if (dialog.dispatchEvent(new view.Event('cancel', {cancelable:true}))) dialog.close();
          } else if (key === ' ' && el.matches('input[type=checkbox],input[type=radio]')) activate(el);
          else if ((key === 'Enter' && el.matches('button,a[href],input[type=submit],input[type=button]')) ||
                   (key === ' ' && el.matches('button'))) el.click();
          else if (key === 'Enter' && el.tagName === 'INPUT' && el.form) implicitSubmit(el.form);
        }
        send('keyup');
        return success('Dispatched key events.');
      }

      function enterText(el, text) {
        center(el);
        el.focus();
        if (!el.isConnected || !isVisible(el)) return failure(staleRef);
        if (protectedTarget(el)) return failure(privateField);
        if (el.matches(':disabled') || el.readOnly) return failure('Control is not editable.');
        if (el.isContentEditable) {
          el.textContent = text;
          dispatchAgentEvent(el, new Event('input', { bubbles: true, composed: true }));
        } else {
          setNativeValue(el, text, true, true);
        }
        // Only an exact echo counts as the agent's: a page that rewrote it may have put anything there.
        if (editableValue(el) === text) agentValues.set(el, text);
        return success('Updated text.');
      }

      function updateField(el, action, value, validateOnly) {
        if (!el || !isVisible(el)) return failure(staleRef);
        if (protectedTarget(el)) return failure(privateField);
        if (el.matches(':disabled') || el.readOnly) return failure('Control is not editable.');
        if (action === 'fill_form') {
          action = el.tagName === 'SELECT' ? 'select' : el.matches('input[type=checkbox],input[type=radio]') ? 'check' : 'type';
        }
        if (action === 'check') {
          if (!el.matches('input[type=checkbox],input[type=radio]') || typeof value !== 'boolean')
            return failure('Expected a checkbox or radio and boolean checked state.');
          if (!value && el.type === 'radio' && el.checked) return failure('Select another radio instead.');
          if (!validateOnly && el.checked !== value) {
            var result = activate(el);
            if (!result.ok) return result;
            if (el.checked !== value) return failure('Checked state did not change.');
          }
        } else if (action === 'select') {
          if (el.matches('[role=combobox],[role=listbox]') && el.tagName !== 'SELECT') {
            var list = el.getRootNode().getElementById(el.getAttribute('aria-controls')) || el;
            var choices = Array.from(list.querySelectorAll('[role=option]')).filter(o =>
              isVisible(o) && !disabled(o) && !protectedTarget(o) && labelFor(o) === value);
            if (choices.length !== 1) return failure('Open the list and choose a unique visible option.');
            return validateOnly ? success('Found option.') : activate(choices[0]);
          }
          if (el.tagName !== 'SELECT' || typeof value !== 'string') return failure('Expected a select and option value.');
          var enabled = Array.from(el.options).filter(o => !o.matches(':disabled'));
          var options = enabled.filter(o => o.value === value);
          if (!options.length) options = enabled.filter(o => o.label.trim() === value);
          if (options.length !== 1) return failure('Choose a unique enabled option by value or label.');
          var option = options[0];
          if (!validateOnly) {
            center(el);
            el.selectedIndex = option.index;
            dispatchAgentEvent(el, new Event('input', { bubbles: true, composed: true }));
            dispatchAgentEvent(el, new Event('change', { bubbles: true }));
            if (el.value === option.value) agentValues.set(el, el.value);
          }
        } else {
          if (typeof value !== 'string' || !(el.isContentEditable || el.tagName === 'TEXTAREA' ||
              (el.tagName === 'INPUT' && /^(text|search|tel|url|email|number|date|datetime-local|month|week|time)$/.test(el.type))))
            return failure('Expected a text field and string value.');
          if (!validateOnly) return enterText(el, value);
        }
        return success('Updated control.');
      }

      function interact(action, params) {
        try {
          if (action === 'annotate') return annotate(params.enabled === true);
          if (action === 'click_at') return clickAt(params.x, params.y);
          if (action === 'fill_form') {
            if (!Array.isArray(params.fields) || !params.fields.length || params.fields.length > 30) return failure('Expected 1–30 form fields.');
            // Preflight every field before making edits; recheck after each page event handler.
            for (var validateOnly of [true, false]) {
              for (var field of params.fields) {
                var result = updateField(resolveRef(field.ref), action, field.value, validateOnly);
                if (!result.ok) return result;
              }
            }
            return success('Filled ' + params.fields.length + ' fields.');
          }
          var el = resolveRef(params.ref);
          if (!el || !isVisible(el)) return failure(staleRef);
          if (action === 'scroll_to') { center(el); return success('Scrolled to element.'); }
          if (protectedTarget(el)) return failure(privateField);
          if (action === 'hover') { hover(el, center(el)); return success('Dispatched hover events.'); }
          if (action === 'drag') return drag(el, resolveRef(params.target));
          if (action === 'press') return press(el, params.key);
          if (action === 'check') return updateField(el, action, params.checked, false);
          if (action === 'select') return updateField(el, action, params.value, false);
          return failure('Unsupported browser action.');
        } catch (_) {
          return failure('Could not perform browser action. Refresh the snapshot and retry.');
        }
      }

      window.__pcodeBrowser = {
        interact: interact,
        // `opaque` marks a document whose own origin is opaque: its fields still count for the
        // auth-wall check, but it is never a fill target.
        describeLoginForm: function() {
          var f = findLoginFields();
          return {
            ok: true,
            origin: window.location.origin,
            href: window.location.href,
            targetID: loginTargetID(f),
            opaque: !hasOwnOrigin(),
            username: !!f.username,
            password: !!f.password,
            otp: !!f.otp
          };
        },
        // Subframe fill discovery. Booleans and sizes only, never field values, and the origin
        // rather than the full URL. `visible` means a fill target intersects the top-level
        // viewport right now (so not hidden or off-screen).
        describeFrame: function() {
          if (!hasOwnOrigin()) return Promise.resolve({ ok: false, opaque: true });
          var f = findLoginFields();
          var shape = {
            ok: true,
            token: frameToken,
            targetID: loginTargetID(f),
            origin: window.location.origin,
            username: !!f.username,
            password: !!f.password,
            otp: !!f.otp,
            width: window.innerWidth,
            height: window.innerHeight,
            visible: false
          };
          var target = f.password || f.username || f.otp;
          if (!target || typeof IntersectionObserver !== 'function') {
            return Promise.resolve(shape);
          }
          return new Promise(function(resolve) {
            var done = false;
            var observer = new IntersectionObserver(function(entries) {
              if (done) return;
              done = true;
              observer.disconnect();
              shape.visible = entries.some(function(e) {
                return e.isIntersecting && e.intersectionRect.width > 0 && e.intersectionRect.height > 0;
              });
              resolve(shape);
            });
            observer.observe(target);
            setTimeout(function() {
              if (done) return;
              done = true;
              observer.disconnect();
              resolve(shape);
            }, 1000);
          });
        },
        // Same-origin parent frames call these while masking a screenshot or redacting a snapshot.
        maskTargets: function() {
          return collectMaskTargets(document);
        },
        privateCopies: function() {
          return privateCopies();
        },
        filledValues: function() {
          return filledValues();
        },
        // Called only from the native Fill button. Every target is tainted before its value is
        // written, and nothing read back from the page is returned. A subframe also has to be the
        // same document Swift picked (`expectedToken`), not just the same origin.
        fillCredentials: function(expectedOrigin, username, password, totp, expectedToken, expectedURL, expectedTarget) {
          var sameDocument = isTopFrame && expectedToken === undefined ? true : expectedToken === frameToken;
          if (!hasOwnOrigin() || window.location.origin !== expectedOrigin || !sameDocument ||
              (expectedURL && window.location.href !== expectedURL)) {
            return { ok: false, error: 'The page changed before filling. Click Fill again.' };
          }
          var f = findLoginFields();
          var target = expectedTarget || loginTargetID(f);
          var changed = { ok: false, error: 'The form changed before filling. Click Fill again.' };
          var wrote = false;
          function write(el, value) {
            // The previous write fired page input/change handlers synchronously. A new
            // form, reassigned input, route change or hidden target ends this fill.
            if (!el.isConnected || (expectedURL && location.href !== expectedURL) ||
                loginTargetID(wrote ? findLoginFields() : f) !== target) return false;
            tainted.add(el);
            filledRefs.push(new WeakRef(el));
            wrote = true;
            setNativeValue(el, String(value));
            return true;
          }
          var filled = [];
          if (f.username && username) {
            if (!write(f.username, username)) return changed;
            filled.push('username');
          }
          if (f.password && password) {
            if (!write(f.password, password)) return changed;
            filled.push('password');
          }
          if (f.otp && totp) {
            var code = String(totp);
            if (f.otpBoxes.length > 1) {
              for (var i = 0; i < f.otpBoxes.length; i++) {
                if (!write(f.otpBoxes[i], code.charAt(i))) return changed;
              }
            } else if (!write(f.otp, code)) return changed;
            filled.push('one-time code');
          }
          if (filled.length === 0) {
            return { ok: false, error: 'This login has nothing to fill on this page.' };
          }
          return { ok: true, filled: filled };
        },
        // True while this document (or a same-origin child) holds a credential the agent didn't
        // type: a password manager fill, or a non-empty password / one-time-code field. Masking
        // stops the agent reading it, not submitting it, so Swift refuses input actions until
        // the user finishes signing in or the page navigates. Cross-origin frames answer for
        // themselves when Swift asks each registered frame.
        hasPendingCredential: function() {
          // Only fields still on the page: a single-page app can drop the login form after
          // sign-in while keeping a reference to it.
          var filledLive = filledRefs.some(function(ref) {
            var el = ref.deref();
            return el && el.isConnected && String(el.value || '').length >= 3;
          });
          if (filledLive) return { ok: true, pending: true };
          var inputs = queryAllDeep(document, 'input');
          for (var i = 0; i < inputs.length; i++) {
            var el = inputs[i];
            var ac = autocompleteOf(el);
            var credential = inputType(el) === 'password' || credentialInputs.has(el) ||
              ac.indexOf('current-password') !== -1 || ac.indexOf('one-time-code') !== -1;
            // A value from the page's own markup (a masked placeholder) isn't anyone's secret.
            if (credential && el.value && el.value !== el.defaultValue && agentValues.get(el) !== el.value) {
              return { ok: true, pending: true };
            }
          }
          var frames = queryAllDeep(document, 'iframe, frame');
          for (var f = 0; f < frames.length; f++) {
            try {
              var child = frames[f].contentWindow && frames[f].contentWindow.__pcodeBrowser;
              if (child && child.hasPendingCredential && child.hasPendingCredential().pending) {
                return { ok: true, pending: true };
              }
            } catch (_) {}
          }
          return { ok: true, pending: false };
        },
        hasPasswordField: function() {
          var inputs = queryAllDeep(document, 'input[type="password"], input[autocomplete*="password"], input[autocomplete*="one-time-code"]');
          for (var i = 0; i < inputs.length; i++) {
            if (isVisible(inputs[i])) {
              tainted.add(inputs[i]);
              return { ok: true, has_password_field: true };
            }
          }
          return { ok: true, has_password_field: false };
        },
        setSensitiveMask: function(mask) {
          if (mask) {
            var targets = collectMaskTargets(document);
            var targetBoxes = new Map();
            var rects = [];
            var unresolved = 0;
            for (var i = 0; i < targets.length; i++) {
              var el = targets[i];
              var box = viewportBox(el);
              if (!box || !Number.isFinite(box.left) || !Number.isFinite(box.top) ||
                  !Number.isFinite(box.width) || !Number.isFinite(box.height)) {
                unresolved++;
              } else {
                targetBoxes.set(el, box);
                if (box.width > 0 && box.height > 0 &&
                    box.left + box.width > 0 && box.top + box.height > 0 &&
                    box.left < window.innerWidth && box.top < window.innerHeight) {
                  rects.push({ x: box.left, y: box.top, width: box.width, height: box.height });
                }
              }
              var alreadyMasked = false;
              for (var k = 0; k < savedMasks.length; k++) {
                if (savedMasks[k].el === el) { alreadyMasked = true; break; }
              }
              if (alreadyMasked) continue;
              savedMasks.push({
                el: el,
                filter: [el.style.getPropertyValue('filter'), el.style.getPropertyPriority('filter')],
                color: [el.style.getPropertyValue('color'), el.style.getPropertyPriority('color')],
                fill: [el.style.getPropertyValue('-webkit-text-fill-color'), el.style.getPropertyPriority('-webkit-text-fill-color')],
                shadow: [el.style.getPropertyValue('text-shadow'), el.style.getPropertyPriority('text-shadow')]
              });
              el.style.setProperty('filter', 'blur(12px)', 'important');
              el.style.setProperty('color', 'transparent', 'important');
              el.style.setProperty('-webkit-text-fill-color', 'transparent', 'important');
              el.style.setProperty('text-shadow', 'none', 'important');
            }
            maskedState = {
              scrollX: window.scrollX,
              scrollY: window.scrollY,
              innerWidth: window.innerWidth,
              innerHeight: window.innerHeight,
              boxes: targetBoxes
            };
            if (isTopFrame) rememberLayout();
            return {
              ok: true,
              viewport_width: window.innerWidth,
              viewport_height: window.innerHeight,
              rects: rects,
              unresolved_target_count: unresolved
            };
          } else {
            var newUnmasked = 0;
            var layoutChanged = !maskedState ||
              maskedState.scrollX !== window.scrollX ||
              maskedState.scrollY !== window.scrollY ||
              maskedState.innerWidth !== window.innerWidth ||
              maskedState.innerHeight !== window.innerHeight;
            try {
              var currentTargets = collectMaskTargets(document);
              for (var c = 0; c < currentTargets.length; c++) {
                var curEl = currentTargets[c];
                var prevBox = maskedState && maskedState.boxes.get(curEl);
                if (!prevBox) {
                  newUnmasked++;
                  layoutChanged = true;
                  continue;
                }
                var nowBox = viewportBox(curEl);
                if (!nowBox ||
                    Math.abs(nowBox.left - prevBox.left) > 1 ||
                    Math.abs(nowBox.top - prevBox.top) > 1 ||
                    Math.abs(nowBox.width - prevBox.width) > 1 ||
                    Math.abs(nowBox.height - prevBox.height) > 1) {
                  layoutChanged = true;
                }
              }
            } catch (_) {
              newUnmasked = 1;
              layoutChanged = true;
            }
            for (var j = 0; j < savedMasks.length; j++) {
              var item = savedMasks[j];
              item.el.style.setProperty('filter', item.filter[0], item.filter[1]);
              item.el.style.setProperty('color', item.color[0], item.color[1]);
              item.el.style.setProperty('-webkit-text-fill-color', item.fill[0], item.fill[1]);
              item.el.style.setProperty('text-shadow', item.shadow[0], item.shadow[1]);
            }
            savedMasks = [];
            maskedState = null;
            if (capture) capture.observer.takeRecords(); // Ignore our own mask restoration.
            return { ok: true, new_unmasked_targets: newUnmasked, layout_or_masks_changed: layoutChanged };
          }
        },
        isSensitive: function(el) {
          return el.ownerDocument !== bridgeDocument || isSensitive(el);
        },
        // Drops stale refs, snapshot diff baselines, and click_at layout state after an auth
        // handoff resumes. Never clears taint, filledRefs, or agentValues.
        resetAgentState: function() {
          refs.clear();
          nodeRefs = new WeakMap();
          baselines.clear();
          forgetLayout();
          return { ok: true };
        },
        snapshot: snapshot,
        probe: probe,
        // For the inspector's overlay only: scrolls the target into view (as click/type would)
        // and reports its box and label. Never reads a field's value or an editor's text, and
        // leaves the page alone for a type that `type` would refuse.
        peek: function(ref, kind) {
          var el = resolveRef(ref);
          if (!el) return { ok: false };
          var tag = (el.tagName || '').toLowerCase();
          var role = el.getAttribute('role') || '';
          if (kind === 'type'
              && ((tag !== 'input' && tag !== 'textarea' && !el.isContentEditable) || isSensitive(el))) {
            return { ok: false };
          }
          var editable = el.isContentEditable || /^(textbox|searchbox|combobox)$/i.test(role);
          try {
            el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
          } catch (_) {
            el.scrollIntoView({ block: 'center', inline: 'center' });
          }
          if (kind === 'handoff') {
            // A short native animation follows the target through layout changes without
            // polling the page during handoff or replacing its own focus styles.
            el.animate([{outline: '3px solid orange', outlineOffset: '4px'},
                        {outline: '3px solid orange', outlineOffset: '4px', offset: 0.85},
                        {outline: '3px solid transparent', outlineOffset: '4px'}], 6000);
            return { ok: true };
          }
          var r = viewportBox(el);
          if (!r) return { ok: false };
          return {
            ok: true,
            x: r.left,
            y: r.top,
            width: r.width,
            height: r.height,
            label: labelFor(el, editable),
            tag: tag,
            role: role
          };
        },
        upload: function(ref) {
          var el = resolveRef(ref);
          if (!(el instanceof HTMLInputElement) || el.type !== 'file' || !el.isConnected ||
              disabled(el) || el.webkitdirectory) return failure('Choose an enabled file input on this page.');
          el.click();
          return {ok:true};
        },
        click: function(ref) {
          var el = resolveRef(ref);
          if (!el) return { ok: false, error: 'Unknown ref ' + ref + '. Run browser_snapshot first.' };
          if (!isVisible(el)) return failure(staleRef);
          return activate(el);
        },
        type: function(ref, text, submit) {
          var el = resolveRef(ref);
          if (!el) return { ok: false, error: 'Unknown ref ' + ref + '. Run browser_snapshot first.' };
          var tag = (el.tagName || '').toLowerCase();
          if (tag !== 'input' && tag !== 'textarea' && !el.isContentEditable) {
            return { ok: false, error: 'Element ' + ref + ' (' + tag + ') is not a text input.' };
          }
          if (isSensitive(el)) {
            return {
              ok: false,
              error: 'Refused to type into a password or sensitive field (' + ref + '). Call browser_request_human so the user can fill it safely.'
            };
          }
          var result = enterText(el, String(text));
          if (!result.ok) return result;
          if (submit) {
            el.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', bubbles: true }));
            el.dispatchEvent(new KeyboardEvent('keyup', { key: 'Enter', code: 'Enter', bubbles: true }));
            if (el.form) {
              if (typeof el.form.requestSubmit === 'function') {
                el.form.requestSubmit();
              } else {
                el.form.submit();
              }
            }
          }
          return { ok: true, message: 'Typed into ' + ref + (submit ? ' and submitted.' : '.') };
        },
        scroll: function(direction, amount) {
          var dir = String(direction || 'down').toLowerCase();
          var px = Number(amount) || 500;
          if (dir === 'top') {
            window.scrollTo({ top: 0, behavior: 'instant' });
          } else if (dir === 'bottom') {
            window.scrollTo({ top: document.documentElement.scrollHeight, behavior: 'instant' });
          } else if (dir === 'up') {
            window.scrollBy({ top: -px, behavior: 'instant' });
          } else {
            window.scrollBy({ top: px, behavior: 'instant' });
          }
          return { ok: true, message: 'Scrolled ' + dir + ' (y=' + Math.round(window.scrollY) + ').' };
        }
      };
      // Internals for PCodeBrowserAgentReach.extensionJS (native input and frame routing), which
      // runs next in this same private world. Never reachable from the page.
      Object.defineProperty(window.__pcodeBrowser, 'kit', { value: {
        document: bridgeDocument, token: frameToken, isTopFrame: isTopFrame,
        resolveRef: resolveRef, isVisible: isVisible, isSensitive: isSensitive, disabled: disabled,
        protectedTarget: protectedTarget, center: center, viewportBox: viewportBox, frameBox: frameBox,
        shadowOf: shadowOf, editableValue: editableValue, agentValues: agentValues,
        taintEditable: taintEditable, resolveClickAt: resolveClickAt, forgetLayout: forgetLayout,
        relativeFramePath: relativeFramePath, failure: failure, success: success, redact: redact,
        staleRef: staleRef, privateField: privateField,
        setNativeAgentEdit: function(el) { nativeAgentEdit = el || null; }
      } });
      // Subframes answer agent actions too: Swift routes a frame-qualified ref (`@f3:e2`) to the
      // registered WKFrameInfo, so only Swift (never the page or another frame) can call them.
      if (!isTopFrame) {
        // Register this document with Swift. The handler exists only in this content world, so a
        // page can't post to it; Swift takes the frame and its origin from WebKit, not from here.
        // Only http(s) documents: about:blank and srcdoc children inherit their parent's origin,
        // and a page creating many of them could otherwise push a real login frame out.
        var isWebDocument = location.protocol === 'http:' || location.protocol === 'https:';
        if (!isWebDocument) return;
        try {
          window.webkit.messageHandlers.pcodeFrame.postMessage({ token: frameToken });
        } catch (_) {}
        // Swift forgets every frame when the main frame commits, including on a back/forward
        // cache restore, where this script doesn't run again. Register once more then.
        window.addEventListener('pageshow', function(e) {
          // The window can outlive this document (initial about:blank reuse); only it re-registers.
          if (!e.persisted || document !== bridgeDocument) return;
          try {
            window.webkit.messageHandlers.pcodeFrame.postMessage({ token: frameToken });
          } catch (_) {}
        });
      }
    })();
    """#
}
