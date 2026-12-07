import AppKit
import QuartzCore

/// The transcript's hover peek: dwelling on a collapsed row floats a small card over the
/// transcript showing what the row holds (a group's calls, a call's command and first lines
/// of output, more of a collapsed note), without expanding or reflowing anything. A click
/// still expands the row inline.
///
/// It is a plain overlay view on the enclosing scroll view rather than a window or
/// popover: it never takes key focus, never moves rows, and it goes away on scroll, so it
/// doesn't need to follow the content.
@MainActor
final class PCodeRowPeekScheduler {
    /// Dwell before a peek shows; long enough that sweeping the pointer across rows doesn't
    /// flash peeks, short enough to feel like hover.
    static let dwellDelay: TimeInterval = 0.38
    /// Grace before a shown peek closes once the pointer leaves row and peek, so crossing
    /// the small gap between them doesn't close it.
    static let closeGrace: TimeInterval = 0.12

    /// The row waiting out its dwell.
    private(set) var pendingItemID: String?
    /// The row whose peek is showing.
    private(set) var shownItemID: String?
    private var openWork: DispatchWorkItem?
    private var closeWork: DispatchWorkItem?

    /// Show a peek for this row now (the dwell finished).
    var onShow: ((String) -> Void)?
    /// Take the peek down.
    var onHide: (() -> Void)?

    /// The pointer now hovers `itemID`'s peekable region (`nil`: no peekable row).
    /// `overPeek` is true while the pointer is over the shown peek itself.
    func hoverChanged(to itemID: String?, overPeek: Bool = false) {
        if overPeek, shownItemID != nil {
            cancelClose()
            return
        }
        if let itemID, itemID == shownItemID {
            cancelClose()
            return
        }
        if let itemID, itemID == pendingItemID { return }
        cancelOpen()
        if shownItemID != nil {
            if let itemID {
                // Moving straight to another row swaps the peek after its own dwell.
                hide()
                scheduleOpen(itemID)
            } else {
                scheduleClose()
            }
            return
        }
        if let itemID { scheduleOpen(itemID) }
    }

    /// Scroll, a mouse-down, a drag-selection, the row changing or the window going away:
    /// drop any pending peek and close a shown one at once.
    func cancel() {
        cancelOpen()
        cancelClose()
        if shownItemID != nil { hide() }
    }

    /// Finish the dwell now (tests; the timer calls this too).
    func fireOpen() {
        guard let id = pendingItemID else { return }
        openWork = nil
        pendingItemID = nil
        shownItemID = id
        onShow?(id)
    }

    /// The peek could not show after all (nothing to peek, row unmounted).
    func showFailed() {
        shownItemID = nil
    }

    private func scheduleOpen(_ itemID: String) {
        pendingItemID = itemID
        let work = DispatchWorkItem { [weak self] in self?.fireOpen() }
        openWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.dwellDelay, execute: work)
    }

    private func scheduleClose() {
        guard closeWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.closeWork = nil
            self?.hide()
        }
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
final class PCodeRowPeekView: NSView {
    static let maxWidth: CGFloat = 540
    static let minWidth: CGFloat = 260
    static let maxHeight: CGFloat = 320
    static let padX: CGFloat = 12
    static let padY: CGFloat = 9

    let textView = PCodeTextKit2BlockView()
    /// A click on the peek expands its row, as a click on the row would.
    var onClick: (() -> Void)?
    private let fadeMask = CAGradientLayer()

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
        textView.wantsLayer = true
        addSubview(textView)
        // A hover-only glance: VoiceOver already hears the row's full summary, so the peek
        // stays out of the accessibility tree rather than appearing and vanishing in it.
        setAccessibilityElement(false)
        textView.setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Lay out `text` for a peek at most `maxWidth` wide; returns the card's size.
    func configure(text: NSAttributedString, maxWidth: CGFloat, theme: PCodeTranscriptTheme) -> CGSize {
        // Never wider than the room given, even below `minWidth` in a very narrow pane.
        let width = min(maxWidth, max(Self.minWidth, min(Self.maxWidth, maxWidth)))
        let textWidth = width - Self.padX * 2
        let textHeight = textView.configure(attributedText: text, width: textWidth)
        let visibleHeight = min(textHeight, Self.maxHeight - Self.padY * 2)
        textView.frame = CGRect(x: Self.padX, y: Self.padY, width: textWidth, height: textHeight)
        // A long peek is cut at the bottom with a fade rather than scrolling: it is a glance.
        let clipped = textHeight > visibleHeight + 0.5
        layer?.masksToBounds = false
        if clipped {
            fadeMask.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
            fadeMask.locations = [0, NSNumber(value: Double(max(0, (visibleHeight - 28) / textHeight))), NSNumber(value: Double(visibleHeight / textHeight))]
            fadeMask.startPoint = CGPoint(x: 0.5, y: 0)
            fadeMask.endPoint = CGPoint(x: 0.5, y: 1)
            fadeMask.frame = textView.bounds
            textView.layer?.mask = fadeMask
        } else {
            textView.layer?.mask = nil
        }
        let size = CGSize(width: width, height: ceil(visibleHeight + Self.padY * 2))
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let bg = theme.background.blended(withFraction: theme.isDark ? 0.07 : 0.0, of: .white) ?? theme.background
            layer?.backgroundColor = bg.cgColor
            layer?.borderColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.14 : 0.12).cgColor
            layer?.shadowColor = NSColor.black.withAlphaComponent(theme.isDark ? 0.45 : 0.16).cgColor
        }
        return size
    }

    override func layout() {
        super.layout()
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 8, cornerHeight: 8, transform: nil)
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }
}

