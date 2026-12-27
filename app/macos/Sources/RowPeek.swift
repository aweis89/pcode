import AppKit
import QuartzCore

/// The transcript's hover peek: dwelling on a collapsed row floats a small card over the
/// transcript showing what the row holds (a group's calls, a call's command and first lines
/// of output, an edit's diff, more of a collapsed note), without expanding or reflowing anything. A running
/// command's card follows the end of its output, like a terminal.
///
/// It is informational: a plain overlay view on the enclosing scroll view. One that fits
/// hit-tests as nothing, so clicks, the cursor and scrolling all reach whatever is under
/// it; one taller than its card scrolls, takes the pointer, and stays open while the
/// pointer rests on it. It never takes key focus, never moves rows, and closes once the
/// pointer leaves its row (or the peek), on transcript scroll, and on any key press or
/// click in the window outside it.
@MainActor
final class RowPeekScheduler {
    /// Dwell before a peek shows; long enough that sweeping the pointer across rows doesn't
    /// flash peeks, short enough to feel like hover.
    static let dwellDelay: TimeInterval = 0.38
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

    /// Whether a peek is pending or shown.
    var isActive: Bool { pendingItemID != nil || shownItemID != nil }

    /// The pointer now hovers `itemID`'s peekable region (`nil`: no peekable row).
    func hoverChanged(to itemID: String?) {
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
    /// and as tall as its lines up to a share of the space it floats over, then it scrolls.
    static let maxDiffWidth: CGFloat = 720
    static func maxDiffHeight(in available: CGFloat) -> CGFloat { max(maxHeight, floor(available * 0.6)) }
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

    /// A peek that fits is purely informational: clicks, the cursor and scroll go to whatever
    /// is underneath. One that scrolls takes the pointer so it can be scrolled.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isScrollable, !isDismissing, !isHidden, frame.contains(point) else { return nil }
        if let diffScrollView, !diffScrollView.isHidden {
            // The diff's own rows take key focus when clicked; a peek never does.
            let hit = super.hitTest(point)
            return hit is NSScroller ? hit : diffScrollView
        }
        return super.hitTest(point) ?? self
    }

    /// Where a card's text starts out; `following` stays at the end unless the reader has
    /// scrolled back from it.
    enum Scroll { case toStart, toEnd, following }

    /// Lay out `text` for a peek at most `maxWidth` wide and `maxHeight` tall (content past
    /// that scrolls); returns the card's size.
    func configure(
        text: NSAttributedString,
        maxWidth: CGFloat,
        maxHeight: CGFloat = RowPeekView.maxHeight,
        theme: TranscriptTheme,
        scroll: Scroll = .toStart
    ) -> CGSize {
        scrollView.isHidden = false
        diffScrollView?.isHidden = true
        // Read before the new text moves anything.
        let origin = scrollView.contentView.bounds.minY
        let isAtEnd = origin + scrollView.contentView.bounds.height >= textView.frame.height - 1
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
        let end = max(0, textView.frame.height - visibleHeight)
        let y: CGFloat = switch scroll {
        case .toStart: 0
        case .toEnd: end
        case .following: isAtEnd ? end : min(origin, end)
        }
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        applyColors(theme)
        return CGSize(width: width, height: ceil(visibleHeight + Self.padY * 2))
    }

