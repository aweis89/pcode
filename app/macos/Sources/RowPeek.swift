import AppKit
import QuartzCore

/// The transcript's hover peek: dwelling on a collapsed edit diff (or an answer link via
/// `LinkPeek.swift`) floats a small card over the transcript without expanding or reflowing
/// anything. Other collapsed rows (commands, tools, groups, notes) open on click instead.
///
/// It is a plain overlay view on the enclosing scroll view. Text that fits hit-tests as
/// nothing, so clicks, the cursor and scrolling all reach whatever is under it. One taller
/// than its card, or a diff whose lines can be referenced, takes the pointer and stays open
/// while the pointer rests on it, or while lines are picked. It never takes key focus, never
/// moves rows, and closes once the pointer leaves its row (or the peek), on transcript scroll,
/// and on any key press or click in the window outside it.
@MainActor
final class RowPeekScheduler {
    /// Dwell before a peek shows; long enough that resting the pointer while reading
    /// doesn't trigger cards, short enough that deliberate hover feels responsive.
    static let dwellDelay: TimeInterval = 0.55
    /// Grace before a shown peek closes once the pointer leaves its row, so crossing the
    /// few points between stacked rows doesn't flicker it.
    static let closeGrace: TimeInterval = 0.12

    /// The row waiting out its dwell.
    private(set) var pendingItemID: String? { didSet { notifyActive() } }
    /// The row whose peek is showing.
    private(set) var shownItemID: String? { didSet { notifyActive() } }
    private var openWork: DispatchWorkItem?
    private var closeWork: DispatchWorkItem?
    private var lastActive = false

    /// Show a peek for this row now (the dwell finished).
    var onShow: ((String) -> Void)?
    /// Take the peek down.
    var onHide: (() -> Void)?
    /// A peek is pending or shown (`true`), or neither any more (`false`). Fires on change only.
    var onActiveChange: ((Bool) -> Void)?

    /// The shown peek is in use (lines are picked in it): the pointer can go anywhere.
    var isHeld: () -> Bool = { false }

    /// Whether a peek is pending or shown.
    var isActive: Bool { pendingItemID != nil || shownItemID != nil }

    /// The pointer now hovers `itemID`'s peekable region (`nil`: no peekable row).
    func hoverChanged(to itemID: String?) {
        if shownItemID != nil, isHeld() {
            cancelOpen()
            cancelClose()
            return
        }
        if let itemID, itemID == shownItemID {
            // Back on the shown peek: a dwell started on another row meanwhile (an overshoot
            // past the card's edge) must not replace it.
            cancelOpen()
            cancelClose()
            return
        }
        if let itemID, itemID == pendingItemID { return }
        cancelOpen()
        // Leaving the shown row closes its peek after a short grace...
        if shownItemID != nil { scheduleClose() }
        // ...and a different peekable row starts its own dwell (longer than the grace, so
        // the old peek is gone before the new one shows).
        if let itemID { scheduleOpen(itemID) }
    }

    /// Scroll, a click or key press, the row changing or the window going away: drop any
    /// pending peek and close a shown one at once.
    func cancel() {
        cancelOpen()
        cancelClose()
        if shownItemID != nil { hide() }
    }

    /// Finish the dwell now (tests; the timer calls this too).
    func fireOpen() {
        guard let id = pendingItemID else { return }
        openWork = nil
        if shownItemID != nil { hide() }
        shownItemID = id
        pendingItemID = nil
        onShow?(id)
    }

    /// Finish the close grace now (tests; the timer calls this too).
    func fireClose() {
        guard closeWork != nil else { return }
        closeWork?.cancel()
        closeWork = nil
        hide()
    }

    /// The peek could not show after all (nothing to peek, row unmounted).
    func showFailed() {
        shownItemID = nil
    }

    private func notifyActive() {
        let active = isActive
        guard active != lastActive else { return }
        lastActive = active
        onActiveChange?(active)
    }

    private func scheduleOpen(_ itemID: String) {
        pendingItemID = itemID
        let work = DispatchWorkItem { [weak self] in self?.fireOpen() }
        openWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.dwellDelay, execute: work)
    }

    private func scheduleClose() {
        guard closeWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.fireClose() }
        closeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.closeGrace, execute: work)
    }

    private func cancelOpen() {
        openWork?.cancel()
        openWork = nil
        pendingItemID = nil
    }

    private func cancelClose() {
        closeWork?.cancel()
        closeWork = nil
    }

    private func hide() {
        cancelClose()
        shownItemID = nil
        onHide?()
    }
}