/// What a row's peek shows. Pure, so it is shared by the view and tests.
enum PCodeRowPeekContent {
    /// Calls listed before folding the rest into "+N more".
    static let maxEntries = 12
    /// Output lines a single call's peek shows.
    static let maxOutputLines = 10
    /// Characters of a collapsed note a peek shows.
    static let maxNoteCharacters = 1200

    static func attributedText(
        for item: PCodeTranscriptItem,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString? {
        switch item.payload {
        case .toolGroup(let payload) where !payload.isExpanded:
            return group(payload, typography: typography, theme: theme)
        case .tool(let call, let isExpanded) where !isExpanded && call.canExpand:
            return tool(call, typography: typography, theme: theme)
        case .diff(let payload, let isExpanded) where !isExpanded && !payload.patch.isEmpty:
            return diff(payload, typography: typography, theme: theme)
        case .narration(let note) where !note.isExpanded:
            return narration(note, typography: typography, theme: theme)
        default:
            return nil
        }
    }

    private struct Styles {
        let font: NSFont
        let style: NSParagraphStyle
        let lineStyle: NSParagraphStyle
        let primary: NSColor
        let secondary: NSColor
        let dim: NSColor
        let body: NSColor

        init(typography: PCodeTypographySnapshot, theme: PCodeTranscriptTheme) {
            font = typography.codeNSFont(scale: 0.80)
            let lineHeight = typography.lineHeight(scale: 0.84)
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
            dim = PCodeToolRowHeader.durationColor(theme)
            body = theme.foreground.withAlphaComponent(0.80)
        }

        func run(_ text: String, _ color: NSColor, oneLine: Bool = false) -> NSAttributedString {
            NSAttributedString(
                string: text,
                attributes: [.font: font, .foregroundColor: color, .paragraphStyle: oneLine ? lineStyle : style])
        }
    }

    /// The full breakdown, then each call on one line with its own duration.
    static func group(
        _ payload: PCodeToolGroupPayload,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        let s = Styles(typography: typography, theme: theme)
        let out = NSMutableAttributedString()
        out.append(s.run(payload.fullSummaryText, s.primary))
        if let total = payload.formattedTotalElapsed {
            out.append(s.run("  \(total)", s.dim))
        }
        for entry in payload.entries.prefix(maxEntries) {
            let line = PCodeToolGroupCardView.entryLine(entry)
            let (glyph, glyphColor) = PCodeToolGroupCardView.windowGlyph(for: entry, theme: theme)
            out.append(s.run("\n", s.secondary, oneLine: true))
            out.append(s.run("\(glyph) ", glyphColor, oneLine: true))
            out.append(s.run(line.name, s.primary, oneLine: true))
            if !line.detail.isEmpty { out.append(s.run(" \(line.detail)", s.secondary, oneLine: true)) }
            if let elapsed = line.elapsed { out.append(s.run("  \(elapsed)", s.dim, oneLine: true)) }
        }
        if payload.entries.count > maxEntries {
            out.append(s.run("\n+\(payload.entries.count - maxEntries) more", s.dim, oneLine: true))
        }
        return out
    }

    /// The call's whole summary (or command), then the first lines of its output.
    static func tool(
        _ call: PCodePeekToolCall,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        let s = Styles(typography: typography, theme: theme)
        let out = NSMutableAttributedString()
        out.append(s.run(call.isDelegate ? call.displayName : call.spokenDisplayName, s.primary))
        let summary = call.isJobWait ? call.jobSubjectText : call.summaryText
        if !summary.isEmpty {
            out.append(s.run("  \(summary)", s.secondary))
        }
        if let nested = call.nestedSummary, nested.totalCount > 0 {
            var counts = nested.totalCount == 1 ? "1 tool" : "\(nested.totalCount) tools"
            if nested.failedCount > 0 { counts += " · \(nested.failedCount) failed" }
            out.append(s.run("  · \(counts)", s.secondary))
        }
        if let elapsed = call.formattedElapsed {
            out.append(s.run("  \(elapsed)", s.dim))
        }
        let output = call.output.trimmingCharacters(in: .newlines)
        guard !output.isEmpty else { return out }
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        let shown = lines.prefix(maxOutputLines).joined(separator: "\n")
        out.append(s.run("\n", s.body))
        if call.isDelegate {
            // A sub-agent's report is Markdown written for a reader.
            out.append(PCodeTranscriptMarkdown.attributedString(
                forProse: shown, typography: typography, theme: theme, scale: 0.86))
        } else {
            out.append(s.run(shown, s.body))
        }
        if lines.count > maxOutputLines {
            out.append(s.run("\n… \(lines.count - maxOutputLines) more lines", s.dim))
        }
        return out
    }

    /// The edit's summary, then the start of its patch.
    static func diff(
        _ payload: PCodeDiffPayload,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        let s = Styles(typography: typography, theme: theme)
        let out = NSMutableAttributedString()
        out.append(s.run(PCodeDiffCardView.summaryLine(for: payload), s.primary))
        if let elapsed = payload.formattedElapsed {
            out.append(s.run("  \(elapsed)", s.dim))
        }
        out.append(s.run("\n", s.body))
        out.append(PCodeDiffCardView.attributedPatch(
            payload.patch, maxLines: maxOutputLines + 2, typography: typography, theme: theme))
        return out
    }

    /// More of the note than its two collapsed lines.
    static func narration(
        _ note: PCodeNarrationPayload,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        var markdown = note.markdown.isEmpty ? note.excerpt : note.markdown
        if markdown.count > maxNoteCharacters {
            markdown = String(markdown.prefix(maxNoteCharacters)) + "…"
        }
        return PCodeTranscriptMarkdown.attributedString(
            forProse: markdown,
            referenceDefinitions: note.referenceDefinitions,
            typography: typography,
            theme: theme,
            scale: 0.88)
    }
}

// MARK: - Document View Hookup

extension PCodeTranscriptDocumentView {
    /// Room kept between a peek and the edges of the visible transcript.
    private static let peekMargin: CGFloat = 8
    /// Gap between the row and its peek.
    private static let peekGap: CGFloat = 3

