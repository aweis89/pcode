import AppKit

/// Something in a long transcript worth finding from the scrollbar.
struct TranscriptMark: Equatable {
    enum Kind { case prompt, picture, failure }

    let kind: Kind
    /// The row it is in.
    let rowID: String
    let text: String

    /// What `items` have to offer, in order. Only what the reader can see counts: a failure
    /// folded away with finished work was dealt with.
    static func marks(in items: [TranscriptItem]) -> [TranscriptMark] {
        items.compactMap { item in
            switch item.payload {
            case .prompt(_, let text, false) where item.promptSource.isEmpty:
                return TranscriptMark(kind: .prompt, rowID: item.id, text: line(PromptImages.excerpt(text)))
            case .prose(let markdown, let definitions, _, _, _, _)
                where TranscriptMarkdown.localImageCount(markdown, referenceDefinitions: definitions) > 0:
                return TranscriptMark(kind: .picture, rowID: item.id, text: "Picture")
            case .codeBlock:
                switch item.figure {
                case .chart(let spec): return TranscriptMark(
                    kind: .picture, rowID: item.id, text: spec.title.isEmpty ? "Chart" : spec.title)
                case .drawing(let drawing): return TranscriptMark(kind: .picture, rowID: item.id, text: line(drawing.title ?? "Drawing"))
                case .comparison(let spec): return TranscriptMark(
                    kind: .picture, rowID: item.id, text: spec.isPair ? "Before and after" : "Comparison (\(spec.sides.count))")
                default: return nil
                }
            case .note(let text, .error):
                return TranscriptMark(kind: .failure, rowID: item.id, text: line(text))
            case .status(.failed):
                return TranscriptMark(kind: .failure, rowID: item.id, text: "The turn failed")
            default: return nil
            }
        }
    }

    var accessibilityKindLabel: String {
        switch kind {
        case .prompt: return "Prompt"
        case .picture: return "Picture"
        case .failure: return "Failure"
        }
    }

    var accessibilityLabel: String {
        text.isEmpty ? accessibilityKindLabel : "\(accessibilityKindLabel): \(text)"
    }

    private static func line(_ text: String) -> String {
        ConversationTurnNode.singleLineExcerpt(text, limit: 90)
    }
}

/// VoiceOver proxy for one scrollbar marker tick in `TranscriptMarksView`.
final class TranscriptMarkAccessibilityElement: NSAccessibilityElement {
    private weak var marksView: TranscriptMarksView?
    let tick: TranscriptMarksView.Tick

    init(marksView: TranscriptMarksView, tick: TranscriptMarksView.Tick) {
        self.marksView = marksView
        self.tick = tick
        super.init()
        setAccessibilityRole(.button)
        setAccessibilityRoleDescription("scrollbar marker")
        setAccessibilityLabel(tick.mark.accessibilityLabel)
    }

    override func accessibilityParent() -> Any? {
        marksView
    }

    override func accessibilityFrame() -> NSRect {
        guard let marksView, let window = marksView.window else { return .zero }
        let reach = TranscriptMarksView.reach
        let local = CGRect(
            x: 0,
            y: max(0, tick.y - reach),
            width: marksView.bounds.width,
            height: reach * 2)
        let windowRect = marksView.convert(local, to: nil)
        return window.convertToScreen(windowRect)
    }

    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(accessibilityPerformPress) {
            return true
        }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    override func accessibilityPerformPress() -> Bool {
        guard let marksView else { return false }
        marksView.onPick(tick.mark)
        return true
    }
}

/// Ticks beside the scrollbar for prompts, pictures and failures. They sit at subtle
/// resting visibility whenever marks exist and intensify on hover or keyboard focus;
/// pointing at or focusing one says what it is and clicking or pressing Return goes there.
final class TranscriptMarksView: NSView {
    struct Tick: Equatable {
        let mark: TranscriptMark
        /// Down this view, in its own coordinates.
        let y: CGFloat
    }

    static let width: CGFloat = 18
    /// Subtle resting opacity when marks exist, intensifying to `activeAlpha` on hover/focus.
    static let restingAlpha: CGFloat = 0.4
    static let activeAlpha: CGFloat = 1.0
    /// How near a tick the pointer has to be.
    fileprivate static let reach: CGFloat = 7
    private static let labelMargin: CGFloat = 8
    private static let labelGap: CGFloat = 6

    /// Asked on layout and hover to position ticks along the scrollbar track.
    var ticks: (CGFloat) -> [Tick] = { _ in [] }
    var onPick: (TranscriptMark) -> Void = { _ in }
    var theme: TranscriptTheme? { didSet { needsDisplay = true } }

    private(set) var shown: [Tick] = []
    private(set) var focusedIndex: Int?
    private var isHovered = false
    private var accessibilityElementsCache: [TranscriptMarkAccessibilityElement] = []
    private var pointed: Tick? {
        didSet {
            guard pointed != oldValue else { return }
            needsDisplay = true
            showLabel()
        }
    }
    private let label = MarkLabel()