/// The floating card itself.
final class RowPeekView: NSView {
    static let maxWidth: CGFloat = 540
    static let minWidth: CGFloat = 260
    static let maxHeight: CGFloat = 320
    static let padX: CGFloat = 12
    static let padY: CGFloat = 9
    /// An edit's card fits its code: wide enough for about 90 columns, past which lines wrap,
    /// and as tall as its lines while there is room, then it scrolls.
    static let maxDiffWidth: CGFloat = 720
    static let diffPadY: CGFloat = 5
    static let diffFontScale: CGFloat = 0.78

    let textView = TextKit2BlockView()
    let scrollView = NSScrollView()
    /// The Inspector's diff view, made for the first edit peeked.
    private(set) var diffScrollView: DiffScrollView?
    private let diffSyntax = DiffSyntaxStore()
    /// The text is taller than the card, so it scrolls: the peek then takes the pointer
    /// (scroll wheel, scroller) and stays open while the pointer rests on it.
    private(set) var isScrollable = false
    /// Takes lines picked in the diff, where there is a message to put them in.
    var onReference: ((LineReference, LineSnippet?) -> Void)?
    /// The lines picked changed: whoever placed the card lays it out again, as an update, since
    /// it makes room for the bar.
    var onSelectionChange: (() -> Void)?
    private var picker = DiffLinePicker()
    private(set) var shownDiff: FileDiff?
    /// The tallest the card can be where it is, before any room for the bar.
    var heightLimit = RowPeekView.maxHeight
    private var selectionBar: DiffSelectionBarHost?
    nonisolated(unsafe) private var keyMonitor: Any?
    var selection: DiffSelection? { picker.selection }
    private var showsDiff: Bool { diffScrollView?.isHidden == false }
    /// Whether the pointer can be on it, rather than on what is underneath.
    var takesPointer: Bool { isScrollable || (showsDiff && onReference != nil) }
    /// Fading out: no longer takes the pointer, so a click there reaches the transcript.
    var isDismissing = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.shadowOpacity = 1
        layer?.shadowRadius = 14
        layer?.shadowOffset = CGSize(width: 0, height: -4)
        layer?.masksToBounds = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentView.drawsBackground = false
        scrollView.documentView = textView
        addSubview(scrollView)
        // A hover-only glance: VoiceOver already hears the row's full summary, so the peek
        // stays out of the accessibility tree rather than appearing and vanishing in it.
        setAccessibilityElement(false)
        scrollView.setAccessibilityElement(false)
        textView.setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit { keyMonitor.map(NSEvent.removeMonitor) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { clearSelection() }
    }

