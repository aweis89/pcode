import AppKit
import Combine
import SwiftUI
import WebKit

// Point at an element in a browser tab and ask the agent about it.
//
// Safety model:
// - The page never sees the pointing. A native overlay sits on top of the web view and takes
//   every mouse and key event while pointing, so no click, hover or keypress reaches page
//   scripts. Only the scroll wheel is passed through, so you can scroll to the element you want.
// - Element lookup is read-only and runs in the isolated agent content world: no DOM changes, no
//   dispatched events, no `.value` reads. The highlight is drawn natively.
// - Form field contents, contenteditable text and password/one-time-code/payment fields are
//   never read. Attributes are allowlisted and URLs lose their query and fragment.
// - Pointing is offered only for http(s) pages in profiles that allow the agent, and not on
//   login/auth pages, while the agent drives the tab, or during a human handoff.
// - Navigation, a page load, the tab closing, Esc, a right click or focus moving elsewhere all
//   cancel pointing.

// MARK: - Policy

enum PCodeBrowserPointPolicy {
    enum Availability: Equatable {
        case available
        case unavailable(String)

        var isAvailable: Bool { self == .available }
    }

    /// Same fail-closed route check the human handoff uses for auth and approval pages.
    private static let sensitivePathPattern =
        #"(?i)(login|log[-_]?in|sign[-_]?in|auth|consent|approv|confirm|verify|challenge|password|mfa|2fa|otp|sso)"#

    static func isSensitivePath(_ url: URL) -> Bool {
        url.path.range(of: sensitivePathPattern, options: .regularExpression) != nil
    }

    static func availability(
        url: URL?,
        profileAllowsAgent: Bool,
        hasLoginForm: Bool,
        isClosed: Bool,
        agentBusy: Bool,
        handoffActive: Bool,
        magnified: Bool,
        isPDF: Bool = false
    ) -> Availability {
        if isClosed { return .unavailable("This tab is closed") }
        guard profileAllowsAgent else { return .unavailable("This browser profile doesn't allow the agent") }
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else {
            return .unavailable("Open a web page to point at its elements")
        }
        if url.user != nil || url.password != nil || hasLoginForm || isSensitivePath(url) {
            return .unavailable("Not available on sign-in or verification pages")
        }
        if isPDF { return .unavailable("Not available in PDF viewer") }
        if handoffActive { return .unavailable("Not available while you have control of this tab") }
        if agentBusy { return .unavailable("The agent is using this tab") }
        if magnified { return .unavailable("Reset pinch zoom to point at elements") }
        return .available
    }
}

// MARK: - Element description

/// What the read-only page script reports about the element under the pointer.
struct PCodeBrowserPointElement: Equatable {
    var tag: String
    var attributes: [(name: String, value: String)]
    var text: String
    var path: [String]
    /// The element is or contains a password, hidden, one-time-code or payment field.
    var sensitive: Bool
    /// A form field or contenteditable: its contents are never included.
    var editable: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.tag == rhs.tag && lhs.text == rhs.text && lhs.path == rhs.path
            && lhs.sensitive == rhs.sensitive && lhs.editable == rhs.editable
            && lhs.attributes.map { $0.name } == rhs.attributes.map { $0.name }
            && lhs.attributes.map { $0.value } == rhs.attributes.map { $0.value }
    }

    init(
        tag: String,
        attributes: [(name: String, value: String)] = [],
        text: String = "",
        path: [String] = [],
        sensitive: Bool = false,
        editable: Bool = false
    ) {
        self.tag = tag
        self.attributes = attributes
        self.text = text
        self.path = path
        self.sensitive = sensitive
        self.editable = editable
    }

    /// Parses the page script's result; nil for anything malformed.
    init?(script result: [String: Any]) {
        guard (result["ok"] as? Bool) == true, let tag = result["tag"] as? String, !tag.isEmpty else { return nil }
        let pairs = (result["attrs"] as? [Any] ?? []).compactMap { item -> (name: String, value: String)? in
            guard let pair = item as? [Any], pair.count == 2,
                  let name = pair[0] as? String, let value = pair[1] as? String else { return nil }
            return (name, value)
        }
        self.init(
            tag: tag,
            attributes: pairs,
            text: result["text"] as? String ?? "",
            path: (result["path"] as? [Any] ?? []).compactMap { $0 as? String },
            sensitive: (result["sensitive"] as? Bool) ?? true,
            editable: (result["editable"] as? Bool) ?? true
        )
    }
}

