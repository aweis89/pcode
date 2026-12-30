import AppKit
import QuartzCore
import SwiftUI

/// Shared geometry and styling for the transcript's collapsible rows: single tool calls,
/// tool groups, sub-agents, edits, background jobs and collapsed notes.
///
/// A row's disclosure chevron (or status glyph) starts on the prose's left edge (`glyphX`),
/// so prose, chevrons, spinners and the live heading share one edge down the page, and
/// its text follows a step in (`textX`). The view itself starts `hang` points left of the
/// reading column, only to give the hover highlight room around the glyph. Timed rows reserve the trailing edge for the clock and
/// controls. Untimed rows hug their content.
///
/// Words that describe (tool names, counts, a command's stated purpose, a sub-agent's task)
/// are set in the reader's prose font (`labelFont`); text quoted from the machine (commands,
/// paths, patterns) is set in the code font (`literalFont`).
enum ToolRowHeader {
    /// How far a collapsible row's view starts left of the column.
    static let hang: CGFloat = 4
    /// The glyph's left edge inside a hung row: the prose's.
    static let glyphX: CGFloat = hang + ProseRowView.textInsetX
    /// The text's left edge inside a hung row, as far in from the glyph as a list item's
    /// text is from its bullet.
    static let textX: CGFloat = glyphX + MarkdownIndent.listMarkerWidth
    /// A collapsed row's (and an expanded card's header line's) height.
    static let height: CGFloat = 24
    /// `column` widened by `hang`, as far as a narrow pane has the room.
    static func hung(_ column: CGRect) -> CGRect {
        let hang = min(hang, max(0, column.minX))
        return CGRect(x: column.minX - hang, y: column.minY, width: column.width + hang, height: column.height)
    }
    /// The glyph's box. Whatever it shows is drawn from its left edge.
    static let glyphSize: CGFloat = 16
    /// The chevron's box, and how far left of the glyph's it starts: the arrow is narrower
    /// than the box it turns in, and it is the arrow that sits on the edge.
    static let chevronSize: CGFloat = 12
    static let chevronOutset: CGFloat = 3
    /// The chevron's vertical axis inside a hung row.
    static let chevronMidX: CGFloat = glyphX - chevronOutset + chevronSize * 0.5
    /// The hover highlight's inset from the row's left edge, and its padding after the content.
    static let hugMinX: CGFloat = 1
    static let hugTrailingPad: CGFloat = 7
    static let hugCornerRadius: CGFloat = 6
    static let allCorners: CACornerMask = [
        .layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner,
    ]
    /// Gap between the text and the trailing metadata or duration.
    static let durationGap: CGFloat = 8
    static let durationHeight: CGFloat = 16
    /// Gap between a row's trailing metadata (job id, line count, a sub-agent's model) and
    /// its clock.
    static let metaGap: CGFloat = 10
    /// A clock as wide as most get. Rows with metadata give their clock at least this much,
    /// so stacked rows' metadata ends on one edge and their clocks read as a column.
    static let clockSlotSample = "00m00s"
    /// Hover-only controls (copy, open in inspector) right after the highlight.
    static let controlGap: CGFloat = 2
    static let controlSize: CGFloat = 20
    /// Room kept clear at a row's right edge.
    static let trailingInset: CGFloat = 4