    /// Text that fits is purely informational: clicks, the cursor and scroll go to whatever
    /// is underneath.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard takesPointer, !isDismissing, !isHidden, frame.contains(point) else { return nil }
        if let diffScrollView, !diffScrollView.isHidden {
            let hit = super.hitTest(point)
            return hit is NSScroller || onReference != nil ? hit : diffScrollView
        }
        return super.hitTest(point) ?? self
    }

    /// Lay out `text` for a peek at most `maxWidth` wide and `maxHeight` tall (content past
    /// that scrolls); returns the card's size.
    func configure(
        text: NSAttributedString,
        maxWidth: CGFloat,
        maxHeight: CGFloat = RowPeekView.maxHeight,
        theme: TranscriptTheme
    ) -> CGSize {
        resetSelection()
        shownDiff = nil
        scrollView.isHidden = false
        diffScrollView?.isHidden = true
        // Never wider than the room given, even below `minWidth` in a very narrow pane.
        let width = max(1, min(maxWidth, max(Self.minWidth, min(Self.maxWidth, maxWidth))))
        let textWidth = max(1, width - Self.padX * 2)
        // Re-asserted each time: the system resets it when the scroll bar preference
        // changes, and a legacy scroller would narrow the clip view and cut the text.
        scrollView.scrollerStyle = .overlay
        isDismissing = false
        let textHeight = textView.configure(attributedText: text, width: textWidth)
        let room = max(1, min(Self.maxHeight, maxHeight) - Self.padY * 2)
        let visibleHeight = min(ceil(textHeight), room)
        isScrollable = textHeight > visibleHeight + 0.5
        // The scroll view runs to the card's right edge so its overlay scroller sits in the
        // padding rather than over the text.
        scrollView.frame = CGRect(x: Self.padX, y: Self.padY, width: width - Self.padX, height: visibleHeight)
        textView.frame = CGRect(x: 0, y: 0, width: textWidth, height: ceil(textHeight))
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        applyColors(theme)
        return CGSize(width: width, height: ceil(visibleHeight + Self.padY * 2))
    }

    /// Lay out an edit's diff as the Inspector shows it (line numbers, syntax colors, changed
    /// words marked), in a card as wide as its longest line where there is room, or always
    /// `maxWidth` wide with `fillsWidth`; returns the card's size.
    func configure(
        diff: FileDiff,
        keepsScroll: Bool = false,
        fillsWidth: Bool = false,
        fontScale: CGFloat = RowPeekView.diffFontScale,
        maxWidth: CGFloat,
        maxHeight: CGFloat,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> CGSize {
        isDismissing = false
        // Edited meanwhile, the same numbers can be other lines.
        if let selection, !keepsScroll || shownDiff.map(selection.lines) != selection.lines(in: diff) { resetSelection() }
        shownDiff = diff
        let diffTheme = DiffTheme.make(
            isDark: theme.isDark,
            surfaceBackground: theme.background,
            foreground: theme.foreground,
            codeFont: typography.codeNSFont(scale: fontScale),
            maxLineNumber: DiffTheme.maxLineNumber(in: [diff]))
        // Measured, not estimated from the character count, which is far off for tabs and
        // anything beyond ASCII. The 2 is the card's border, the 1 rounding.
        func neededWidth() -> CGFloat {
            let codeWidth = diff.hunks.lazy.flatMap(\.lines).map { line in
                NSAttributedString(string: line.text, attributes: [.font: diffTheme.codeFont]).size().width
            }.max() ?? 0
            return ceil(diffTheme.unifiedGutterWidth + codeWidth + DiffLayoutSnapshot.wrapRightPadding) + 2 + 1
        }
        let width = max(1, fillsWidth
            ? maxWidth : min(maxWidth, Self.maxDiffWidth, max(Self.minWidth, neededWidth())))
        let content = DiffLayoutSnapshot.build(
            diffs: [diff], layout: .unified, collapsedFiles: [], expandedGaps: [:],
            focusedFilePath: nil, updatedUnseenFiles: [], copiedPath: nil,
            lineRowHeight: diffTheme.lineRowHeight, charAdvance: diffTheme.charAdvance,
            // Takes back the gap left for a next file, so the card's padding is even. The bar
            // covers no line: a short card grows, and a long one scrolls past it.
            bottomPadding: (selection == nil ? 0 : Self.selectionBarRoom) - DiffLayoutSnapshot.fileBottomSpacerHeight,
            // Always wrapping, even when every line fits, so the card only scrolls down.
            wrapCodeWidth: DiffLayoutSnapshot.unifiedWrapCodeWidth(viewportWidth: width - 2, theme: diffTheme),
            codeFont: diffTheme.codeFont,
            // The row beside the card names the file, and the gutter has the line numbers.
            showsFileHeaders: false, showsFirstHunkHeader: false)
        let room = max(1, maxHeight - Self.diffPadY * 2)
        let visibleHeight = min(ceil(content.totalHeight), floor(room))
        isScrollable = content.totalHeight > visibleHeight + 0.5

        let view = diffScrollView ?? makeDiffScrollView(theme: diffTheme)
        let origin = view.contentView.bounds.minY
        scrollView.isHidden = true
        view.isHidden = false
        view.scrollerStyle = .overlay
        view.passesScrolling = !isScrollable && selection == nil
        // Full width, so changed lines are bands across the card, inside its border.
        view.frame = CGRect(x: 1, y: Self.diffPadY, width: max(1, width - 2), height: visibleHeight)
        view.layoutSubtreeIfNeeded()
        view.diffDocumentView.apply(
            snapshot: content, layout: .unified, selection: selection, theme: diffTheme,
            followBottom: false, allowSmoothGlide: false)
        let scrolled = keepsScroll ? min(origin, max(0, content.totalHeight - visibleHeight)) : 0
        view.contentView.scroll(to: CGPoint(x: 0, y: scrolled))
        view.reflectScrolledClipView(view.contentView)
        view.diffDocumentView.reconcileVirtualizedViewport()
        applyColors(theme)
        let size = CGSize(width: width, height: visibleHeight + Self.diffPadY * 2)
        placeSelectionBar(in: size, isDark: theme.isDark)
        return size
    }

    // MARK: Referencing lines

    static let selectionBarRoom: CGFloat = 50
    /// Narrower cards leave out the bar's file name: the row beside them has it.
    private static let selectionBarNameWidth: CGFloat = 420

    func clearSelection() {
        guard selection != nil else { return }
        resetSelection()
        onSelectionChange?()
    }

    private func pick(_ line: DiffLine, in path: String, extends: Bool) {
        guard onReference != nil else { return }
        picker.click(line, in: path, extends: extends)
        watchKeys()
        onSelectionChange?()
    }

    private func referenceSelection() {
        guard let selection, let onReference else { return }
        let snippet = shownDiff.flatMap { LineSnippet(selection, in: $0) }
        clearSelection()
        onReference(selection.reference, snippet)
    }

    private func resetSelection() {
        picker.clear()
        selectionBar?.isHidden = true
        watchKeys()
    }

    private func placeSelectionBar(in size: CGSize, isDark: Bool) {
        guard let selection else {
            selectionBar?.isHidden = true
            return
        }
        let content = DiffSelectionBar(
            selection: selection, showsName: size.width >= Self.selectionBarNameWidth,
            reference: { [weak self] in self?.referenceSelection() },
            clear: { [weak self] in self?.clearSelection() })
        let bar = selectionBar ?? DiffSelectionBarHost(rootView: content)
        bar.rootView = content
        bar.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        if bar.superview == nil { addSubview(bar) }
        selectionBar = bar
        bar.isHidden = false
        let fitting = bar.fittingSize
        bar.frame = CGRect(
            x: max(4, size.width - fitting.width - 14), y: max(4, size.height - fitting.height - 10),
            width: min(fitting.width, size.width - 8), height: fitting.height)
    }

    /// ⌘L and Escape are the picked lines' while there are some. The card never has key focus,
    /// so they are taken on their way to whatever does.
    private func watchKeys() {
        if selection == nil {
            keyMonitor.map(NSEvent.removeMonitor)
            keyMonitor = nil
        } else if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                MainActor.assumeIsolated { self?.handleKey(event) == true } ? nil : event
            }
        }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard takesKey(event) else { return false }
        if event.keyCode == 53 { clearSelection() } else { referenceSelection() }
        return true
    }

    /// Whether `event` is for the lines picked here.
    func takesKey(_ event: NSEvent) -> Bool {
        guard selection != nil, event.type == .keyDown, isOver(event.window) else { return false }
        switch event.modifierFlags.intersection([.command, .option, .control, .shift]) {
        case []: return event.keyCode == 53
        case .command: return event.charactersIgnoringModifiers?.lowercased() == "l"
        default: return false
        }
    }

    /// Whether `other` is this card's window or one it is a child of.
    private func isOver(_ other: NSWindow?) -> Bool {
        guard let window, let other else { return false }
        return sequence(first: window, next: \.parent).contains { $0 === other }
    }

    private func makeDiffScrollView(theme: DiffTheme) -> DiffScrollView {
        let view = DiffScrollView(theme: theme, syntaxStore: diffSyntax)
        view.takesKeyFocus = false
        view.drawsBackground = false
        view.contentView.drawsBackground = false
        view.automaticallyAdjustsContentInsets = false
        view.setAccessibilityElement(false)
        view.diffDocumentView.setAccessibilityElement(false)
        view.diffDocumentView.onLineClick = { [weak self] line, path, modifiers in
            self?.pick(line, in: path, extends: modifiers.contains(.shift))
        }
        // The store lives and dies with this view, so the observer is never removed.
        diffSyntax.addTokensReadyObserver { [weak view] hunkKey in
            view?.diffDocumentView.handleTokensReady(forHunkKey: hunkKey)
        }
        addSubview(view, positioned: .below, relativeTo: selectionBar)
        diffScrollView = view
        return view
    }

    /// For a card that is a window of its own: the window casts the shadow, and the content is
    /// clipped to its corners.
    func fillsWindow(cornerRadius: CGFloat) {
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.shadowOpacity = 0
        layer?.masksToBounds = true
    }

    /// Flash the scroller of whichever content is showing.
    func flashScrollers() {
        if let diffScrollView, !diffScrollView.isHidden {
            diffScrollView.flashScrollers()
        } else {
            scrollView.flashScrollers()
        }
    }

    private func applyColors(_ theme: TranscriptTheme) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let bg = theme.background.blended(withFraction: theme.isDark ? 0.07 : 0.0, of: .white) ?? theme.background
            layer?.backgroundColor = bg.cgColor
            layer?.borderColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.14 : 0.12).cgColor
            layer?.shadowColor = NSColor.black.withAlphaComponent(theme.isDark ? 0.45 : 0.16).cgColor
        }
    }

    override func layout() {
        super.layout()
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 8, cornerHeight: 8, transform: nil)
    }
}