    /// The currently visible tooltip frame in superview coordinates, for layout tests.
    var tooltipFrame: CGRect? { label.isHidden ? nil : label.frame }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        alphaValue = 0
        label.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { !shown.isEmpty }

    override func isAccessibilityElement() -> Bool {
        !shown.isEmpty
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .group
    }

    override func accessibilityLabel() -> String? {
        "Transcript markers"
    }

    override func accessibilityChildren() -> [Any]? {
        guard !shown.isEmpty else {
            accessibilityElementsCache = []
            return []
        }
        if accessibilityElementsCache.count != shown.count
            || zip(accessibilityElementsCache, shown).contains(where: { $0.0.tick != $0.1 })
        {
            accessibilityElementsCache = shown.map {
                TranscriptMarkAccessibilityElement(marksView: self, tick: $0)
            }
        }
        return accessibilityElementsCache
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect], owner: self))
    }

    // Only a tick takes clicks, so text and the scrollbar beside it keep theirs.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard alphaValue > 0, let superview, tick(at: convert(point, from: superview)) != nil else { return nil }
        return self
    }

    override func mouseEntered(with event: NSEvent) { appear() }
    override func mouseMoved(with event: NSEvent) { point(at: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) {
        isHovered = false
        if focusedIndex == nil {
            point(at: nil)
            fade(to: shown.isEmpty ? 0 : Self.restingAlpha)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let tick = tick(at: convert(event.locationInWindow, from: nil)) else { return }
        onPick(tick.mark)
    }

    override func becomeFirstResponder() -> Bool {
        guard !shown.isEmpty else { return false }
        let idx = focusedIndex.flatMap { shown.indices.contains($0) ? $0 : nil } ?? 0
        focusMark(at: idx)
        return true
    }

    override func resignFirstResponder() -> Bool {
        focusedIndex = nil
        if !isHovered {
            point(at: nil)
            fade(to: shown.isEmpty ? 0 : Self.restingAlpha)
        }
        return true
    }

    /// Move keyboard focus to mark `index` (clamped) and display its tooltip.
    @discardableResult
    func focusMark(at index: Int) -> Bool {
        guard !shown.isEmpty else {
            focusedIndex = nil
            point(at: nil)
            return false
        }
        let clamped = min(max(0, index), shown.count - 1)
        focusedIndex = clamped
        pointed = shown[clamped]
        if abs(alphaValue - Self.activeAlpha) > 0.01 {
            fade(to: Self.activeAlpha)
        }
        return true
    }

    /// Step keyboard focus forward (`+1`) or backward (`-1`) across scrollbar marks.
    @discardableResult
    func stepFocusedMark(_ direction: Int) -> Bool {
        guard !shown.isEmpty else { return false }
        let next: Int
        if let current = focusedIndex {
            next = min(max(0, current + direction), shown.count - 1)
        } else {
            next = direction >= 0 ? 0 : shown.count - 1
        }
        return focusMark(at: next)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 126: // Up arrow
            _ = stepFocusedMark(-1)
        case 125: // Down arrow
            _ = stepFocusedMark(1)
        case 36, 76, 49: // Return, Enter, Space
            if let idx = focusedIndex, shown.indices.contains(idx) {
                onPick(shown[idx].mark)
            }
        case 53: // Escape
            focusedIndex = nil
            if !isHovered {
                point(at: nil)
                fade(to: shown.isEmpty ? 0 : Self.restingAlpha)
            }
            if let superview { window?.makeFirstResponder(superview) }
        default:
            super.keyDown(with: event)
        }
    }

    func appear() {
        isHovered = true
        let updated = ticks(bounds.height)
        if updated != shown {
            shown = updated
            accessibilityElementsCache = []
        }
        needsDisplay = true
        if !shown.isEmpty { fade(to: Self.activeAlpha) }
    }

    /// The rows moved under the ticks or the transcript loaded new marks.
    func refresh() {
        let updated = ticks(bounds.height)
        let marksChanged = updated.map(\.mark) != shown.map(\.mark)
        let positionsChanged = updated != shown
        shown = updated
        if marksChanged {
            accessibilityElementsCache = []
            if let idx = focusedIndex, !shown.indices.contains(idx) { focusedIndex = nil }
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
        if positionsChanged {
            if let current = pointed {
                // Keep hover/focus tooltip pinned to the same mark while streaming shifts `y`.
                self.pointed = shown.first { $0.mark.rowID == current.mark.rowID }
            }
            needsDisplay = true
        }
        let targetAlpha: CGFloat = shown.isEmpty ? 0 : ((isHovered || focusedIndex != nil) ? Self.activeAlpha : Self.restingAlpha)
        if abs(alphaValue - targetAlpha) > 0.01 {
            alphaValue = targetAlpha
        }
    }

    override func layout() {
        super.layout()
        if pointed != nil { showLabel() }
    }

    private func fade(to alpha: CGFloat) {
        let shouldAnimate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && window?.isVisible == true
        guard shouldAnimate else {
            alphaValue = alpha
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            animator().alphaValue = alpha
        }
    }

    func point(at point: NSPoint?) { pointed = point.flatMap(tick(at:)) }

    func tick(at point: NSPoint) -> Tick? {
        guard bounds.contains(point) else { return nil }
        return shown.min { abs($0.y - point.y) < abs($1.y - point.y) }.flatMap {
            abs($0.y - point.y) <= Self.reach ? $0 : nil
        }
    }

    private func color(_ kind: TranscriptMark.Kind, _ theme: TranscriptTheme) -> NSColor {
        switch kind {
        case .prompt: return theme.secondaryForeground
        case .picture: return theme.accent
        case .failure: return theme.palette.color(.error)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let theme else { return }
        for tick in shown {
            let isPointed = tick == pointed
            let width: CGFloat = isPointed ? 14 : tick.mark.kind == .prompt ? 9 : 6
            let height: CGFloat = isPointed ? 3 : 2
            color(tick.mark.kind, theme).withAlphaComponent(isPointed ? 1 : 0.6).setFill()
            NSBezierPath(
                roundedRect: CGRect(x: bounds.maxX - width - 2, y: tick.y - height / 2, width: width, height: height),
                xRadius: height / 2, yRadius: height / 2).fill()
        }
    }

    private func showLabel() {
        guard let pointed, let theme, let superview else { return label.isHidden = true }
        if label.superview !== superview { superview.addSubview(label) }
        let edge = convert(CGPoint(x: bounds.minX, y: pointed.y), to: superview)
        let minX = superview.bounds.minX + Self.labelMargin
        let availableOuterWidth = max(40, edge.x - Self.labelGap - minX)
        label.show(pointed.mark.text, theme: theme, maxOuterWidth: availableOuterWidth)
        let size = label.frame.size
        let x = max(minX, edge.x - size.width - Self.labelGap)
        let maxY = max(4, superview.bounds.height - size.height - 4)
        let y = min(max(4, edge.y - size.height / 2), maxY)
        label.setFrameOrigin(CGPoint(x: x, y: y))
        label.isHidden = false
    }
}

/// What a tick stands for, beside it.
private final class MarkLabel: NSView {
    private let text = NSTextField(labelWithString: "")
    private static let maxWidth: CGFloat = 340
    private static let paddingX: CGFloat = 10

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        shadow = NSShadow()
        layer?.shadowOpacity = 0.18
        layer?.shadowRadius = 6
        layer?.shadowOffset = CGSize(width: 0, height: -2)
        text.font = .systemFont(ofSize: 12)
        text.lineBreakMode = .byTruncatingTail
        addSubview(text)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ words: String, theme: TranscriptTheme, maxOuterWidth: CGFloat) {
        text.stringValue = words
        text.textColor = theme.foreground
        layer?.backgroundColor = theme.floatingFill.cgColor
        layer?.borderColor = theme.foreground.withAlphaComponent(0.12).cgColor
        let natural = text.intrinsicContentSize
        let clampedOuter = min(Self.maxWidth + Self.paddingX * 2, maxOuterWidth)
        let maxTextWidth = max(20, clampedOuter - Self.paddingX * 2)
        let width = min(maxTextWidth, ceil(natural.width) + 4)
        text.frame = CGRect(x: Self.paddingX, y: 5, width: width, height: ceil(natural.height))
        setFrameSize(CGSize(width: width + Self.paddingX * 2, height: ceil(natural.height) + 10))
    }
}

extension TranscriptDocumentView {
    /// What to mark beside the scrollbar down a strip `height` tall. Nothing for a transcript
    /// short enough to scroll through, or with too little to choose from.
    func markTicks(height: CGFloat) -> [TranscriptMarksView.Tick] {
        guard let clip = enclosingScrollView?.contentView.bounds.height, clip > 0,
              layoutEngine.totalHeight > clip * 2 else { return [] }
        let marks = knownMarks ?? TranscriptMark.marks(in: items)
        knownMarks = marks
        guard marks.count > 2 else { return [] }
        return marks.compactMap { mark in
            guard let index = indexOfItem(id: mark.rowID), layoutEngine.entries.indices.contains(index) else { return nil }
            let place = layoutEngine.entries[index].yOffset / layoutEngine.totalHeight
            let rawY = 4 + place * max(0, height - 8)
            return .init(mark: mark, y: (rawY * 2).rounded() / 2)
        }
    }

    func jump(to mark: TranscriptMark) {
        guard let index = indexOfItem(id: mark.rowID) else { return }
        onWillJump?()
        if mark.kind == .prompt, let turn = items[index].turnID, scrollToTurn(turn) { return }
        places.dropNewLanding()
        scrollItemToVisible(at: index)
        refreshJumpToBottomVisibility()
    }
}
