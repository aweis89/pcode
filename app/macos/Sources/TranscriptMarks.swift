import AppKit

/// Something in a long transcript worth going back to.
struct TranscriptMark: Equatable {
    enum Kind: Equatable { case prompt, question(QuestionState), picture, failure }

    /// What became of a question the agent asked with `ask_user`.
    enum QuestionState {
        case open, answered
        /// The reader wrote something else instead of answering, or dismissed it.
        case passed
    }

    /// A mark whatever its text or state is now.
    struct ID: Hashable {
        let rowID: String
        let part: Int
    }

    let kind: Kind
    /// The row it is in.
    let rowID: String
    /// Which of its row's marks it is: one card can ask several questions.
    var part = 0
    let text: String

    var id: ID { ID(rowID: rowID, part: part) }
    var isOpenQuestion: Bool { kind == .question(.open) }

    /// What `items` have to offer, in order. Only what the reader can see counts: a failure
    /// folded away with finished work was dealt with.
    /// `dismissed` are the rows of question cards the reader closed.
    static func marks(in items: [TranscriptItem], dismissed: Set<String> = []) -> [TranscriptMark] {
        let asked = Set(items.flatMap(\.inlineQuestions).map(\.question))
        return items.indices.flatMap { index -> [TranscriptMark] in
            let item = items[index]
            if item.inlineQuestions.isEmpty { return mark(for: item, asked: asked).map { [$0] } ?? [] }
            return questions(at: index, in: items, isDismissed: dismissed.contains(item.id))
        }
    }

    private static func questions(at index: Int, in items: [TranscriptItem], isDismissed: Bool) -> [TranscriptMark] {
        let asked = items[index].inlineQuestions
        let replies = items.replies(toQuestionsAt: index)
        let unanswered: QuestionState = replies.movedOn || isDismissed ? .passed : .open
        return zip(asked, InlineQuestions.matched(replies.answers, to: asked)).enumerated().map { part, pair in
            TranscriptMark(
                kind: .question(pair.1 == nil ? unanswered : .answered), rowID: items[index].id, part: part,
                text: line(pair.0.question))
        }
    }

    /// A reply that repeats questions among those `asked`, which the list has already, as just
    /// its answers.
    private static func answers(in text: String, asked: Set<String>) -> String? {
        guard !asked.isEmpty, let batch = AnsweredQuestion.parse(text),
              batch.allSatisfy({ asked.contains($0.question) }) else { return nil }
        return batch.map(\.plainAnswer).joined(separator: ", ")
    }