    /// Lay out an edit's diff as the Inspector shows it (line numbers, syntax colors, changed
    /// words marked), in a card as wide as its longest line where there is room; returns the
    /// card's size.
    func configure(
        diff: FileDiff,
        keepsScroll: Bool = false,
        maxWidth: CGFloat,
        maxHeight: CGFloat,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> CGSize {
        isDismissing = false
        let diffTheme = DiffTheme.make(
            isDark: theme.isDark,
            surfaceBackground: theme.background,
            foreground: theme.foreground,
            codeFont: typography.codeNSFont(scale: Self.diffFontScale),
            maxLineNumber: DiffTheme.maxLineNumber(in: [diff]))
        // Measured, not estimated from the character count, which is far off for tabs and
        // anything beyond ASCII. The 2 is the card's border, the 1 rounding.
        let codeWidth = diff.hunks.lazy.flatMap(\.lines).map { line in
            NSAttributedString(string: line.text, attributes: [.font: diffTheme.codeFont]).size().width
        }.max() ?? 0
        let needed = ceil(diffTheme.unifiedGutterWidth + codeWidth + DiffLayoutSnapshot.wrapRightPadding) + 2 + 1
        let width = max(1, min(maxWidth, Self.maxDiffWidth, max(Self.minWidth, needed)))
        let content = DiffLayoutSnapshot.build(
            diffs: [diff], layout: .unified, collapsedFiles: [], expandedGaps: [:],
            focusedFilePath: nil, updatedUnseenFiles: [], copiedPath: nil,
            lineRowHeight: diffTheme.lineRowHeight, charAdvance: diffTheme.charAdvance,
            // Takes back the gap left for a next file, so the card's padding is even.
            bottomPadding: -DiffLayoutSnapshot.fileBottomSpacerHeight,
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
        // Full width, so changed lines are bands across the card, inside its border.
        view.frame = CGRect(x: 1, y: Self.diffPadY, width: max(1, width - 2), height: visibleHeight)
        view.layoutSubtreeIfNeeded()
        view.diffDocumentView.apply(
            snapshot: content, layout: .unified, selection: nil, theme: diffTheme,
            followBottom: false, allowSmoothGlide: false)
        let scrolled = keepsScroll ? min(origin, max(0, content.totalHeight - visibleHeight)) : 0
        view.contentView.scroll(to: CGPoint(x: 0, y: scrolled))
        view.reflectScrolledClipView(view.contentView)
        view.diffDocumentView.reconcileVirtualizedViewport()
        applyColors(theme)
        return CGSize(width: width, height: visibleHeight + Self.diffPadY * 2)
    }

    private func makeDiffScrollView(theme: DiffTheme) -> DiffScrollView {
        let view = DiffScrollView(theme: theme, syntaxStore: diffSyntax)
        view.takesKeyFocus = false
        view.drawsBackground = false
        view.contentView.drawsBackground = false
        view.automaticallyAdjustsContentInsets = false
        view.setAccessibilityElement(false)
        view.diffDocumentView.setAccessibilityElement(false)
        // The store lives and dies with this view, so the observer is never removed.
        diffSyntax.addTokensReadyObserver { [weak view] hunkKey in
            view?.diffDocumentView.handleTokensReady(forHunkKey: hunkKey)
        }
        addSubview(view)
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
    /// Calls listed before folding the rest into "+N more" (the card scrolls past its height).
    static let maxEntries = 40
    /// Output lines a single call's peek shows.
    static let maxOutputLines = 40
    /// Characters of a collapsed note a peek shows.
    static let maxNoteCharacters = 4000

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
        if let call = liveCall(in: item.payload) {
            return live(call, output: nil, typography: typography, theme: theme)
        }
        // Other live rows (a spinner, a running group's preview line) already show what is
        // happening and change under the pointer, so they don't peek.
        switch item.payload {
        case .toolGroup(let payload)
            where !payload.isExpanded && payload.runningCount == 0 && payload.windowEntries.isEmpty:
            return group(payload, typography: typography, theme: theme)
        case .tool(let call, let isExpanded)
            where !isExpanded && call.canExpand && !ToolCardView.isEffectivelyRunning(call):
            return tool(call, typography: typography, theme: theme)
        case .diff(let payload, let isExpanded) where !isExpanded && !payload.patch.isEmpty && !payload.isPreview:
            return diff(payload, typography: typography, theme: theme)
        case .narration(let note) where !note.isExpanded:
            return narration(note, typography: typography, theme: theme)
        default:
            return nil
        }
    }

    /// A command still running, whose output is worth watching.
    static func isLiveCommand(_ call: PeekToolCall) -> Bool {
        call.isRunning && call.isShellLike && !call.isDelegate
    }

    /// The running command a collapsed row stands for: its own, or the one a live group shows.
    static func liveCall(in payload: TranscriptItem.Payload) -> PeekToolCall? {
        switch payload {
        case .tool(let call, let isExpanded) where !isExpanded && isLiveCommand(call):
            return call
        case .toolGroup(let group) where !group.isExpanded:
            for entry in group.windowEntries.reversed() {
                if case .tool(let call) = entry.content, isLiveCommand(call) { return call }
            }
            return nil
        default:
            return nil
        }
    }

    /// The call `id` as a collapsed row has it now, running or not.
    static func call(_ id: Int, in payload: TranscriptItem.Payload) -> PeekToolCall? {
        switch payload {
        case .tool(let call, let isExpanded) where !isExpanded && call.id == id:
            return call
        case .toolGroup(let group) where !group.isExpanded:
            for entry in group.entries {
                if case .tool(let call) = entry.content, call.id == id { return call }
            }
            return nil
        default:
            return nil
        }
    }

    /// The command, then the end of its output, `output` being newer than the call's own.
    static func live(
        _ call: PeekToolCall,
        output: String?,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        let s = Styles(typography: typography, theme: theme)
        let out = NSMutableAttributedString()
        out.append(s.run(call.spokenDisplayName, s.primary, oneLine: true, font: s.label))
        let summary = (call.isJobWait ? call.jobSubjectText : call.summaryText)
            .split(separator: "\n").first.map(String.init) ?? ""
        if !summary.isEmpty { out.append(s.run("  \(summary)", s.secondary, oneLine: true)) }
        let shown = (output ?? call.output).trimmingCharacters(in: .newlines)
        guard !shown.isEmpty else {
            let empty = call.isRunning ? "Waiting for output…" : "No output"
            out.append(s.run("\n\(empty)", s.dim, font: s.label))
            return out
        }
        // One row per line, cut rather than wrapped, so a progress bar stays a bar.
        let lines = shown.split(separator: "\n", omittingEmptySubsequences: false).suffix(maxOutputLines)
        out.append(s.run("\n" + lines.joined(separator: "\n"), s.body, oneLine: true))
        return out
    }

    struct Styles {
        /// Quoted text (commands, paths); `label` sets the words about it, as rows do
        /// (`ToolRowHeader`).
        let font: NSFont
        let label: NSFont
        let typography: TypographySnapshot
        let style: NSParagraphStyle
        let lineStyle: NSParagraphStyle
        let primary: NSColor
        let secondary: NSColor
        let dim: NSColor
        let body: NSColor

        init(typography: TypographySnapshot, theme: TranscriptTheme) {
            self.typography = typography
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

    /// The full breakdown, then each call (or chronological work steps for work groups).
    static func group(
        _ payload: ToolGroupPayload,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        if payload.isWorkGroup {
            return workGroup(payload, typography: typography, theme: theme)
        }
        let s = Styles(typography: typography, theme: theme)
        let out = NSMutableAttributedString()
        out.append(s.run(payload.fullSummaryText, s.primary, font: s.label))
        // Background commands overlap, so a folded `Commands` section has no total to give.
        if payload.sectionTitle == nil, let total = payload.formattedTotalElapsed {
            out.append(s.run("  \(total)", s.dim, font: s.label))
        }
        for entry in payload.entries.prefix(maxEntries) {
            appendEntryLine(entry, to: out, styles: s, theme: theme)
        }
        if payload.entries.count > maxEntries {
            out.append(s.run("\n+\(payload.entries.count - maxEntries) more", s.dim, oneLine: true, font: s.label))
        }
        return out
    }

    private static func appendEntryLine(
        _ entry: ToolGroupEntry,
        to out: NSMutableAttributedString,
        styles s: Styles,
        theme: TranscriptTheme
    ) {
        let line = ToolGroupCardView.entryLine(entry)
        let (glyph, glyphColor) = ToolGroupCardView.windowGlyph(for: entry, theme: theme)
        out.append(s.run("\n", s.secondary, oneLine: true))
        out.append(s.run("\(glyph) ", glyphColor, oneLine: true))
        out.append(s.run(
            line.name, s.primary, oneLine: true,
            font: ToolRowHeader.nameFont(line.name, typography: s.typography)))
        if !line.detail.isEmpty {
            out.append(s.run(" \(line.detail)", s.secondary, oneLine: true, font: line.describes ? s.label : s.font))
        }
        if let elapsed = line.elapsed { out.append(s.run("  \(elapsed)", s.dim, oneLine: true, font: s.label)) }
    }

    private static func groupStepGlyph(
        failedCount: Int,
        succeededCount: Int,
        theme: TranscriptTheme
    ) -> (String, NSColor) {
        if failedCount > 0 {
            return succeededCount == 0
                ? ("✗", theme.toolFailureForeground)
                : ("•", theme.secondaryForeground.withAlphaComponent(0.68))
        }
        return ("✓", theme.secondaryForeground.withAlphaComponent(0.55))
    }

    private static func renderedNoteLine(
        _ excerpt: String,
        referenceDefinitions: String,
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        styles s: Styles
    ) -> NSAttributedString? {
        let baseFont = typography.proseNSFont(scale: 0.82)
        let boldFont = typography.proseNSFont(scale: 0.82, weight: typography.weight.nsEmphasisWeight)
        let peekNoteTheme = TranscriptTheme(
            palette: theme.palette,
            isDark: theme.isDark,
            background: theme.background,
            foreground: s.body,
            secondaryForeground: s.secondary,
            accent: theme.accent,
            linkColor: s.body,
            promptBackground: theme.promptBackground,
            codeBackground: theme.codeBackground,
            inlineCodeFill: theme.inlineCodeFill,
            inlineCodeForeground: theme.inlineCodeForeground,
            toolBackground: theme.toolBackground,
            toolFailureForeground: theme.toolFailureForeground)

        let paragraphs = excerpt
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for paragraph in paragraphs {
            let rendered = NSMutableAttributedString(attributedString: TranscriptMarkdown.attributedString(
                forProse: paragraph,
                referenceDefinitions: referenceDefinitions,
                typography: typography,
                theme: peekNoteTheme,
                scale: 0.82))
            guard rendered.length > 0 else { continue }

            // Strip thematic break placeholder runs (`\u{00A0}` with `.pcodeThematicBreak`).
            var breakRanges: [NSRange] = []
            rendered.enumerateAttribute(
                .pcodeThematicBreak,
                in: NSRange(location: 0, length: rendered.length),
                options: []
            ) { value, range, _ in
                if value != nil { breakRanges.append(range) }
            }
            for range in breakRanges.reversed() {
                rendered.deleteCharacters(in: range)
            }
            guard rendered.length > 0 else { continue }

            // Strip block-level and interactive attributes that clash with a single-line peek.
            let fullRange = NSRange(location: 0, length: rendered.length)
            for key: NSAttributedString.Key in [
                .pcodeBlockquoteDepth,
                .pcodeCodeBlockFill,
                .pcodeThematicBreak,
                .pcodeTableHeaderRule,
                .pcodeTableWidth,
                .link,
            ] {
                rendered.removeAttribute(key, range: fullRange)
            }

            // Clamp oversized heading fonts so lines never clip inside `s.lineStyle`.
            rendered.enumerateAttribute(.font, in: fullRange, options: []) { value, range, _ in
                if let font = value as? NSFont, font.pointSize > baseFont.pointSize + 0.5 {
                    rendered.addAttribute(.font, value: boldFont, range: range)
                }
            }

            // Normalize runs of newlines, tabs, and consecutive spaces into single spaces.
            let ns = rendered.string as NSString
            var idx = ns.length
            var runEnd: Int?
            while idx > 0 {
                idx -= 1
                let ch = ns.character(at: idx)
                let isWS = ch == 0x20 || ch == 0x09 || ch == 0x0A || ch == 0x0D || ch == 0x2028 || ch == 0x2029
                if isWS {
                    if runEnd == nil { runEnd = idx + 1 }
                } else if let end = runEnd {
                    let start = idx + 1
                    let len = end - start
                    if len > 1 || ns.character(at: start) != 0x20 {
                        rendered.replaceCharacters(in: NSRange(location: start, length: len), with: " ")
                    }
                    runEnd = nil
                }
            }
            if let end = runEnd {
                rendered.deleteCharacters(in: NSRange(location: 0, length: end))
            }
            while rendered.length > 0 {
                let last = (rendered.string as NSString).character(at: rendered.length - 1)
                if last == 0x20 || last == 0x09 || last == 0x0A || last == 0x0D || last == 0x2028 || last == 0x2029 {
                    rendered.deleteCharacters(in: NSRange(location: rendered.length - 1, length: 1))
                } else {
                    break
                }
            }
            guard rendered.length > 0 else { continue }

            // Clip rendered text cleanly (never mid-Markdown token or mid-surrogate pair).
            let maxChars = 240
            if rendered.length > maxChars {
                let safeBoundary = (rendered.string as NSString)
                    .rangeOfComposedCharacterSequence(at: maxChars - 1)
                    .location
                let cut = safeBoundary > 0 ? safeBoundary : maxChars
                rendered.deleteCharacters(in: NSRange(location: cut, length: rendered.length - cut))
                rendered.append(NSAttributedString(
                    string: "…",
                    attributes: [.font: baseFont, .foregroundColor: s.body]))
            }

            rendered.insert(NSAttributedString(
                string: "  ",
                attributes: [.font: baseFont, .foregroundColor: s.body]), at: 0)
            rendered.addAttribute(
                .paragraphStyle,
                value: s.lineStyle,
                range: NSRange(location: 0, length: rendered.length))
            return rendered
        }
        return nil
    }

    /// Narrative timeline peek for a collapsed work stretch: uncapped summary, then each
    /// note excerpt and tool burst in order.
    private static func workGroup(
        _ payload: ToolGroupPayload,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        let s = Styles(typography: typography, theme: theme)
        let out = NSMutableAttributedString()
        out.append(s.run(payload.fullSummaryText, s.primary, font: s.label))
        // A finished turn says how long it took; its tools' summed time would contradict it.
        if payload.turnWork == nil, let total = payload.formattedTotalElapsed {
            out.append(s.run("  \(total)", s.dim, font: s.label))
        }
        for step in payload.workSteps.prefix(maxEntries) {
            switch step {
            case .note(_, let excerpt, let refDefs):
                guard let line = renderedNoteLine(
                    excerpt,
                    referenceDefinitions: refDefs,
                    typography: typography,
                    theme: theme,
                    styles: s)
                else {
                    continue
                }
                out.append(s.run("\n", s.secondary, oneLine: true))
                out.append(line)
            case .toolGroup(_, let summary, let elapsed, let failedCount, let succeededCount):
                let (glyph, glyphColor) = groupStepGlyph(
                    failedCount: failedCount,
                    succeededCount: succeededCount,
                    theme: theme)
                out.append(s.run("\n", s.secondary, oneLine: true))
                out.append(s.run("\(glyph) ", glyphColor, oneLine: true))
                out.append(s.run(summary, s.primary, oneLine: true, font: s.label))
                if let elapsed {
                    out.append(s.run("  \(elapsed)", s.dim, oneLine: true, font: s.label))
                }
            case .entry(let entry), .marker(let entry):
                appendEntryLine(entry, to: out, styles: s, theme: theme)
            }
        }
        if payload.workSteps.count > maxEntries {
            out.append(s.run("\n+\(payload.workSteps.count - maxEntries) more", s.dim, oneLine: true, font: s.label))
        }
        return out
    }

    /// The call's whole summary (or command), then the first lines of its output.
    static func tool(
        _ call: PeekToolCall,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        let s = Styles(typography: typography, theme: theme)
        let out = NSMutableAttributedString()
        out.append(s.run(call.isDelegate ? call.displayName : call.spokenDisplayName, s.primary, font: s.label))
        let summary = call.isJobWait ? call.jobSubjectText : call.summaryText
        if !summary.isEmpty {
            // A sub-agent's summary is its task in words; a tool's quotes what it ran.
            out.append(s.run("  \(summary)", s.secondary, font: call.isDelegate ? s.label : nil))
        }
        if let nested = call.nestedSummary, nested.totalCount > 0 {
            var counts = nested.totalCount == 1 ? "1 tool" : "\(nested.totalCount) tools"
            if nested.failedCount > 0 { counts += " · \(nested.failedCount) failed" }
            out.append(s.run("  · \(counts)", s.secondary, font: s.label))
        }
        if let elapsed = call.formattedElapsed {
            out.append(s.run("  \(elapsed)", s.dim, font: s.label))
        }
        // A sub-agent's report arrives wrapped for the model (a spill notice, YAML
        // frontmatter); the peek shows only the report itself.
        let rawOutput = call.isDelegate
            ? (AgentReportResolver.parseSpill(call.output)?.previewBody
                ?? AgentReportResolver.stripWorkerHeader(call.output))
            : call.output
        let output = rawOutput.trimmingCharacters(in: .newlines)
        guard !output.isEmpty else { return out }
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        let shown = lines.prefix(maxOutputLines).joined(separator: "\n")
        out.append(s.run("\n", s.body))
        if call.outputIsMarkdown {
            out.append(TranscriptMarkdown.attributedString(
                forProse: shown, typography: typography, theme: theme, scale: 0.86))
        } else {
            out.append(s.run(shown, s.body))
        }
        if lines.count > maxOutputLines {
            out.append(s.run("\n… \(lines.count - maxOutputLines) more lines", s.dim, font: s.label))
        }
        return out
    }

    /// The edit's summary, then the start of its patch.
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

    /// More of the note than its two collapsed lines.
    static func narration(
        _ note: NarrationPayload,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        var markdown = note.markdown.isEmpty ? note.excerpt : note.markdown
        if markdown.count > maxNoteCharacters {
            markdown = String(markdown.prefix(maxNoteCharacters)) + "…"
        }
        return TranscriptMarkdown.attributedString(
            forProse: markdown,
            referenceDefinitions: note.referenceDefinitions,
            typography: typography,
            theme: theme,
            scale: 0.88)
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

    func showRowPeek(for id: String) {
        if let target = linkPeekTarget, target.id == id {
            showLinkPeek(target)
            return
        }
        if let item = item(withID: id), let call = RowPeekContent.liveCall(in: item.payload) {
            livePeek = (call.id, nil)
            showLivePeek(for: id, isUpdate: false)
            if rowPeek.shownItemID == id, let jobID = call.jobID { followJob(jobID, in: id) }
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
            let visibleHeight = enclosingScrollView.map { unobscuredVisibleRect(in: $0).height } ?? 0
            presentPeek(on: item, row: row, anchorRect: anchorRect, textX: textX) { peek, room in
                peek.configure(
                    diff: diff, maxWidth: room.width,
                    maxHeight: min(room.height, RowPeekView.maxDiffHeight(in: visibleHeight)), typography: typography, theme: theme)
            }
        } else if let text = RowPeekContent.attributedText(for: item, typography: typography, theme: theme) {
            presentPeek(text, on: item, row: row, anchorRect: anchorRect, textX: textX)
        } else {
            rowPeek.showFailed()
        }
    }

    /// Show the followed command's latest output, or close the card once its row no longer
    /// has that command. One that just finished stays, on its result.
    private func showLivePeek(for id: String, isUpdate: Bool) {
        guard let live = livePeek, let item = item(withID: id),
              let call = RowPeekContent.call(live.callID, in: item.payload),
              let row = mountedRow(forItemID: id), let anchor = row.peekAnchorRect
        else {
            if isUpdate { rowPeek.cancel() } else { rowPeek.showFailed() }
            return
        }
        let text = RowPeekContent.live(
            call, output: call.isRunning ? live.output : nil, typography: typography, theme: theme)
        let anchorRect = row.convert(anchor, to: self)
        presentPeek(
            text, on: item, row: row, anchorRect: anchorRect,
            textX: anchorRect.minX - anchor.minX + ToolRowHeader.textX,
            isUpdate: isUpdate, followsEnd: true)
    }

    /// How often an open card asks for its job's output.
    private static let jobTailInterval: Duration = .milliseconds(300)
    /// Unanswered asks in a row before an open card stops asking.
    private static let jobTailMisses = 3

    /// A background job's output isn't streamed to the transcript, so ask for it while its
    /// card is open and it runs. A busy host may miss a turn; one that keeps not answering
    /// (or is too old to) leaves the card on what it has.
    private func followJob(_ jobID: String, in id: String) {
        livePeekTask?.cancel()
        livePeekTask = Task { [weak self] in
            var missed = 0
            while missed < Self.jobTailMisses, let ask = self?.jobTail {
                let tail = await ask(jobID)
                guard !Task.isCancelled, let self, self.rowPeek.shownItemID == id, let live = self.livePeek
                else { return }
                missed = tail == nil ? missed + 1 : 0
                if let tail, live.output != tail.output {
                    self.livePeek?.output = tail.output
                    self.showLivePeek(for: id, isUpdate: true)
                }
                if tail?.isRunning == false { return }
                try? await Task.sleep(for: Self.jobTailInterval)
                if Task.isCancelled { return }
            }
        }
    }

    /// Float `text` beside `anchorRect` (document coordinates), its own text starting at
    /// `textX` where there is room. `isUpdate` replaces the text of a card already showing;
    /// `followsEnd` keeps it scrolled to the end as it grows.
    func presentPeek(
        _ text: NSAttributedString, on item: TranscriptItem, row: any TranscriptRowHosting,
        anchorRect: CGRect, textX: CGFloat, isUpdate: Bool = false, followsEnd: Bool = false
    ) {
        presentPeek(
            on: item, row: row, anchorRect: anchorRect, textX: textX, isUpdate: isUpdate, followsEnd: followsEnd
        ) { peek, room in
            peek.configure(
                text: text, maxWidth: room.width, maxHeight: room.height, theme: theme,
                scroll: !followsEnd ? .toStart : isUpdate ? .following : .toEnd)
        }
    }

    /// Float a card beside `anchorRect`; `configure` fills it within the room given and
    /// returns its size.
    private func presentPeek(
        on item: TranscriptItem, row: any TranscriptRowHosting, anchorRect: CGRect, textX: CGFloat,
        isUpdate: Bool = false, followsEnd: Bool = false, configure: (RowPeekView, CGSize) -> CGSize
    ) {
        guard let scrollView = enclosingScrollView else {
            rowPeek.showFailed()
            return
        }
        let peek = rowPeekView ?? RowPeekView()
        rowPeekView = peek

        let visible = unobscuredVisibleRect(in: scrollView)
        let margin = Self.peekMargin
        // Open on whichever side of the row has more room, and never taller than that room,
        // so it can't run under the composer or past the top bar.
        let roomBelow = visible.maxY - margin - (anchorRect.maxY + Self.peekGap)
        let roomAbove = (anchorRect.minY - Self.peekGap) - (visible.minY + margin)
        let size = configure(peek, CGSize(width: visible.width - margin * 2, height: max(roomBelow, roomAbove)))
        // A card that will grow picks its side for its full height, so it never switches.
        let height = followsEnd ? RowPeekView.maxHeight : size.height
        let x = max(visible.minX + margin, min(textX - RowPeekView.padX, visible.maxX - size.width - margin))
        let y = (height <= roomBelow || roomBelow >= roomAbove)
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
        if peek.isScrollable, !(followsEnd && isUpdate) { peek.flashScrollers() }
    }

    /// The pointer (window coordinates) is on a shown peek that takes the pointer (one that
    /// scrolls), so moving onto it keeps it open.
    func isPointerOverRowPeek(_ locationInWindow: NSPoint) -> Bool {
        guard rowPeekShownState != nil, let peek = rowPeekView, peek.isScrollable,
              !peek.isHidden, let host = peek.superview
        else { return false }
        return peek.frame.contains(host.convert(locationInWindow, from: nil))
    }

    func hideRowPeek() {
        rowPeekShownState = nil
        livePeek = nil
        livePeekTask?.cancel()
        livePeekTask = nil
        linkPeekTask?.cancel()
        linkPeekTask = nil
        guard let peek = rowPeekView, peek.superview != nil else { return }
        peek.isDismissing = true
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
        if livePeek != nil {
            guard let item = item(withID: shown.id), let row = mountedRow(forItemID: shown.id) else {
                rowPeek.cancel()
                return
            }
            // New output or a nudge from above is what this card expects.
            if item.revision != shown.revision || row.frame != shown.frame {
                showLivePeek(for: shown.id, isUpdate: true)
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
                // A click on a scrollable peek (its scroller) leaves it open.
                if let self, event.window === self.window,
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
