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

    private static func line(_ text: String) -> String {
        ConversationTurnNode.singleLineExcerpt(text, limit: 90)
    }
}

/// Ticks beside the scrollbar for prompts, pictures and failures. They show while the pointer
/// is at that edge; pointing at one says what it is and a click goes there.
final class TranscriptMarksView: NSView {
    struct Tick: Equatable {
        let mark: TranscriptMark
        /// Down this view, in its own coordinates.
        let y: CGFloat
    }

    static let width: CGFloat = 18
    /// How near a tick the pointer has to be.
    private static let reach: CGFloat = 7

    /// Asked each time the pointer arrives: marks cost nothing while nobody looks.
    var ticks: (CGFloat) -> [Tick] = { _ in [] }
    var onPick: (TranscriptMark) -> Void = { _ in }
    var theme: TranscriptTheme? { didSet { needsDisplay = true } }

    private(set) var shown: [Tick] = []
    private var pointed: Tick? {
        didSet {
            guard pointed != oldValue else { return }
            needsDisplay = true
            showLabel()
        }
    }
    private let label = MarkLabel()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        alphaValue = 0
        label.isHidden = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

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
        point(at: nil)
        fade(to: 0)
    }

    override func mouseDown(with event: NSEvent) {
        guard let tick = tick(at: convert(event.locationInWindow, from: nil)) else { return }
        onPick(tick.mark)
    }

    func appear() {
        shown = ticks(bounds.height)
        needsDisplay = true
        if !shown.isEmpty { fade(to: 1) }
    }

    /// The rows moved under the ticks.
    func refresh() {
        guard alphaValue > 0 else { return }
        shown = ticks(bounds.height)
        needsDisplay = true
    }

    private func fade(to alpha: CGFloat) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.15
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
        label.show(pointed.mark.text, theme: theme)
        let edge = convert(CGPoint(x: bounds.minX, y: pointed.y), to: superview)
        let size = label.frame.size
        label.setFrameOrigin(CGPoint(
            x: edge.x - size.width - 6,
            y: min(max(4, edge.y - size.height / 2), superview.bounds.height - size.height - 4)))
        label.isHidden = false
    }
}

/// What a tick stands for, beside it.
private final class MarkLabel: NSView {
    private let text = NSTextField(labelWithString: "")
    private static let maxWidth: CGFloat = 340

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

    func show(_ words: String, theme: TranscriptTheme) {
        text.stringValue = words
        text.textColor = theme.foreground
        layer?.backgroundColor = theme.floatingFill.cgColor
        layer?.borderColor = theme.foreground.withAlphaComponent(0.12).cgColor
        let natural = text.intrinsicContentSize
        let width = min(Self.maxWidth, ceil(natural.width) + 4)
        text.frame = CGRect(x: 10, y: 5, width: width, height: ceil(natural.height))
        setFrameSize(CGSize(width: width + 20, height: ceil(natural.height) + 10))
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
            return .init(mark: mark, y: 4 + place * max(0, height - 8))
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