/// What a row's peek shows. Pure, so it is shared by the view and tests.
enum RowPeekContent {
    /// Patch lines a hunkless edit peek shows before truncating.
    static let maxOutputLines = 40

    /// The diff a collapsed edit's row stands for, or `nil` for any other row, and for a patch
    /// without hunks, which `attributedText` shows as it is.
    static func fileDiff(for item: TranscriptItem) -> FileDiff? {
        guard case .diff(let payload, let isExpanded) = item.payload, !isExpanded, !payload.isPreview
        else { return nil }
        let diff = DiffParser.parseFile(payload.patch, path: payload.path, truncated: payload.truncated)
        return diff.hunks.isEmpty ? nil : diff
    }

    static func attributedText(
        for item: TranscriptItem,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString? {
        // Only collapsed edit diffs hover-peek in the transcript; commands, tools, groups,
        // and notes open in place on click.
        guard case .diff(let payload, let isExpanded) = item.payload,
              !isExpanded, !payload.patch.isEmpty, !payload.isPreview
        else { return nil }
        return diff(payload, typography: typography, theme: theme)
    }

    struct Styles {
        /// Quoted text (commands, paths); `label` sets the words about it, as rows do
        /// (`ToolRowHeader`).
        let font: NSFont
        let label: NSFont
        let style: NSParagraphStyle
        let lineStyle: NSParagraphStyle
        let primary: NSColor
        let secondary: NSColor
        let dim: NSColor
        let body: NSColor

        init(typography: TypographySnapshot, theme: TranscriptTheme) {
            font = ToolRowHeader.literalFont(typography)
            label = ToolRowHeader.labelFont(typography)
            let lineHeight = typography.lineHeight(scale: ToolRowHeader.lineScale)
            let wrap = NSMutableParagraphStyle()
            wrap.minimumLineHeight = lineHeight
            wrap.maximumLineHeight = lineHeight
            wrap.lineBreakMode = .byWordWrapping
            style = wrap
            let line = NSMutableParagraphStyle()
            line.minimumLineHeight = lineHeight
            line.maximumLineHeight = lineHeight
            line.lineBreakMode = .byTruncatingTail
            lineStyle = line
            primary = theme.foreground.withAlphaComponent(0.88)
            secondary = theme.secondaryForeground.withAlphaComponent(0.85)
            dim = ToolRowHeader.durationColor(theme)
            body = theme.foreground.withAlphaComponent(0.80)
        }

        func run(_ text: String, _ color: NSColor, oneLine: Bool = false, font: NSFont? = nil) -> NSAttributedString {
            NSAttributedString(
                string: text,
                attributes: [
                    .font: font ?? self.font, .foregroundColor: color, .paragraphStyle: oneLine ? lineStyle : style,
                ])
        }
    }

    /// The edit's summary, then the start of its patch (fallback when a patch has no hunks).
    static func diff(
        _ payload: DiffPayload,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        let s = Styles(typography: typography, theme: theme)
        let out = NSMutableAttributedString()
        out.append(s.run(DiffCardView.summaryLine(for: payload), s.primary))
        if let elapsed = payload.formattedElapsed {
            out.append(s.run("  \(elapsed)", s.dim, font: s.label))
        }
        out.append(s.run("\n", s.body))
        out.append(DiffCardView.attributedPatch(
            payload.patch, maxLines: maxOutputLines + 2, typography: typography, theme: theme))
        return out
    }
}

// MARK: - Document View Hookup

extension TranscriptDocumentView {
    /// Room kept between a peek and the edges of the visible transcript.
    private static let peekMargin: CGFloat = 8
    /// Gap between the row and its peek.
    private static let peekGap: CGFloat = 3