    func isPointOverRowPeek(_ point: CGPoint) -> Bool {
        guard let peek = rowPeekView, let host = peek.superview, rowPeek.shownItemID != nil else { return false }
        return peek.frame.contains(host.convert(point, from: self))
    }

    func showRowPeek(for id: String) {
        guard let item = item(withID: id),
              let row = mountedRow(forItemID: id),
              let anchor = row.peekAnchorRect,
              let scrollView = enclosingScrollView,
              let text = PCodeRowPeekContent.attributedText(for: item, typography: typography, theme: theme)
        else {
            rowPeek.showFailed()
            return
        }
        let peek = rowPeekView ?? PCodeRowPeekView()
        rowPeekView = peek
        peek.onClick = { [weak self] in
            self?.rowPeek.cancel()
            self?.toggleRowFromPeek(id: id)
        }

        let visible = scrollView.contentView.documentVisibleRect
        let anchorRect = row.convert(anchor, to: self)
        let margin = Self.peekMargin
        let size = peek.configure(text: text, maxWidth: visible.width - margin * 2, theme: theme)
        // The peek's text lines up with the row's text (and the prose).
        let textAlignedX = anchorRect.minX - anchor.minX + PCodeToolRowHeader.textX - PCodeRowPeekView.padX
        let x = max(visible.minX + margin, min(textAlignedX, visible.maxX - size.width - margin))
        var y = anchorRect.maxY + Self.peekGap
        if y + size.height > visible.maxY - margin, anchorRect.minY - Self.peekGap - size.height >= visible.minY + margin {
            y = anchorRect.minY - Self.peekGap - size.height
        }
        let frameInDocument = CGRect(x: x, y: y, width: size.width, height: size.height)
        peek.frame = scrollView.convert(frameInDocument, from: self)
        if peek.superview !== scrollView {
            peek.removeFromSuperview()
            scrollView.addSubview(peek, positioned: .above, relativeTo: nil)
        }
        peek.isHidden = false
        peek.layer?.removeAllAnimations()
        peek.layer?.opacity = 1
        if !PCodeMotion.appKitReduceMotion {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = PCodeMotion.scaled(PCodeMotion.peekEnterDuration)
            fade.timingFunction = PCodeMotion.easeOut
            peek.layer?.add(fade, forKey: "pcode.rowPeek.fade")
        }
    }

    func hideRowPeek() {
        guard let peek = rowPeekView, peek.superview != nil else { return }
        peek.onClick = nil
        peek.layer?.removeAllAnimations()
        guard !PCodeMotion.appKitReduceMotion, window != nil else {
            peek.removeFromSuperview()
            return
        }
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak peek] in
            // A new peek may have reused the view meanwhile.
            guard let peek, self?.rowPeek.shownItemID == nil else { return }
            peek.removeFromSuperview()
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = PCodeMotion.scaled(PCodeMotion.peekExitDuration)
        fade.timingFunction = PCodeMotion.easeOut
        peek.layer?.opacity = 0
        peek.layer?.add(fade, forKey: "pcode.rowPeek.fade")
        CATransaction.commit()
    }
}