    static var durationFont: NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: Typography.secondarySize, weight: .regular)
    }

    static let literalScale: CGFloat = 0.80
    /// Scale of the line height every collapsible row's header clamps to, whichever fonts
    /// it mixes, and of `labelFont`: a step under prose.
    static let lineScale: CGFloat = Typography.secondarySize / CGFloat(Typography.defaultSize)

    /// Descriptive words: tool names, counts, purposes, a sub-agent's task.
    static func labelFont(_ typography: TypographySnapshot, weight: NSFont.Weight? = nil) -> NSFont {
        typography.proseNSFont(scale: lineScale, weight: weight)
    }

    /// Text quoted from the machine: commands, paths, patterns, output.
    static func literalFont(_ typography: TypographySnapshot) -> NSFont {
        typography.codeNSFont(scale: literalScale)
    }

    /// The font of a row's leading tool name: a word (`read`, `edit`) is a label, the shell
    /// prompt `$` is a mark from the terminal.
    static func nameFont(_ name: String, typography: TypographySnapshot) -> NSFont {
        name == "$" ? literalFont(typography) : labelFont(typography)
    }

    // MARK: Colors

    static func delegateAccent(_ theme: TranscriptTheme) -> NSColor {
        theme.isDark
            ? NSColor(srgbRed: 0.64, green: 0.69, blue: 0.98, alpha: 1)
            : NSColor(srgbRed: 0.34, green: 0.39, blue: 0.73, alpha: 1)
    }

    /// A collapsed row's leading words (the tool name, the count): metadata, so quieter than prose.
    static func primaryColor(_ theme: TranscriptTheme, running: Bool = false) -> NSColor {
        if running { return theme.foreground.withAlphaComponent(0.94) }
        return theme.secondaryForeground.withAlphaComponent(theme.isDark ? 0.63 : 0.72)
    }

    /// The rest of a collapsed row's text (summaries, breakdowns, counts).
    static func secondaryColor(_ theme: TranscriptTheme, running: Bool = false) -> NSColor {
        if running { return theme.foreground.withAlphaComponent(0.86) }
        return theme.secondaryForeground.withAlphaComponent(theme.isDark ? 0.52 : 0.59)
    }

    static func separatorColor(_ theme: TranscriptTheme) -> NSColor {
        theme.secondaryForeground.withAlphaComponent(0.32)
    }

    /// A settled duration: dimmer than the text it follows.
    static func durationColor(_ theme: TranscriptTheme) -> NSColor {
        theme.secondaryForeground.withAlphaComponent(theme.isDark ? 0.42 : 0.50)
    }

    /// A ticking clock: a step clearer than a settled one, and neutral. The spinner alone
    /// says the row is live.
    static func runningDurationColor(_ theme: TranscriptTheme) -> NSColor {
        theme.secondaryForeground.withAlphaComponent(theme.isDark ? 0.60 : 0.66)
    }

    /// Trailing metadata ahead of the clock: quieter than the clock it sits beside.
    static func metaColor(_ theme: TranscriptTheme) -> NSColor {
        theme.secondaryForeground.withAlphaComponent(theme.isDark ? 0.36 : 0.44)
    }

    /// The guide joining an expanded sub-agent to its nested rows.
    static func nestingGuideColor(_ theme: TranscriptTheme) -> NSColor {
        theme.secondaryForeground.withAlphaComponent(theme.isDark ? 0.30 : 0.28)
    }

    static func hoverColor(_ theme: TranscriptTheme) -> NSColor {
        theme.foreground.withAlphaComponent(theme.isDark ? 0.075 : 0.06)
    }

    /// A section heading as a header line (`Commands · 3 completed · 1 failed`): the title
    /// names the rows under it, so it is a step heavier and clearer than their text; the
    /// counts are a summary's. The plain heading over a short list and the row a long
    /// `Commands` section folds into draw this same line, so folding never restyles it.
    static func sectionHeadingText(
        parts: [String],
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        let lineHeight = typography.lineHeight(scale: lineScale)
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        style.lineBreakMode = .byTruncatingTail
        let out = NSMutableAttributedString()
        func append(_ string: String, _ font: NSFont, _ color: NSColor) {
            out.append(NSAttributedString(
                string: string, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
        }
        for (index, part) in parts.enumerated() {
            if index == 0 {
                append(part, labelFont(typography, weight: .medium), theme.foreground.withAlphaComponent(0.82))
            } else {
                append(ToolGrouper.headingSeparator, labelFont(typography), separatorColor(theme))
                append(part, labelFont(typography), secondaryColor(theme))
            }
        }
        return out
    }

    // MARK: Geometry

    /// Top of the header line's text in a row whose header is `headerHeight` tall.
    static func textY(headerHeight: CGFloat, lineHeight: CGFloat) -> CGFloat {
        max(2, floor((headerHeight - lineHeight) * 0.5))
    }

    /// The vertical centre of a header line's text as the eye reads it: halfway between the
    /// middle of its capitals and the middle of its lowercase. A clamped line keeps its spare
    /// height above the letters, so this sits below the row's own centre. It depends on the
    /// typography alone, never on a row's text, so every row's glyph lands on the same line.
    static func textMidY(headerHeight: CGFloat, typography: TypographySnapshot) -> CGFloat {
        let lineHeight = typography.lineHeight(scale: lineScale)
        let baseline = textY(headerHeight: headerHeight, lineHeight: lineHeight)
            + (lineHeight - headerDescent(typography)).rounded(.down)
        return baseline - opticalRise(labelFont(typography))
    }

    /// The deeper of the two header fonts' descents: what a line mixing them sits on.
    static func headerDescent(_ typography: TypographySnapshot) -> CGFloat {
        max(-labelFont(typography).descender, -literalFont(typography).descender)
    }

    /// How far `textView`'s first line rests below the baseline every header line shares,
    /// to subtract from the text view's y.
    ///
    /// A clamped line rests on its deepest descender, so a line set only in the shallower
    /// of the two header fonts (a bare command, or a summary of counts) would sit lower
    /// than a neighbour that mixes both. Measured from the laid-out line, so a fallback
    /// font's metrics count too; bounded, since the text may only shift within its padding.
    @MainActor static func baselineShift(
        of textView: TextKit2BlockView,
        typography: TypographySnapshot
    ) -> CGFloat {
        guard let actual = textView.firstLineBaseline() else { return 0 }
        let lineHeight = typography.lineHeight(scale: lineScale)
        let shared = (lineHeight - headerDescent(typography)).rounded(.down)
        // A whole point, so the text never lands between pixels.
        return min(2, max(-2, (actual - shared).rounded()))
    }

    /// How far above its baseline `font`'s text centres for the eye.
    static func opticalRise(_ font: NSFont) -> CGFloat {
        (font.capHeight + font.xHeight) * 0.25
    }

    /// The same centre measured from `textView`'s laid-out first line, in its superview's
    /// coordinates, for rows whose text is not a tool header's (collapsed notes).
    @MainActor static func textMidY(of textView: TextKit2BlockView) -> CGFloat? {
        guard let baseline = firstBaseline(of: textView),
              let storage = textView.textContentStorage.attributedString, storage.length > 0,
              let font = storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        else { return nil }
        return baseline - opticalRise(font)
    }

    /// The glyph's frame in a row whose header line is `headerHeight` tall, centred
    /// on the header text (`textMidY`) and never outside the header.
    static func glyphFrame(headerHeight: CGFloat, typography: TypographySnapshot) -> CGRect {
        glyphFrame(midY: textMidY(headerHeight: headerHeight, typography: typography), within: headerHeight)
    }

    /// The glyph's frame centred on `midY`, on a whole point and inside `height`.
    /// Every row that shows a glyph goes through here, so they all round the same way.
    static func glyphFrame(midY: CGFloat, within height: CGFloat) -> CGRect {
        let y = min(max(0, (midY - glyphSize * 0.5).rounded()), max(0, height - glyphSize))
        return CGRect(x: glyphX, y: y, width: glyphSize, height: glyphSize)
    }

    /// Width that holds `text` and every string with the same digit count, so a ticking
    /// clock in monospaced digits never changes width. It includes the label's own insets
    /// (`labelSlack`), so a clock in a slot wider than itself ends where a snug one does.
    static func durationWidth(_ text: String) -> CGFloat {
        let zeroed = String(text.map { $0.isNumber ? "0" : $0 })
        return ceil((zeroed as NSString).size(withAttributes: [.font: durationFont]).width) + labelSlack
    }

    static func styleDuration(_ label: NSTextField, color: NSColor) {
        label.font = durationFont
        label.textColor = color
        label.alignment = .right
        label.lineBreakMode = .byClipping
    }

    /// Room for a row's controls (each `controlSize` wide) after its highlight.
    static func controlsWidth(count: Int) -> CGFloat {
        guard count > 0 else { return 0 }
        return controlGap + CGFloat(count) * controlSize + CGFloat(count - 1) * controlGap
    }

    /// What a row keeps clear for its controls. A row with trailing text always keeps at least
    /// one control's room, even with no control to show, so stacked rows' trailing text ends
    /// on one edge and hovering never moves it. Without any, only a hovered row makes room.
    static func reservedControlsWidth(_ controlsWidth: CGFloat, hasTrailing: Bool, hovered: Bool) -> CGFloat {
        if hasTrailing { return max(controlsWidth, self.controlsWidth(count: 1)) }
        return hovered ? controlsWidth : 0
    }

    /// Width of the clock's slot in a row that also shows metadata: the clock's own, or the
    /// standard slot when that is wider (or the row has no clock yet).
    static func clockSlotWidth(_ text: String?) -> CGFloat {
        max(text.map(durationWidth) ?? 0, durationWidth(clockSlotSample))
    }

    /// Width a metadata label needs: `NSTextField` insets its text, so the measured width
    /// alone would truncate it.
    static func metaWidth(_ text: String) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: durationFont]).width) + labelSlack
    }

    /// What an `NSTextField` label needs beyond its text's measured width to draw it whole.
    static let labelSlack: CGFloat = 5

    /// What the trailing metadata and duration take after the text, gaps included.
    static func trailingWidth(metaWidth: CGFloat?, durationWidth: CGFloat?) -> CGFloat {
        switch (metaWidth, durationWidth) {
        case (nil, nil): return 0
        case (let meta?, nil): return durationGap + meta
        case (nil, let duration?): return durationGap + duration
        case (let meta?, let duration?): return durationGap + meta + metaGap + duration
        }
    }

    /// The most room a row's header text gets: whatever is left of `rowWidth` once the
    /// metadata, the duration, the highlight's padding and the controls fit after it. Text
    /// truncates only at this edge.
    static func maxTextWidth(
        rowWidth: CGFloat,
        metaWidth: CGFloat? = nil,
        durationWidth: CGFloat?,
        controlsWidth: CGFloat
    ) -> CGFloat {
        let trailing = trailingWidth(metaWidth: metaWidth, durationWidth: durationWidth)
        return max(1, rowWidth - textX - trailingInset - controlsWidth - hugTrailingPad - trailing)
    }

    struct Layout: Equatable {
        /// The trailing metadata's frame (job id, line count, a sub-agent's model), ahead of
        /// the duration, when the row shows any.
        var metaFrame: CGRect?
        /// The inline duration's frame, when the row shows one.
        var durationFrame: CGRect?
        /// The hover highlight and click target: chevron through duration, and through
        /// every visible line when the row shows more than one.
        var hugRect: CGRect
        /// Where the first hover-only control starts.
        var controlsX: CGFloat
        /// Vertical centre of the first (header) line, where the controls sit.
        var headerMidY: CGFloat

        /// The hover region the controls add: their frames plus a 1pt bridge from the
        /// highlight, so moving from the highlight to a control never drops hover.
        func controlsHoverRect(_ controls: CGRect) -> CGRect {
            guard !controls.isEmpty else { return .zero }
            return controls.union(CGRect(x: hugRect.maxX, y: controls.minY, width: 1, height: controls.height))
        }
    }

    /// Where a row's first hover control goes: right after the highlight, but never past
    /// the row's right edge.
    static func controlsStartX(layout: Layout, rowWidth: CGFloat, controlsWidth: CGFloat) -> CGFloat {
        min(layout.controlsX, rowWidth - trailingInset - max(0, controlsWidth - controlGap))
    }

    /// How far below a duration label's top its baseline sits.
    @MainActor private static let durationBaselineOffset: CGFloat = {
        let label = NSTextField(labelWithString: "0.0s")
        label.font = durationFont
        label.sizeToFit()
        return label.firstBaselineOffsetFromTop
    }()

    /// The first line's baseline in `textView`'s superview coordinates, so the duration
    /// can sit on it whatever the text's font and line height.
    @MainActor static func firstBaseline(of textView: TextKit2BlockView) -> CGFloat? {
        textView.firstLineBaseline().map { textView.frame.minY + $0 }
    }

    /// Lay out a header line whose text is `usedTextWidth` wide, starting at `textX`: the
    /// metadata, then the duration, follow it. With `baseline`, both sit on the text's
    /// baseline; otherwise they are centred.
    /// A row showing more lines below the header passes their widest `blockWidth` and the
    /// block's bottom `blockMaxY`, so the highlight covers all of it.
    @MainActor static func layout(
        usedTextWidth: CGFloat,
        metaWidth: CGFloat? = nil,
        durationWidth: CGFloat?,
        baseline: CGFloat? = nil,
        headerHeight: CGFloat,
        blockWidth: CGFloat? = nil,
        blockMaxY: CGFloat? = nil
    ) -> Layout {
        var contentMaxX = textX + max(0, ceil(usedTextWidth))
        let trailingY = baseline.map { round($0 - durationBaselineOffset) }
            ?? floor((headerHeight - durationHeight) * 0.5)
        var metaFrame: CGRect?
        if let metaWidth {
            let frame = CGRect(x: contentMaxX + durationGap, y: trailingY, width: metaWidth, height: durationHeight)
            metaFrame = frame
            contentMaxX = frame.maxX
        }
        var durationFrame: CGRect?
        if let durationWidth {
            let frame = CGRect(
                x: contentMaxX + (metaFrame == nil ? durationGap : metaGap),
                y: trailingY,
                width: durationWidth,
                height: durationHeight)
            durationFrame = frame
            contentMaxX = frame.maxX
        }
        if let blockWidth {
            contentMaxX = max(contentMaxX, textX + ceil(blockWidth))
        }
        let bottom = max(headerHeight - 1, (blockMaxY ?? 0) + 1)
        let hug = CGRect(
            x: hugMinX,
            y: 1,
            width: contentMaxX + hugTrailingPad - hugMinX,
            height: max(1, bottom - 1))
        return Layout(
            metaFrame: metaFrame,
            durationFrame: durationFrame,
            hugRect: hug,
            controlsX: hug.maxX + controlGap,
            headerMidY: headerHeight * 0.5)
    }

    /// The width a laid-out text view's lines actually use (at most `limit` lines).
    static func usedWidth(of textView: TextKit2BlockView, lines limit: Int = 1) -> CGFloat {
        let frames = textView.lineFrames(limit: limit).frames
        let widest = frames.map(\.maxX).max() ?? 0
        return min(textView.frame.width, ceil(widest))
    }
}

