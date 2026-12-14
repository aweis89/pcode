import AppKit
import WebKit

/// How far the agent's browser bridge reaches into a page: closed shadow roots, cross-origin
/// frames, and real (trusted) input.
///
/// - Closed shadow roots: the agent world is created with `allowAccessingClosedShadowRoots`
///   (macOS 27+), so `el.shadowRoot` returns closed roots there and only there. Pages see no
///   change. (Wrapping `attachShadow` can't do this: every content world has its own
///   prototypes, so a wrapper in the agent world never sees the page's calls.) On older macOS
///   closed roots stay unreachable.
/// - Cross-origin frames: every frame runs the bridge. A frame registers with Swift (see
///   `PCodeBrowserTab.handleFrameMessage`), which takes its origin from `WKFrameInfo`, never
///   from the page. Snapshots merge each visible cross-origin frame in with refs qualified
///   by its registration (`@f3:e2`), and actions on such a ref go to that `WKFrameInfo`, only
///   while it still shows the same document (its bridge token).
/// - Native input: click, type, press, hover, drag, and click_at send AppKit events to the
///   web view (`PCodeBrowserNativeInput`) so the page gets `isTrusted` events (staging a
///   windowless background tab in an offscreen window for the action), and fall back to the
///   bridge's synthetic events, saying why, when that can't work.
enum PCodeBrowserAgentReach {
    /// The private content world the agent bridge runs in.
    @MainActor
    static func makeAgentWorld() -> WKContentWorld {
        if #available(macOS 27.0, *) {
            let configuration = WKContentWorld.Configuration()
            configuration.allowAccessingClosedShadowRoots = true
            return WKContentWorld(configuration: configuration)
        }
        return WKContentWorld.world(name: "pcode.agent.browser")
    }

    /// A ref as the agent passes it: `@e4` in the main frame, or `@f3:e4` in registered frame 3.
    struct Ref: Equatable {
        let frameID: Int?
        let local: String

        init?(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            let body = trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed
            guard body.hasPrefix("f"), let colon = body.firstIndex(of: ":") else {
                frameID = nil
                local = raw
                return
            }
            let id = body[body.index(after: body.startIndex)..<colon]
            let element = body[body.index(after: colon)...]
            guard let number = Int(id), number > 0, String(number) == id,
                  element.hasPrefix("e"), Int(element.dropFirst()) != nil else { return nil }
            frameID = number
            local = "@" + element
        }

        static func qualified(_ local: String, frameID: Int) -> String {
            "@f\(frameID):" + (local.hasPrefix("@") ? String(local.dropFirst()) : local)
        }
    }

    static let staleFrameRef = "Unknown or stale frame ref. Run browser_snapshot again."
    /// Frames merged into one snapshot, and rows and text kept from each.
    static let maxSnapshotFrames = 8
    static let maxFrameRows = 60
    static let maxFrameText = 1500

    /// Prefixes each `@eN` row of a frame's snapshot with its frame id; drops anything else.
    static func qualifyRows(_ elements: String, frameID: Int) -> [String] {
        elements.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            let row = String(line)
            guard row.hasPrefix("@e"), let space = row.firstIndex(of: " ") else {
                return row.hasPrefix("[truncated") ? row : nil
            }
            return qualified(String(row[..<space]), frameID: frameID) + String(row[space...])
        }
    }

    private static func qualified(_ local: String, frameID: Int) -> String {
        Ref.qualified(local, frameID: frameID)
    }

    /// Agent-world script that runs before `agentBridgeJS` in every frame. A world that may access
    /// closed roots also sees WebKit's own user-agent roots (an `<input>`'s inner editor, media
    /// controls), which the bridge would mistake for page editors. Only hosts `attachShadow`
    /// accepts (custom elements and a short list of tags) can carry a page's root, so others
    /// read as having none. This patches the agent world's own prototype; pages see nothing.
    static let shadowAccessJS = #"""
    (function() {
      var proto = Element.prototype;
      var desc = Object.getOwnPropertyDescriptor(proto, 'shadowRoot');
      if (!desc || !desc.get || desc.get.__pcodePageRoots) return;
      var hosts = { article: 1, aside: 1, blockquote: 1, body: 1, div: 1, footer: 1, h1: 1, h2: 1,
        h3: 1, h4: 1, h5: 1, h6: 1, header: 1, main: 1, nav: 1, p: 1, section: 1, span: 1 };
      var original = desc.get;
      var getter = function() {
        var root = original.call(this);
        if (!root || root.mode === 'open') return root;
        var name = this.localName || '';
        return (name.indexOf('-') > 0 && this.namespaceURI === 'http://www.w3.org/1999/xhtml') || hosts[name] ? root : null;
      };
      Object.defineProperty(getter, '__pcodePageRoots', { value: true });
      Object.defineProperty(proto, 'shadowRoot', { get: getter, configurable: true, enumerable: desc.enumerable });
    })();
    """#

    /// Agent-world script that runs after `agentBridgeJS` in every frame and adds native-input
    /// targeting and frame geometry, using the bridge's private `kit`.
    static let extensionJS = #"""
    (function() {
      var api = window.__pcodeBrowser;
      if (!api || !api.kit || api.nativeTarget) return;
      var kit = api.kit;
      if (kit.document !== document) return;

      function composedContains(el, node) {
        for (var n = node, depth = 0; n && depth < 4096; depth++) {
          if (n === el) return true;
          n = n.parentNode || n.host || null;
        }
        return false;
      }

      // The element actually under a point of this window's viewport, through same-origin
      // frames and the shadow roots the bridge reads.
      function deepHit(x, y) {
        var root = document, hit = null;
        for (var depth = 0; depth < 32; depth++) {
          var el = root.elementFromPoint(x, y);
          if (!el || el === hit) return hit;
          hit = el;
          if (el.tagName === 'IFRAME' || el.tagName === 'FRAME') {
            var doc = null;
            try { doc = el.contentDocument; } catch (_) {}
            if (!doc) return el;
            var f = contentBox(el);
            x = (x - f.x) / f.sx; y = (y - f.y) / f.sy;
            root = doc;
          } else if (kit.shadowOf(el) && kit.shadowOf(el) !== root) {
            root = kit.shadowOf(el);
          } else {
            return el;
          }
        }
        return hit;
      }

      // Where a frame element's document starts, in its own document's viewport.
      function contentBox(frame) {
        var f = kit.frameBox(frame);
        var style = frame.ownerDocument.defaultView.getComputedStyle(frame);
        f.x += (parseFloat(style.paddingLeft) || 0) * f.sx;
        f.y += (parseFloat(style.paddingTop) || 0) * f.sy;
        return f;
      }

      function pathFromTop() {
        var path = [], win = window;
        try {
          for (var depth = 0; win !== win.top && depth < 16; depth++) {
            var parent = win.parent, index = -1;
            for (var i = 0; i < parent.frames.length; i++) {
              if (parent.frames[i] === win) { index = i; break; }
            }
            if (index < 0) return null;
            path.unshift(index);
            win = parent;
          }
        } catch (_) { return null; }
        return path;
      }

      // A frame whose parent is another origin gets its own snapshot section. A same-origin
      // parent's bridge already reads this document.
      function ownSection() {
        if (kit.isTopFrame) return true;
        try { return !window.frameElement; } catch (_) { return true; }
      }

      function viewport() {
        var vv = window.visualViewport;
        return { offset_x: vv ? vv.offsetLeft : 0, offset_y: vv ? vv.offsetTop : 0,
          width: innerWidth, height: innerHeight };
      }

      function isHtml5Draggable(el) {
        for (var node = el; node && node.nodeType === 1; node = node.parentElement || node.getRootNode().host) {
          var attr = (node.getAttribute && node.getAttribute('draggable') || '').toLowerCase();
          if (attr === 'true') return true;
          if (attr === 'false') return false;
          if ((node.tagName === 'IMG' || (node.tagName === 'A' && node.hasAttribute('href'))) && node.draggable) return true;
        }
        return false;
      }

      function deepActiveElement(root) {
        var active = root && root.activeElement;
        for (var depth = 0; active && depth < 32; depth++) {
          var shadow = kit.shadowOf(active);
          if (shadow && shadow.activeElement) { active = shadow.activeElement; continue; }
          break;
        }
        return active || null;
      }

      // Elements that open a native menu or picker on a real click (which would block in a
      // modal loop) are left to synthetic events.
      function nativeBlocker(el, kind, text) {
        if (kind === 'hover') return '';
        if (kind === 'drag' && isHtml5Draggable(el))
          return 'HTML5 draggable elements need DragEvent drop dispatch';
        if (el.matches('select,option,optgroup')) return 'a select menu opens a native popup';
        if (el.matches('input[type=color],input[type=date],input[type=datetime-local],input[type=month],' +
            'input[type=week],input[type=time]')) return 'this control opens a native picker';
        if (el.tagName === 'LABEL' && el.control && el.control.matches('select,input[type=color]'))
          return 'its control opens a native picker';
        if (kind === 'type' && /[\r\n]/.test(text) && el.tagName === 'INPUT')
          return 'a single-line field would submit on a newline';
        // Tab (and other control keys) would move focus out of the field mid-text.
        if (kind === 'type' && /[\t\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/.test(text))
          return 'the text has control characters';
        return '';
      }

      var armed = null;
      var watched = ['mousemove', 'pointermove', 'mouseover', 'pointerover',
        'pointerdown', 'mousedown', 'mouseup', 'pointerup',
        'click', 'keydown', 'beforeinput', 'input', 'keyup', 'dragstart'];
      function disarm() {
        if (!armed) return null;
        var done = armed;
        armed = null;
        done.detach();
        kit.setNativeAgentEdit(null);
        done.waiters.forEach(function(w) { w(); });
        return done;
      }
      // Is `node` (an event's target as a window listener sees it) the armed element, inside
      // it, its label's control, the drag target, or a shadow host whose (retargeted) tree holds it?
      function hitsElement(el, node) {
        if (!el || !node) return false;
        var control = el.tagName === 'LABEL' ? el.control : null;
        if (composedContains(el, node) || (control && composedContains(control, node))) return true;
        for (var root = el.getRootNode(), depth = 0; root && root.host && depth < 64; depth++) {
          if (root.host === node) return true;
          root = root.host.getRootNode();
        }
        return false;
      }
      function hitsArmed(node) {
        if (!node) return false;
        if (node.nodeType === 3) node = node.parentNode;
        return hitsElement(armed.el, node) || hitsElement(armed.extra, node);
      }
      // One capture listener on the window, registered at document start before any page
      // script's, sees every trusted event first (a page's stopPropagation can't hide it) and
      // tells input that reached the target from input that landed somewhere else.
      watched.forEach(function(type) {
        window.addEventListener(type, function(e) {
          if (!e.isTrusted || !armed) return;
          var path = typeof e.composedPath === 'function' ? e.composedPath() : [];
          var hit = hitsArmed(path[0] || e.target);
          (hit ? armed.seen : armed.stray)[e.type] = true;
          if (hit && e.type === 'keyup') armed.segmentKeyUps += 1;
          armed.waiters.slice().forEach(function(w) { w(); });
        }, true);
      });
      function isEditable(el) {
        if (!el || el.nodeType !== 1) return false;
        var tag = (el.tagName || '').toLowerCase();
        return tag === 'input' || tag === 'textarea' || !!el.isContentEditable;
      }
      function arm(el, extra) {
        disarm();
        // Ownership lapses on its own, so a call Swift never finished (a page dialog blocked it)
        // can't leave a person's later edits counted as the agent's.
        var expiry = setTimeout(function() { if (armed && armed.el === el) disarm(); }, 15000);
        armed = { el: el, extra: extra || null, beforeValue: isEditable(el) ? kit.editableValue(el) : null,
          seen: {}, stray: {}, segmentKeyUps: 0, waiters: [],
          detach: function() { clearTimeout(expiry); } };
        kit.setNativeAgentEdit(el);
      }
      function waitFor(test, ms) {
        return new Promise(function(resolve) {
          var current = armed;
          if (!current || test(current)) { resolve(!!current && test(current)); return; }
          var timer = null;
          function check() {
            if (armed !== current) { finish(false); return; }
            if (test(current)) finish(true);
          }
          function finish(value) {
            clearTimeout(timer);
            var i = current.waiters.indexOf(check);
            if (i >= 0) current.waiters.splice(i, 1);
            resolve(value);
          }
          current.waiters.push(check);
          timer = setTimeout(function() { finish(test(current)); }, ms);
        });
      }

      function hitPoint(el, scroll) {
        if (scroll) kit.center(el);
        var box = kit.viewportBox(el);
        if (!box) return { ok: false, reason: 'its box could not be measured' };
        var left = Math.max(box.left, 0), top = Math.max(box.top, 0);
        var right = Math.min(box.left + box.width, innerWidth), bottom = Math.min(box.top + box.height, innerHeight);
        if (right - left < 1 || bottom - top < 1) return { ok: false, reason: 'it is outside the viewport' };
        var x = (left + right) / 2, y = (top + bottom) / 2;
        var hit = deepHit(x, y);
        var control = el.tagName === 'LABEL' ? el.control : null;
        if (!hit || !(composedContains(el, hit) || (control && composedContains(control, hit))))
          return { ok: false, reason: 'another element covers it' };
        if (hit !== el && kit.protectedTarget(hit)) return { ok: false, error: kit.privateField };
        return { ok: true, x: x, y: y };
      }

      // Checks a target like click/type/hover/press would, scrolls it into view, and (when native
      // input can work) arms trusted-edit ownership for it and returns its center point.
      api.nativeTarget = function(ref, kind, text) {
        disarm();
        var el = kit.resolveRef(ref);
        if (!el) return { ok: false, error: 'Unknown ref ' + ref + '. Run browser_snapshot first.' };
        if (!kit.isVisible(el)) return kit.failure(kit.staleRef);
        var tag = (el.tagName || '').toLowerCase();
        if (kind === 'type') {
          if (tag !== 'input' && tag !== 'textarea' && !el.isContentEditable)
            return { ok: false, error: 'Element ' + ref + ' (' + tag + ') is not a text input.' };
          if (kit.isSensitive(el))
            return { ok: false, error: 'Refused to type into a password or sensitive field (' + ref +
              '). Call browser_request_human so the user can fill it safely.' };
        }
        if (kit.protectedTarget(el)) return kit.failure(kit.privateField);
        if (kind === 'type' && (el.matches(':disabled') || el.readOnly)) return kit.failure('Control is not editable.');
        if (kind === 'click' && el.closest(':disabled,[inert]')) return kit.failure('Control is disabled.');
        if (el.ownerDocument !== document)
          return { ok: true, native: false, reason: 'element is inside a same-origin iframe' };
        var why = nativeBlocker(el, kind, String(text || ''));
        if (why) return { ok: true, native: false, reason: why };
        if (kind === 'press') {
          kit.center(el);
          try { window.focus(); } catch (_) {}
          el.focus({ preventScroll: true });
          if (el.getRootNode().activeElement !== el) {
            return { ok: true, native: false, reason: 'the element cannot take keyboard focus' };
          }
          arm(el);
          return { ok: true, native: true };
        }
        var pt = hitPoint(el, true);
        if (!pt.ok) {
          if (pt.error) return kit.failure(pt.error);
          return { ok: true, native: false, reason: pt.reason };
        }
        arm(el);
        return { ok: true, native: true, x: pt.x, y: pt.y, viewport: viewport(), path: pathFromTop(),
          multiline: tag === 'textarea' || !!el.isContentEditable };
      };

      // Validates both endpoints of a pointer drag and returns their viewport centers when both
      // fit on screen without being covered.
      api.nativeDragTarget = function(ref, targetRef) {
        disarm();
        var el = kit.resolveRef(ref);
        if (!el || !kit.isVisible(el)) return kit.failure(kit.staleRef);
        if (kit.protectedTarget(el)) return kit.failure(kit.privateField);
        var dst = kit.resolveRef(targetRef);
        if (!dst || !kit.isVisible(dst)) return kit.failure(kit.staleRef);
        if (kit.protectedTarget(dst)) return kit.failure(kit.privateField);
        if (dst.ownerDocument !== el.ownerDocument) return kit.failure('Cannot drag across documents.');
        if (el.ownerDocument !== document)
          return { ok: true, native: false, reason: 'element is inside a same-origin iframe' };
        var why = nativeBlocker(el, 'drag', '');
        if (why) return { ok: true, native: false, reason: why };
        var srcPt = hitPoint(el, true);
        if (!srcPt.ok) {
          if (srcPt.error) return kit.failure(srcPt.error);
          return { ok: true, native: false, reason: srcPt.reason };
        }
        var dstPt = hitPoint(dst, false);
        if (!dstPt.ok && dstPt.reason === 'it is outside the viewport') {
          dst.scrollIntoView({ block: 'nearest', inline: 'nearest', behavior: 'instant' });
          srcPt = hitPoint(el, false);
          dstPt = hitPoint(dst, false);
        }
        if (!srcPt.ok) {
          if (srcPt.error) return kit.failure(srcPt.error);
          return { ok: true, native: false, reason: 'both drag endpoints must be in the viewport' };
        }
        if (!dstPt.ok) {
          if (dstPt.error) return kit.failure(dstPt.error);
          return { ok: true, native: false, reason: dstPt.reason === 'it is outside the viewport'
            ? 'both drag endpoints must be in the viewport' : dstPt.reason };
        }
        arm(el, dst);
        return { ok: true, native: true, x: srcPt.x, y: srcPt.y, tx: dstPt.x, ty: dstPt.y,
          viewport: viewport(), path: pathFromTop() };
      };

      // Validates a coordinate click against the last screenshot capture without consuming it,
      // so fallback to synthetic `click_at` can reuse the same capture.
      api.nativeClickAtTarget = function(x, y) {
        disarm();
        var resolved = kit.resolveClickAt(x, y);
        if (!resolved.ok) return resolved;
        var el = resolved.el;
        if (el.closest(':disabled,[inert]')) return kit.failure('Control is disabled.');
        if (el.ownerDocument !== document)
          return { ok: true, native: false, reason: 'element is inside a same-origin iframe' };
        var why = nativeBlocker(el, 'click', '');
        if (why) return { ok: true, native: false, reason: why };
        arm(el);
        return { ok: true, native: true, x: x, y: y, viewport: viewport() };
      };

      api.nativeForgetLayout = function() {
        kit.forgetLayout();
        return { ok: true };
      };

      // Drains one `.keys` segment's trusted keyups on the armed element before a synchronous
      // `insertText:` chunk, resetting the per-segment counter and reporting focus/stray state.
      api.nativeWaitSegmentKeys = function(count, ms) {
        var current = armed;
        return waitFor(function(a) {
          return a.segmentKeyUps >= count || a.stray.keydown || a.stray.beforeinput || a.stray.input;
        }, ms).then(function(done) {
          if (!current || armed !== current) return { ok: true, done: false, stray: false, focused: false };
          current.segmentKeyUps = 0;
          var stray = !!(current.stray.keydown || current.stray.beforeinput || current.stray.input);
          var focused = current.el.isConnected && current.el.getRootNode().activeElement === current.el;
          return { ok: true, done: done, stray: stray, focused: focused };
        });
      };

      // Round-trip check after a `.text` (`insertText:`) chunk before queuing further keys.
      api.nativeCheckSegmentFocus = function() {
        if (!armed) return { ok: true, stray: false, focused: false };
        armed.segmentKeyUps = 0;
        var stray = !!(armed.stray.keydown || armed.stray.beforeinput || armed.stray.input);
        var focused = armed.el.isConnected && armed.el.getRootNode().activeElement === armed.el;
        return { ok: true, stray: stray, focused: focused };
      };

      // Waits for the drag's release (`pointerup`/`mouseup`) to finish processing in WebKit so
      // `Stage` is never torn down mid-drag, then reports whether the drag hit the armed targets.
      api.nativeWaitDrag = function(ms) {
        var current = armed;
        return waitFor(function(a) {
          return a.seen.pointerup || a.seen.mouseup || a.stray.pointerup || a.stray.mouseup;
        }, ms).then(function() {
          if (!current) return { ok: true, seen: false, stray: false };
          var seen = !!(current.seen.pointerdown || current.seen.mousedown ||
            current.seen.pointerup || current.seen.mouseup);
          var stray = !seen && !!(current.stray.pointerdown || current.stray.mousedown ||
            current.stray.pointerup || current.stray.mouseup);
          return { ok: true, seen: seen, stray: stray };
        });
      };

      // Resolves once a trusted event of one of `types` reached the armed target, or after `ms`.
      // `stray`: one of them landed on another element instead.
      api.nativeWait = function(types, ms) {
        var current = armed;
        return waitFor(function(a) {
          return types.some(function(t) { return a.seen[t]; });
        }, ms).then(function(seen) {
          var stray = !!current && types.some(function(t) { return current.stray[t]; });
          return { ok: true, seen: seen, stray: stray && !seen };
        });
      };

      // Submits the way the synthetic `type` does, for fields where Return is a newline.
      api.submitField = function(ref) {
        var el = kit.resolveRef(ref);
        if (!el) return kit.failure(kit.staleRef);
        var view = el.ownerDocument.defaultView;
        el.dispatchEvent(new view.KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', bubbles: true }));
        el.dispatchEvent(new view.KeyboardEvent('keyup', { key: 'Enter', code: 'Enter', bubbles: true }));
        var form = el.form || el.closest('form');
        if (form) {
          if (typeof form.requestSubmit === 'function') form.requestSubmit(); else form.submit();
        }
        return { ok: true };
      };

      // Selects the field's whole content so typing replaces it, as the synthetic path does.
      api.nativeSelectAll = function() {
        if (!armed || !armed.el.isConnected) return kit.failure(kit.staleRef);
        var el = armed.el;
        var active = el.getRootNode().activeElement;
        if (active !== el) el.focus({ preventScroll: true });
        if (el.isContentEditable) {
          var range = el.ownerDocument.createRange();
          range.selectNodeContents(el);
          var selection = el.ownerDocument.defaultView.getSelection();
          selection.removeAllRanges();
          selection.addRange(range);
        } else {
          el.select();
        }
        return { ok: true, focused: el.getRootNode().activeElement === el };
      };

      // Resolves once the armed field shows exactly `text` (true), or after `ms` (false).
      api.nativeValueWait = function(text, ms) {
        var start = Date.now();
        return new Promise(function(resolve) {
          (function poll() {
            if (!armed) return resolve({ ok: true, matches: false });
            if (kit.editableValue(armed.el) === text) return resolve({ ok: true, matches: true });
            if (Date.now() - start >= ms) return resolve({ ok: true, matches: false });
            setTimeout(poll, 25);
          })();
        });
      };

      // Ends native ownership. With `expected`, records the value as the agent's only when it
      // is an exact echo; any mismatch (or `forceTaint` on failure, or `taintIfChanged` when a
      // `press` altered an editable field) marks the field private so the agent cannot read
      // unexpected content back out. If a native key (e.g. Tab) moved focus onto a protected
      // element, blur it so keyboard focus never stays parked on a sensitive field.
      api.nativeFinish = function(expected, forceTaint, taintIfChanged) {
        var done = disarm();
        if (!done) return { ok: true, armed: false };
        var result = { ok: true, armed: true, seen: Object.keys(done.seen), connected: done.el.isConnected };
        if (forceTaint) {
          kit.taintEditable(done.el);
        } else if (typeof expected === 'string') {
          result.matches = kit.editableValue(done.el) === expected;
          if (result.matches) {
            kit.agentValues.set(done.el, expected);
          } else {
            kit.taintEditable(done.el);
          }
        } else if (taintIfChanged && done.beforeValue !== null && kit.editableValue(done.el) !== done.beforeValue) {
          kit.taintEditable(done.el);
        }
        if (taintIfChanged) {
          var active = deepActiveElement(document);
          if (active && active !== done.el && kit.protectedTarget(active)) {
            try { active.blur(); } catch (_) {}
          }
        }
        return result;
      };

      api.nativeViewport = function() { return { ok: true, viewport: viewport() }; };

      // Maps a point in a descendant frame (`path` of window.frames indices from this window)
      // into this window's viewport, and checks that this frame is what's at that point.
      api.childFramePoint = function(path, x, y) {
        var refuse = kit.failure('The frame is hidden or covered.');
        try {
          if (!Array.isArray(path) || !path.length) return refuse;
          var win = window;
          for (var i = 0; i < path.length - 1; i++) win = win.frames[path[i]];
          var target = win.frames[path[path.length - 1]];
          var doc = win.document, frame = null;
          var candidates = doc.querySelectorAll('iframe,frame');
          for (var j = 0; j < candidates.length && !frame; j++) {
            if (candidates[j].contentWindow === target) frame = candidates[j];
          }
          if (!frame) {
            // In a shadow root of that document.
            var all = doc.querySelectorAll('*');
            for (var k = 0; k < all.length && !frame; k++) {
              var root = kit.shadowOf(all[k]);
              if (!root) continue;
              var inner = root.querySelectorAll('iframe,frame');
              for (var m = 0; m < inner.length; m++) {
                if (inner[m].contentWindow === target) { frame = inner[m]; break; }
              }
            }
          }
          if (!frame || !kit.isVisible(frame)) return refuse;
          var f = contentBox(frame);
          var px = f.x + x * f.sx, py = f.y + y * f.sy;
          for (var view = frame.ownerDocument.defaultView; view !== window; view = view.parent) {
            if (!view.frameElement) return refuse;
            var up = contentBox(view.frameElement);
            px = up.x + px * up.sx; py = up.y + py * up.sy;
          }
          if (px < 0 || py < 0 || px >= innerWidth || py >= innerHeight) return refuse;
          if (deepHit(px, py) !== frame) return refuse;
          return { ok: true, x: px, y: py };
        } catch (_) {
          return refuse;
        }
      };

      api.framePath = function() {
        return { ok: true, token: kit.token, path: pathFromTop(), section: ownSection() };
      };

      // A snapshot of this frame for merging into the top page's. Origin and URL come from
      // Swift's registration, not from here.
      api.frameSnapshot = function(params) {
        var shot = api.snapshot(params || {});
        if (!shot.ok) return shot;
        return { ok: true, token: kit.token, path: pathFromTop(), section: ownSection(),
          width: innerWidth, height: innerHeight, elements: shot.elements, text: shot.text,
          frames: shot.frames || [] };
      };
    })();
    """#
}

// MARK: - Routing and native input

/// Inputs and results of one `evalEach` pass, shared with its main-actor tasks.
@MainActor
final class EvalBatch {
    let targets: [PCodeBrowserTab.AgentTarget]
    let params: [String: Any]
    var results: [[String: Any]]

    init(targets: [PCodeBrowserTab.AgentTarget], params: [String: Any]) {
        self.targets = targets
        self.params = params
        results = Array(repeating: ["ok": false], count: targets.count)
    }
}

/// Process-wide focus guard shared across all browser tabs in a window (H2, M4, L3).
///
/// Reference-counted per window so concurrent agent actions on two tabs in split view never
/// overwrite the user's saved responder with the other tab's `PCodeBrowserWebView`. While active:
/// - Any key event delivered while a guarded web view holds first responder restores first
///   responder to the user's saved responder and lets AppKit dispatch the event normally (or
///   swallows it if restoration fails), so Cmd-key equivalents and typing go to the user's view.
/// - Edit-menu actions and `performKeyEquivalent` targeting a guarded `PCodeBrowserWebView`
///   forward to the user's saved responder (or are swallowed).
@MainActor
final class PCodeBrowserFocusGuard {
    static let shared = PCodeBrowserFocusGuard()

    private final class WeakWebView {
        weak var view: WKWebView?
        init(_ view: WKWebView) { self.view = view }
    }

    private final class WindowState {
        weak var window: NSWindow?
        weak var savedResponder: NSResponder?
        var refCount = 0
        var guardedViews: [ObjectIdentifier: Int] = [:]
        var weakViews: [ObjectIdentifier: WeakWebView] = [:]
        var userClicked = false
        var monitor: Any?

        init(window: NSWindow, savedResponder: NSResponder) {
            self.window = window
            self.savedResponder = savedResponder
        }
    }

    final class Session {
        fileprivate let windowID: ObjectIdentifier
        fileprivate let viewID: ObjectIdentifier
        fileprivate weak var view: WKWebView?
        fileprivate var ended = false

        fileprivate init(windowID: ObjectIdentifier, viewID: ObjectIdentifier, view: WKWebView) {
            self.windowID = windowID
            self.viewID = viewID
            self.view = view
        }
    }

    private var windows: [ObjectIdentifier: WindowState] = [:]

    /// True if `responder` is a browser web view or lives inside one.
    static func isInsideBrowserWebView(_ responder: NSResponder?) -> Bool {
        guard var view = responder as? NSView else { return false }
        while true {
            if view is PCodeBrowserWebView || view is WKWebView { return true }
            guard let parent = view.superview else { return false }
            view = parent
        }
    }

    private static func isResponder(_ responder: NSResponder?, inside view: NSView) -> Bool {
        guard let responderView = responder as? NSView else { return false }
        return responderView === view || responderView.isDescendant(of: view)
    }

    private static func isResponderInGuardedView(_ responder: NSResponder?, state: WindowState) -> Bool {
        for (id, count) in state.guardedViews where count > 0 {
            if let view = state.weakViews[id]?.view, isResponder(responder, inside: view) {
                return true
            }
        }
        return false
    }

    private static func unwrappedResponder(_ responder: NSResponder) -> NSResponder {
        // A text field's editor stands in for the field; give focus back to the field.
        if let editor = responder as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSResponder {
            return field
        }
        return responder
    }

    /// Begins guarding `view` in its window. Returns nil only when the user was already
    /// interacting with `view` itself (or `view` has no window / first responder).
    func begin(for view: WKWebView) -> Session? {
        guard let window = view.window else { return nil }
        let windowID = ObjectIdentifier(window)
        let viewID = ObjectIdentifier(view)
        if let state = windows[windowID] {
            // If a prior click ended redirection for an earlier session, capture the user's new
            // responder for this concurrent session unless the user clicked into a guarded view.
            if state.userClicked, let current = window.firstResponder {
                let candidate = Self.unwrappedResponder(current)
                if !Self.isResponder(candidate, inside: view),
                   !Self.isResponderInGuardedView(candidate, state: state)
                {
                    state.savedResponder = candidate
                    state.userClicked = false
                }
            }
            state.refCount += 1
            state.guardedViews[viewID, default: 0] += 1
            state.weakViews[viewID] = WeakWebView(view)
            return Session(windowID: windowID, viewID: viewID, view: view)
        }

        guard let keyTarget = window.firstResponder else { return nil }
        let saved = Self.unwrappedResponder(keyTarget)
        // Only skip guarding if the user was already focused inside `view` itself; if they were
        // typing in another unguarded web view (e.g. split view), guard `view` so we don't steal
        // their focus into `view`.
        guard !Self.isResponder(saved, inside: view) else { return nil }

        let state = WindowState(window: window, savedResponder: saved)
        state.refCount = 1
        state.guardedViews[viewID] = 1
        state.weakViews[viewID] = WeakWebView(view)
        state.monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak state] event in
            guard let state, let window = state.window, event.window === window, !state.userClicked else {
                return event
            }
            switch event.type {
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                state.userClicked = true
                return event
            default:
                guard Self.isResponderInGuardedView(window.firstResponder, state: state) else {
                    return event
                }
                // L3/H2: restore first responder to the user's saved responder (only if it is not
                // currently guarded) and let AppKit dispatch the event natively.
                if let saved = state.savedResponder, !Self.isResponderInGuardedView(saved, state: state) {
                    window.makeFirstResponder(saved)
                }
                if !Self.isResponderInGuardedView(window.firstResponder, state: state) {
                    return event
                }
                // Restoration failed (or saved responder is gone/guarded): swallow so the
                // keystroke never lands in a guarded web view.
                return nil
            }
        }
        windows[windowID] = state
        return Session(windowID: windowID, viewID: viewID, view: view)
    }

    func end(_ session: Session?) {
        guard let session, !session.ended else { return }
        session.ended = true
        guard let state = windows[session.windowID] else { return }
        if let count = state.guardedViews[session.viewID] {
            if count <= 1 {
                state.guardedViews.removeValue(forKey: session.viewID)
                state.weakViews.removeValue(forKey: session.viewID)
            } else {
                state.guardedViews[session.viewID] = count - 1
            }
        }
        state.refCount = max(0, state.refCount - 1)
        if !state.userClicked, let window = state.window,
           let saved = state.savedResponder, !Self.isResponderInGuardedView(saved, state: state),
           let view = session.view,
           Self.isResponder(window.firstResponder, inside: view)
        {
            window.makeFirstResponder(saved)
        }
        if state.refCount == 0 {
            if let monitor = state.monitor {
                NSEvent.removeMonitor(monitor)
                state.monitor = nil
            }
            if !state.userClicked, let window = state.window,
               let saved = state.savedResponder,
               let current = window.firstResponder,
               current !== saved,
               Self.isInsideBrowserWebView(current)
            {
                let inSaved = (saved as? NSView).map { Self.isResponder(current, inside: $0) } ?? false
                if !inSaved {
                    window.makeFirstResponder(saved)
                }
            }
            windows.removeValue(forKey: session.windowID)
        }
    }

    /// True while `view` is actively guarded against receiving user keyboard/menu input.
    /// Remains true even if `savedResponder` was deallocated so guarded views fail closed.
    func isGuarding(_ view: WKWebView) -> Bool {
        guard let window = view.window,
              let state = windows[ObjectIdentifier(window)],
              !state.userClicked,
              (state.guardedViews[ObjectIdentifier(view)] ?? 0) > 0
        else { return false }
        return true
    }

    /// True when `window`'s current first responder lives inside any currently guarded web view.
    func isFirstResponderGuarded(in window: NSWindow?) -> Bool {
        guard let window,
              let state = windows[ObjectIdentifier(window)],
              !state.userClicked
        else { return false }
        return Self.isResponderInGuardedView(window.firstResponder, state: state)
    }

    /// The user's saved responder for `view`'s window, when `view` is guarded and the saved
    /// responder is still alive and not itself guarded.
    func savedResponder(for view: WKWebView) -> NSResponder? {
        guard isGuarding(view), let window = view.window,
              let state = windows[ObjectIdentifier(window)],
              let saved = state.savedResponder,
              !Self.isResponderInGuardedView(saved, state: state)
        else { return nil }
        return saved
    }

    /// Restores first responder to the saved responder when `view` is guarded. Returns true if
    /// first responder is now outside all guarded views.
    @discardableResult
    func restoreFirstResponder(from view: WKWebView) -> Bool {
        guard let window = view.window,
              let state = windows[ObjectIdentifier(window)],
              !state.userClicked
        else { return true }
        if let saved = state.savedResponder, !Self.isResponderInGuardedView(saved, state: state) {
            window.makeFirstResponder(saved)
        }
        return !Self.isResponderInGuardedView(window.firstResponder, state: state)
    }

    /// Resolves a safe non-guarded target for an Edit-menu action while `view` is guarded.
    /// When `restoreFocus` is true (action dispatch), restores first responder first so field
    /// editors (e.g. for an `NSTextField`) are active; menu validation passes `false` to stay read-only.
    func actionTarget(for action: Selector, sender: Any?, from view: WKWebView, restoreFocus: Bool = true) -> AnyObject? {
        guard isGuarding(view), let window = view.window,
              let state = windows[ObjectIdentifier(window)]
        else { return nil }
        if restoreFocus {
            _ = restoreFirstResponder(from: view)
        }
        var roots: [NSResponder] = []
        if let current = window.firstResponder, !Self.isResponderInGuardedView(current, state: state) {
            roots.append(current)
        }
        if let saved = savedResponder(for: view) {
            if let field = saved as? NSTextField, let editor = field.currentEditor(),
               !Self.isResponderInGuardedView(editor, state: state),
               !roots.contains(where: { $0 === editor })
            {
                roots.append(editor)
            }
            if !roots.contains(where: { $0 === saved }) {
                roots.append(saved)
            }
        }
        var visited: Set<ObjectIdentifier> = []
        for root in roots {
            var current: NSResponder? = root
            while let responder = current {
                let id = ObjectIdentifier(responder)
                guard visited.insert(id).inserted else { break }
                if Self.isResponderInGuardedView(responder, state: state) {
                    current = responder.nextResponder
                    continue
                }
                if responder.responds(to: action) {
                    return responder
                }
                if let supplemental = responder.supplementalTarget(forAction: action, sender: sender) as AnyObject?,
                   !Self.isResponderInGuardedView(supplemental as? NSResponder, state: state)
                {
                    return supplemental
                }
                current = responder.nextResponder
            }
        }
        return nil
    }
}

extension PCodeBrowserTab {
    /// Where an agent ref lives: the main frame, or a registered frame's current document.
    struct AgentTarget {
        let frame: RegisteredFrame?
        let token: String?
        let local: String

        var frameInfo: WKFrameInfo? { frame?.frameInfo }
    }

    /// Whether the agent may read or act inside a cross-origin `RegisteredFrame` under the
    /// trusted-sites blocklist and approval rules (M3).
    func isFrameAllowed(_ frame: RegisteredFrame) -> Bool {
        guard let url = URL(string: frame.origin) else { return false }
        if settings.trust.decision(for: url, isMainFrame: true) == .allowed {
            return true
        }
        return isFrameOriginApproved?(url) ?? false
    }

    private static func blockedFrameResult(_ frame: RegisteredFrame) -> [String: Any] {
        ["ok": false, "error": "Frame \(frame.origin) is blocked for agent access."]
    }

    func resolveAgentTarget(_ raw: String) -> AgentTarget? {
        guard let ref = PCodeBrowserAgentReach.Ref(raw) else { return nil }
        guard let id = ref.frameID else { return AgentTarget(frame: nil, token: nil, local: ref.local) }
        guard let entry = registeredFrames.first(where: { $0.value.order == id }) else { return nil }
        return AgentTarget(frame: entry.value, token: entry.key, local: ref.local)
    }

    /// Runs `body` (with `api` bound to the bridge) where `target` lives, refusing when its
    /// frame now shows another document or its origin is blocked for the agent.
    func evalAgent(
        _ target: AgentTarget,
        _ body: String,
        arguments: [String: Any] = [:],
        timeoutSeconds: Double? = nil
    ) async -> [String: Any] {
        if let frame = target.frame, !isFrameAllowed(frame) {
            return Self.blockedFrameResult(frame)
        }
        return await evalAgentUnchecked(target, body, arguments: arguments, timeoutSeconds: timeoutSeconds)
    }

    private func evalAgentUnchecked(
        _ target: AgentTarget,
        _ body: String,
        arguments: [String: Any] = [:],
        timeoutSeconds: Double? = nil
    ) async -> [String: Any] {
        var args = arguments
        args["__token"] = target.token ?? ""
        let script = """
        await (async () => {
          const api = window.__pcodeBrowser;
          if (!api || !api.kit) return {ok: false, error: 'Browser bridge not ready.'};
          if (__token && api.kit.token !== __token) return {ok: false, error: \(Self.jsString(PCodeBrowserAgentReach.staleFrameRef))};
          return (\(body));
        })()
        """
        guard let timeoutSeconds else { return await evalBridge(script, arguments: args, in: target.frameInfo) }
        return await evalBridge(script, arguments: args, in: target.frameInfo, timeoutSeconds: timeoutSeconds)
    }

    /// Queries only `api.framePath()` (structural path + token, zero page content) so a blocked
    /// frame can still be placed as a `[frame fN origin: blocked for agent]` placeholder if visible.
    private func evalFramePaths(_ targets: [AgentTarget], timeoutSeconds: Double) async -> [[String: Any]] {
        let box = EvalBatch(targets: targets, params: [:])
        let tasks = targets.indices.map { index in
            Task { @MainActor [box] in
                box.results[index] = await self.evalAgentUnchecked(
                    box.targets[index], "api.framePath()", timeoutSeconds: timeoutSeconds)
            }
        }
        for task in tasks { await task.value }
        return box.results
    }

    /// Every registered frame as a target, keyed by its token.
    var registeredTargets: [AgentTarget] {
        registeredFrames.sorted { $0.value.order < $1.value.order }
            .map { AgentTarget(frame: $0.value, token: $0.key, local: "") }
    }

    /// Runs `body` in every target at once, so a frame WebKit suspended can't hold up the rest.
    func evalEach(
        _ targets: [AgentTarget],
        _ body: String,
        params: [String: Any] = [:],
        timeoutSeconds: Double
    ) async -> [[String: Any]] {
        let box = EvalBatch(targets: targets, params: params)
        let tasks = targets.indices.map { index in
            Task { @MainActor [box] in
                box.results[index] = await self.evalAgent(
                    box.targets[index], body, arguments: ["params": box.params], timeoutSeconds: timeoutSeconds)
            }
        }
        for task in tasks { await task.value }
        return box.results
    }

    private static func jsString(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"\"]".utf8)
        let array = String(decoding: data, as: UTF8.self)
        return String(array.dropFirst().dropLast())
    }

    // MARK: Actions

    /// Runs an agent action, then gives keyboard focus back if the page took it. WebKit makes
    /// the web view first responder whenever page script focuses an element, which would
    /// pull the user's typing out of their terminal mid-sentence.
    ///
    /// Uses the process-wide `PCodeBrowserFocusGuard` so concurrent actions on two tabs in the
    /// same window never save another browser web view as the user's responder, and so user
    /// keystrokes, Cmd-key equivalents, and Edit-menu actions route back to the user's responder.
    func keepingUserFocus(_ body: () async -> [String: Any]) async -> [String: Any] {
        let session = PCodeBrowserFocusGuard.shared.begin(for: webView)
        defer { PCodeBrowserFocusGuard.shared.end(session) }
        return await body()
    }

    /// `interact` actions, routed to the frame their refs live in.
    func routedInteract(_ action: String, params: [String: Any]) async -> [String: Any] {
        await keepingUserFocus { await interactRouted(action, params: params) }
    }

    private func interactRouted(_ action: String, params: [String: Any]) async -> [String: Any] {
        var params = params
        var target: AgentTarget?
        func localize(_ raw: Any?) -> String?? {
            guard let raw = raw as? String else { return .some(nil) }
            guard let resolved = resolveAgentTarget(raw) else { return nil }
            if let existing = target, existing.token != resolved.token { return nil }
            target = resolved
            return .some(resolved.local)
        }
        for key in ["ref", "target"] where params[key] != nil {
            guard let local = localize(params[key]) else { return Self.mixedOrStaleFrames }
            params[key] = local
        }
        if var fields = params["fields"] as? [[String: Any]] {
            for index in fields.indices {
                guard let local = localize(fields[index]["ref"]) else { return Self.mixedOrStaleFrames }
                fields[index]["ref"] = local
            }
            params["fields"] = fields
        }
        if let frame = target?.frame, !isFrameAllowed(frame) {
            return Self.blockedFrameResult(frame)
        }
        return await evalAgent(
            target ?? AgentTarget(frame: nil, token: nil, local: ""),
            "api.interact(action, params)",
            arguments: ["action": action, "params": params]
        )
    }

    private static let mixedOrStaleFrames: [String: Any] = [
        "ok": false,
        "error": "Unknown or stale frame ref, or refs from different frames. Run browser_snapshot again.",
    ]

    /// Per-action guard capturing access version and the window `webView` was bound to (either
    /// the guarded real window from `keepingUserFocus`, or a private offscreen `Stage` window).
    struct NativeActionContext {
        let version: UUID
        weak var expectedWindow: NSWindow?
        let stageLease: PCodeBrowserNativeInput.Lease?

        @MainActor
        func isSameWindow(_ view: WKWebView) -> Bool {
            guard let window = view.window else { return false }
            if let stageLease { return stageLease.owns(window) }
            return window === expectedWindow
        }
    }

    /// Mounts a windowless tab (`view.window == nil`) in an offscreen `Stage` for the duration
    /// of a native-input action, waiting briefly for WebKit to lay out if the view started empty.
    func withNativeStage(_ body: (NativeActionContext) async -> [String: Any]) async -> [String: Any] {
        let version = agentAccessVersion
        let view = webView
        let lease = PCodeBrowserNativeInput.Stage.lease(view)
        defer { lease?.release() }
        let ctx = NativeActionContext(
            version: version,
            expectedWindow: lease?.hostWindow ?? view.window,
            stageLease: lease
        )
        if lease?.resizedFromEmpty == true {
            for _ in 0..<12 {
                guard stillAllowed(version), ctx.isSameWindow(view) else { break }
                let size = await evalAgent(
                    AgentTarget(frame: nil, token: nil, local: ""),
                    "({ok: true, w: innerWidth, h: innerHeight})",
                    timeoutSeconds: 1
                )
                if ((size["w"] as? NSNumber)?.doubleValue ?? 0) >= 1,
                   ((size["h"] as? NSNumber)?.doubleValue ?? 0) >= 1 {
                    break
                }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
        }
        guard stillAllowed(version) else { return Self.revokedActionResult }
        return await body(ctx)
    }

    func agentClick(ref: String) async -> [String: Any] {
        await keepingUserFocus { await withNativeStage { ctx in await click(ref: ref, ctx: ctx) } }
    }

    func agentType(ref: String, text: String, submit: Bool) async -> [String: Any] {
        await keepingUserFocus { await withNativeStage { ctx in await type(ref: ref, text: text, submit: submit, ctx: ctx) } }
    }

    func agentPress(ref: String, key: String) async -> [String: Any] {
        await keepingUserFocus { await withNativeStage { ctx in await press(ref: ref, key: key, ctx: ctx) } }
    }

    func agentHover(ref: String) async -> [String: Any] {
        await keepingUserFocus { await withNativeStage { ctx in await hover(ref: ref, ctx: ctx) } }
    }

    func agentDrag(ref: String, target: String) async -> [String: Any] {
        await keepingUserFocus { await withNativeStage { ctx in await drag(ref: ref, targetRef: target, ctx: ctx) } }
    }

    func agentClickAt(x: Double, y: Double) async -> [String: Any] {
        await keepingUserFocus { await withNativeStage { ctx in await clickAt(x: x, y: y, ctx: ctx) } }
    }

    /// How a native attempt went: it ran, nothing reached the page (so synthetic events can
    /// safely run instead), or input landed somewhere else (so they must not).
    enum NativeOutcome {
        case done(matches: Bool)
        case fallback(String)
        case failed(String)

        var didDeliver: Bool {
            switch self {
            case .done, .failed: return true
            case .fallback: return false
            }
        }
    }

    private static let revokedActionResult: [String: Any] = [
        "ok": false,
        "error": "The tab is no longer available for agent control.",
    ]

    private func stillAllowed(_ version: UUID) -> Bool {
        !isClosed && !isAgentBlocked && !agentActionRevoked
            && agentAccessVersion == version
            && (validateAgentAccess?() ?? true)
    }

    private func click(ref: String, ctx: NativeActionContext) async -> [String: Any] {
        guard let target = resolveAgentTarget(ref) else {
            return ["ok": false, "error": PCodeBrowserAgentReach.staleFrameRef]
        }
        if let frame = target.frame, !isFrameAllowed(frame) {
            return Self.blockedFrameResult(frame)
        }
        let prepared = await evalAgent(target, "api.nativeTarget(ref, 'click')", arguments: ["ref": target.local])
        guard prepared["ok"] as? Bool == true else { return prepared }
        var reason = prepared["reason"] as? String ?? "the page couldn't place the element"
        if prepared["native"] as? Bool == true {
            let outcome = await nativeClick(target, prepared: prepared, ctx: ctx)
            _ = await evalAgent(target, "api.nativeFinish()", timeoutSeconds: 2)
            switch outcome {
            case .done:
                return ["ok": true, "input": "native", "message": "Clicked element with native input."]
            case .failed(let error):
                return ["ok": false, "input": "native", "error": error]
            case .fallback(let why):
                reason = why
            }
        }
        guard stillAllowed(ctx.version) else { return Self.revokedActionResult }
        var result = await evalAgent(target, "api.click(ref)", arguments: ["ref": target.local])
        if result["ok"] as? Bool == true {
            result["input"] = "js"
            result["message"] = "Clicked element with synthetic JS events (native input unavailable: \(reason))."
        }
        return result
    }

    private func type(ref: String, text: String, submit: Bool, ctx: NativeActionContext) async -> [String: Any] {
        guard let target = resolveAgentTarget(ref) else {
            return ["ok": false, "error": PCodeBrowserAgentReach.staleFrameRef]
        }
        if let frame = target.frame, !isFrameAllowed(frame) {
            return Self.blockedFrameResult(frame)
        }
        let done = "Typed into \(ref)" + (submit ? " and submitted" : "")
        let prepared = await evalAgent(
            target, "api.nativeTarget(ref, 'type', text)", arguments: ["ref": target.local, "text": text])
        guard prepared["ok"] as? Bool == true else { return prepared }
        var reason = prepared["reason"] as? String ?? "the page couldn't place the element"
        if prepared["native"] as? Bool == true {
            let outcome = await nativeType(target, prepared: prepared, text: text, submit: submit, ctx: ctx)
            switch outcome {
            case .done(let matches):
                let note = matches ? "" : " The field shows different text now (the page may reformat input)."
                return ["ok": true, "input": "native", "message": done + " with native input." + note]
            case .failed(let error):
                _ = await evalAgent(target, "api.nativeFinish(null, true)", timeoutSeconds: 2)
                return ["ok": false, "input": "native", "error": error]
            case .fallback(let why):
                _ = await evalAgent(target, "api.nativeFinish()", timeoutSeconds: 2)
                reason = why
            }
        }
        guard stillAllowed(ctx.version) else { return Self.revokedActionResult }
        var result = await evalAgent(
            target, "api.type(ref, text, submit)", arguments: ["ref": target.local, "text": text, "submit": submit])
        if result["ok"] as? Bool == true {
            result["input"] = "js"
            result["message"] = done + " with synthetic JS events (native input unavailable: \(reason))."
        }
        return result
    }

    private func press(ref: String, key: String, ctx: NativeActionContext) async -> [String: Any] {
        guard !key.isEmpty else { return ["ok": false, "error": "Expected a key."] }
        guard let target = resolveAgentTarget(ref) else {
            return ["ok": false, "error": PCodeBrowserAgentReach.staleFrameRef]
        }
        if let frame = target.frame, !isFrameAllowed(frame) {
            return Self.blockedFrameResult(frame)
        }
        let stroke: PCodeBrowserNativeInput.Keystroke?
        var reason: String
        // Cross-origin frame keypresses cannot safely verify WebKit's page-level focused frame
        // without clicking (which would activate buttons/links), so use synthetic dispatch there.
        if target.frame != nil {
            stroke = nil
            reason = "cross-origin frame keypresses use synthetic events"
        } else {
            do {
                stroke = try PCodeBrowserNativeInput.Keystroke.parse(key)
                reason = "the page couldn't focus the element"
            } catch {
                stroke = nil
                reason = error.reason
            }
        }
        if let stroke {
            let prepared = await evalAgent(
                target, "api.nativeTarget(ref, 'press', key)", arguments: ["ref": target.local, "key": key])
            guard prepared["ok"] as? Bool == true else { return prepared }
            if prepared["native"] as? Bool == true {
                let outcome = await nativePress(target, stroke: stroke, ctx: ctx)
                let taintOnChange = outcome.didDeliver
                _ = await evalAgent(
                    target, "api.nativeFinish(null, false, taintIfChanged)",
                    arguments: ["taintIfChanged": taintOnChange], timeoutSeconds: 2)
                switch outcome {
                case .done:
                    return ["ok": true, "input": "native", "message": "Pressed \(key) with native input."]
                case .failed(let error):
                    return ["ok": false, "input": "native", "error": error]
                case .fallback(let why):
                    reason = why
                }
            } else if let why = prepared["reason"] as? String {
                reason = why
            }
        }
        guard stillAllowed(ctx.version) else { return Self.revokedActionResult }
        var result = await evalAgent(
            target, "api.interact('press', params)",
            arguments: ["params": ["ref": target.local, "key": key]])
        if result["ok"] as? Bool == true {
            result["input"] = "js"
            result["message"] = "Pressed \(key) with synthetic JS events (native input unavailable: \(reason))."
        }
        return result
    }

    private func hover(ref: String, ctx: NativeActionContext) async -> [String: Any] {
        guard let target = resolveAgentTarget(ref) else {
            return ["ok": false, "error": PCodeBrowserAgentReach.staleFrameRef]
        }
        if let frame = target.frame, !isFrameAllowed(frame) {
            return Self.blockedFrameResult(frame)
        }
        let prepared = await evalAgent(target, "api.nativeTarget(ref, 'hover')", arguments: ["ref": target.local])
        guard prepared["ok"] as? Bool == true else { return prepared }
        var reason = prepared["reason"] as? String ?? "the page couldn't place the element"
        if prepared["native"] as? Bool == true {
            let outcome = await nativeHover(target, prepared: prepared, ctx: ctx)
            _ = await evalAgent(target, "api.nativeFinish()", timeoutSeconds: 2)
            switch outcome {
            case .done:
                return ["ok": true, "input": "native", "message": "Hovered element with native input."]
            case .failed(let error):
                return ["ok": false, "input": "native", "error": error]
            case .fallback(let why):
                reason = why
            }
        }
        guard stillAllowed(ctx.version) else { return Self.revokedActionResult }
        var result = await evalAgent(
            target, "api.interact('hover', params)",
            arguments: ["params": ["ref": target.local]])
        if result["ok"] as? Bool == true {
            result["input"] = "js"
            result["message"] = "Hovered element with synthetic JS events (native input unavailable: \(reason))."
        }
        return result
    }

    private func drag(ref: String, targetRef: String, ctx: NativeActionContext) async -> [String: Any] {
        guard let src = resolveAgentTarget(ref),
              let dst = resolveAgentTarget(targetRef),
              src.token == dst.token else {
            return Self.mixedOrStaleFrames
        }
        if let frame = src.frame, !isFrameAllowed(frame) {
            return Self.blockedFrameResult(frame)
        }
        let prepared = await evalAgent(
            src, "api.nativeDragTarget(ref, target)",
            arguments: ["ref": src.local, "target": dst.local])
        guard prepared["ok"] as? Bool == true else { return prepared }
        var reason = prepared["reason"] as? String ?? "the page couldn't place the drag endpoints"
        if prepared["native"] as? Bool == true {
            let outcome = await nativeDrag(src, prepared: prepared, ctx: ctx)
            _ = await evalAgent(src, "api.nativeFinish()", timeoutSeconds: 2)
            switch outcome {
            case .done:
                return ["ok": true, "input": "native", "message": "Dragged element with native input."]
            case .failed(let error):
                return ["ok": false, "input": "native", "error": error]
            case .fallback(let why):
                reason = why
            }
        }
        guard stillAllowed(ctx.version) else { return Self.revokedActionResult }
        var result = await evalAgent(
            src, "api.interact('drag', params)",
            arguments: ["params": ["ref": src.local, "target": dst.local]])
        if result["ok"] as? Bool == true {
            result["input"] = "js"
            result["message"] = "Dragged element with synthetic JS events (native input unavailable: \(reason))."
        }
        return result
    }

    private func clickAt(x: Double, y: Double, ctx: NativeActionContext) async -> [String: Any] {
        let target = AgentTarget(frame: nil, token: nil, local: "")
        let prepared = await evalAgent(
            target, "api.nativeClickAtTarget(x, y)",
            arguments: ["x": x, "y": y])
        guard prepared["ok"] as? Bool == true else { return prepared }
        var reason = prepared["reason"] as? String ?? "the page couldn't place the point"
        if prepared["native"] as? Bool == true {
            let outcome = await nativeClick(target, prepared: prepared, ctx: ctx)
            _ = await evalAgent(target, "api.nativeFinish()", timeoutSeconds: 2)
            switch outcome {
            case .done:
                _ = await evalAgent(target, "api.nativeForgetLayout()", timeoutSeconds: 2)
                return ["ok": true, "input": "native", "message": "Clicked element with native input."]
            case .failed(let error):
                _ = await evalAgent(target, "api.nativeForgetLayout()", timeoutSeconds: 2)
                return ["ok": false, "input": "native", "error": error]
            case .fallback(let why):
                reason = why
            }
        }
        guard stillAllowed(ctx.version) else { return Self.revokedActionResult }
        var result = await evalAgent(
            target, "api.interact('click_at', params)",
            arguments: ["params": ["x": x, "y": y]])
        if result["ok"] as? Bool == true {
            result["input"] = "js"
            result["message"] = "Clicked element with synthetic JS events (native input unavailable: \(reason))."
        }
        return result
    }

    /// Hovers, then clicks at the armed target with AppKit events.
    private func nativeClick(
        _ target: AgentTarget,
        prepared: [String: Any],
        ctx: NativeActionContext
    ) async -> NativeOutcome {
        let view = webView
        guard ctx.isSameWindow(view) else { return .fallback("the tab moved to another window") }
        if let reason = PCodeBrowserNativeInput.unavailableReason(view) { return .fallback(reason) }
        guard let point = await topViewportPoint(target, prepared: prepared) else {
            return .fallback("the frame is hidden or covered")
        }
        guard ctx.isSameWindow(view) else { return .fallback("the tab moved to another window") }
        if let reason = PCodeBrowserNativeInput.unavailableReason(view) { return .fallback(reason) }
        guard let viewPoint = PCodeBrowserNativeInput.viewPoint(css: point.css, viewport: point.viewport, in: view) else {
            return .fallback("the element is outside the visible view")
        }
        guard stillAllowed(ctx.version) else { return .failed("The tab is no longer available for agent control.") }
        // Best effort: WebKit drops mouse moves while its window isn't key, but takes presses.
        recordNativeAgentInput()
        PCodeBrowserNativeInput.moveMouse(view, to: viewPoint)
        PCodeBrowserNativeInput.click(view, at: viewPoint)
        let pressed = await evalAgent(
            target, "api.nativeWait(['pointerdown', 'mousedown', 'click'], 800)", timeoutSeconds: 3)
        // Only a bridge that answered proves anything. A timeout (a dialog the click opened) or
        // a gone document (it navigated) means the press landed.
        guard pressed["ok"] as? Bool == true, pressed["seen"] as? Bool == false else { return .done(matches: true) }
        if pressed["stray"] as? Bool == true {
            return .failed("The click landed on another element (something moved over the target). Run browser_snapshot again.")
        }
        return .fallback("the native press didn't reach the page")
    }

    private func nativeHover(
        _ target: AgentTarget,
        prepared: [String: Any],
        ctx: NativeActionContext
    ) async -> NativeOutcome {
        let view = webView
        guard ctx.isSameWindow(view) else { return .fallback("the tab moved to another window") }
        if let reason = PCodeBrowserNativeInput.unavailableReason(view) { return .fallback(reason) }
        guard let point = await topViewportPoint(target, prepared: prepared) else {
            return .fallback("the frame is hidden or covered")
        }
        guard ctx.isSameWindow(view) else { return .fallback("the tab moved to another window") }
        if let reason = PCodeBrowserNativeInput.unavailableReason(view) { return .fallback(reason) }
        guard let viewPoint = PCodeBrowserNativeInput.viewPoint(css: point.css, viewport: point.viewport, in: view) else {
            return .fallback("the element is outside the visible view")
        }
        guard stillAllowed(ctx.version) else { return .failed("The tab is no longer available for agent control.") }
        recordNativeAgentInput()
        PCodeBrowserNativeInput.moveMouse(view, to: viewPoint)
        let hovered = await evalAgent(
            target, "api.nativeWait(['pointerover', 'mouseover', 'pointermove', 'mousemove'], 200)", timeoutSeconds: 2)
        guard hovered["ok"] as? Bool == true, hovered["seen"] as? Bool == false else { return .done(matches: true) }
        return .fallback("the native hover didn't reach the page")
    }

    private func nativeDrag(
        _ target: AgentTarget,
        prepared: [String: Any],
        ctx: NativeActionContext
    ) async -> NativeOutcome {
        let view = webView
        guard ctx.isSameWindow(view) else { return .fallback("the tab moved to another window") }
        if let reason = PCodeBrowserNativeInput.unavailableReason(view) { return .fallback(reason) }
        guard let sx = (prepared["x"] as? NSNumber)?.doubleValue,
              let sy = (prepared["y"] as? NSNumber)?.doubleValue,
              let tx = (prepared["tx"] as? NSNumber)?.doubleValue,
              let ty = (prepared["ty"] as? NSNumber)?.doubleValue
        else { return .fallback("the drag endpoints couldn't be measured") }
        guard let start = await topViewportPoint(target, css: CGPoint(x: sx, y: sy), prepared: prepared),
              let end = await topViewportPoint(target, css: CGPoint(x: tx, y: ty), prepared: prepared)
        else { return .fallback("the frame is hidden or covered") }
        guard ctx.isSameWindow(view) else { return .fallback("the tab moved to another window") }
        if let reason = PCodeBrowserNativeInput.unavailableReason(view) { return .fallback(reason) }
        guard let startPoint = PCodeBrowserNativeInput.viewPoint(css: start.css, viewport: start.viewport, in: view),
              let endPoint = PCodeBrowserNativeInput.viewPoint(css: end.css, viewport: end.viewport, in: view)
        else { return .fallback("the drag endpoints are outside the visible view") }
        guard stillAllowed(ctx.version) else { return .failed("The tab is no longer available for agent control.") }
        recordNativeAgentInput()
        PCodeBrowserNativeInput.drag(view, from: startPoint, to: endPoint)
        let moved = await evalAgent(target, "api.nativeWaitDrag(1200)", timeoutSeconds: 3)
        guard moved["ok"] as? Bool == true, moved["seen"] as? Bool == false else { return .done(matches: true) }
        if moved["stray"] as? Bool == true {
            return .failed("The drag landed on another element (something moved over the target). Run browser_snapshot again.")
        }
        return .fallback("the native drag didn't reach the page")
    }

    private func nativePress(
        _ target: AgentTarget,
        stroke: PCodeBrowserNativeInput.Keystroke,
        ctx: NativeActionContext
    ) async -> NativeOutcome {
        let view = webView
        guard ctx.isSameWindow(view) else { return .fallback("the tab moved to another window") }
        if let reason = PCodeBrowserNativeInput.unavailableReason(view) { return .fallback(reason) }
        guard stillAllowed(ctx.version) else { return .failed("The tab is no longer available for agent control.") }
        if let window = view.window, window.firstResponder !== view {
            window.makeFirstResponder(view)
        }
        recordNativeAgentInput()
        PCodeBrowserNativeInput.press(view, stroke)
        let pressed = await evalAgent(
            target, "api.nativeWait(['keydown', 'beforeinput', 'input', 'keyup'], 800)", timeoutSeconds: 3)
        guard pressed["ok"] as? Bool == true, pressed["seen"] as? Bool == false else { return .done(matches: true) }
        if pressed["stray"] as? Bool == true {
            return .failed("The keypress landed on another element (focus moved). Run browser_snapshot again.")
        }
        return .fallback("WebKit didn't deliver the native keypress to the element")
    }

    private func nativeType(
        _ target: AgentTarget,
        prepared: [String: Any],
        text: String,
        submit: Bool,
        ctx: NativeActionContext
    ) async -> NativeOutcome {
        let view = webView
        // A real click puts focus (and the page's focused frame) where a person's would.
        let clicked = await nativeClick(target, prepared: prepared, ctx: ctx)
        guard case .done = clicked else { return clicked }
        let selected = await evalAgent(target, "api.nativeSelectAll()", timeoutSeconds: 3)
        guard stillAllowed(ctx.version) else { return .failed("The tab is no longer available for agent control.") }
        guard selected["focused"] as? Bool == true else {
            return .failed("The field didn't keep focus after the click. Run browser_snapshot again.")
        }
        guard ctx.isSameWindow(view) else {
            return .failed("The tab moved to another window before typing could finish.")
        }
        if let reason = PCodeBrowserNativeInput.unavailableReason(view) {
            return .failed("Native input became unavailable before typing (\(reason)).")
        }
        // WebKit inserts typed text only while the web view is first responder (it usually is
        // already: focusing the field made it so). `keepingUserFocus` gives focus back after
        // and, meanwhile, sends the user's own keystrokes to where they were typing.
        if let window = view.window, window.firstResponder !== view {
            window.makeFirstResponder(view)
        }
        recordNativeAgentInput()
        var abortedError: String?
        if text.isEmpty {
            PCodeBrowserNativeInput.pressDelete(view)
        } else {
            _ = await PCodeBrowserNativeInput.type(view, text: text) { [weak self] keyCount in
                guard let self else { return false }
                let status: [String: Any]
                if keyCount > 0 {
                    status = await self.evalAgent(
                        target, "api.nativeWaitSegmentKeys(count, ms)",
                        arguments: ["count": keyCount, "ms": min(2000, 300 + keyCount * 25)],
                        timeoutSeconds: 3)
                } else {
                    status = await self.evalAgent(target, "api.nativeCheckSegmentFocus()", timeoutSeconds: 2)
                }
                guard self.stillAllowed(ctx.version) else {
                    abortedError = "The tab is no longer available for agent control."
                    return false
                }
                guard ctx.isSameWindow(view) else {
                    abortedError = "The tab moved to another window while typing."
                    return false
                }
                if let reason = PCodeBrowserNativeInput.unavailableReason(view) {
                    abortedError = "Native input became unavailable while typing (\(reason))."
                    return false
                }
                if status["stray"] as? Bool == true || status["focused"] as? Bool == false {
                    abortedError = "Some keystrokes went to another element (the page moved focus). Run browser_snapshot again."
                    return false
                }
                return true
            }
        }
        if let abortedError {
            return .failed(abortedError)
        }
        let echoed = await evalAgent(
            target, "api.nativeValueWait(text, ms)",
            arguments: ["text": text, "ms": min(4000, 800 + text.count * 15)], timeoutSeconds: 8)
        var matches = echoed["matches"] as? Bool == true
        let heard = await evalAgent(target, "api.nativeWait(['keydown', 'beforeinput', 'input'], 0)", timeoutSeconds: 2)
        if heard["ok"] as? Bool == true, heard["stray"] as? Bool == true {
            return .failed("Some keystrokes went to another element (the page moved focus). Run browser_snapshot again.")
        }
        // Only a bridge that answered and heard no key at all proves the keys never reached the
        // field; then the synthetic path can type without doubling anything.
        if !matches, heard["ok"] as? Bool == true, heard["seen"] as? Bool == false {
            return .fallback("WebKit didn't deliver native key events to the field")
        }
        let multiline = prepared["multiline"] as? Bool == true
        // Return while still armed, so its trusted key events count as the agent's.
        if submit, !multiline, stillAllowed(ctx.version), ctx.isSameWindow(view),
           PCodeBrowserNativeInput.unavailableReason(view) == nil {
            recordNativeAgentInput()
            PCodeBrowserNativeInput.pressReturn(view)
        }
        let finished = await evalAgent(target, "api.nativeFinish(text)", arguments: ["text": text], timeoutSeconds: 2)
        matches = finished["matches"] as? Bool ?? matches
        // In a textarea or editor, Return is a newline; submit the way the synthetic path does.
        if submit, multiline, stillAllowed(ctx.version) {
            _ = await evalAgent(target, "api.submitField(ref)", arguments: ["ref": target.local], timeoutSeconds: 3)
        }
        return .done(matches: matches)
    }

    /// Maps a point in `target`'s viewport (defaulting to `prepared["x"]`/`prepared["y"]`) up
    /// through each cross-origin ancestor frame's bridge into top-level viewport CSS pixels.
    private func topViewportPoint(
        _ target: AgentTarget,
        css explicitPoint: CGPoint? = nil,
        prepared: [String: Any]
    ) async -> (css: CGPoint, viewport: PCodeBrowserNativeInput.Viewport)? {
        let initial: CGPoint
        if let explicitPoint {
            initial = explicitPoint
        } else {
            guard let x = (prepared["x"] as? NSNumber)?.doubleValue,
                  let y = (prepared["y"] as? NSNumber)?.doubleValue
            else { return nil }
            initial = CGPoint(x: x, y: y)
        }
        guard target.frame != nil else {
            return (initial, PCodeBrowserNativeInput.Viewport(prepared["viewport"] as? [String: Any]))
        }
        guard var path = (prepared["path"] as? [NSNumber])?.map(\.intValue), !path.isEmpty else { return nil }
        // Sections: registered frames whose parent is another origin, by their path from the top.
        var sections: [[Int]: AgentTarget] = [:]
        let targets = registeredTargets
        for (probe, answer) in zip(targets, await evalEach(targets, "api.framePath()", timeoutSeconds: 1)) {
            if answer["token"] as? String == probe.token, answer["section"] as? Bool == true,
               let p = (answer["path"] as? [NSNumber])?.map(\.intValue) {
                sections[p] = probe
            }
        }
        var point = initial
        while !path.isEmpty {
            // The nearest ancestor section owns the frame element for `path`.
            var ownerLength = path.count - 1
            while ownerLength > 0, sections[Array(path.prefix(ownerLength))] == nil { ownerLength -= 1 }
            let owner = ownerLength == 0 ? AgentTarget(frame: nil, token: nil, local: "")
                : sections[Array(path.prefix(ownerLength))]!
            let mapped = await evalAgent(
                owner, "api.childFramePoint(path, x, y)",
                arguments: ["path": Array(path.dropFirst(ownerLength)), "x": point.x, "y": point.y],
                timeoutSeconds: 3)
            guard mapped["ok"] as? Bool == true,
                  let mx = (mapped["x"] as? NSNumber)?.doubleValue,
                  let my = (mapped["y"] as? NSNumber)?.doubleValue
            else { return nil }
            point = CGPoint(x: mx, y: my)
            path = Array(path.prefix(ownerLength))
        }
        let top = await evalAgent(AgentTarget(frame: nil, token: nil, local: ""), "api.nativeViewport()", timeoutSeconds: 3)
        return (point, PCodeBrowserNativeInput.Viewport(top["viewport"] as? [String: Any]))
    }

    // MARK: Snapshot

    /// The main frame's snapshot with every visible cross-origin frame's merged in under its
    /// frame id. A frame-qualified `ref` snapshots just that frame's subtree.
    func snapshotAcrossFrames(_ params: [String: Any]) async -> [String: Any] {
        if let raw = params["ref"] as? String, let target = resolveAgentTarget(raw), let frame = target.frame {
            guard isFrameAllowed(frame) else { return Self.blockedFrameResult(frame) }
            var local = params
            local["ref"] = target.local
            local.removeValue(forKey: "workflow")
            let shot = await evalAgent(target, "api.frameSnapshot(params)", arguments: ["params": local])
            guard shot["ok"] as? Bool == true else { return shot }
            let rows = PCodeBrowserAgentReach.qualifyRows(shot["elements"] as? String ?? "", frameID: frame.order)
            let pieces = [(["[frame f\(frame.order) \(frame.origin)]"] + rows).joined(separator: "\n"),
                          shot["text"] as? String ?? ""]
            guard let scrubbed = await redactedByMainFrame(pieces) else {
                return ["ok": false, "error": "Could not read the frame. Run browser_snapshot again."]
            }
            return ["ok": true, "elements": scrubbed[0], "text": scrubbed[1]]
        }
        if let raw = params["ref"] as? String, resolveAgentTarget(raw) == nil {
            return ["ok": false, "error": PCodeBrowserAgentReach.staleFrameRef]
        }
        var result = await evalAgent(AgentTarget(frame: nil, token: nil, local: ""), "api.snapshot(params)",
                                     arguments: ["params": params])
        let listed = (result.removeValue(forKey: "frames") as? [[NSNumber]]) ?? []
        // Frames ride along with the first page only; later pages (`offset`) are the main frame's.
        let offset = (params["offset"] as? NSNumber)?.intValue ?? 0
        guard result["ok"] as? Bool == true, params["ref"] == nil, offset == 0, !listed.isEmpty,
              !registeredFrames.isEmpty
        else { return result }
        var frameParams = params
        frameParams.removeValue(forKey: "workflow")
        let targets = registeredTargets
        let allowedTargets = targets.filter { $0.frame.map(isFrameAllowed) ?? false }
        let blockedTargets = targets.filter { !($0.frame.map(isFrameAllowed) ?? false) }
        async let allowedShots = evalEach(allowedTargets, "api.frameSnapshot(params)", params: frameParams, timeoutSeconds: 2)
        async let blockedPaths = evalFramePaths(blockedTargets, timeoutSeconds: 2)
        let (shots, paths) = await (allowedShots, blockedPaths)
        // Include a frame only where a section that is itself included shows it.
        var visible = Set(listed.map { $0.map(\.intValue) })
        struct FrameCandidate {
            let frame: RegisteredFrame
            let path: [Int]
            let shot: [String: Any]?
            let blocked: Bool
        }
        var candidates: [FrameCandidate] = zip(allowedTargets, shots).compactMap { target, shot in
            guard let frame = target.frame, shot["ok"] as? Bool == true, shot["token"] as? String == target.token,
                  shot["section"] as? Bool == true,
                  let path = (shot["path"] as? [NSNumber])?.map(\.intValue), !path.isEmpty
            else { return nil }
            return FrameCandidate(frame: frame, path: path, shot: shot, blocked: false)
        }
        candidates.append(contentsOf: zip(blockedTargets, paths).compactMap { target, info in
            guard let frame = target.frame, info["ok"] as? Bool == true, info["token"] as? String == target.token,
                  info["section"] as? Bool == true,
                  let path = (info["path"] as? [NSNumber])?.map(\.intValue), !path.isEmpty
            else { return nil }
            return FrameCandidate(frame: frame, path: path, shot: nil, blocked: true)
        })
        candidates.sort { $0.path.count != $1.path.count ? $0.path.count < $1.path.count : $0.frame.order < $1.frame.order }
        var elements: [String] = []
        var text: [String] = []
        var merged = 0
        for candidate in candidates where merged < PCodeBrowserAgentReach.maxSnapshotFrames {
            guard visible.contains(candidate.path) else { continue }
            if candidate.blocked {
                merged += 1
                elements.append("[frame f\(candidate.frame.order) \(candidate.frame.origin): blocked for agent]")
                continue
            }
            guard let shot = candidate.shot else { continue }
            for nested in (shot["frames"] as? [[NSNumber]]) ?? [] {
                visible.insert(candidate.path + nested.map(\.intValue))
            }
            let header = "[frame f\(candidate.frame.order) \(candidate.frame.origin)]"
            var rows = PCodeBrowserAgentReach.qualifyRows(shot["elements"] as? String ?? "",
                                                          frameID: candidate.frame.order)
            if rows.count > PCodeBrowserAgentReach.maxFrameRows {
                rows = Array(rows.prefix(PCodeBrowserAgentReach.maxFrameRows))
                rows.append("[truncated: snapshot this frame with ref=@f\(candidate.frame.order):eN or a query]")
            }
            var frameText = shot["text"] as? String ?? ""
            if frameText.count > PCodeBrowserAgentReach.maxFrameText {
                frameText = String(frameText.prefix(PCodeBrowserAgentReach.maxFrameText)) + "\n[truncated]"
            }
            if rows.isEmpty && frameText.isEmpty { continue }
            merged += 1
            if !rows.isEmpty { elements.append(([header] + rows).joined(separator: "\n")) }
            if !frameText.isEmpty { text.append(header + "\n" + frameText) }
        }
        // A secret filled in the main frame and echoed inside a frame is scrubbed too.
        guard !elements.isEmpty || !text.isEmpty, let scrubbed = await redactedByMainFrame(elements + text) else {
            return result
        }
        let main = [result["elements"] as? String ?? "", result["text"] as? String ?? ""]
        result["elements"] = ([main[0]] + scrubbed.prefix(elements.count)).filter { !$0.isEmpty }.joined(separator: "\n")
        result["text"] = ([main[1]] + scrubbed.dropFirst(elements.count)).filter { !$0.isEmpty }.joined(separator: "\n\n")
        return result
    }

    /// `pieces` with the main frame's filled and private values redacted, the values never
    /// leaving its bridge. Nil when it doesn't answer, and then frame content is left out.
    private func redactedByMainFrame(_ pieces: [String]) async -> [String]? {
        let answer = await evalAgent(
            AgentTarget(frame: nil, token: nil, local: ""),
            "({ok: true, pieces: pieces.map(p => api.kit.redact(p))})",
            arguments: ["pieces": pieces], timeoutSeconds: 3)
        guard let scrubbed = answer["pieces"] as? [String], scrubbed.count == pieces.count else { return nil }
        return scrubbed
    }
}