    /// The part of the document the reader can see: the clip view less the insets that
    /// floating chrome (the composer, the top bar) sits in.
    func unobscuredVisibleRect(in scrollView: NSScrollView) -> CGRect {
        let clip = scrollView.contentView.bounds
        let insets = scrollView.contentInsets
        let scroller = scrollView.verticalScroller.map { $0.isHidden ? 0 : $0.frame.width } ?? 0
        return CGRect(
            x: clip.minX + insets.left,
            y: clip.minY + insets.top,
            width: max(1, clip.width - insets.left - insets.right - scroller),
            height: max(1, clip.height - insets.top - insets.bottom))
    }

    func makeRowPeekScheduler() -> RowPeekScheduler {
        let scheduler = RowPeekScheduler()
        scheduler.onShow = { [weak self] id in self?.showRowPeek(for: id) }
        scheduler.onHide = { [weak self] in self?.hideRowPeek() }
        scheduler.isHeld = { [weak self] in self?.rowPeekView?.selection != nil }
        scheduler.onActiveChange = { [weak self] active in self?.setRowPeekEventMonitor(active: active) }
        return scheduler
    }

    /// Tell the peek scheduler what the pointer rests on: a link with something to show, or a
    /// collapsed edit diff, and never while a mouse button is down (drag-selecting).
    func updateRowPeekHover(at point: CGPoint) {
        guard !textSelection.isDragging, NSEvent.pressedMouseButtons == 0 else {
            rowPeek.hoverChanged(to: nil)
            return
        }
        if let shown = rowPeek.shownItemID,
           let location = window?.mouseLocationOutsideOfEventStream,
           isPointerOverRowPeek(location)
        {
            rowPeek.hoverChanged(to: shown)
            return
        }
        if let target = linkPeekTarget(at: point) {
            // A shown card keeps its own target until it closes.
            if target.id != rowPeek.shownItemID { linkPeekTarget = target }
            rowPeek.hoverChanged(to: target.id)
            return
        }
        guard let id = hoveredItemID, mountedViews[id]?.peekAnchorRect != nil
        else {
            rowPeek.hoverChanged(to: nil)
            return
        }
        rowPeek.hoverChanged(to: id)
    }