/// The leading glyph of a collapsible row: a disclosure chevron or, when the row has news
/// to report, its status (a spinner while running, a tinted cross when it failed, a muted
/// mark for a non-zero exit or a group with some failures). A plain success shows no
/// status at all. Status wins at rest; hovering or expanding the row brings the chevron
/// back, so the click target always reads as one.
final class RowDisclosureGlyph: NSView {
    enum Status: Equatable {
        case none
        case running
        case succeeded
        case stopped
        case failed
        /// Worth a look but not a failure: a non-zero exit, or a group where only some failed.
        case attention
        /// A sub-agent stopped on a question.
        case waiting
    }

    let chevronContainer = NSView()
    private let chevronView = NSImageView()
    private let statusView = NSImageView()
    private let runningDot = RunningDotView()
    private var lastIsExpanded: Bool?
    private var lastStatus: Status = .none

    /// Whether the chevron (rather than a status) is showing (tests and accessibility).
    private(set) var showsChevron = false
    private(set) var status: Status = .none
    private(set) var isExpanded = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        chevronContainer.wantsLayer = true
        chevronView.imageScaling = .scaleNone
        chevronView.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold))
        chevronContainer.addSubview(chevronView)
        addSubview(chevronContainer)
        statusView.wantsLayer = true
        statusView.imageScaling = .scaleNone
        statusView.imageAlignment = .alignLeft
        addSubview(statusView)
        runningDot.isHidden = true
        addSubview(runningDot)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Whether the glyph is the chevron: always for a plain row that expands, and for a
    /// row with a status only while it is hovered or expanded.
    static func showsChevron(status: Status, canExpand: Bool, isExpanded: Bool, hovered: Bool) -> Bool {
        guard canExpand else { return false }
        return status == .none || isExpanded || hovered
    }

    static func statusSymbol(_ status: Status) -> (name: String, label: String)? {
        switch status {
        case .none, .running: return nil
        case .succeeded: return ("checkmark", "Succeeded")
        case .stopped: return ("stop.circle", "Stopped")
        case .failed: return ("xmark.circle", "Failed")
        case .attention: return ("exclamationmark.circle", "Needs attention")
        case .waiting: return ("questionmark.circle.fill", "Waiting for an answer")
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        updateChevronRotation(isExpanded: isExpanded, animated: false)
    }

    override func layout() {
        super.layout()
        layoutGlyphSubviews()
        updateChevronRotation(isExpanded: isExpanded, animated: false)
    }

    private func chevronRect(in box: CGRect) -> CGRect {
        let chevSize = ToolRowHeader.chevronSize
        return CGRect(
            x: -ToolRowHeader.chevronOutset, y: floor((box.height - chevSize) * 0.5),
            width: chevSize, height: chevSize)
    }

    private func layoutGlyphSubviews() {
        let box = bounds
        let chevRect = chevronRect(in: box)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let chevLayer = chevronContainer.layer
        let expectedCenter = CGPoint(x: chevRect.midX, y: chevRect.midY)
        let needsChevronFrame: Bool
        if chevronContainer.bounds.size != chevRect.size {
            needsChevronFrame = true
        } else if let chevLayer, chevLayer.anchorPoint == CGPoint(x: 0.5, y: 0.5) {
            needsChevronFrame = chevLayer.position != expectedCenter
        } else {
            needsChevronFrame = chevronContainer.frame != chevRect
        }
        if needsChevronFrame {
            chevLayer?.transform = CATransform3DIdentity
            chevLayer?.anchorPoint = .zero
            chevronContainer.frame = chevRect
        }
        chevronView.frame = chevronContainer.bounds
        statusView.frame = box
        runningDot.frame = CGRect(x: 0, y: floor((box.height - 12) * 0.5), width: 12, height: 12)
        CATransaction.commit()
    }

    func configure(
        status: Status,
        canExpand: Bool,
        isExpanded: Bool,
        hovered: Bool,
        theme: TranscriptTheme,
        isDelegate: Bool = false,
        animated: Bool = false
    ) {
        self.status = status
        self.isExpanded = isExpanded
        let chevron = Self.showsChevron(status: status, canExpand: canExpand, isExpanded: isExpanded, hovered: hovered)
        let fade = animated && showsChevron != chevron && window != nil
        showsChevron = chevron

        layoutGlyphSubviews()

        chevronView.contentTintColor = theme.secondaryForeground.withAlphaComponent(hovered ? 0.85 : 0.6)
        if let symbol = Self.statusSymbol(status) {
            statusView.image = NSImage(systemSymbolName: symbol.name, accessibilityDescription: symbol.label)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10.5, weight: .regular))
            if status == .failed {
                statusView.contentTintColor = isDelegate
                    ? (theme.isDark
                        ? NSColor(srgbRed: 0.93, green: 0.56, blue: 0.63, alpha: 0.9)
                        : NSColor(srgbRed: 0.71, green: 0.26, blue: 0.35, alpha: 0.9))
                    : theme.toolFailureForeground
            } else if status == .waiting {
                statusView.contentTintColor = theme.palette.color(.attention)
            } else {
                statusView.contentTintColor = theme.secondaryForeground.withAlphaComponent(0.62)
            }
        } else {
            statusView.image = nil
        }
        if status == .running {
            runningDot.startAnimating(color: theme.palette.color(.running))
        } else if lastStatus == .running {
            runningDot.stopAnimating()
        }
        lastStatus = status

        let statusVisible = !chevron && status != .none
        Motion.runLayerTransaction(animated: fade) {
            chevronContainer.layer?.opacity = chevron ? 1 : 0
            statusView.layer?.opacity = (statusVisible && status != .running) ? 1 : 0
            runningDot.layer?.opacity = (statusVisible && status == .running) ? 1 : 0
        }
        chevronContainer.isHidden = !canExpand
        runningDot.isHidden = status != .running

        updateChevronRotation(isExpanded: isExpanded, animated: animated && lastIsExpanded != nil && lastIsExpanded != isExpanded)
        lastIsExpanded = isExpanded
    }

    func reset() {
        isExpanded = false
        lastIsExpanded = nil
        lastStatus = .none
        status = .none
        showsChevron = false
        runningDot.stopAnimating()
        runningDot.isHidden = true
        chevronContainer.layer?.removeAllAnimations()
        chevronContainer.layer?.transform = CATransform3DIdentity
    }

    private func updateChevronRotation(isExpanded: Bool, animated: Bool) {
        guard let chevLayer = chevronContainer.layer else { return }
        let chevRect = chevronRect(in: bounds)
        // Clockwise a quarter turn in this flipped view: the chevron points down.
        let targetAngle: CGFloat = isExpanded ? (.pi / 2) : 0
        let targetAnchor = CGPoint(x: 0.5, y: 0.5)
        let targetPosition = CGPoint(x: chevRect.midX, y: chevRect.midY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if chevLayer.bounds.size != chevRect.size {
            chevLayer.bounds = CGRect(origin: .zero, size: chevRect.size)
        }
        if chevLayer.anchorPoint != targetAnchor {
            chevLayer.anchorPoint = targetAnchor
        }
        if chevLayer.position != targetPosition {
            chevLayer.position = targetPosition
        }
        chevLayer.transform = CATransform3DMakeRotation(targetAngle, 0, 0, 1)
        CATransaction.commit()
        if animated && !Motion.appKitReduceMotion && window != nil {
            let anim = CABasicAnimation(keyPath: "transform.rotation.z")
            anim.fromValue = isExpanded ? 0 : (CGFloat.pi / 2)
            anim.toValue = targetAngle
            anim.duration = Motion.scaled(Motion.chevronDuration)
            anim.timingFunction = Motion.easeOutCubic
            chevLayer.add(anim, forKey: "pcode.row.chevron")
        } else {
            chevLayer.removeAnimation(forKey: "pcode.row.chevron")
        }
    }
}

