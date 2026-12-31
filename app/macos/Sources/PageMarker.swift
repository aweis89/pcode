import AppKit
import WebKit

/// Marks parts of a page to ask about: a click picks the element under it, a drag draws a box
/// for what has none, such as a canvas. Each takes a note, and one message can carry several.
@MainActor final class PageMarker {
    let selector: AreaSelector
    private let bar = PageNoteBar()
    private let page: WebPageView
    private let file: URL
    private var element: WebPageView.Element?
    /// Where the pointer is, over the page.
    private var pointer: CGPoint?
    /// One question to the page at a time while the pointer moves.
    private var isLooking = false
    /// Raised by whatever the reader does next. A page answers late, and an answer to something
    /// they have moved on from must not change what they are doing now.
    private var step = 0
    /// Marked, and the reader is done with it when `isLast`.
    var onAdd: (_ quote: ComposerQuote, _ isLast: Bool) -> Void = { _, _ in }
    var onFail: () -> Void = {}

    init(_ page: WebPageView, file: URL) {
        self.page = page
        self.file = file
        selector = AreaSelector(controls: bar)
        selector.onHover = { [weak self] in self?.look(at: $0) }
        selector.onBegin = { [weak self] in self?.step += 1 }
        selector.onClick = { [weak self] in self?.pick(at: $0) }
        selector.onScroll = { [weak page] in page?.scrollWheel(with: $0) }
        selector.onBox = { [weak self] in
            self?.element = nil
            self?.bar.focus()
        }
        bar.onAdd = { [weak self] in self?.add(isLast: $0) }
        bar.onCancel = { [weak self] in _ = self?.letGo() }
    }

    /// Whether the reader is writing a note, so keys are text.
    var isTyping: Bool { bar.isEditing }
    /// Whether Escape belongs to the input method.
    var isComposing: Bool { bar.isComposing }

    /// Let go of what is marked, even while it is being added; false when nothing was.
    func letGo() -> Bool {
        guard selector.area != nil else { return false }
        step += 1
        selector.isLocked = false
        element = nil
        bar.note = ""
        selector.clear()
        selector.window?.makeFirstResponder(selector.superview)
        return true
    }

    private func look(at point: CGPoint?) {
        pointer = point
        guard let point else { return selector.hovered = nil }
        guard !isLooking else { return }
        isLooking = true
        Task {
            let found = await page.element(at: selector.convert(point, to: page))
            isLooking = false
            guard selector.area == nil, let pointer else { return selector.hovered = nil }
            // It moved on meanwhile.
            guard pointer == point else { return look(at: pointer) }
            selector.hovered = found.map { selector.convert($0.rect, from: page).intersection(selector.limits) }
        }
    }

    func pick(at point: CGPoint) {
        step += 1
        let asked = step
        Task {
            let found = await page.element(at: selector.convert(point, to: page))
            guard asked == step else { return }
            guard let found else { return onFail() }
            element = found
            selector.mark(selector.convert(found.rect, from: page))
            bar.focus()
        }
    }

    func add(isLast: Bool) {
        guard let area = selector.area, !selector.isLocked else { return }
        selector.isLocked = true
        step += 1
        let asked = step
        let box = selector.convert(area, to: page), element = element, note = bar.note, file = file
        // Kept alive until it is done: the reader may close the page right after adding.
        Task {
            let settings = await page.settings()
            // With a little around an element, to show what it sits against.
            let around = (element == nil ? box : box.insetBy(dx: -24, dy: -24)).intersection(page.bounds)
            let image = await page.picture(of: around)
            let saved = await Task.detached {
                image.flatMap { MediaArea.save(CGRect(x: 0, y: 0, width: $0.width, height: $0.height), of: $0, backing: nil) }
            }.value
            guard asked == step else { return }
            selector.isLocked = false
            guard let quote = PageMark(element: element, box: box, size: page.bounds.size, note: note, settings: settings)
                .quote(of: file, picture: saved) else { return onFail() }
            _ = letGo()
            onAdd(quote, isLast)
        }
    }
}