    func showRowPeek(for id: String) {
        if let target = linkPeekTarget, target.id == id {
            showLinkPeek(target)
            return
        }
        guard let item = item(withID: id),
              let row = mountedRow(forItemID: id),
              let anchor = row.peekAnchorRect
        else {
            rowPeek.showFailed()
            return
        }
        let anchorRect = row.convert(anchor, to: self)
        // The peek's text lines up with the row's text.
        let textX = anchorRect.minX - anchor.minX + ToolRowHeader.textX
        if let diff = RowPeekContent.fileDiff(for: item) {
            presentPeek(on: item, row: row, anchorRect: anchorRect, textX: textX) { peek, room in
                peek.configure(
                    diff: diff, maxWidth: room.width, maxHeight: room.height, typography: typography, theme: theme)
            }
        } else if let text = RowPeekContent.attributedText(for: item, typography: typography, theme: theme) {
            presentPeek(text, on: item, row: row, anchorRect: anchorRect, textX: textX)
        } else {
            rowPeek.showFailed()
        }
    }

    /// Float `text` beside `anchorRect` (document coordinates), its own text starting at
    /// `textX` where there is room. `isUpdate` replaces the text of a card already showing.
    func presentPeek(
        _ text: NSAttributedString, on item: TranscriptItem, row: any TranscriptRowHosting,
        anchorRect: CGRect, textX: CGFloat, isUpdate: Bool = false
    ) {
        presentPeek(on: item, row: row, anchorRect: anchorRect, textX: textX, isUpdate: isUpdate) { peek, room in
            peek.configure(text: text, maxWidth: room.width, maxHeight: room.height, theme: theme)
        }
    }