/// A successful pick: the sanitized snippet plus what "Fix in Project" needs.
struct PCodeBrowserPointPick: Equatable {
    var snippet: String
    /// The element's frame in web-view points at pick time, for a region screenshot.
    var rect: CGRect?
    var pageURL: URL?
    /// Sanitized source hints; empty except on local dev servers.
    var sourceHints: [String] = []
}

enum PCodeBrowserPointSnippet {
    /// Attributes worth showing. Never `value`, inline handlers, `style` or arbitrary `data-*`.
    static let allowedAttributes: [String] = [
        "id", "class", "role", "name", "type", "aria-label", "title", "alt", "href", "src",
        "placeholder", "for", "data-testid",
    ]
    static let maxAttributeLength = 120
    static let maxTextLength = 400
    static let maxPathDepth = 6

    /// The selection handed to the agent, or nil when the element must not be shared.
    static func make(element: PCodeBrowserPointElement, pageURL: URL?, title: String) -> String? {
        guard !element.sensitive else { return nil }
        let tag = sanitizedName(element.tag)
        guard !tag.isEmpty else { return nil }

        var lines: [String] = []
        let page = pageURL.flatMap(sanitizedURL) ?? ""
        let heading = collapse(title, limit: 120)
        switch (heading.isEmpty, page.isEmpty) {
        case (false, false): lines.append("Element on \"\(heading)\" (\(page))")
        case (false, true): lines.append("Element on \"\(heading)\"")
        case (true, false): lines.append("Element on \(page)")
        case (true, true): lines.append("Element on the current page")
        }
        let path = element.path.suffix(maxPathDepth).map { collapse($0, limit: 80) }.filter { !$0.isEmpty }
        if !path.isEmpty { lines.append("Path: " + path.joined(separator: " > ")) }

        let attributes = sanitizedAttributes(element.attributes)
            .map { " \($0.name)=\"\(escape($0.value))\"" }
            .joined()
        let text = element.editable ? "" : collapse(element.text, limit: maxTextLength)
        let voidTags: Set<String> = ["input", "img", "br", "hr", "meta", "link", "source", "area", "embed", "wbr"]
        var html = "<\(tag)\(attributes)>"
        if !voidTags.contains(tag) { html += escapeText(text) + "</\(tag)>" }
        lines.append("```html\n\(html)\n```")
        if element.editable { lines.append("Field contents omitted.") }
        return lines.joined(separator: "\n")
    }

    /// A short label for the highlight, like `button#save.primary`.
    static func label(tag: String, id: String?, className: String?) -> String {
        var label = sanitizedName(tag)
        if let id, !id.isEmpty { label += "#" + collapse(id, limit: 30) }
        if let first = className?.split(whereSeparator: \.isWhitespace).first {
            label += "." + collapse(String(first), limit: 30)
        }
        return label
    }

    static func sanitizedAttributes(_ attributes: [(name: String, value: String)]) -> [(name: String, value: String)] {
        var seen = Set<String>()
        var kept: [(name: String, value: String)] = []
        for (rawName, rawValue) in attributes {
            let name = rawName.lowercased()
            guard allowedAttributes.contains(name), seen.insert(name).inserted else { continue }
            let value: String
            if name == "href" || name == "src" {
                guard let url = sanitizedReference(rawValue) else { continue }
                value = url
            } else {
                value = collapse(rawValue, limit: maxAttributeLength)
            }
            kept.append((name, value))
        }
        return kept.sorted { allowedAttributes.firstIndex(of: $0.name)! < allowedAttributes.firstIndex(of: $1.name)! }
    }