/// A delegated sub-agent's provider mark and model name, in the header line's trailing
/// metadata slot ahead of the clock (collapsed and expanded, while running and after
/// completion). It is plain text beside a tinted mark, in the clock's own type, so stacked
/// sub-agents line their models up in a column without a pill competing with the task.
///
/// Subclassing `NSButton` keeps the badge in `TranscriptDocumentView.hitTest(_:)`'s
/// pass-through list so AppKit delivers its `toolTip` even when the row is not yet expandable,
/// while mouse presses and drags forward seamlessly to the row's disclosure header or document.
final class DelegateModelBadgeView: NSButton {
    private var presentation: AgentModelPresentation?
    static func providerIcon(_ presentation: AgentModelPresentation?) -> NSImage? {
        let symbol: String
        switch presentation?.palette {
        case .claude, .anthropic: symbol = "asterisk"
        case .google, .googleCloud, .antigravity: symbol = "sparkle"
        case .openai: return Self.openAIIcon
        default: symbol = "cpu"
        }
        return NSImage(systemSymbolName: symbol, accessibilityDescription: presentation?.providerLabel)?
            .withSymbolConfiguration(Self.iconSymbolConfig)
    }

    private static let openAIIcon: NSImage = {
        let size = NSSize(width: iconSize, height: iconSize)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            // Each lobe turns inward to form one side of the central hexagon.
            // Leave a little padding around the 24-unit mark for antialiasing.
            context.translateBy(x: rect.midX, y: rect.midY)
            context.scaleBy(x: rect.width / 25, y: rect.height / 25)
            context.setStrokeColor(NSColor.black.cgColor)
            context.setLineWidth(1.8)
            context.setLineJoin(.round)
            for _ in 0..<6 {
                context.addArc(center: CGPoint(x: -1.25, y: 5.95), radius: 5.25,
                               startAngle: .pi / 5, endAngle: .pi, clockwise: false)
                context.addLine(to: CGPoint(x: -6.5, y: 0.4))
                context.addLine(to: CGPoint(x: 0, y: -3.35))
                context.strokePath()
                context.rotate(by: .pi / 3)
            }
            return true
        }
        image.isTemplate = true
        return image
    }()

    /// The trailing slot's own height, so the name shares the clock's baseline.
    static let height: CGFloat = ToolRowHeader.durationHeight
    static let iconSize: CGFloat = 11
    static let iconGap: CGFloat = 2.5
    static let minimumWidth: CGFloat = 36
    static let maxWidth: CGFloat = 160

    static var labelFont: NSFont { ToolRowHeader.durationFont }

    private static let iconSymbolConfig = NSImage.SymbolConfiguration(pointSize: 8.5, weight: .medium)

    let iconView = NSImageView()
    let labelView = NSTextField(labelWithString: "")
    weak var forwardingHeaderButton: DisclosureHeaderButton?

    private weak var activeMouseTarget: NSView?
    private var lastTheme: TranscriptTheme?
    private var lastRunning = false
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        title = ""
        focusRingType = .none
        refusesFirstResponder = true
        if let buttonCell = cell as? NSButtonCell {
            buttonCell.highlightsBy = []
            buttonCell.showsStateBy = []
        }
        wantsLayer = true
        layer?.masksToBounds = true

        iconView.imageScaling = .scaleNone
        addSubview(iconView)

        labelView.isEditable = false
        labelView.isSelectable = false
        labelView.drawsBackground = false
        labelView.isBezeled = false
        labelView.font = Self.labelFont
        labelView.lineBreakMode = .byTruncatingTail
        labelView.maximumNumberOfLines = 1
        labelView.usesSingleLineMode = true
        labelView.cell?.truncatesLastVisibleLine = true
        addSubview(labelView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Width that shows `label` whole (`ToolRowHeader.metaWidth` covers the text
    /// field's own insets; the measured text alone would truncate it).
    static func intrinsicWidth(for label: String) -> CGFloat {
        min(maxWidth, max(minimumWidth, iconSize + iconGap + ToolRowHeader.metaWidth(label)))
    }

    func configure(identity: WorkerIdentity, running: Bool, theme: TranscriptTheme) {
        presentation = AgentModelPresentation.parse(identity.model)
        lastTheme = theme
        lastRunning = running
        iconView.image = Self.providerIcon(presentation)
        iconView.setAccessibilityLabel(presentation?.providerLabel)
        labelView.stringValue = identity.displayName
        toolTip = identity.help
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(identity.model)
        setAccessibilityHelp(identity.help)
        layoutContent()
        applyAppearance()
    }

    func applyAppearance() {
        guard let theme = lastTheme, let presentation else { return }
        let tint = NSColor(presentation.palette.tint(isDark: theme.isDark))
        // The provider's colour stays on the mark alone; the name reads as the clock does.
        iconView.contentTintColor = tint.withAlphaComponent(lastRunning ? 0.95 : 0.72)
        labelView.textColor = lastRunning
            ? ToolRowHeader.runningDurationColor(theme)
            : ToolRowHeader.durationColor(theme)
    }

    func reset() {
        isHidden = true
        activeMouseTarget = nil
        toolTip = nil
        presentation = nil
        lastTheme = nil
        lastRunning = false
        iconView.image = nil
        labelView.stringValue = ""
        setAccessibilityLabel(nil)
        setAccessibilityHelp(nil)
    }

    override func layout() {
        super.layout()
        layoutContent()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func layoutContent() {
        // The name fills the slot's height, as the clock's label does, so both share a
        // baseline; the mark centres on the name's capitals.
        let labelX = Self.iconSize + Self.iconGap
        labelView.frame = CGRect(x: labelX, y: 0, width: max(1, bounds.width - labelX), height: bounds.height)
        let capMidY = labelView.firstBaselineOffsetFromTop - Self.labelFont.capHeight * 0.5
        iconView.frame = CGRect(
            x: 0, y: (capMidY - Self.iconSize * 0.5).rounded(), width: Self.iconSize, height: Self.iconSize)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        return self
    }

    private var transcriptDocumentView: TranscriptDocumentView? {
        var ancestor = superview
        while let current = ancestor {
            if let doc = current as? TranscriptDocumentView { return doc }
            ancestor = current.superview
        }
        return nil
    }

    private func resolveMouseTarget() -> NSView? {
        if let header = forwardingHeaderButton, !header.isHidden {
            return header
        }
        return transcriptDocumentView
    }

    override func mouseDown(with event: NSEvent) {
        let target = resolveMouseTarget()
        activeMouseTarget = transcriptDocumentView != nil ? target : nil
        target?.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        activeMouseTarget?.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        let target = activeMouseTarget
        activeMouseTarget = nil
        target?.mouseUp(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        resolveMouseTarget()?.menu(for: event) ?? super.menu(for: event)
    }
}

/// Invisible hit target over a disclosure row's header: a click without a drag toggles
/// the row, as native disclosure rows do; the second click of a double-click doesn't
/// toggle it again, and a click on a link opens the link instead. Mouse events are forwarded to the transcript
/// document view, so a drag that starts on the header still makes a model-owned text
/// selection, and right-clicks get the transcript's context menu. Without a document
/// view (standalone or in tests) it behaves as a plain button. Being an `NSButton` keeps
/// it in the document view's hit-test pass-through list and gives it a button role and
/// press action for accessibility.
final class DisclosureHeaderButton: NSButton {
    /// Movement (in points) beyond which a press counts as a drag rather than a click.
    static let clickSlop: CGFloat = 3

    private var mouseDownLocation: NSPoint?
    private var isDragging = false
    private var isMultiClick = false
    /// The document view that took this press's mouseDown. Held for the whole gesture so a
    /// row unmounted mid-press still finishes the document's drag state on mouseUp.
    private weak var gestureDocument: TranscriptDocumentView?
    /// When set, only the top `hitHeight` points take clicks; the rest of the frame (still
    /// tinted on hover) passes clicks through to the text below.
    var hitHeight: CGFloat?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        title = ""
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var transcriptDocumentView: TranscriptDocumentView? {
        var ancestor = superview
        while let current = ancestor {
            if let doc = current as? TranscriptDocumentView { return doc }
            ancestor = current.superview
        }
        return nil
    }

    /// The link under `point` (in this button's coordinates) in the enclosing row's text,
    /// using the same lookup the document view uses to open links on click.
    func linkURL(at point: NSPoint) -> URL? {
        var ancestor = superview
        while let current = ancestor {
            if let row = current as? TranscriptRowHosting {
                return row.linkURL(at: row.convert(point, from: self))
            }
            ancestor = current.superview
        }
        return nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard hit === self, let hitHeight else { return hit }
        let local = convert(point, from: superview)
        let fromTop = isFlipped ? local.y : bounds.height - local.y
        return fromTop <= hitHeight ? self : nil
    }

    /// Whether a press from `start` to `end` with `clickCount` is a toggle click.
    static func isToggleClick(from start: NSPoint, to end: NSPoint, clickCount: Int) -> Bool {
        clickCount <= 1 && hypot(end.x - start.x, end.y - start.y) <= clickSlop
    }

    /// Subtle header highlight; `nil` clears it.
    func setHoverTint(
        _ color: NSColor?,
        cornerRadius: CGFloat = 6,
        maskedCorners: CACornerMask = [],
        animated: Bool = false
    ) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            Motion.runLayerTransaction(animated: animated) {
                layer?.backgroundColor = color?.cgColor
                layer?.cornerRadius = cornerRadius
                layer?.maskedCorners = maskedCorners
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        gestureDocument = transcriptDocumentView
        guard let doc = gestureDocument else {
            super.mouseDown(with: event)
            return
        }
        mouseDownLocation = event.locationInWindow
        isDragging = false
        isMultiClick = event.clickCount > 1
        doc.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let doc = gestureDocument else {
            if mouseDownLocation == nil { super.mouseDragged(with: event) }
            return
        }
        if !isDragging, let start = mouseDownLocation,
           !Self.isToggleClick(from: start, to: event.locationInWindow, clickCount: 1) {
            isDragging = true
        }
        // Small jitter inside the slop is still a click: don't let it start a selection.
        if isDragging {
            doc.mouseDragged(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let doc = gestureDocument else {
            if mouseDownLocation == nil { super.mouseUp(with: event) }
            mouseDownLocation = nil
            return
        }
        let start = mouseDownLocation
        // Toggle only if the row is still mounted in the same document (not recycled
        // mid-press). A click on a link opens it (the document view's mouseUp does that)
        // instead of toggling.
        let shouldToggle = !doc.textSelection.pressOpenedPreview && !isDragging && !isMultiClick && transcriptDocumentView === doc && start.map {
            Self.isToggleClick(from: $0, to: event.locationInWindow, clickCount: event.clickCount)
        } == true && linkURL(at: convert(event.locationInWindow, from: nil)) == nil
        mouseDownLocation = nil
        isDragging = false
        isMultiClick = false
        gestureDocument = nil
        doc.mouseUp(with: event)
        if shouldToggle, let action {
            NSApp.sendAction(action, to: target, from: self)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        transcriptDocumentView?.menu(for: event) ?? super.menu(for: event)
    }
}