/// One marked part of a page, as the message tells of it.
struct PageMark {
    var element: WebPageView.Element?
    let box: CGRect
    let size: CGSize
    let note: String
    let settings: String?

    func quote(of file: URL, picture: URL?) -> ComposerQuote? {
        var lines: [String]
        if let element {
            lines = ["\(file.lastPathComponent), this element (\(file.path)):",
                     "- selector: `\(Self.line(element.selector))`", "- size: \(Self.line(element.box))"]
            let text = Self.line(element.text)
            // A selector alone says little of an icon or a canvas.
            lines.append(text.isEmpty ? "- html: `\(Self.line(element.html, to: 300))`" : "- text: `\(text)`")
        } else {
            lines = ["\(file.lastPathComponent), the area at x \(Int(box.minX)), y \(Int(box.minY)), "
                + "\(Int(box.width)) × \(Int(box.height)) of what shows, \(Int(size.width)) × \(Int(size.height)) (\(file.path))"]
        }
        if let settings { lines.append("- the page was set to: `\(settings)`") }
        // First, since the row above the editor only shows the start.
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !note.isEmpty { lines.insert("My note: \(note)", at: 0) }
        var quote = ComposerQuote(text: lines.joined(separator: "\n"), origin: .reply)
        quote?.picture = picture
        return quote
    }

    /// The whole page as it is set now, or nil when it has nothing to say of that.
    static func quote(_ settings: String?, of file: URL) -> ComposerQuote? {
        settings.flatMap { ComposerQuote(text: "\(file.lastPathComponent) (\(file.path)), set to: `\($0)`", origin: .reply) }
    }

    /// One line and no backticks, or the page could write outside its quotes.
    static func line(_ text: String, to length: Int = 200) -> String {
        // By scalar: a mark joined to a backtick hides it from a search for one, any number of them
        // count as one character, and some text can't be seen at all.
        var kept = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar == "`" {
                kept.append("'")
            } else if scalar.properties.isWhitespace {
                if let last = kept.last, last != " " { kept.append(" ") }
            } else if !scalar.properties.isDefaultIgnorableCodePoint,
                      ![.control, .format, .privateUse, .unassigned].contains(scalar.properties.generalCategory) {
                kept.append(scalar)
            }
            if kept.count > length { return String(kept.prefix(length)) + "…" }
        }
        return String(kept).trimmingCharacters(in: .whitespaces)
    }
}

extension WebPageView {
    struct Element: Equatable {
        /// In this view's coordinates.
        let rect: CGRect
        let selector: String
        /// Its size and place in the page's own pixels.
        let box: String
        let text: String
        let html: String
    }

    /// Runs apart from the page's own scripts, so it can't answer for itself.
    func element(at point: CGPoint) async -> Element? {
        // A page can be zoomed as a whole, and pinched. Pinched, `visualViewport` has an offset too,
        // but WebKit on the Mac already counts from what shows.
        guard let pinch = await ask("visualViewport.scale") as? Double, pinch > 0 else { return nil }
        let scale = pinch * pageZoom
        let there = CGPoint(x: point.x / scale, y: point.y / scale)
        guard let found = await ask(LiveBrowserScripts.describe(at: there)) as? [String: Any],
              let rect = found["rect"] as? [Double], rect.count == 4 else { return nil }
        func text(_ key: String) -> String { found[key] as? String ?? "" }
        return Element(
            rect: CGRect(
                x: rect[0] * scale, y: rect[1] * scale, width: rect[2] * scale, height: rect[3] * scale),
            selector: text("selector"), box: text("box"), text: text("text"), html: text("html"))
    }