    private static func mark(for item: TranscriptItem, asked: Set<String>) -> TranscriptMark? {
        switch item.payload {
        case .prompt(_, let text, false) where item.promptSource.isEmpty:
            return TranscriptMark(
                kind: .prompt, rowID: item.id, text: line(answers(in: text, asked: asked) ?? PromptImages.excerpt(text)))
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

    /// In the card's list, beside what isn't a prompt.
    var symbol: String? {
        switch kind {
        case .prompt: return nil
        case .question(.open): return "questionmark.circle.fill"
        case .question(.answered): return "checkmark"
        case .question(.passed): return "bubble.left"
        case .picture: return "photo"
        case .failure: return "exclamationmark.triangle"
        }
    }

    var accessibilityKindLabel: String {
        switch kind {
        case .prompt: return "Prompt"
        case .question(.open): return "Open question"
        case .question(.answered): return "Answered question"
        case .question(.passed): return "Question passed over"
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

/// What a transcript has to go to, and where the reader is among it.
struct TranscriptOutline: Equatable {
    var marks: [TranscriptMark] = []
    /// The marks the pill has a dash for, as indices into `marks`: the prompts and each card
    /// with an open question, or everything where there are too few prompts to tell places apart.
    var stops: [Int] = []
    /// The one being read, as an index into `stops`.
    var current: Int?

    /// The same of `marks`.
    var currentMark: Int? { current.map { stops[$0] } }

    init() {}

    init(marks: [TranscriptMark]) {
        self.marks = marks
        guard marks.count(where: { $0.kind == .prompt }) > 1 else {
            stops = Array(marks.indices)
            return
        }
        var asking: Set<String> = []
        stops = marks.indices.filter {
            marks[$0].kind == .prompt || (marks[$0].isOpenQuestion && asking.insert(marks[$0].rowID).inserted)
        }
    }

    /// Whether `stop`'s dash says a question is open: its own, or one past the end of the dashes
    /// drawn in `window` that it is the nearest to.
    func flagsQuestion(_ stop: Int, in window: Range<Int>) -> Bool {
        let lower = stop == window.lowerBound ? 0 : stop
        let upper = stop == window.upperBound - 1 ? stops.count - 1 : stop
        return stops[lower...upper].contains { marks[$0].isOpenQuestion }
    }

    /// The stops drawn when there are more than `limit`: those around the current one.
    func window(limit: Int) -> Range<Int> {
        guard stops.count > limit else { return stops.indices }
        let start = min(max(0, (current ?? 0) - limit / 2), stops.count - limit)
        return start..<(start + limit)
    }
}

/// VoiceOver proxy for one mark in `TranscriptMarksView`.
final class TranscriptMarkAccessibilityElement: NSAccessibilityElement {
    private weak var marksView: TranscriptMarksView?
    let mark: TranscriptMark
    private let index: Int

    init(marksView: TranscriptMarksView, mark: TranscriptMark, index: Int) {
        self.marksView = marksView
        self.mark = mark
        self.index = index
        super.init()
        setAccessibilityRole(.button)
        setAccessibilityLabel(mark.accessibilityLabel)
    }

    override func accessibilityParent() -> Any? { marksView }

    override func accessibilityFrame() -> NSRect {
        guard let marksView, let window = marksView.window else { return .zero }
        return window.convertToScreen(marksView.convert(marksView.accessibilityRect(ofMark: index), to: nil))
    }

    override func isAccessibilitySelected() -> Bool { marksView?.shown.currentMark == index }
    override func isAccessibilityFocused() -> Bool { marksView?.focusedIndex == index }

    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(accessibilityPerformPress) {
            return true
        }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    override func accessibilityPerformPress() -> Bool {
        guard let marksView else { return false }
        marksView.onPick(mark)
        return true
    }
}

/// A small pill on the transcript's right edge with a dash for each prompt, the one being read
/// in bold, and a colored one for an open question. Pointing at it, or giving it keyboard focus,
/// opens a card listing the prompts, questions, pictures and failures; clicking one or pressing
/// Return goes there.
final class TranscriptMarksView: NSView {
    /// Everything there is to go to. Asked when the rows change.
    var outline: () -> TranscriptOutline = { .init() }
    /// Which of its `stops` is being read. Asked as the reader scrolls.
    var currentStop: (TranscriptOutline) -> Int? = { _ in nil }
    var onPick: (TranscriptMark) -> Void = { _ in }
    var theme: TranscriptTheme? { didSet { applyTheme() } }

    private(set) var shown = TranscriptOutline()
    private(set) var focusedIndex: Int?
    private(set) var hoveredIndex: Int?
    /// The pointer while it is over the pill or card, in superview coordinates.
    private var pointer: CGPoint?
    /// The open card's top, kept as rows arrive so those under the pointer stay put.
    private var cardTop: CGFloat?
    /// Whether the scroll gesture under way began over the card.
    private var scrollsCard = false
    private var accessibilityElementsCache: [TranscriptMarkAccessibilityElement] = []
    /// Where the pill and card may go, in superview coordinates.
    private var area = CGRect.zero
    private let pill = MarkPill()
    private let card = MarkCard()

    var isOpen: Bool { !card.isHidden }
    /// In superview coordinates, for layout tests.
    var pillFrame: CGRect { convert(pill.frame, to: superview) }
    var cardFrame: CGRect? { isOpen ? convert(card.frame, to: superview) : nil }

    /// Between the text's right margin and the scrollbar's knob.
    static let trailingInset: CGFloat = 10
    private static let gap: CGFloat = 6
    private static let leftMargin: CGFloat = 8
    /// Kept clear above and below for the round buttons in the corners.
    private static let verticalMargin = TranscriptNavigationButton.side + 22

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        card.isHidden = true
        isHidden = true
        card.onScroll = { [weak self] in self?.updateHover() }
        addSubview(card)
        addSubview(pill)
        // Always active: with `.activeInKeyWindow`, switching apps never reports the exit.
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    // A click must leave the keyboard with the composer.
    override var acceptsFirstResponder: Bool {
        !shown.marks.isEmpty && NSApp?.currentEvent?.type != .leftMouseDown
    }

    // MARK: Contents

    /// The rows changed or moved.
    func refresh() {
        var updated = outline()
        updated.current = currentStop(updated)
        show(updated)
    }

    /// The reader scrolled: only the place among the marks can differ.
    func refreshCurrent() {
        guard !shown.marks.isEmpty else { return }
        var updated = shown
        updated.current = currentStop(shown)
        show(updated)
    }

    /// Fit the pill and card in `area` of the superview.
    func place(in area: CGRect) {
        guard area != self.area else { return }
        self.area = area
        cardTop = nil
        arrange()
    }

    private func show(_ updated: TranscriptOutline) {
        guard updated != shown else { return }
        let marksChanged = updated.marks != shown.marks
        // An answer changes how a question looks, not what is listed.
        let isSameList = updated.marks.lazy.map(\.id).starts(with: shown.marks.lazy.map(\.id))
        let focused = focusedIndex.map { shown.marks[$0].id }
        shown = updated
        pill.outline = updated
        card.list.outline = updated
        guard marksChanged else { return }
        accessibilityElementsCache = []
        // The same mark, wherever it is now: its text may have changed too.
        focusedIndex = focused.flatMap { old in updated.marks.firstIndex { $0.id == old } }
        hoveredIndex = nil
        update()
        arrange()
        if isOpen, !isSameList, let index = focusedIndex ?? updated.currentMark { card.reveal(index, centered: true) }
        updateHover()
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    /// The view is just the pill until the card opens, then reaches round both, so the
    /// pointer can cross the gap between them.
    private func arrange() {
        let pillSize = pill.fittingSize
        let room = area.height - Self.verticalMargin * 2
        isHidden = shown.marks.isEmpty || room < pillSize.height
        guard !isHidden else { return }
        let pillFrame = CGRect(
            x: area.maxX - pillSize.width, y: (area.midY - pillSize.height / 2).rounded(),
            width: pillSize.width, height: pillSize.height)
        guard isOpen else {
            frame = pillFrame
            pill.frame = bounds
            return
        }
        let cardSize = card.size(
            maxWidth: pillFrame.minX - Self.gap - area.minX - Self.leftMargin, maxHeight: room)
        let lowest = area.maxY - Self.verticalMargin - cardSize.height
        let top = min(cardTop ?? (area.midY - cardSize.height / 2).rounded(), lowest)
        cardTop = top
        let cardFrame = CGRect(
            x: pillFrame.minX - Self.gap - cardSize.width, y: top,
            width: cardSize.width, height: cardSize.height)
        frame = pillFrame.union(cardFrame)
        pill.frame = pillFrame.offsetBy(dx: -frame.minX, dy: -frame.minY)
        card.frame = cardFrame.offsetBy(dx: -frame.minX, dy: -frame.minY)
        card.layoutList()
    }

    private func applyTheme() {
        pill.theme = theme
        card.theme = theme
    }

    // MARK: Opening

    /// Bring the card and its highlight in line with the pointer and the keyboard.
    private func update() {
        card.list.highlighted = hoveredIndex ?? focusedIndex
        let opens = (pointer != nil || focusedIndex != nil) && !shown.marks.isEmpty
        guard opens != isOpen else { return }
        card.isHidden = !opens
        cardTop = nil
        arrange()
        guard opens else { return }
        if let index = focusedIndex ?? shown.currentMark { card.reveal(index, centered: true) }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, window?.isVisible == true else { return }
        card.alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            card.animator().alphaValue = 1
        }
    }

    /// The pointer is at `point`, or gone.
    func point(at point: NSPoint?) {
        pointer = point.map { convert($0, to: superview) }
        update()
        updateHover()
    }

    /// The row under the pointer, which the rows can move under.
    private func updateHover() {
        hoveredIndex = pointer.flatMap { mark(at: convert($0, from: superview)) }
        card.list.highlighted = hoveredIndex ?? focusedIndex
    }

    /// AppKit need not report the pointer leaving a view that is hidden or taken out of its
    /// window, and a parked transcript comes back later.
    private func close() {
        pointer = nil
        hoveredIndex = nil
        focusedIndex = nil
        update()
    }

    override func viewDidHide() {
        super.viewDidHide()
        close()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        close()
    }

    func mark(at point: NSPoint) -> Int? {
        guard isOpen, card.frame.contains(point) else { return nil }
        return card.list.row(at: card.list.convert(point, from: self))
    }

    /// Whether the pill or card is under a point, for the transcript beneath them.
    func covers(_ locationInWindow: NSPoint) -> Bool {
        !isHiddenOrHasHiddenAncestor && bounds.contains(convert(locationInWindow, from: nil))
    }

    // MARK: Pointer

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, let superview, bounds.contains(convert(point, from: superview)) else { return nil }
        return self
    }

    override func mouseEntered(with event: NSEvent) { follow(event) }
    override func mouseMoved(with event: NSEvent) { follow(event) }
    override func mouseExited(with event: NSEvent) { point(at: nil) }

    private func follow(_ event: NSEvent) {
        guard window?.isKeyWindow == true else { return }
        point(at: convert(event.locationInWindow, from: nil))
        (hoveredIndex == nil ? NSCursor.arrow : .pointingHand).set()
    }

    override func mouseDown(with event: NSEvent) {
        guard let index = mark(at: convert(event.locationInWindow, from: nil)) else { return }
        onPick(shown.marks[index])
    }

    override func scrollWheel(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        // One gesture, with its momentum, scrolls one thing.
        if event.phase.contains(.began) || event.phase.contains(.mayBegin)
            || (event.phase.isEmpty && event.momentumPhase.isEmpty)
        {
            scrollsCard = isOpen && card.canScroll && card.frame.contains(location)
        }
        guard scrollsCard, isOpen else { return super.scrollWheel(with: event) }
        card.scrollList(with: event)
    }

    // MARK: Keyboard

    override func becomeFirstResponder() -> Bool {
        focusMark(at: focusedIndex ?? shown.currentMark ?? 0)
    }

    override func resignFirstResponder() -> Bool {
        focusedIndex = nil
        update()
        return true
    }

    /// Move keyboard focus to mark `index` (clamped), opening the card.
    @discardableResult
    func focusMark(at index: Int) -> Bool {
        guard !shown.marks.isEmpty else { return false }
        let clamped = min(max(0, index), shown.marks.count - 1)
        focusedIndex = clamped
        hoveredIndex = nil
        update()
        card.reveal(clamped)
        if let element = accessibilityFocusedUIElement {
            NSAccessibility.post(element: element, notification: .focusedUIElementChanged)
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        let focused = focusedIndex ?? shown.currentMark ?? 0
        switch event.keyCode {
        case 126: // Up arrow
            focusMark(at: focused - 1)
        case 125: // Down arrow
            focusMark(at: focused + 1)
        case 36, 76, 49: // Return, Enter, Space
            if let index = focusedIndex { onPick(shown.marks[index]) }
        case 53: // Escape
            focusedIndex = nil
            update()
            if let superview { window?.makeFirstResponder(superview) }
        default:
            super.keyDown(with: event)
        }
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { !shown.marks.isEmpty }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Prompts and questions in this conversation" }

    override func accessibilityChildren() -> [Any]? {
        if accessibilityElementsCache.count != shown.marks.count {
            accessibilityElementsCache = shown.marks.enumerated().map {
                TranscriptMarkAccessibilityElement(marksView: self, mark: $1, index: $0)
            }
        }
        return accessibilityElementsCache
    }

    override var accessibilityFocusedUIElement: Any? {
        guard let focusedIndex else { return nil }
        return accessibilityChildren()?[focusedIndex]
    }

    /// A mark's row while the card shows it, else the pill.
    fileprivate func accessibilityRect(ofMark index: Int) -> CGRect {
        guard isOpen else { return pill.frame }
        let row = convert(card.list.rect(ofRow: index), from: card.list).intersection(card.frame)
        return row.isEmpty ? pill.frame : row
    }
}

/// The dashes, evenly stacked however far apart their prompts are.
private final class MarkPill: NSView {
    var theme: TranscriptTheme? {
        didSet {
            guard let theme else { return }
            layer?.backgroundColor = theme.background.cgColor
            layer?.borderColor = theme.floatingBorder.cgColor
            needsDisplay = true
        }
    }
    var outline = TranscriptOutline() { didSet { needsDisplay = true } }

    private static let maxDashes = 7
    private static let width: CGFloat = 14
    private static let pitch: CGFloat = 7
    private static let padding: CGFloat = 9

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = Self.width / 2
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override var fittingSize: NSSize {
        let dashes = outline.window(limit: Self.maxDashes).count
        return CGSize(width: Self.width, height: Self.padding * 2 + CGFloat(max(0, dashes - 1)) * Self.pitch)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let theme else { return }
        let window = outline.window(limit: Self.maxDashes)
        for (place, stop) in window.enumerated() {
            let isCurrent = stop == outline.current
            let size = CGSize(width: isCurrent ? 10 : 6, height: 2)
            let y = Self.padding + CGFloat(place) * Self.pitch
            let color = outline.flagsQuestion(stop, in: window)
                ? theme.palette.color(.attention) : theme.foreground.withAlphaComponent(isCurrent ? 1 : 0.28)
            color.setFill()
            NSBezierPath(
                roundedRect: CGRect(
                    x: bounds.midX - size.width / 2, y: y - size.height / 2, width: size.width, height: size.height),
                xRadius: size.height / 2, yRadius: size.height / 2).fill()
        }
    }
}

/// The list the pill opens.
private final class MarkCard: NSView {
    let list = MarkList()
    var onScroll: () -> Void = {}
    private var scrollObserver: NSObjectProtocol?
    private let scroll = NSScrollView()
    private static let maxWidth: CGFloat = 300
    private static let maxRows: CGFloat = 12
    private static let padding: CGFloat = 6

    var theme: TranscriptTheme? {
        didSet {
            guard let theme else { return }
            layer?.backgroundColor = theme.floatingFill.cgColor
            layer?.borderColor = theme.floatingBorder.cgColor
            let recipe = FloatingCard.shadow(isLight: !theme.isDark, elevation: .floating)
            let drop = NSShadow()
            drop.shadowColor = NSColor.black.withAlphaComponent(recipe.opacity)
            drop.shadowBlurRadius = recipe.radius
            drop.shadowOffset = NSSize(width: 0, height: -recipe.y)
            shadow = drop
            list.theme = theme
        }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        scroll.drawsBackground = false
        scroll.documentView = list
        addSubview(scroll)
        scroll.contentView.postsBoundsChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onScroll() }
        }
    }

    deinit { scrollObserver.map(NotificationCenter.default.removeObserver) }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    var canScroll: Bool { list.frame.height > scroll.frame.height + 0.5 }

    func size(maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
        let rows = min(CGFloat(list.outline.marks.count), Self.maxRows + 0.5)
        return CGSize(
            width: max(40, min(Self.maxWidth, list.naturalWidth + Self.padding * 2, maxWidth)),
            height: min(rows * MarkList.rowHeight + Self.padding * 2, maxHeight))
    }

    func layoutList() {
        scroll.frame = bounds.insetBy(dx: Self.padding, dy: Self.padding)
        list.setFrameSize(CGSize(
            width: scroll.frame.width, height: CGFloat(list.outline.marks.count) * MarkList.rowHeight))
    }

    func scrollList(with event: NSEvent) { scroll.scrollWheel(with: event) }

    func reveal(_ index: Int, centered: Bool = false) {
        let row = list.rect(ofRow: index)
        list.scrollToVisible(centered ? row.insetBy(dx: 0, dy: -(scroll.frame.height - row.height) / 2) : row)
    }
}

private final class MarkList: NSView {
    static let rowHeight: CGFloat = 30
    private static let paddingX: CGFloat = 10
    /// Questions, pictures and failures sit under the prompt they belong to, after a symbol.
    private static let symbolSide: CGFloat = 20
    private static let font = NSFont.systemFont(ofSize: 13)
    private static let openFont = NSFont.systemFont(ofSize: 13, weight: .medium)

    private static func font(for mark: TranscriptMark) -> NSFont { mark.isOpenQuestion ? openFont : font }

    var theme: TranscriptTheme? { didSet { needsDisplay = true } }
    var outline = TranscriptOutline() {
        didSet {
            needsDisplay = true
            if outline.marks != oldValue.marks { measuredWidth = nil }
        }
    }
    var highlighted: Int? { didSet { if highlighted != oldValue { needsDisplay = true } } }
    private var measuredWidth: CGFloat?

    override var isFlipped: Bool { true }

    /// What the longest row takes uncut.
    var naturalWidth: CGFloat {
        if let measuredWidth { return measuredWidth }
        let width = outline.marks.map { mark in
            ceil((mark.text as NSString).size(withAttributes: [.font: Self.font(for: mark)]).width)
                + (mark.symbol == nil ? 0 : Self.symbolSide)
        }.max() ?? 0
        measuredWidth = width + Self.paddingX * 2 + 2
        return width + Self.paddingX * 2 + 2
    }

    func rect(ofRow index: Int) -> CGRect {
        CGRect(x: 0, y: CGFloat(index) * Self.rowHeight, width: bounds.width, height: Self.rowHeight)
    }

    func row(at point: NSPoint) -> Int? {
        guard bounds.contains(point) else { return nil }
        let index = Int(point.y / Self.rowHeight)
        return outline.marks.indices.contains(index) ? index : nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let theme else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let textHeight = ceil(Self.font.ascender - Self.font.descender + Self.font.leading)
        for (index, mark) in outline.marks.enumerated() {
            let row = rect(ofRow: index)
            guard row.intersects(dirtyRect) else { continue }
            let isCurrent = index == outline.currentMark
            if isCurrent || index == highlighted {
                theme.foreground.withAlphaComponent(isCurrent ? 0.10 : 0.05).setFill()
                NSBezierPath(roundedRect: row.insetBy(dx: 0, dy: 1), xRadius: 8, yRadius: 8).fill()
            }
            var text = CGRect(
                x: Self.paddingX, y: row.minY + ((row.height - textHeight) / 2).rounded(),
                width: row.width - Self.paddingX * 2, height: textHeight)
            if let symbol = mark.symbol {
                drawSymbol(symbol, colors: symbolColors(mark, theme),
                           in: CGRect(x: text.minX, y: row.minY, width: Self.symbolSide, height: row.height))
                text.origin.x += Self.symbolSide
                text.size.width -= Self.symbolSide
            }
            (mark.text as NSString).draw(with: text, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: [
                .font: Self.font(for: mark), .paragraphStyle: style,
                .foregroundColor: mark.kind == .prompt || mark.isOpenQuestion ? theme.foreground : theme.secondaryForeground,
            ])
        }
    }

    private func symbolColors(_ mark: TranscriptMark, _ theme: TranscriptTheme) -> [NSColor] {
        switch mark.kind {
        case .failure: return [theme.palette.color(.error)]
        // The ?, then the disc it is on.
        case .question(.open): return [theme.floatingFill, theme.palette.color(.attention)]
        case .prompt, .question, .picture: return [theme.secondaryForeground]
        }
    }

    private func drawSymbol(_ name: String, colors: [NSColor], in rect: CGRect) {
        let look = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
            .applying(.init(paletteColors: colors))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(look) else { return }
        image.draw(
            in: CGRect(x: rect.minX, y: rect.midY - image.size.height / 2, width: image.size.width, height: image.size.height),
            from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

extension TranscriptDocumentView {
    /// What to list beside the scrollbar. Nothing for a transcript short enough to scroll
    /// through, or with too little to choose from.
    func markOutline() -> TranscriptOutline {
        guard let clip = enclosingScrollView?.contentView.bounds.height, clip > 0,
              layoutEngine.totalHeight > clip * 2 else { return .init() }
        if let knownOutline { return knownOutline }
        let marks = TranscriptMark.marks(in: items, dismissed: inlineQuestions.dismissed)
        let outline = marks.count > 2 ? TranscriptOutline(marks: marks) : .init()
        knownOutline = outline
        return outline
    }

    /// The first stop in the upper part of the view, where a jump puts one, else the one the
    /// view is inside of. At the very end, the last.
    func currentStop(in outline: TranscriptOutline) -> Int? {
        guard !outline.stops.isEmpty, let scroll = enclosingScrollView else { return nil }
        let viewport = TranscriptViewport(scroll)
        // A glide trails the end while the answer grows.
        if following.glidesWithGrowth || viewport.originY >= endOriginY(viewport) - 1 { return outline.stops.count - 1 }
        let top = viewport.originY + viewport.topInset
        var current = 0
        for (index, stop) in outline.stops.enumerated() {
            guard let y = rowTop(outline.marks[stop].rowID) else { continue }
            if y > top + viewport.unobstructedHeight * 0.4 { break }
            current = index
            if y >= top { break }
        }
        return current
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