    /// Float a card beside `anchorRect`; `configure` fills it within the room given and
    /// returns its size.
    private func presentPeek(
        on item: TranscriptItem, row: any TranscriptRowHosting, anchorRect: CGRect, textX: CGFloat,
        isUpdate: Bool = false, configure: (RowPeekView, CGSize) -> CGSize
    ) {
        guard let scrollView = enclosingScrollView else {
            rowPeek.showFailed()
            return
        }
        let peek = rowPeekView ?? RowPeekView()
        rowPeekView = peek
        peek.onReference = onReferenceLines.map { [weak self] reference in
            { lines, snippet in
                guard let self else { return }
                let diff = self.rowPeekView?.shownDiff
                self.rowPeek.cancel()
                if let diff, self.referenceMoved(lines, in: diff, reference) { return }
                reference(lines, snippet)
            }
        }
        peek.onSelectionChange = { [weak self] in self?.rowPeekSelectionChanged() }

        let visible = unobscuredVisibleRect(in: scrollView)
        let margin = Self.peekMargin
        // Open on whichever side of the row has more room, and never taller than that room,
        // so it can't run under the composer or past the top bar.
        let roomBelow = visible.maxY - margin - (anchorRect.maxY + Self.peekGap)
        let roomAbove = (anchorRect.minY - Self.peekGap) - (visible.minY + margin)
        peek.heightLimit = max(roomBelow, roomAbove)
        let size = configure(peek, CGSize(width: visible.width - margin * 2, height: peek.heightLimit))
        let x = max(visible.minX + margin, min(textX - RowPeekView.padX, visible.maxX - size.width - margin))
        let y = (size.height <= roomBelow || roomBelow >= roomAbove)
            ? anchorRect.maxY + Self.peekGap
            : anchorRect.minY - Self.peekGap - size.height
        let frameInDocument = CGRect(x: x, y: y, width: size.width, height: size.height)
        peek.frame = scrollView.convert(frameInDocument, from: self)
        if peek.superview !== scrollView {
            peek.removeFromSuperview()
            scrollView.addSubview(peek, positioned: .above, relativeTo: nil)
        }
        rowPeekShownState = (id: item.id, revision: item.revision, frame: row.frame)
        peek.isHidden = false
        peek.layer?.removeAllAnimations()
        peek.layer?.opacity = 1
        if !isUpdate, !Motion.appKitReduceMotion {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = Motion.scaled(Motion.peekEnterDuration)
            fade.timingFunction = Motion.easeOut
            peek.layer?.add(fade, forKey: "pcode.rowPeek.fade")
        }
        // Hint that a long peek scrolls.
        if peek.isScrollable { peek.flashScrollers() }
    }

    /// Make room in the shown peek for the bar, or take it back. Its top stays where it is,
    /// so the lines do too.
    private func rowPeekSelectionChanged() {
        guard rowPeekShownState != nil, let peek = rowPeekView, let scrollView = enclosingScrollView,
              let diff = peek.shownDiff else { return }
        let visible = unobscuredVisibleRect(in: scrollView)
        let top = convert(peek.frame, from: scrollView).minY
        let size = peek.configure(
            diff: diff, keepsScroll: true, maxWidth: visible.width - Self.peekMargin * 2,
            maxHeight: min(
                visible.maxY - Self.peekMargin - top,
                peek.heightLimit + (peek.selection == nil ? 0 : RowPeekView.selectionBarRoom)),
            typography: typography, theme: theme)
        peek.setFrameSize(size)
        // Let go with the pointer elsewhere: nothing keeps it open.
        if peek.selection == nil, let window, !isPointerOverRowPeek(window.mouseLocationOutsideOfEventStream) {
            rowPeek.hoverChanged(to: nil)
        }
    }

    /// An edit's numbers are those of its time. Lines that later edits moved are referenced where
    /// they are now, and ones that are gone are quoted instead. False when neither is needed.
    private func referenceMoved(
        _ picked: LineReference, in diff: FileDiff, _ reference: (LineReference, LineSnippet?) -> Void
    ) -> Bool {
        guard let directory = pathLinkBaseDirectories.first, let onAskAbout else { return false }
        let selection = DiffSelection(path: picked.path, startLine: picked.lines.lowerBound, endLine: picked.lines.upperBound)
        if let text = LineSnippet.text(of: picked.file(in: directory)), let now = selection.place(from: diff, in: text) {
            guard now != picked.lines else { return false }
            reference(LineReference(path: picked.path, lines: now), nil)
            return true
        }
        let path = PathNormalizer.normalize(rawPath: picked.path, sessionDirectory: directory).displayPath
        let code = selection.lines(in: diff).joined(separator: "\n")
        guard let quote = ComposerQuote(text: "\(path), in an earlier edit:\n\(code)", origin: .file) else { return false }
        onAskAbout(quote)
        return true
    }