    /// An http(s) URL without credentials, query or fragment; nil for anything else.
    static func sanitizedURL(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.user = nil
        components.password = nil
        components.percentEncodedQuery = nil
        components.fragment = nil
        return components.string.map { collapse($0, limit: 200) }
    }

    /// `href`/`src` values: relative paths and http(s) URLs keep only their path. Other schemes
    /// (`javascript:`, `data:`, `mailto:`, `blob:`) are dropped.
    static func sanitizedReference(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let colon = trimmed.firstIndex(of: ":"),
           !trimmed[..<colon].contains(where: { "/?#".contains($0) }) {
            return URL(string: trimmed).flatMap(sanitizedURL)
        }
        let path = trimmed.prefix { $0 != "?" && $0 != "#" }
        return path.isEmpty ? nil : collapse(String(path), limit: maxAttributeLength)
    }

    static func collapse(_ text: String, limit: Int) -> String {
        let words = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        let joined = words.joined(separator: " ")
        guard joined.count > limit else { return joined }
        return String(joined.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…"
    }

    private static func sanitizedName(_ name: String) -> String {
        String(name.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(40))
    }

    private static func escape(_ value: String) -> String {
        escapeText(value).replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func escapeText(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}

// MARK: - Page script

enum PCodeBrowserPointScript {
    /// Read-only: finds the element at CSS point (`x`, `y`) and, when `details` is true, describes
    /// it. Never reads form values or contenteditable text, never mutates the DOM, never
    /// dispatches events. Evaluated in the agent content world, so page scripts can't see it.
    static let source = #"""
    (() => {
      const allowed = new Set(["id","class","role","name","type","aria-label","title","alt","href","src","placeholder","for","data-testid"]);
      const fieldSel = "input,textarea,select,[contenteditable]:not([contenteditable='false'])";
      const secretAuto = /(password|one-time-code|cc-|csc|card)/i;
      const isSecretField = (n) => {
        if (!(n instanceof Element)) return false;
        const tag = n.tagName.toLowerCase();
        const type = (n.getAttribute("type") || "").toLowerCase();
        if (tag === "input" && (type === "password" || type === "hidden")) return true;
        return n.matches(fieldSel) && secretAuto.test(n.getAttribute("autocomplete") || "");
      };
      let el = document.elementFromPoint(x, y);
      for (let i = 0; el && el.shadowRoot && i < 16; i++) {
        const inner = el.shadowRoot.elementFromPoint(x, y);
        if (!inner || inner === el) break;
        el = inner;
      }
      if (!el || el === document.documentElement || el === document.body) return { ok: false };
      const r = el.getBoundingClientRect();
      const tag = el.tagName.toLowerCase();
      const base = { ok: true, tag, x: r.left, y: r.top, width: r.width, height: r.height,
                     id: el.id || "", className: typeof el.className === "string" ? el.className : "" };
      if (!details) return base;

      const field = el.closest(fieldSel);
      const editable = !!field || el.isContentEditable;
      let sensitive = isSecretField(el) || isSecretField(field);
      if (!sensitive) {
        for (const n of el.querySelectorAll(fieldSel)) { if (isSecretField(n)) { sensitive = true; break; } }
      }
      if (sensitive) return { ok: true, tag, sensitive: true, editable: true };

      const attrs = [];
      for (const a of el.attributes) {
        const name = a.name.toLowerCase();
        if (allowed.has(name)) attrs.push([name, String(a.value).slice(0, 2000)]);
      }

      let text = "";
      if (!editable) {
        const skip = new Set(["SCRIPT","STYLE","NOSCRIPT","TEMPLATE","INPUT","TEXTAREA","SELECT","OPTION","IFRAME","OBJECT","EMBED"]);
        const walker = document.createTreeWalker(el, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
          acceptNode(n) {
            if (n.nodeType === Node.ELEMENT_NODE) {
              return (skip.has(n.tagName) || n.isContentEditable || n.getAttribute("aria-hidden") === "true")
                ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_SKIP;
            }
            return NodeFilter.FILTER_ACCEPT;
          }
        });
        while (text.length < 1200 && walker.nextNode()) text += " " + walker.currentNode.nodeValue;
      }

      const path = [];
      for (let n = el, i = 0; n && n.nodeType === Node.ELEMENT_NODE && i < 6; n = n.parentElement, i++) {
        let part = n.tagName.toLowerCase();
        if (n.id) part += "#" + n.id;
        else if (typeof n.className === "string" && n.className.trim()) part += "." + n.className.trim().split(/\s+/).slice(0, 2).join(".");
        path.unshift(part.slice(0, 80));
        if (n === document.body) break;
      }
      const extra = { attrs, text: text.slice(0, 1200), path, sensitive: false, editable };
      // Source hints for local dev servers only (the caller passes `hints` for those).
      if (hints) {
        const names = ["data-source-file","data-source-line","data-source","data-inspector-relative-path",
                       "data-inspector-line","data-astro-source-file","data-astro-source-loc","data-v-inspector",
                       "data-component","data-component-name"];
        const found = [];
        for (let n = el, i = 0; n && n.nodeType === Node.ELEMENT_NODE && i < 8 && found.length < 12; n = n.parentElement, i++) {
          for (const h of names) { const v = n.getAttribute(h); if (v) found.push([h, String(v).slice(0, 300)]); }
        }
        const fw = [];
        if (document.getElementById("__next")) fw.push("next");
        if (document.getElementById("__nuxt")) fw.push("nuxt");
        if (document.querySelector("[data-v-app]")) fw.push("vue");
        if (document.querySelector("[ng-version]")) fw.push("angular");
        if (document.querySelector("astro-island")) fw.push("astro");
        if (document.querySelector("[data-svelte-h]")) fw.push("svelte");
        if (document.querySelector("[data-reactroot]")) fw.push("react");
        const modules = [];
        for (const s of document.querySelectorAll("script[src]")) {
          if (modules.length >= 6) break;
          try {
            const u = new URL(s.getAttribute("src"), location.href);
            if (u.origin !== location.origin) continue;
            if (u.pathname.includes("/@vite/client")) fw.push("vite");
            else if (/\/src\//.test(u.pathname)) modules.push(u.pathname.slice(0, 200));
          } catch (e) {}
        }
        Object.assign(extra, { hints: found, frameworks: fw, modules });
      }
      return Object.assign(base, extra);
    })()
    """#
}

// MARK: - Pointing session

/// One pointing pass over one tab. Owns the native overlay and tears it down on every exit.
@MainActor
final class PCodeBrowserPointSession: ObservableObject {
    @Published private(set) var isPointing = false
    @Published private(set) var notice: String? {
        didSet { overlay?.needsDisplay = true }
    }

    private weak var tab: PCodeBrowserTab?
    private weak var overlay: PCodeBrowserPointOverlayView?
    private weak var previousResponder: NSResponder?
    private var startURL: URL?
    private var generation = 0
    private var hoverInFlight = false
    private var pendingHover: CGPoint?
    private var picking = false
    private var cancellables: Set<AnyCancellable> = []
    private var urlObservation: NSKeyValueObservation?
    private var onPick: ((PCodeBrowserPointPick) -> Void)?
    private var isStillAllowed: () -> Bool = { false }

    /// Starts pointing; `onPick` receives the sanitized pick once, and only on success.
    func start(
        tab: PCodeBrowserTab, isStillAllowed: @escaping () -> Bool,
        onPick: @escaping (PCodeBrowserPointPick) -> Void
    ) {
        cancel()
        let webView = tab.webView
        guard tab.pdfDocument == nil,
              isStillAllowed(), let window = webView.window, let url = webView.url else { return }
        generation += 1
        self.tab = tab
        self.startURL = url
        self.onPick = onPick
        self.isStillAllowed = isStillAllowed
        notice = nil

        let overlay = PCodeBrowserPointOverlayView(frame: webView.bounds)
        overlay.autoresizingMask = [.width, .height]
        overlay.session = self
        webView.addSubview(overlay, positioned: .above, relativeTo: nil)
        self.overlay = overlay
        previousResponder = window.firstResponder
        isPointing = true
        window.makeFirstResponder(overlay)
        window.invalidateCursorRects(for: overlay)

        // Anything that changes the page or who controls it ends pointing.
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] view, _ in
            MainActor.assumeIsolated {
                guard let self, view.url != self.startURL else { return }
                self.cancel()
            }
        }
        let end: (Bool) -> Void = { [weak self] stop in if stop { self?.cancel() } }
        tab.$isLoading.dropFirst().sink(receiveValue: end).store(in: &cancellables)
        tab.$isAgentDriving.dropFirst().sink(receiveValue: end).store(in: &cancellables)
        tab.$isWaitingForHuman.dropFirst().sink(receiveValue: end).store(in: &cancellables)
        tab.$isPausedByUser.dropFirst().sink(receiveValue: end).store(in: &cancellables)
        tab.$pageHasLoginForm.dropFirst().sink(receiveValue: end).store(in: &cancellables)
        tab.$currentURLString.dropFirst().removeDuplicates().sink { [weak self] _ in self?.cancel() }.store(in: &cancellables)
        tab.$pdfDocument.dropFirst().sink { [weak self] doc in if doc != nil { self?.cancel() } }.store(in: &cancellables)
    }

    func cancel() {
        guard isPointing || overlay != nil else { return }
        generation += 1
        isPointing = false
        picking = false
        hoverInFlight = false
        pendingHover = nil
        cancellables.removeAll()
        urlObservation?.invalidate()
        urlObservation = nil
        onPick = nil
        isStillAllowed = { false }
        if let overlay {
            overlay.session = nil
            let window = overlay.window
            let hadFocus = window?.firstResponder === overlay
            overlay.removeFromSuperview()
            if hadFocus, let window {
                // Back to whatever had focus, if it's still in this window; else the web view.
                if let view = previousResponder as? NSView, view.window === window {
                    window.makeFirstResponder(view)
                } else {
                    window.makeFirstResponder(tab?._webViewIfLoaded)
                }
            }
        }
        overlay = nil
        previousResponder = nil
        tab = nil
        startURL = nil
    }

    func toggle(
        tab: PCodeBrowserTab, isStillAllowed: @escaping () -> Bool,
        onPick: @escaping (PCodeBrowserPointPick) -> Void
    ) {
        if isPointing { cancel() } else { start(tab: tab, isStillAllowed: isStillAllowed, onPick: onPick) }
    }

    // MARK: Overlay callbacks

    fileprivate func hover(at point: CGPoint) {
        pendingHover = point
        runHoverIfIdle()
    }

    fileprivate func pick(at point: CGPoint) {
        guard isPointing, !picking, let css = cssPoint(point) else { return }
        picking = true
        let token = generation
        let localDev = PCodeBrowserFixBrief.isLocalDevPage(startURL)
        Task { @MainActor [weak self] in
            guard let self, let tab = self.tab else { return }
            let result = await tab.evalBridge(
                PCodeBrowserPointScript.source,
                arguments: ["x": css.x, "y": css.y, "details": true, "hints": localDev])
            guard self.isCurrent(token), let tab = self.tab else { return }
            self.picking = false
            guard let element = PCodeBrowserPointElement(script: result) else {
                self.notice = "Nothing to select there"
                return
            }
            guard let snippet = PCodeBrowserPointSnippet.make(
                element: element, pageURL: self.startURL, title: tab.pageTitle) else {
                self.notice = "That element may hold private input. Choose another."
                self.overlay?.flashRejected()
                return
            }
            var rect: CGRect?
            if let view = tab._webViewIfLoaded {
                rect = PCodeBrowserAgentOverlay.viewRect(
                    cssX: Self.number(result["x"]), cssY: Self.number(result["y"]),
                    width: Self.number(result["width"]), height: Self.number(result["height"]),
                    zoom: Double(view.pageZoom), viewSize: view.bounds.size)
            }
            let pick = PCodeBrowserPointPick(
                snippet: snippet, rect: rect, pageURL: self.startURL,
                sourceHints: PCodeBrowserFixSourceHints.lines(from: result, pageURL: self.startURL))
            let onPick = self.onPick
            self.cancel()
            onPick?(pick)
        }
    }

    // MARK: Helpers

    private func runHoverIfIdle() {
        guard isPointing, !hoverInFlight, let point = pendingHover else { return }
        pendingHover = nil
        guard let css = cssPoint(point) else { return }
        hoverInFlight = true
        let token = generation
        Task { @MainActor [weak self] in
            guard let self, let tab = self.tab else { return }
            let result = await tab.evalBridge(
                PCodeBrowserPointScript.source,
                arguments: ["x": css.x, "y": css.y, "details": false, "hints": false])
            guard self.isCurrent(token), let view = tab._webViewIfLoaded else { return }
            self.hoverInFlight = false
            var highlight: PCodeBrowserPointOverlayView.Highlight?
            if (result["ok"] as? Bool) == true,
               let rect = PCodeBrowserAgentOverlay.viewRect(
                   cssX: Self.number(result["x"]), cssY: Self.number(result["y"]),
                   width: Self.number(result["width"]), height: Self.number(result["height"]),
                   zoom: Double(view.pageZoom), viewSize: view.bounds.size) {
                highlight = .init(
                    rect: rect,
                    label: PCodeBrowserPointSnippet.label(
                        tag: result["tag"] as? String ?? "",
                        id: result["id"] as? String,
                        className: result["className"] as? String))
            }
            self.overlay?.highlight = highlight
            self.runHoverIfIdle()
        }
    }

    /// The session is still the same pass, on the same page, and still allowed.
    private func isCurrent(_ token: Int) -> Bool {
        guard token == generation, isPointing, let tab, !tab.isClosed,
              let view = tab._webViewIfLoaded, view.url == startURL else { return false }
        guard tab.pdfDocument == nil, isStillAllowed() else {
            cancel()
            return false
        }
        return true
    }

    private func cssPoint(_ point: CGPoint) -> CGPoint? {
        guard let view = tab?._webViewIfLoaded, view.magnification == 1, view.pageZoom > 0 else { return nil }
        let zoom = view.pageZoom
        return CGPoint(x: point.x / zoom, y: point.y / zoom)
    }

    private static func number(_ value: Any?) -> Double {
        (value as? NSNumber)?.doubleValue ?? .nan
    }
}

private extension PCodeBrowserTab {
    /// The web view of an open tab that has a page. A blank tab returns nil rather than having
    /// `webView` build one just to be inspected.
    var _webViewIfLoaded: WKWebView? {
        guard !isClosed, !currentURLString.isEmpty, deferredURL == nil else { return nil }
        return webView
    }
}

// MARK: - Overlay

/// Covers the web view while pointing. Swallows mouse and key input so the page never sees it,
/// and draws the hover highlight natively.
final class PCodeBrowserPointOverlayView: NSView {
    struct Highlight: Equatable {
        var rect: CGRect
        var label: String
    }

    weak var session: PCodeBrowserPointSession?
    var highlight: Highlight? { didSet { if highlight != oldValue { needsDisplay = true } } }
    private var rejectedUntil: Date?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self))
    }

    private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }

    override func mouseMoved(with event: NSEvent) { session?.hover(at: point(event)) }
    override func mouseDragged(with event: NSEvent) { session?.hover(at: point(event)) }
    override func mouseExited(with event: NSEvent) { highlight = nil }
    override func mouseDown(with event: NSEvent) { session?.pick(at: point(event)) }
    override func mouseUp(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) { session?.cancel() }
    override func otherMouseDown(with event: NSEvent) {}

    /// Scrolling reaches the page so the element can be brought into view; the highlight follows.
    override func scrollWheel(with event: NSEvent) {
        superview?.scrollWheel(with: event)
        let location = point(event)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 50_000_000)
            self?.session?.hover(at: location)
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { session?.cancel() }
        // Every other key is swallowed so it can't reach the page.
    }
    override func cancelOperation(_ sender: Any?) { session?.cancel() }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53 {
            session?.cancel()
            return true
        }
        return false
    }

    /// Losing focus (a click in another view, another window) ends pointing.
    override func resignFirstResponder() -> Bool {
        let session = session
        Task { @MainActor in session?.cancel() }
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil, let session { Task { @MainActor in session.cancel() } }
    }

    func flashRejected() {
        rejectedUntil = Date().addingTimeInterval(0.6)
        needsDisplay = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 650_000_000)
            self?.needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let rejected = rejectedUntil.map { $0 > Date() } ?? false
        if let highlight {
            let color: NSColor = rejected ? .systemRed : .controlAccentColor
            let rect = highlight.rect.insetBy(dx: -1, dy: -1)
            let path = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3)
            color.withAlphaComponent(0.12).setFill()
            path.fill()
            color.setStroke()
            path.lineWidth = 2
            path.stroke()
            drawTag(highlight.label, near: rect, color: color)
        }
        drawHint()
    }

    private func drawTag(_ text: String, near rect: CGRect, color: NSColor) {
        guard !text.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let box = CGSize(width: min(size.width + 10, bounds.width - 8), height: size.height + 4)
        var origin = CGPoint(x: rect.minX, y: rect.minY - box.height - 3)
        if origin.y < 34 { origin.y = min(rect.maxY + 3, bounds.height - box.height - 4) }
        origin.x = max(4, min(origin.x, bounds.width - box.width - 4))
        let frame = CGRect(origin: origin, size: box)
        color.setFill()
        NSBezierPath(roundedRect: frame, xRadius: 3, yRadius: 3).fill()
        (text as NSString).draw(
            with: frame.insetBy(dx: 5, dy: 2), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: attrs)
    }

    private func drawHint() {
        let text = session?.notice ?? "Click an element to ask about it · Esc to cancel"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let box = CGSize(width: min(size.width + 20, bounds.width - 16), height: size.height + 8)
        let frame = CGRect(x: (bounds.width - box.width) / 2, y: 8, width: box.width, height: box.height)
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: frame, xRadius: box.height / 2, yRadius: box.height / 2).fill()
        (text as NSString).draw(
            with: frame.insetBy(dx: 10, dy: 4), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: attrs)
    }
}

// MARK: - Toolbar button

/// Toolbar button: point at an element on the page and ask the agent about it.
struct BrowserPointButton: View {
    let workspace: PCodeWorkspace
    @ObservedObject var tab: PCodeBrowserTab
    /// When true, renders as the leading segment of the unified browser-agent split control.
    var grouped: Bool = false
    @StateObject private var session = PCodeBrowserPointSession()
    /// The element just picked, while choosing between asking and "Fix in Project".
    @State private var pick: PCodeBrowserPointPick?
    @State private var reviewingFix = false

    init(workspace: PCodeWorkspace, tab: PCodeBrowserTab, grouped: Bool = false) {
        self.workspace = workspace
        _tab = ObservedObject(wrappedValue: tab)
        self.grouped = grouped
    }

    var body: some View {
        let availability = currentAvailability()
        let enabled = session.isPointing || availability.isAvailable
        Button {
            pick = nil
            session.toggle(tab: tab, isStillAllowed: { currentAvailability().isAvailable }) { picked in
                // With nowhere to hand a fix, asking is the only choice.
                if workspace.panes.isEmpty && workspace.browserProjectPaths.isEmpty {
                    workspace.askBrowserAgent(tabIDs: [tab.id], selection: picked.snippet)
                } else {
                    reviewingFix = false
                    pick = picked
                }
            }
        } label: {
            Image(systemName: "scope")
                // The reticle draws about 1.2× its point size, so it sits a step below its neighbours.
                .font(.system(size: grouped ? 11 : 10.5, weight: .medium))
                .frame(width: grouped ? 26 : 24, height: grouped ? PCodeChromeStyle.titleBarControlHeight : 22)
                .contentShape(Rectangle())
        }
        .modifier(PointButtonStyle(grouped: grouped, active: session.isPointing))
        .disabled(!enabled)
        .help(helpText(availability))
        .accessibilityLabel(session.isPointing ? "Cancel pointing" : "Point at an element and ask")
        .popover(isPresented: Binding(get: { pick != nil }, set: { if !$0 { pick = nil } }), arrowEdge: .bottom) {
            if let pick {
                if reviewingFix {
                    PCodeBrowserFixReview(
                        workspace: workspace, tab: tab, pick: pick,
                        isStillAllowed: { currentAvailability().isAvailable }
                    ) { self.pick = nil }
                } else {
                    choice(pick)
                }
            }
        }
        .onChange(of: availability) { _, next in
            if !next.isAvailable {
                session.cancel()
                pick = nil
            }
        }
        .onChange(of: tab.id) { _, _ in
            session.cancel()
            pick = nil
        }
        .onDisappear { session.cancel() }
    }

    /// After a pick: ask the browser assistant (the default) or hand a fix to a session.
    private func choice(_ picked: PCodeBrowserPointPick) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Element selected").font(.headline)
            Button {
                pick = nil
                workspace.askBrowserAgent(tabIDs: [tab.id], selection: picked.snippet)
            } label: {
                Label("Ask Browser Assistant", systemImage: "sparkles")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .keyboardShortcut(.defaultAction)
            Button {
                reviewingFix = true
            } label: {
                Label("Fix in Project\u{2026}", systemImage: "hammer")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .help("Describe what's wrong and hand it to a coding session as an unsent draft")
            .disabled(workspace.panes.isEmpty && workspace.browserProjectPaths.isEmpty)
        }
        .padding(12)
        .frame(width: 240)
    }

    private func helpText(_ availability: PCodeBrowserPointPolicy.Availability) -> String {
        if session.isPointing { return "Cancel pointing (Esc)" }
        if case .unavailable(let reason) = availability { return reason }
        return "Point at an element and ask the agent about it"
    }

    private func currentAvailability() -> PCodeBrowserPointPolicy.Availability {
        guard !tab.settings.loginPaused, !tab.settings.isBitwardenIsolated,
              !tab.settings.requiresPageApproval(tab.historyProfileID) else {
            return .unavailable("Use page review to share this protected page without a screenshot")
        }
        // A registered store is the authority on the profile; an unregistered tab fails closed.
        let store = workspace.browserRegistry.entries.first { $0.id == tab.id }?.store
        let allows = store.map { $0.tab(withID: tab.id) === tab && $0.profile(for: tab).allowAgent } ?? false
        let view = tab.isClosed ? nil : tab._webViewIfLoaded
        return PCodeBrowserPointPolicy.availability(
            url: view?.url ?? URL(string: tab.currentURLString),
            profileAllowsAgent: allows,
            hasLoginForm: tab.pageHasLoginForm,
            isClosed: tab.isClosed,
            agentBusy: tab.isAgentDriving || tab.agentActionLockHeld,
            handoffActive: tab.isLocallyPausedOrWaiting,
            magnified: (view?.magnification ?? 1) != 1,
            isPDF: tab.pdfDocument != nil
        )
    }

    private struct PointButtonStyle: ViewModifier {
        let grouped: Bool
        let active: Bool

        func body(content: Content) -> some View {
            if grouped {
                content.buttonStyle(GroupedSegmentStyle(active: active))
            } else {
                content.buttonStyle(PCodeTitleBarButtonStyle(active: active, cornerRadius: 5))
            }
        }
    }

    private struct GroupedSegmentStyle: ButtonStyle {
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        let active: Bool

        func makeBody(configuration: Configuration) -> some View {
            let highlight = enabled && (hovering || configuration.isPressed)
            return configuration.label
                .foregroundStyle(active ? Color.white : Color.accentColor)
                .background(
                    active
                        ? Color.accentColor
                        : (highlight ? Color.accentColor.opacity(configuration.isPressed ? 0.24 : 0.14) : Color.clear)
                )
                .opacity(enabled ? 1 : 0.45)
                .onHover { hovering = $0 }
                .onDisappear { hovering = false }
        }
    }
}