    /// What a page with controls says it is set to: `window.pcodeState = () => ({ radius: 12 })`.
    /// The page only answers when the reader asks, and the reader sees the answer before sending it.
    func settings() async -> String? {
        let state = await ask("""
            (() => { if (typeof window.pcodeState !== 'function') return null;
              const state = window.pcodeState();
              return state == null ? null : typeof state === 'string' ? state : JSON.stringify(state); })()
            """, in: .page) as? String
        return state.map { PageMark.line($0, to: 1500) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Whether it offers settings, without asking for them. Its scripts may only do so once a
    /// library has loaded, so this can take a few seconds to say no.
    func offersSettings() async -> Bool {
        for wait in [0.3, 1, 2, 4] {
            try? await Task.sleep(for: .seconds(wait))
            guard window != nil else { return false }
            if await ask("typeof window.pcodeState === 'function'", in: .page) as? Bool == true { return true }
        }
        return false
    }

    func scrolled() async -> CGPoint {
        let place = await ask("[scrollX, scrollY]") as? [Double] ?? []
        return place.count == 2 ? CGPoint(x: place[0], y: place[1]) : .zero
    }

    func scroll(to place: CGPoint) async {
        if place != .zero { _ = await ask("scrollTo(\(place.x), \(place.y)); 1") }
    }

    func picture(of rect: CGRect) async -> CGImage? {
        guard rect.width >= 1, rect.height >= 1 else { return nil }
        let wanted = WKSnapshotConfiguration()
        wanted.rect = rect
        return await answer { done in
            self.takeSnapshot(with: wanted) { image, _ in done(image?.cgImage(forProposedRect: nil, context: nil, hints: nil)) }
        }
    }

    private func ask(_ script: String, in world: WKContentWorld = .defaultClient) async -> Any? {
        await answer { done in
            self.evaluateJavaScript(script, in: nil, in: world) { done(try? $0.get()) }
        }
    }

    /// A page whose script never ends would never answer.
    private func answer<Value>(_ body: (@escaping @MainActor (Value?) -> Void) -> Void) async -> Value? {
        await withCheckedContinuation { (waiting: CheckedContinuation<Value?, Never>) in
            var isDone = false
            let finish: @MainActor (Value?) -> Void = { value in
                guard !isDone else { return }
                isDone = true
                waiting.resume(returning: value)
            }
            body(finish)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { finish(nil) }
        }
    }
}

/// A note on what is marked, and the ways to add it.
private final class PageNoteBar: NSView, NSTextFieldDelegate {
    /// True when it is the last one.
    var onAdd: (Bool) -> Void = { _ in }
    var onCancel: () -> Void = {}
    private let field = NSTextField(string: "")
    private lazy var another = NSButton(title: "Add Another", target: self, action: #selector(anotherPressed))
    private lazy var done = NSButton(title: "Add to Message", target: self, action: #selector(donePressed))

    init() {
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.16, alpha: 1).cgColor
        layer?.cornerRadius = 10
        field.placeholderString = "What about this? (optional)"
        field.setAccessibilityLabel("Note on the marked part")
        field.bezelStyle = .roundedBezel
        field.controlSize = .large
        field.delegate = self
        another.toolTip = "Add this, then mark another part (⇧Return)"
        done.bezelColor = .controlAccentColor
        for button in [another, done] {
            button.bezelStyle = .push
            button.controlSize = .large
        }
        // Two rows, to fit in the side panel.
        let buttons = NSStackView(views: [another, done])
        buttons.spacing = 8
        let row = NSStackView(views: [field, buttons])
        row.orientation = .vertical
        row.alignment = .trailing
        row.spacing = 8
        field.widthAnchor.constraint(equalTo: buttons.widthAnchor).isActive = true
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: 10),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: 10),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var note: String {
        get { field.stringValue }
        set { field.stringValue = newValue }
    }
    var isEditing: Bool { field.currentEditor() != nil }
    var isComposing: Bool { (field.currentEditor() as? NSTextView)?.hasMarkedText() == true }

    func focus() { window?.makeFirstResponder(field) }

    @objc private func anotherPressed() { onAdd(false) }
    @objc private func donePressed() { onAdd(true) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            onCancel()
            return true
        }
        guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        onAdd(NSApp.currentEvent?.modifierFlags.contains(.shift) != true)
        return true
    }
}