    /// The content moved. A peek goes with it, but one with lines picked in it is over the
    /// transcript, not a row: streaming leaves it, and only the reader's own scrolling drops it.
    func contentMovedUnderRowPeek(byReader isLiveScrolling: Bool) {
        if rowPeek.isHeld(), !isLiveScrolling {
            // The last event can also be from scrolling in the card.
            guard let event = NSApp?.currentEvent, event.type == .scrollWheel, event.window === window,
                  !isPointerOverRowPeek(event.locationInWindow) else { return }
        }
        rowPeek.cancel()
    }

    /// The pointer (window coordinates) is on a shown peek that takes the pointer, so moving
    /// onto it keeps it open.
    func isPointerOverRowPeek(_ locationInWindow: NSPoint) -> Bool {
        guard rowPeekShownState != nil, let peek = rowPeekView, peek.takesPointer,
              !peek.isHidden, let host = peek.superview
        else { return false }
        return peek.frame.contains(host.convert(locationInWindow, from: nil))
    }

    func hideRowPeek() {
        rowPeekShownState = nil
        linkPeekTask?.cancel()
        linkPeekTask = nil
        guard let peek = rowPeekView, peek.superview != nil else { return }
        peek.isDismissing = true
        peek.clearSelection()
        peek.layer?.removeAllAnimations()
        guard !Motion.appKitReduceMotion, window != nil else {
            peek.removeFromSuperview()
            return
        }
        let duration = Motion.scaled(Motion.peekExitDuration)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = duration
        fade.timingFunction = Motion.easeOut
        peek.layer?.opacity = 0
        peek.layer?.add(fade, forKey: "pcode.rowPeek.fade")
        // Removed on a timer rather than the animation's completion, which never fires when
        // the window isn't drawing. The peek hit-tests as nothing, so it never swallows a
        // click meanwhile.
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.02) { [weak self, weak peek] in
            // A new peek may have reused the view meanwhile.
            guard let peek, self?.rowPeekShownState == nil else { return }
            peek.removeFromSuperview()
        }
    }

    /// Close a shown peek whose row changed after it opened (new content, moved, resized,
    /// unmounted), so it never drifts from its row or shows stale content.
    func validateRowPeek() {
        // A link's card belongs to its row's text, not to a row that can be opened.
        let isLink = linkPeekTarget.map { $0.id == rowPeek.pendingItemID || $0.id == rowPeek.shownItemID } ?? false
        guard let shown = rowPeekShownState else {
            if isLink {
                if let target = linkPeekTarget, mountedRow(forItemID: target.itemID) == nil { rowPeek.cancel() }
            } else if let pending = rowPeek.pendingItemID, mountedRow(forItemID: pending)?.peekAnchorRect == nil {
                rowPeek.cancel()
            }
            return
        }
        if rowPeek.isHeld() {
            // Its row can move, or fold away with its turn; only another edit ends the picking.
            guard let item = item(withID: shown.id), item.revision != shown.revision else { return }
            if RowPeekContent.fileDiff(for: item)?.hunks == rowPeekView?.shownDiff?.hunks {
                rowPeekShownState?.revision = item.revision
            } else {
                rowPeek.cancel()
            }
            return
        }
        guard let item = item(withID: shown.id), item.revision == shown.revision,
              let row = mountedRow(forItemID: shown.id), row.frame == shown.frame,
              isLink || row.peekAnchorRect != nil
        else {
            rowPeek.cancel()
            return
        }
    }

    /// While a peek is pending or shown, any click or key press anywhere in this window
    /// (the composer included, which keeps first responder) closes it; the event itself
    /// passes through untouched.
    func setRowPeekEventMonitor(active: Bool) {
        if active {
            guard rowPeekEventMonitor == nil, window != nil else { return }
            rowPeekEventMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] event in
                // A click on a peek that takes the pointer leaves it open, as do the keys for
                // the lines picked in it.
                if let self, event.window === self.window, self.rowPeekView?.takesKey(event) != true,
                   event.type == .keyDown || !self.isPointerOverRowPeek(event.locationInWindow)
                {
                    self.rowPeek.cancel()
                }
                return event
            }
        } else if let monitor = rowPeekEventMonitor {
            NSEvent.removeMonitor(monitor)
            rowPeekEventMonitor = nil
        }
    }
}
